// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 外部预编译包索引加载协议（`PackageIndexProvider`）与内置最小核心标准库引导。

const std = @import("std");
const common = @import("common");
const ids = @import("../ids.zig");
const pkg_state_mod = @import("PackageState.zig");
const file_state_mod = @import("FileState.zig");
const type_interner_mod = @import("../interner/TypeInterner.zig");
const queries_mod = @import("../view/Queries.zig");
const db_mod = @import("Database.zig");

const CallableHeaderSig = pkg_state_mod.CallableHeaderSig;
const CallableParamSig = pkg_state_mod.CallableParamSig;
const Database = db_mod.Database;
const DefEntry = pkg_state_mod.DefEntry;
const DefFlags = pkg_state_mod.DefFlags;
const DefId = ids.DefId;
const ExportEntry = pkg_state_mod.ExportEntry;
const ExtendEntry = pkg_state_mod.ExtendEntry;
const ExtendTargetKind = pkg_state_mod.ExtendTargetKind;
const InternedId = ids.InternedId;
const Location = queries_mod.Location;
const NominalHeader = pkg_state_mod.NominalHeader;
const PackageId = ids.PackageId;
const PackageState = pkg_state_mod.PackageState;
const PlatformError = file_state_mod.PlatformError;
const PrimKind = ids.PrimKind;
const SymbolKind = ids.SymbolKind;
const TypeAliasHeader = pkg_state_mod.TypeAliasHeader;
const TypeId = ids.TypeId;
const TypeInterner = type_interner_mod.TypeInterner;
const TypeParamRef = ids.TypeParamRef;
const Visibility = ids.Visibility;

/// 预编译索引符号检索命中项（支撑未导入标准库符号的自动导入补全）。
pub const PreloadSymbolMatch = struct {
    pkg: PackageId,
    name: InternedId,
    kind: SymbolKind,
};

/// 预编译包索引加载器（纯内存抽象，无宿主磁盘 I/O 依赖）。
pub const PackageIndexProvider = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// 查询给定 `PackageId` 是否由预编译索引提供。
        hasPackage: *const fn (ctx: *anyopaque, db: *Database, pkg: PackageId) bool,

        /// 将目标包反序列化到新分配的 `*PackageState`（必须通过 `db.gpa` 分配并置 `is_preloaded = true`，
        /// 同时填充包内 `defs`、`nominal_headers`、`type_alias_headers`、`callable_headers`、`prop_types`、`explicit_var_types`、
        /// `top_exports`、`enum_ctors`、`member_to_owners`、`extends` 及对应文档注释句柄；内置目录在加载后自行写入内置类型文档）。
        /// 返回的 `*PackageState` 所有权移交 `Database`，由 `Database` 统一托管与释放。
        loadPackage: *const fn (
            ctx: *anyopaque,
            db: *Database,
            pkg: PackageId,
        ) PlatformError!?*PackageState,

        /// 列举指定父包下的直接子包列表（`parent == null` 时列举根包，支撑 `import std.` 补全）。
        /// 返回切片由调用者传入的 `alloc` 分配，结束后须由调用者释放。
        listSubpackages: *const fn (
            ctx: *anyopaque,
            db: *Database,
            parent: ?PackageId,
            alloc: std.mem.Allocator,
        ) PlatformError![]PackageId,

        /// 按标识符前缀检索尚未加载的预编译包中可自动导入的公开符号。
        /// 返回切片由调用者传入的 `alloc` 分配，结束后须由调用者释放。
        searchExportedSymbols: *const fn (
            ctx: *anyopaque,
            db: *Database,
            prefix: []const u8,
            alloc: std.mem.Allocator,
        ) PlatformError![]PreloadSymbolMatch,

        /// 在执行定义跳转或类型定义跳转时，按需为预编译声明生成只读内存声明源码（`FileType.Header`）并返回精确跳转位置 `Location`。
        materializeHeaderSource: *const fn (
            ctx: *anyopaque,
            db: *Database,
            def: DefId,
        ) PlatformError!?Location,
    };
};

/// 引导初始化内置最小 `std.core` 只读核心包并绑定 `Database.types.known` 与基础类型默认文档注释。
/// 仅在未配置外部 `preload_provider` 或外部索引未提供 `std.core` 时由 `Database.init` / `Database.gcTypes` 调用。
pub fn bootstrapBuiltinCore(db: *Database) PlatformError!void {
    const s_std = try db.strings.intern("std");
    const s_core = try db.strings.intern("core");
    const core_pkg = try db.pkg_interner.internPackage(null, &.{ s_std, s_core });
    const pkg_info = db.pkg_interner.getPackage(core_pkg);

    const state = try db.gpa.create(PackageState);
    errdefer db.gpa.destroy(state);
    state.* = .{
        .pkg_id = core_pkg,
        .module_id = pkg_info.module_id,
        .pkg_vis = .public,
        .is_preloaded = true,
        .is_bootstrap = true,
        .generation = 1,
        .arena = .init(db.gpa),
    };
    errdefer state.deinit();

    const a = state.arena.allocator();
    var defs_buf: std.ArrayListUnmanaged(DefEntry) = .empty;

    // 可调用成员的形参规格（引导包成员一律为公开、无默认值）。
    const ParamSpec = struct {
        /// 形参名称（`null` 表示不具名）。
        name: ?[]const u8,
        ty: TypeId,
        /// 是否为命名实参（`name!: T`）。
        is_named: bool = false,
    };

    // 引导包成员规格：按成员种类统一写入 `DefEntry` 与对应签名/类型表。
    const MemberSpec = struct {
        kind: SymbolKind,
        /// 成员名称；运算符按源码书写形式（如 `+`、`[]`）。
        name: []const u8,
        /// 成员前导文档注释正文。
        doc: []const u8,
        flags: DefFlags = .{},
        /// 成员自身声明的类型形参名称（如 `Option<T>.map<R>` 的 `R`）。
        type_params: []const []const u8 = &.{},
        /// 属性/字段类型，或可调用成员的显式返回类型。
        ty: ?TypeId = null,
        /// 可调用成员的形参列表；`null` 表示属性或字段成员。
        params: ?[]const ParamSpec = null,
        /// 可调用成员沿用的泛型形参引用（构造器沿用宿主类型形参）；`null` 时取成员自身类型形参。
        sig_type_params: ?[]const TypeParamRef = null,
    };

    // 登记单个引导包成员并写入对应签名/类型表，返回其稳定 `DefId`。
    const appendMember = struct {
        fn call(
            db_inner: *Database,
            alloc: std.mem.Allocator,
            buf: *std.ArrayListUnmanaged(DefEntry),
            st: *PackageState,
            owner: DefId,
            spec: MemberSpec,
        ) PlatformError!DefId {
            const def_idx: u32 = @intCast(buf.items.len);
            const def_id: DefId = .{ .pkg = st.pkg_id, .pkg_gen = st.generation, .idx = def_idx };
            const tp_names = try alloc.alloc(InternedId, spec.type_params.len);
            const tp_refs = try alloc.alloc(TypeParamRef, spec.type_params.len);
            for (spec.type_params, 0..) |tp, i| {
                tp_names[i] = try db_inner.strings.intern(tp);
                tp_refs[i] = .{ .owner = .{ .def = def_id }, .index = @intCast(i) };
            }
            try buf.append(alloc, .{
                .id = def_id,
                .kind = spec.kind,
                .name = try db_inner.strings.intern(spec.name),
                .declared_vis = .public,
                .effective_vis = .public,
                .owner = owner,
                .doc = try db_inner.strings.intern(spec.doc),
                .flags = spec.flags,
                .type_param_names = tp_names,
                .is_header_decl = true,
            });
            if (spec.params) |params| {
                const param_sigs = try alloc.alloc(CallableParamSig, params.len);
                for (params, 0..) |p, i| {
                    param_sigs[i] = .{
                        .name = if (p.name) |n| try db_inner.strings.intern(n) else null,
                        .ty = p.ty,
                        .is_named = p.is_named,
                        .has_default = false,
                    };
                }
                const sig = try alloc.create(CallableHeaderSig);
                sig.* = .{
                    .owner = .{ .def = def_id },
                    .type_params = spec.sig_type_params orelse tp_refs,
                    .where_bounds = &.{},
                    .params = param_sigs,
                    .is_variadic = false,
                    .explicit_ret = spec.ty,
                    .is_ctor = spec.kind == .constructor,
                };
                try st.callable_headers.put(alloc, def_idx, sig);
            } else if (spec.ty) |ty| {
                switch (spec.kind) {
                    .prop => try st.prop_types.put(alloc, def_idx, ty),
                    .field => try st.explicit_var_types.put(alloc, def_idx, ty),
                    else => {},
                }
            }
            return def_id;
        }
    }.call;

    // 引导包 `extend` 声明对象及其被扩展目标的泛型形参引用。
    const ExtendDecl = struct {
        def: DefId,
        type_params: []const TypeParamRef,
        doc: InternedId,
    };

    // 登记 `extend` 块声明对象（`std.core` 的扩展块不产生顶层导出名称）。
    const appendExtendDecl = struct {
        fn call(
            db_inner: *Database,
            alloc: std.mem.Allocator,
            buf: *std.ArrayListUnmanaged(DefEntry),
            st: *PackageState,
            doc_str: []const u8,
            tp_names: []const []const u8,
        ) PlatformError!ExtendDecl {
            const def_idx: u32 = @intCast(buf.items.len);
            const def_id: DefId = .{ .pkg = st.pkg_id, .pkg_gen = st.generation, .idx = def_idx };
            const tp_ids = try alloc.alloc(InternedId, tp_names.len);
            const tp_refs = try alloc.alloc(TypeParamRef, tp_names.len);
            for (tp_names, 0..) |tp, i| {
                tp_ids[i] = try db_inner.strings.intern(tp);
                tp_refs[i] = .{ .owner = .{ .def = def_id }, .index = @intCast(i) };
            }
            const doc_id = try db_inner.strings.intern(doc_str);
            try buf.append(alloc, .{
                .id = def_id,
                .kind = .extend_,
                .name = try db_inner.strings.intern("extend"),
                .declared_vis = .public,
                .effective_vis = .public,
                .doc = doc_id,
                .type_param_names = tp_ids,
                .is_header_decl = true,
            });
            return .{ .def = def_id, .type_params = tp_refs, .doc = doc_id };
        }
    }.call;

    // 写入 `extend` 的包级元数据条目：`std.core` 对包外可见目标类型的扩展默认导出。
    const appendExtendEntry = struct {
        fn call(
            db_inner: *Database,
            alloc: std.mem.Allocator,
            out: *std.ArrayListUnmanaged(ExtendEntry),
            defs: []const DefEntry,
            decl: ExtendDecl,
            target_kind: ExtendTargetKind,
            target_ty: TypeId,
            implemented_interfaces: []const TypeId,
        ) PlatformError!void {
            // 扩展导出级别受所实现接口有效可见性封顶（内置目标均位于包外）。
            var export_vis: Visibility = .public;
            for (implemented_interfaces) |iface_ty| {
                if (db_inner.types.get(iface_ty) != .nominal) continue;
                const iface_idx = db_inner.types.get(iface_ty).nominal.def.idx;
                if (iface_idx < defs.len) export_vis = Visibility.min(export_vis, defs[iface_idx].effective_vis);
            }
            try out.append(alloc, .{
                .def = decl.def,
                .target_kind = target_kind,
                .target_ty = target_ty,
                .type_params = decl.type_params,
                .where_bounds = &.{},
                .implemented_interfaces = implemented_interfaces,
                .member_ifaces = &.{},
                .export_vis = export_vis,
                .is_direct = implemented_interfaces.len == 0,
                .is_exported = true,
                .constraint_types = &.{},
                .doc = decl.doc,
            });
        }
    }.call;

    const addNominal = struct {
        /// 向核心引导包登记单个名义类型及其 `NominalHeader` 与公开顶层导出条目。
        fn call(
            db_inner: *Database,
            alloc: std.mem.Allocator,
            buf: *std.ArrayListUnmanaged(DefEntry),
            st: *PackageState,
            kind: SymbolKind,
            name_str: []const u8,
            doc_str: []const u8,
            tp_names: []const []const u8,
            supertypes: []const TypeId,
        ) PlatformError!DefId {
            const def_idx: u32 = @intCast(buf.items.len);
            const def_id: DefId = .{ .pkg = st.pkg_id, .pkg_gen = st.generation, .idx = def_idx };
            const name_id = try db_inner.strings.intern(name_str);
            const doc_id = try db_inner.strings.intern(doc_str);
            const tps_interned = try alloc.alloc(InternedId, tp_names.len);
            const tp_refs = try alloc.alloc(TypeParamRef, tp_names.len);
            for (tp_names, 0..) |tp, i| {
                tps_interned[i] = try db_inner.strings.intern(tp);
                tp_refs[i] = .{ .owner = .{ .def = def_id }, .index = @intCast(i) };
            }
            try buf.append(alloc, .{
                .id = def_id,
                .kind = kind,
                .name = name_id,
                .declared_vis = .public,
                .effective_vis = .public,
                .doc = doc_id,
                .type_param_names = tps_interned,
                .is_header_decl = true,
            });
            const nh = try alloc.create(NominalHeader);
            nh.* = .{
                .def = def_id,
                .type_params = tp_refs,
                .supertypes = try alloc.dupe(TypeId, supertypes),
                .where_bounds = &.{},
                .doc = doc_id,
            };
            try st.nominal_headers.put(alloc, def_idx, nh);
            const exp = try alloc.dupe(ExportEntry, &.{.{
                .def = def_id,
                .exported_name = name_id,
                .vis = .public,
                .is_reexport = false,
                .source_file = null,
            }});
            try st.top_exports.put(alloc, name_id, exp);
            return def_id;
        }
    }.call;

    // 预填基础类型默认文档注释
    const prim_doc_pairs = [_]struct { PrimKind, []const u8 }{
        .{ .int8, "8 位有符号整数类型（范围 -128 至 127）。" },
        .{ .int16, "16 位有符号整数类型（范围 -32768 至 32767）。" },
        .{ .int32, "32 位有符号整数类型。" },
        .{ .int64, "64 位有符号整数类型，也是无后缀整数字面量的默认类型。" },
        .{ .int_native, "与目标平台指针位宽一致的有符号整数类型。" },
        .{ .uint8, "8 位无符号整数类型（范围 0 至 255）。" },
        .{ .uint16, "16 位无符号整数类型（范围 0 至 65535）。" },
        .{ .uint32, "32 位无符号整数类型。" },
        .{ .uint64, "64 位无符号整数类型。" },
        .{ .uint_native, "与目标平台指针位宽一致的无符号整数类型。" },
        .{ .float16, "IEEE 754 半精度（16 位）浮点类型。" },
        .{ .float32, "IEEE 754 单精度（32 位）浮点类型。" },
        .{ .float64, "IEEE 754 双精度（64 位）浮点类型，也是无后缀浮点字面量的默认类型。" },
        .{ .rune, "表示单个 Unicode 码点的字符类型。" },
        .{ .bool_, "布尔逻辑类型，取值为 true 或 false。" },
        .{ .unit, "仅包含唯一取值 () 的单元类型。" },
        .{ .nothing, "所有类型的底类型，表示不会正常返回的发散表达式。" },
        .{ .cstring, "C 互操作空终止字节字符串类型。" },
    };
    for (prim_doc_pairs) |pair| {
        db.types.setPrimDoc(pair[0], try db.strings.intern(pair[1]));
    }

    // 注册 std.core 核心名义类型
    const any_def = try addNominal(db, a, &defs_buf, state, .interface_, "Any", "仓颉所有类型默认实现的顶层接口。", &.{}, &.{});
    const any_ty = try db.types.intern(.{ .nominal = .{ .def = any_def, .args = .empty } });
    const ctype_def = try addNominal(db, a, &defs_buf, state, .interface_, "CType", "C 互操作类型约束顶层接口。", &.{}, &.{any_ty});
    const obj_def = try addNominal(db, a, &defs_buf, state, .class_, "Object", "仓颉所有类的默认根父类。", &.{}, &.{any_ty});
    const obj_ty = try db.types.intern(.{ .nominal = .{ .def = obj_def, .args = .empty } });
    const to_str_def = try addNominal(db, a, &defs_buf, state, .interface_, "ToString", "提供字符串格式化转换能力的接口。", &.{}, &.{any_ty});
    const to_str_ty = try db.types.intern(.{ .nominal = .{ .def = to_str_def, .args = .empty } });
    const eq_def = try addNominal(db, a, &defs_buf, state, .interface_, "Equatable", "提供相等比较运算符的泛型接口。", &.{"T"}, &.{any_ty});
    const cmp_def = try addNominal(db, a, &defs_buf, state, .interface_, "Comparable", "提供全序比较运算符的泛型接口。", &.{"T"}, &.{any_ty});
    const cnt_def = try addNominal(db, a, &defs_buf, state, .interface_, "Countable", "表示可离散步进计数类型的泛型接口。", &.{"T"}, &.{any_ty});
    const iter_def = try addNominal(db, a, &defs_buf, state, .interface_, "Iterator", "顺序访问集合元素的迭代器接口。", &.{"E"}, &.{any_ty});
    const iterable_def = try addNominal(db, a, &defs_buf, state, .interface_, "Iterable", "支持 for-in 循环遍历的泛型接口。", &.{"E"}, &.{any_ty});
    const coll_def = try addNominal(db, a, &defs_buf, state, .interface_, "Collection", "可迭代的集合接口，元素类型为 T。", &.{"T"}, &.{any_ty});
    const res_def = try addNominal(db, a, &defs_buf, state, .interface_, "Resource", "支持 try-with-resources 自动释放的资源接口。", &.{}, &.{any_ty});
    const str_def = try addNominal(db, a, &defs_buf, state, .struct_, "String", "UTF-8 编码的不可变字符串类型。", &.{}, &.{to_str_ty});
    const arr_def = try addNominal(db, a, &defs_buf, state, .struct_, "Array", "动态长度顺序数组类型 Array<T>。", &.{"T"}, &.{any_ty});
    const opt_def = try addNominal(db, a, &defs_buf, state, .enum_, "Option", "表示可能存在值（Some）或空值（None）的可选枚举类型。", &.{"T"}, &.{any_ty});
    const range_def = try addNominal(db, a, &defs_buf, state, .struct_, "Range", "表示起止区间与步长的区间类型 Range<T>。", &.{"T"}, &.{any_ty});
    const exc_def = try addNominal(db, a, &defs_buf, state, .class_, "Exception", "可捕获运行时异常基类。", &.{}, &.{ obj_ty, to_str_ty });
    const err_def = try addNominal(db, a, &defs_buf, state, .class_, "Error", "系统级错误基类。", &.{}, &.{ obj_ty, to_str_ty });
    const tc_def = try addNominal(db, a, &defs_buf, state, .interface_, "ThreadContext", "仓颉并发线程调度上下文接口。", &.{}, &.{any_ty});
    const fut_def = try addNominal(db, a, &defs_buf, state, .class_, "Future", "表示并发任务异步执行结果的泛型类 Future<T>。", &.{"T"}, &.{obj_ty});

    // 为 Option<T> 补充 Some(T) 与 None 构造器
    const opt_tp_ty = try db.types.intern(.{ .type_param = .{ .owner = .{ .def = opt_def }, .index = 0 } });
    const opt_self_args = try db.types.internList(&.{opt_tp_ty});
    const opt_self_ty = try db.types.intern(.{ .nominal = .{ .def = opt_def, .args = opt_self_args } });

    const some_idx: u32 = @intCast(defs_buf.items.len);
    const some_def: DefId = .{ .pkg = core_pkg, .pkg_gen = state.generation, .idx = some_idx };
    const s_some = try db.strings.intern("Some");
    try defs_buf.append(a, .{
        .id = some_def,
        .kind = .enum_variant,
        .name = s_some,
        .declared_vis = .public,
        .effective_vis = .public,
        .owner = opt_def,
        .doc = try db.strings.intern("表示 Option<T> 包含有效值。"),
        .is_header_decl = true,
    });
    const some_sig = try a.create(CallableHeaderSig);
    some_sig.* = .{
        .owner = .{ .def = some_def },
        .type_params = state.nominal_headers.get(opt_def.idx).?.type_params,
        .where_bounds = &.{},
        .params = try a.dupe(CallableParamSig, &.{.{ .name = null, .ty = opt_tp_ty, .is_named = false, .has_default = false }}),
        .is_variadic = false,
        .explicit_ret = opt_self_ty,
        .is_enum_ctor = true,
    };
    try state.callable_headers.put(a, some_idx, some_sig);
    try state.enum_ctors.put(a, s_some, try a.dupe(DefId, &.{some_def}));

    const none_idx: u32 = @intCast(defs_buf.items.len);
    const none_def: DefId = .{ .pkg = core_pkg, .pkg_gen = state.generation, .idx = none_idx };
    const s_none = try db.strings.intern("None");
    try defs_buf.append(a, .{
        .id = none_def,
        .kind = .enum_variant,
        .name = s_none,
        .declared_vis = .public,
        .effective_vis = .public,
        .owner = opt_def,
        .doc = try db.strings.intern("表示 Option<T> 为空值。"),
        .is_header_decl = true,
    });
    try state.explicit_var_types.put(a, none_idx, opt_self_ty);
    try state.enum_ctors.put(a, s_none, try a.dupe(DefId, &.{none_def}));

    var opt_members: std.ArrayListUnmanaged(DefId) = .empty;
    try opt_members.appendSlice(a, &.{ some_def, none_def });

    // Option<T> 常用成员：`getOrThrow`/`isSome`/`isNone` 与泛型 `map<R>`/`filter`，供 `?T` 语法糖与链式调用推导。
    try opt_members.append(a, try appendMember(db, a, &defs_buf, state, opt_def, .{
        .kind = .method,
        .name = "getOrThrow",
        .doc = "返回 `Some(T)` 中的值；`None` 时抛出异常。",
        .ty = opt_tp_ty,
        .params = &.{},
    }));
    try opt_members.append(a, try appendMember(db, a, &defs_buf, state, opt_def, .{
        .kind = .method,
        .name = "isSome",
        .doc = "判断可选值是否为 `Some`。",
        .ty = TypeInterner.bool_ty,
        .params = &.{},
    }));
    try opt_members.append(a, try appendMember(db, a, &defs_buf, state, opt_def, .{
        .kind = .method,
        .name = "isNone",
        .doc = "判断可选值是否为 `None`。",
        .ty = TypeInterner.bool_ty,
        .params = &.{},
    }));
    // `map<R>` 的 `R` 引用须先于签名构造，故按紧随其后的成员序号预先构造 `DefId`（期间不得追加其他声明）。
    const opt_map_def: DefId = .{ .pkg = core_pkg, .pkg_gen = state.generation, .idx = @intCast(defs_buf.items.len) };
    const opt_r_ty = try db.types.intern(.{ .type_param = .{ .owner = .{ .def = opt_map_def }, .index = 0 } });
    const opt_map_fn_ty = try db.types.intern(.{ .func = .{
        .params = try db.types.internList(&.{opt_tp_ty}),
        .ret = opt_r_ty,
    } });
    const opt_r_option_ty = try db.types.intern(.{ .nominal = .{
        .def = opt_def,
        .args = try db.types.internList(&.{opt_r_ty}),
    } });
    try opt_members.append(a, try appendMember(db, a, &defs_buf, state, opt_def, .{
        .kind = .method,
        .name = "map",
        .doc = "把 `Some(T)` 按映射函数转换为 `Some(R)`，`None` 保持为空。",
        .type_params = &.{"R"},
        .ty = opt_r_option_ty,
        .params = &.{.{ .name = "fn", .ty = opt_map_fn_ty }},
    }));
    const opt_filter_fn_ty = try db.types.intern(.{ .func = .{
        .params = try db.types.internList(&.{opt_tp_ty}),
        .ret = TypeInterner.bool_ty,
    } });
    try opt_members.append(a, try appendMember(db, a, &defs_buf, state, opt_def, .{
        .kind = .method,
        .name = "filter",
        .doc = "保留满足谓词的 `Some(T)`，其余转换为 `None`。",
        .ty = opt_self_ty,
        .params = &.{.{ .name = "predicate", .ty = opt_filter_fn_ty }},
    }));
    defs_buf.items[opt_def.idx].members = try a.dupe(DefId, opt_members.items);

    // 为 Array<T> 补充常见属性 size 与下标运算符/构造器，确保基础容器表达式可推导
    const arr_tp_ty = try db.types.intern(.{ .type_param = .{ .owner = .{ .def = arr_def }, .index = 0 } });
    const arr_self_args = try db.types.internList(&.{arr_tp_ty});
    const arr_self_ty = try db.types.intern(.{ .nominal = .{ .def = arr_def, .args = arr_self_args } });
    const arr_size_idx: u32 = @intCast(defs_buf.items.len);
    const arr_size_def: DefId = .{ .pkg = core_pkg, .pkg_gen = state.generation, .idx = arr_size_idx };
    const s_size = try db.strings.intern("size");
    try defs_buf.append(a, .{
        .id = arr_size_def,
        .kind = .prop,
        .name = s_size,
        .declared_vis = .public,
        .effective_vis = .public,
        .owner = arr_def,
        .doc = try db.strings.intern("数组元素个数。"),
        .is_header_decl = true,
    });
    try state.prop_types.put(a, arr_size_idx, TypeInterner.int64_ty);

    const arr_init_idx: u32 = @intCast(defs_buf.items.len);
    const arr_init_def: DefId = .{ .pkg = core_pkg, .pkg_gen = state.generation, .idx = arr_init_idx };
    const s_init = try db.strings.intern("init");
    try defs_buf.append(a, .{
        .id = arr_init_def,
        .kind = .constructor,
        .name = s_init,
        .declared_vis = .public,
        .effective_vis = .public,
        .owner = arr_def,
        .doc = try db.strings.intern("构造指定长度与初始值的数组。"),
        .is_header_decl = true,
    });
    const arr_init_sig = try a.create(CallableHeaderSig);
    arr_init_sig.* = .{
        .owner = .{ .def = arr_init_def },
        .type_params = state.nominal_headers.get(arr_def.idx).?.type_params,
        .where_bounds = &.{},
        .params = try a.dupe(CallableParamSig, &.{
            .{ .name = try db.strings.intern("size"), .ty = TypeInterner.int64_ty, .is_named = false, .has_default = false },
            .{ .name = try db.strings.intern("repeat"), .ty = arr_tp_ty, .is_named = true, .has_default = false },
        }),
        .is_variadic = false,
        .explicit_ret = arr_self_ty,
        .is_ctor = true,
    };
    try state.callable_headers.put(a, arr_init_idx, arr_init_sig);

    // Array<T> 构造器重载与成员（`init()`、`init(size, initElement)`、`first`/`last`、`get`/`fill`/`reverse`/`slice`/`isEmpty`）。
    var arr_members: std.ArrayListUnmanaged(DefId) = .empty;
    try arr_members.appendSlice(a, &.{ arr_size_def, arr_init_def });
    const arr_type_params = state.nominal_headers.get(arr_def.idx).?.type_params;
    try arr_members.append(a, try appendMember(db, a, &defs_buf, state, arr_def, .{
        .kind = .constructor,
        .name = "init",
        .doc = "构造空数组。",
        .ty = arr_self_ty,
        .params = &.{},
        .sig_type_params = arr_type_params,
    }));
    const arr_init_element_fn_ty = try db.types.intern(.{ .func = .{
        .params = try db.types.internList(&.{TypeInterner.int64_ty}),
        .ret = arr_tp_ty,
    } });
    try arr_members.append(a, try appendMember(db, a, &defs_buf, state, arr_def, .{
        .kind = .constructor,
        .name = "init",
        .doc = "构造指定长度并按索引生成元素的数组。",
        .ty = arr_self_ty,
        .params = &.{
            .{ .name = "size", .ty = TypeInterner.int64_ty },
            .{ .name = "initElement", .ty = arr_init_element_fn_ty },
        },
        .sig_type_params = arr_type_params,
    }));
    const arr_option_ty = try db.types.intern(.{ .nominal = .{
        .def = opt_def,
        .args = try db.types.internList(&.{arr_tp_ty}),
    } });
    try arr_members.append(a, try appendMember(db, a, &defs_buf, state, arr_def, .{
        .kind = .prop,
        .name = "first",
        .doc = "数组首个元素；空数组为 `None`。",
        .ty = arr_option_ty,
    }));
    try arr_members.append(a, try appendMember(db, a, &defs_buf, state, arr_def, .{
        .kind = .prop,
        .name = "last",
        .doc = "数组最后一个元素；空数组为 `None`。",
        .ty = arr_option_ty,
    }));
    try arr_members.append(a, try appendMember(db, a, &defs_buf, state, arr_def, .{
        .kind = .method,
        .name = "get",
        .doc = "按下标取元素；越界返回 `None`。",
        .ty = arr_option_ty,
        .params = &.{.{ .name = "index", .ty = TypeInterner.int64_ty }},
    }));
    try arr_members.append(a, try appendMember(db, a, &defs_buf, state, arr_def, .{
        .kind = .method,
        .name = "fill",
        .doc = "把全部元素置为 `value`。",
        .ty = TypeInterner.unit_ty,
        .params = &.{.{ .name = "value", .ty = arr_tp_ty }},
    }));
    try arr_members.append(a, try appendMember(db, a, &defs_buf, state, arr_def, .{
        .kind = .method,
        .name = "reverse",
        .doc = "原地反转数组元素顺序。",
        .ty = TypeInterner.unit_ty,
        .params = &.{},
    }));
    try arr_members.append(a, try appendMember(db, a, &defs_buf, state, arr_def, .{
        .kind = .method,
        .name = "slice",
        .doc = "返回自 `start` 起 `len` 个元素的新数组。",
        .ty = arr_self_ty,
        .params = &.{
            .{ .name = "start", .ty = TypeInterner.int64_ty },
            .{ .name = "len", .ty = TypeInterner.int64_ty },
        },
    }));
    try arr_members.append(a, try appendMember(db, a, &defs_buf, state, arr_def, .{
        .kind = .method,
        .name = "isEmpty",
        .doc = "判断数组是否为空。",
        .ty = TypeInterner.bool_ty,
        .params = &.{},
    }));
    try arr_members.append(a, try appendMember(db, a, &defs_buf, state, arr_def, .{
        .kind = .method,
        .name = "contains",
        .doc = "判断数组是否包含与 `element` 相等的元素。",
        .ty = TypeInterner.bool_ty,
        .params = &.{.{ .name = "element", .ty = arr_tp_ty }},
    }));
    defs_buf.items[arr_def.idx].members = try a.dupe(DefId, arr_members.items);

    // 为 String 补充 size 属性
    const str_size_idx: u32 = @intCast(defs_buf.items.len);
    const str_size_def: DefId = .{ .pkg = core_pkg, .pkg_gen = state.generation, .idx = str_size_idx };
    try defs_buf.append(a, .{
        .id = str_size_def,
        .kind = .prop,
        .name = s_size,
        .declared_vis = .public,
        .effective_vis = .public,
        .owner = str_def,
        .doc = try db.strings.intern("字符串 UTF-8 字节长度。"),
        .is_header_decl = true,
    });
    try state.prop_types.put(a, str_size_idx, TypeInterner.int64_ty);

    // String 成员：`isEmpty`/`get` 与只读下标运算符 `[]`（整数取字节、区间取子串）。
    const str_self_ty = try db.types.intern(.{ .nominal = .{ .def = str_def, .args = .empty } });
    const str_byte_option_ty = try db.types.intern(.{ .nominal = .{
        .def = opt_def,
        .args = try db.types.internList(&.{TypeInterner.uint8_ty}),
    } });
    const str_range_i64_ty = try db.types.intern(.{ .nominal = .{
        .def = range_def,
        .args = try db.types.internList(&.{TypeInterner.int64_ty}),
    } });
    var str_members: std.ArrayListUnmanaged(DefId) = .empty;
    try str_members.appendSlice(a, &.{str_size_def});
    try str_members.append(a, try appendMember(db, a, &defs_buf, state, str_def, .{
        .kind = .method,
        .name = "isEmpty",
        .doc = "判断字符串是否为空字符串。",
        .ty = TypeInterner.bool_ty,
        .params = &.{},
    }));
    try str_members.append(a, try appendMember(db, a, &defs_buf, state, str_def, .{
        .kind = .method,
        .name = "get",
        .doc = "按下标取 UTF-8 字节；越界返回 `None`。",
        .ty = str_byte_option_ty,
        .params = &.{.{ .name = "index", .ty = TypeInterner.int64_ty }},
    }));
    try str_members.append(a, try appendMember(db, a, &defs_buf, state, str_def, .{
        .kind = .method,
        .name = "[]",
        .doc = "取指定下标的 UTF-8 字节。",
        .flags = .{ .is_operator = true },
        .ty = TypeInterner.uint8_ty,
        .params = &.{.{ .name = "index", .ty = TypeInterner.int64_ty }},
    }));
    try str_members.append(a, try appendMember(db, a, &defs_buf, state, str_def, .{
        .kind = .method,
        .name = "[]",
        .doc = "取指定字节区间对应的子串。",
        .flags = .{ .is_operator = true },
        .ty = str_self_ty,
        .params = &.{.{ .name = "range", .ty = str_range_i64_ty }},
    }));
    defs_buf.items[str_def.idx].members = try a.dupe(DefId, str_members.items);

    // `extend<T> CPointer<T>` 与 `extend CString <: ToString` 的成员：目标类型分别归类为
    // `builtin.cpointer` 与 `prim.cstring`，与源码版 `std.core` 的扩展声明一致。
    var extends_buf: std.ArrayListUnmanaged(ExtendEntry) = .empty;

    const cptr_extend = try appendExtendDecl(db, a, &defs_buf, state, "`CPointer<T>` 的 C 互操作指针扩展。", &.{"T"});
    const cptr_tp_ty = try db.types.intern(.{ .type_param = .{ .owner = .{ .def = cptr_extend.def }, .index = 0 } });
    const cptr_self_ty = try db.types.intern(.{ .cpointer = cptr_tp_ty });
    const unsafe_flags: DefFlags = .{ .is_unsafe = true };
    var cptr_members: std.ArrayListUnmanaged(DefId) = .empty;
    try cptr_members.append(a, try appendMember(db, a, &defs_buf, state, cptr_extend.def, .{
        .kind = .method,
        .name = "isNull",
        .doc = "判断指针是否为空指针。",
        .ty = TypeInterner.bool_ty,
        .params = &.{},
    }));
    try cptr_members.append(a, try appendMember(db, a, &defs_buf, state, cptr_extend.def, .{
        .kind = .method,
        .name = "isNotNull",
        .doc = "判断指针是否非空。",
        .ty = TypeInterner.bool_ty,
        .params = &.{},
    }));
    try cptr_members.append(a, try appendMember(db, a, &defs_buf, state, cptr_extend.def, .{
        .kind = .method,
        .name = "toUIntNative",
        .doc = "返回指针地址的 `UIntNative` 表示。",
        .ty = TypeInterner.uint_native_ty,
        .params = &.{},
    }));
    try cptr_members.append(a, try appendMember(db, a, &defs_buf, state, cptr_extend.def, .{
        .kind = .method,
        .name = "read",
        .doc = "读取指针当前指向的值；须在 unsafe 上下文调用。",
        .flags = unsafe_flags,
        .ty = cptr_tp_ty,
        .params = &.{},
    }));
    try cptr_members.append(a, try appendMember(db, a, &defs_buf, state, cptr_extend.def, .{
        .kind = .method,
        .name = "read",
        .doc = "读取指针偏移 `index` 个元素后的值；须在 unsafe 上下文调用。",
        .flags = unsafe_flags,
        .ty = cptr_tp_ty,
        .params = &.{.{ .name = "index", .ty = TypeInterner.int64_ty }},
    }));
    try cptr_members.append(a, try appendMember(db, a, &defs_buf, state, cptr_extend.def, .{
        .kind = .method,
        .name = "write",
        .doc = "向指针当前指向位置写入 `value`；须在 unsafe 上下文调用。",
        .flags = unsafe_flags,
        .ty = TypeInterner.unit_ty,
        .params = &.{.{ .name = "value", .ty = cptr_tp_ty }},
    }));
    try cptr_members.append(a, try appendMember(db, a, &defs_buf, state, cptr_extend.def, .{
        .kind = .method,
        .name = "write",
        .doc = "向指针偏移 `index` 个元素后的位置写入 `value`；须在 unsafe 上下文调用。",
        .flags = unsafe_flags,
        .ty = TypeInterner.unit_ty,
        .params = &.{
            .{ .name = "index", .ty = TypeInterner.int64_ty },
            .{ .name = "value", .ty = cptr_tp_ty },
        },
    }));
    try cptr_members.append(a, try appendMember(db, a, &defs_buf, state, cptr_extend.def, .{
        .kind = .method,
        .name = "+",
        .doc = "返回指针后移 `offset` 个元素后的新指针；须在 unsafe 上下文调用。",
        .flags = .{ .is_unsafe = true, .is_operator = true },
        .ty = cptr_self_ty,
        .params = &.{.{ .name = "offset", .ty = TypeInterner.int64_ty }},
    }));
    try cptr_members.append(a, try appendMember(db, a, &defs_buf, state, cptr_extend.def, .{
        .kind = .method,
        .name = "-",
        .doc = "返回指针前移 `offset` 个元素后的新指针；须在 unsafe 上下文调用。",
        .flags = .{ .is_unsafe = true, .is_operator = true },
        .ty = cptr_self_ty,
        .params = &.{.{ .name = "offset", .ty = TypeInterner.int64_ty }},
    }));
    defs_buf.items[cptr_extend.def.idx].members = try a.dupe(DefId, cptr_members.items);
    try appendExtendEntry(db, a, &extends_buf, defs_buf.items, cptr_extend, .{ .builtin = .cpointer }, cptr_self_ty, &.{});

    const cstring_extend = try appendExtendDecl(db, a, &defs_buf, state, "`CString` 的 C 互操作字节字符串扩展。", &.{});
    const cstring_chars_ty = try db.types.intern(.{ .cpointer = TypeInterner.uint8_ty });
    var cstring_members: std.ArrayListUnmanaged(DefId) = .empty;
    try cstring_members.append(a, try appendMember(db, a, &defs_buf, state, cstring_extend.def, .{
        .kind = .method,
        .name = "getChars",
        .doc = "返回底层字节指针。",
        .ty = cstring_chars_ty,
        .params = &.{},
    }));
    try cstring_members.append(a, try appendMember(db, a, &defs_buf, state, cstring_extend.def, .{
        .kind = .method,
        .name = "isNull",
        .doc = "判断是否为 null 指针构造的空字符串。",
        .ty = TypeInterner.bool_ty,
        .params = &.{},
    }));
    try cstring_members.append(a, try appendMember(db, a, &defs_buf, state, cstring_extend.def, .{
        .kind = .method,
        .name = "size",
        .doc = "返回字节长度。",
        .ty = TypeInterner.int64_ty,
        .params = &.{},
    }));
    try cstring_members.append(a, try appendMember(db, a, &defs_buf, state, cstring_extend.def, .{
        .kind = .method,
        .name = "isEmpty",
        .doc = "判断字节长度是否为零。",
        .ty = TypeInterner.bool_ty,
        .params = &.{},
    }));
    try cstring_members.append(a, try appendMember(db, a, &defs_buf, state, cstring_extend.def, .{
        .kind = .method,
        .name = "isNotEmpty",
        .doc = "判断字节长度是否非零。",
        .ty = TypeInterner.bool_ty,
        .params = &.{},
    }));
    try cstring_members.append(a, try appendMember(db, a, &defs_buf, state, cstring_extend.def, .{
        .kind = .method,
        .name = "startsWith",
        .doc = "判断是否以指定字符串开头。",
        .ty = TypeInterner.bool_ty,
        .params = &.{.{ .name = "prefix", .ty = TypeInterner.cstring_ty }},
    }));
    try cstring_members.append(a, try appendMember(db, a, &defs_buf, state, cstring_extend.def, .{
        .kind = .method,
        .name = "endsWith",
        .doc = "判断是否以指定字符串结尾。",
        .ty = TypeInterner.bool_ty,
        .params = &.{.{ .name = "suffix", .ty = TypeInterner.cstring_ty }},
    }));
    try cstring_members.append(a, try appendMember(db, a, &defs_buf, state, cstring_extend.def, .{
        .kind = .method,
        .name = "equals",
        .doc = "判断与指定字符串是否逐字节相等。",
        .ty = TypeInterner.bool_ty,
        .params = &.{.{ .name = "other", .ty = TypeInterner.cstring_ty }},
    }));
    try cstring_members.append(a, try appendMember(db, a, &defs_buf, state, cstring_extend.def, .{
        .kind = .method,
        .name = "equalsLower",
        .doc = "忽略 ASCII 大小写判断与指定字符串是否相等。",
        .ty = TypeInterner.bool_ty,
        .params = &.{.{ .name = "other", .ty = TypeInterner.cstring_ty }},
    }));
    try cstring_members.append(a, try appendMember(db, a, &defs_buf, state, cstring_extend.def, .{
        .kind = .method,
        .name = "subCString",
        .doc = "返回自 `begin` 起的子串。",
        .ty = TypeInterner.cstring_ty,
        .params = &.{.{ .name = "begin", .ty = TypeInterner.uint_native_ty }},
    }));
    try cstring_members.append(a, try appendMember(db, a, &defs_buf, state, cstring_extend.def, .{
        .kind = .method,
        .name = "subCString",
        .doc = "返回 `[begin, end)` 区间内的子串。",
        .ty = TypeInterner.cstring_ty,
        .params = &.{
            .{ .name = "begin", .ty = TypeInterner.uint_native_ty },
            .{ .name = "end", .ty = TypeInterner.uint_native_ty },
        },
    }));
    try cstring_members.append(a, try appendMember(db, a, &defs_buf, state, cstring_extend.def, .{
        .kind = .method,
        .name = "compare",
        .doc = "按字节字典序比较两个字符串。",
        .ty = TypeInterner.int32_ty,
        .params = &.{.{ .name = "other", .ty = TypeInterner.cstring_ty }},
    }));
    try cstring_members.append(a, try appendMember(db, a, &defs_buf, state, cstring_extend.def, .{
        .kind = .method,
        .name = "toString",
        .doc = "转换为 `String`。",
        .ty = str_self_ty,
        .params = &.{},
    }));
    defs_buf.items[cstring_extend.def.idx].members = try a.dupe(DefId, cstring_members.items);
    try appendExtendEntry(db, a, &extends_buf, defs_buf.items, cstring_extend, .{ .prim = .cstring }, TypeInterner.cstring_ty, try a.dupe(TypeId, &.{to_str_ty}));

    // Range<T>：区间字段与空区间判定。字段类型写入 `explicit_var_types`（`field` 成员经 `varTypeOf` 读取）。
    const range_tp_ty = try db.types.intern(.{ .type_param = .{ .owner = .{ .def = range_def }, .index = 0 } });
    const range_field_flags: DefFlags = .{ .is_const = true };
    var range_members: std.ArrayListUnmanaged(DefId) = .empty;
    try range_members.append(a, try appendMember(db, a, &defs_buf, state, range_def, .{
        .kind = .field,
        .name = "start",
        .doc = "区间起始值。",
        .flags = range_field_flags,
        .ty = range_tp_ty,
    }));
    try range_members.append(a, try appendMember(db, a, &defs_buf, state, range_def, .{
        .kind = .field,
        .name = "end",
        .doc = "区间结束值。",
        .flags = range_field_flags,
        .ty = range_tp_ty,
    }));
    try range_members.append(a, try appendMember(db, a, &defs_buf, state, range_def, .{
        .kind = .field,
        .name = "step",
        .doc = "区间步长。",
        .flags = range_field_flags,
        .ty = TypeInterner.int64_ty,
    }));
    try range_members.append(a, try appendMember(db, a, &defs_buf, state, range_def, .{
        .kind = .field,
        .name = "hasStart",
        .doc = "区间是否含起始值。",
        .flags = range_field_flags,
        .ty = TypeInterner.bool_ty,
    }));
    try range_members.append(a, try appendMember(db, a, &defs_buf, state, range_def, .{
        .kind = .field,
        .name = "hasEnd",
        .doc = "区间是否含结束值。",
        .flags = range_field_flags,
        .ty = TypeInterner.bool_ty,
    }));
    try range_members.append(a, try appendMember(db, a, &defs_buf, state, range_def, .{
        .kind = .field,
        .name = "isClosed",
        .doc = "区间是否为闭区间。",
        .flags = range_field_flags,
        .ty = TypeInterner.bool_ty,
    }));
    try range_members.append(a, try appendMember(db, a, &defs_buf, state, range_def, .{
        .kind = .method,
        .name = "isEmpty",
        .doc = "判断区间是否不包含任何元素。",
        .ty = TypeInterner.bool_ty,
        .params = &.{},
    }));
    defs_buf.items[range_def.idx].members = try a.dupe(DefId, range_members.items);

    // 注册内置类型别名：Byte = UInt8、Int = Int64、UInt = UInt64
    const alias_specs = [_]struct { []const u8, TypeId, []const u8 }{
        .{ "Byte", TypeInterner.uint8_ty, "UInt8 的内置类型别名。" },
        .{ "Int", TypeInterner.int64_ty, "Int64 的内置类型别名。" },
        .{ "UInt", TypeInterner.uint64_ty, "UInt64 的内置类型别名。" },
    };
    for (alias_specs) |spec| {
        const idx: u32 = @intCast(defs_buf.items.len);
        const alias_def: DefId = .{ .pkg = core_pkg, .pkg_gen = state.generation, .idx = idx };
        const name_id = try db.strings.intern(spec[0]);
        const doc_id = try db.strings.intern(spec[2]);
        try defs_buf.append(a, .{
            .id = alias_def,
            .kind = .type_alias,
            .name = name_id,
            .declared_vis = .public,
            .effective_vis = .public,
            .doc = doc_id,
            .is_header_decl = true,
        });
        const tah = try a.create(TypeAliasHeader);
        tah.* = .{
            .def = alias_def,
            .type_params = &.{},
            .target = spec[1],
            .doc = doc_id,
        };
        try state.type_alias_headers.put(a, idx, tah);
        try state.top_exports.put(a, name_id, try a.dupe(ExportEntry, &.{.{
            .def = alias_def,
            .exported_name = name_id,
            .vis = .public,
            .is_reexport = false,
            .source_file = null,
        }}));
    }

    // 注册基础打印函数 println / print
    const print_names = [_]struct { []const u8, []const u8 }{
        .{ "println", "向标准输出打印字符串或可转换对象并换行。" },
        .{ "print", "向标准输出打印字符串或可转换对象。" },
    };
    for (print_names) |pn| {
        const idx: u32 = @intCast(defs_buf.items.len);
        const fn_def: DefId = .{ .pkg = core_pkg, .pkg_gen = state.generation, .idx = idx };
        const name_id = try db.strings.intern(pn[0]);
        const doc_id = try db.strings.intern(pn[1]);
        try defs_buf.append(a, .{
            .id = fn_def,
            .kind = .func_,
            .name = name_id,
            .declared_vis = .public,
            .effective_vis = .public,
            .doc = doc_id,
            .is_header_decl = true,
        });
        const sig = try a.create(CallableHeaderSig);
        sig.* = .{
            .owner = .{ .def = fn_def },
            .type_params = &.{},
            .where_bounds = &.{},
            .params = try a.dupe(CallableParamSig, &.{.{
                .name = try db.strings.intern("value"),
                .ty = any_ty,
                .is_named = false,
                .has_default = true,
            }}),
            .is_variadic = false,
            .explicit_ret = TypeInterner.unit_ty,
        };
        try state.callable_headers.put(a, idx, sig);
        try state.top_exports.put(a, name_id, try a.dupe(ExportEntry, &.{.{
            .def = fn_def,
            .exported_name = name_id,
            .vis = .public,
            .is_reexport = false,
            .source_file = null,
        }}));
    }

    // 成员名称到所属容器/扩展块的反向索引（同名成员按所有者聚合）：须在 `toOwnedSlice` 前读取成员列表。
    const member_owner_groups = [_]struct { owner: DefId, members: []const DefId }{
        .{ .owner = arr_def, .members = defs_buf.items[arr_def.idx].members },
        .{ .owner = str_def, .members = defs_buf.items[str_def.idx].members },
        .{ .owner = opt_def, .members = defs_buf.items[opt_def.idx].members },
        .{ .owner = range_def, .members = defs_buf.items[range_def.idx].members },
        .{ .owner = cptr_extend.def, .members = defs_buf.items[cptr_extend.def.idx].members },
        .{ .owner = cstring_extend.def, .members = defs_buf.items[cstring_extend.def.idx].members },
    };
    var owners_acc: std.AutoHashMapUnmanaged(InternedId, std.ArrayListUnmanaged(DefId)) = .empty;
    for (member_owner_groups) |group| {
        for (group.members) |m_def| {
            const gop = try owners_acc.getOrPut(a, defs_buf.items[m_def.idx].name);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            var known = false;
            for (gop.value_ptr.items) |existing| {
                if (DefId.eql(existing, group.owner)) {
                    known = true;
                    break;
                }
            }
            if (!known) try gop.value_ptr.append(a, group.owner);
        }
    }
    var owners_it = owners_acc.iterator();
    while (owners_it.next()) |kv| {
        try state.member_to_owners.put(a, kv.key_ptr.*, try a.dupe(DefId, kv.value_ptr.items));
    }
    state.extends = try extends_buf.toOwnedSlice(a);
    state.defs = try defs_buf.toOwnedSlice(a);

    try db.pkg_generations.put(db.gpa, core_pkg, state.generation);
    try db.packages.put(db.gpa, core_pkg, state);

    db.types.known = .{
        .std_core_pkg = core_pkg,
        .any_iface = any_def,
        .ctype_iface = ctype_def,
        .object_class = obj_def,
        .string_struct = str_def,
        .array_struct = arr_def,
        .option_enum = opt_def,
        .option_some = some_def,
        .option_none = none_def,
        .range_struct = range_def,
        .iterable_iface = iterable_def,
        .collection_iface = coll_def,
        .iterator_iface = iter_def,
        .to_string_iface = to_str_def,
        .equatable_iface = eq_def,
        .comparable_iface = cmp_def,
        .countable_iface = cnt_def,
        .resource_iface = res_def,
        .exception_class = exc_def,
        .error_class = err_def,
        .thread_context_iface = tc_def,
        .future_class = fut_def,
    };
}

test "引导包提供 CPointer、CString、Array、Option 与 Range 的编译耦合成员" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const ps = try db.packageState(db.types.known.std_core_pkg.?);
    const s_is_null = try db.strings.intern("isNull");
    const s_read = try db.strings.intern("read");
    const s_size = try db.strings.intern("size");
    const s_is_some = try db.strings.intern("isSome");
    const s_start = try db.strings.intern("start");

    // `extend<T> CPointer<T>` 归类为 `builtin.cpointer`，`extend CString` 归类为 `prim.cstring`。
    var cpointer_members: ?[]const DefId = null;
    var cstring_members: ?[]const DefId = null;
    for (ps.extends) |ext| {
        switch (ext.target_kind) {
            .builtin => |bt| if (bt == .cpointer) {
                cpointer_members = (try db.getDef(ext.def)).members;
            },
            .prim => |pk| if (pk == .cstring) {
                cstring_members = (try db.getDef(ext.def)).members;
            },
            .nominal => {},
        }
    }

    // `CPointer.read` 声明为 unsafe，`isNull` 不是 unsafe，且返回 `Bool`。
    var cptr_is_null: ?DefId = null;
    var cptr_read: ?DefId = null;
    for (cpointer_members.?) |m_def| {
        const entry = try db.getDef(m_def);
        if (entry.name == s_is_null) cptr_is_null = m_def;
        if (entry.name == s_read) {
            try std.testing.expect(entry.flags.is_unsafe);
            cptr_read = m_def;
        }
    }
    try std.testing.expect(!(try db.getDef(cptr_is_null.?)).flags.is_unsafe);
    try std.testing.expectEqual(TypeInterner.bool_ty, try db.returnTypeOf(cptr_is_null.?));
    // `CPointer.read` 返回被指向元素类型（扩展目标的类型形参 `T`）。
    try std.testing.expect(db.types.get(try db.returnTypeOf(cptr_read.?)) == .type_param);

    // `CString.size(): Int64`
    var cstring_size: ?DefId = null;
    for (cstring_members.?) |m_def| {
        if ((try db.getDef(m_def)).name == s_size) cstring_size = m_def;
    }
    try std.testing.expectEqual(TypeInterner.int64_ty, try db.returnTypeOf(cstring_size.?));

    // `Array.size` 属性类型为 `Int64`
    var array_size: ?DefId = null;
    for ((try db.getDef(db.types.known.array_struct.?)).members) |m_def| {
        if ((try db.getDef(m_def)).name == s_size) array_size = m_def;
    }
    try std.testing.expectEqual(TypeInterner.int64_ty, try db.propTypeOf(array_size.?));

    // `Array.contains(element: T): Bool` 是引导包必须提供的常用成员。
    const s_contains = try db.strings.intern("contains");
    var array_contains: ?DefId = null;
    for ((try db.getDef(db.types.known.array_struct.?)).members) |m_def| {
        if ((try db.getDef(m_def)).name == s_contains) array_contains = m_def;
    }
    try std.testing.expect(array_contains != null);
    try std.testing.expectEqual(TypeInterner.bool_ty, try db.returnTypeOf(array_contains.?));
    const contains_sig = try db.callableHeaderSig(.{ .def = array_contains.? });
    try std.testing.expectEqual(@as(usize, 1), contains_sig.params.len);
    try std.testing.expect(db.types.get(contains_sig.params[0].ty) == .type_param);

    // `Option.isSome(): Bool`
    var option_is_some: ?DefId = null;
    for ((try db.getDef(db.types.known.option_enum.?)).members) |m_def| {
        if ((try db.getDef(m_def)).name == s_is_some) option_is_some = m_def;
    }
    try std.testing.expectEqual(TypeInterner.bool_ty, try db.returnTypeOf(option_is_some.?));

    // `Range.start` 字段类型为宿主类型形参 `T`
    var range_start: ?DefId = null;
    for ((try db.getDef(db.types.known.range_struct.?)).members) |m_def| {
        if ((try db.getDef(m_def)).name == s_start) range_start = m_def;
    }
    try std.testing.expect(db.types.get(try db.varTypeOf(range_start.?)) == .type_param);

    // 上述成员可经接收者类型正常解析：`CPointer.isNull`/`toUIntNative`、`CString.size`/`isEmpty`、
    // `Array.size`/`first`/`get`/`isEmpty`、`Option.isSome`/`getOrThrow` 与 `Range.start`/`isEmpty` 均不应产生诊断。
    const src =
        \\func useMembers(p: CPointer<Int64>, s: CString, a: Array<Int64>, o: Option<Int64>, r: Range<Int64>): Int64 {
        \\    let null_ptr = p.isNull()
        \\    let addr = p.toUIntNative()
        \\    let len = s.size()
        \\    let count = a.size
        \\    let first = a.first
        \\    let got = a.get(0)
        \\    let some = o.isSome()
        \\    let value = o.getOrThrow()
        \\    let empty = a.isEmpty() && s.isEmpty() && r.isEmpty()
        \\    let has = a.contains(1)
        \\    let start = r.start
        \\    let _ = (null_ptr, addr, len, count, first, got, some, empty, has)
        \\    value + start
        \\}
    ;
    const f = try db.addWorkspaceFile("/bootstrap_members/use.cj", src, .{});
    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    for (diags) |d| {
        std.debug.print("引导包成员意外诊断: [{d}..{d}] {s}\n", .{ d.range.start, d.range.end, d.message });
    }
    try std.testing.expectEqual(@as(usize, 0), diags.len);
}
