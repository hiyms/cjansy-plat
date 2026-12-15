// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 把单个 `.cjo` 包装配为 `analysis.PackageState`。

const std = @import("std");
const cjo = @import("cjo");
const ids = @import("../ids.zig");
const db_mod = @import("../db/Database.zig");
const file_state = @import("../db/FileState.zig");
const pkg_state = @import("../db/PackageState.zig");
const type_interner = @import("../interner/TypeInterner.zig");
const errors = @import("Errors.zig");
const types_mod = @import("Types.zig");

const AnnotationMeta = pkg_state.AnnotationMeta;
const BuiltinExtendTarget = pkg_state.BuiltinExtendTarget;
const BuiltinType = pkg_state.BuiltinType;
const CallableHeaderSig = pkg_state.CallableHeaderSig;
const CallableParamSig = pkg_state.CallableParamSig;
const Database = db_mod.Database;
const DefEntry = pkg_state.DefEntry;
const DefFlags = pkg_state.DefFlags;
const DefId = ids.DefId;
const DeprecatedInfo = pkg_state.DeprecatedInfo;
const ExportEntry = pkg_state.ExportEntry;
const ExtendEntry = pkg_state.ExtendEntry;
const ExtendMemberIface = pkg_state.ExtendMemberIface;
const ExtendTargetKind = pkg_state.ExtendTargetKind;
const GenericBoundSig = pkg_state.GenericBoundSig;
const InternedId = ids.InternedId;
const NominalHeader = pkg_state.NominalHeader;
const OverflowStrategy = pkg_state.OverflowStrategy;
const PackageId = ids.PackageId;
const PackageState = pkg_state.PackageState;
const PlatformError = file_state.PlatformError;
const PrimKind = ids.PrimKind;
const SymbolKind = ids.SymbolKind;
const TypeAliasHeader = pkg_state.TypeAliasHeader;
const TypeId = ids.TypeId;
const TypeInterner = type_interner.TypeInterner;
const TypeParamRef = ids.TypeParamRef;
const Visibility = ids.Visibility;

/// 单个 `.cjo` 包到 `PackageState` 的装配上下文。
pub const Loader = struct {
    set: *cjo.Set,
    db: *Database,
    file: *const cjo.File,
    file_index: u32,
    pkg: PackageId,
    state: *PackageState,
    decoder: types_mod.Decoder,
    a: std.mem.Allocator,
    scratch: std.mem.Allocator,
    eff_vis: []?cjo.Format.Visibility,
    type_param_refs: []?[]const TypeParamRef,
    defs_buf: []DefEntry = &.{},

    /// 装配指定文件包；返回的 `PackageState` 所有权移交 `Database`。
    pub fn loadPackage(set: *cjo.Set, db: *Database, file_index: u32, pkg: PackageId) PlatformError!*PackageState {
        const file = set.fileAt(file_index) orelse return errors.map(error.InvalidPackageHeader);
        const state = try db.gpa.create(PackageState);
        errdefer db.gpa.destroy(state);
        state.* = .{
            .pkg_id = pkg,
            .module_id = db.pkg_interner.getPackage(pkg).module_id,
            .pkg_vis = mapAccess(file.access),
            .is_macro_pkg = file.kind == .macro,
            .is_preloaded = true,
            .is_bootstrap = false,
            .generation = 1,
            .arena = std.heap.ArenaAllocator.init(db.gpa),
        };
        errdefer state.deinit();

        var temp = std.heap.ArenaAllocator.init(db.gpa);
        defer temp.deinit();
        const scratch = temp.allocator();
        const a = state.arena.allocator();

        const eff_vis = try scratch.alloc(?cjo.Format.Visibility, file.decl_count);
        @memset(eff_vis, null);
        const tp_refs = try scratch.alloc(?[]const TypeParamRef, file.decl_count);
        @memset(tp_refs, null);

        var loader = Loader{
            .set = set,
            .db = db,
            .file = file,
            .file_index = file_index,
            .pkg = pkg,
            .state = state,
            .decoder = types_mod.Decoder.init(set, db, scratch),
            .a = a,
            .scratch = scratch,
            .eff_vis = eff_vis,
            .type_param_refs = tp_refs,
        };
        defer loader.decoder.deinit();
        try loader.run();
        return state;
    }

    /// 装配包状态主体：声明表、头部表、导出表与依赖表。
    fn run(self: *Loader) PlatformError!void {
        const file = self.file;
        const a = self.a;
        const scratch = self.scratch;

        // 1. 预计算每个声明的类型形参引用，供跨包类型与头部共享。
        var i: u32 = 0;
        while (i < file.decl_count) : (i += 1) {
            const meta = &file.decl_meta[i];
            const generic = meta.generic orelse continue;
            const refs = try a.alloc(TypeParamRef, generic.type_params.len);
            for (refs, 0..) |*slot, index| {
                slot.* = .{
                    .owner = .{ .def = self.localDefId(i) },
                    .index = @intCast(index),
                };
            }
            self.type_param_refs[i] = refs;
        }

        // 2. 分配声明表并填写基础字段。
        const defs = try a.alloc(DefEntry, file.decl_count);
        self.defs_buf = defs;
        i = 0;
        while (i < file.decl_count) : (i += 1) {
            const meta = &file.decl_meta[i];
            const owner_def: ?DefId = if (meta.owner_index) |owner| self.localDefId(owner) else null;
            const unavailable = meta.attrs.is_experiment_only and !self.set.experimental();
            const kind = try classify(meta, if (meta.owner_index) |owner| file.decl_meta[owner].kind else null);
            const type_param_names = try self.typeParamNames(meta);
            const declared = if (unavailable) cjo.Format.Visibility.private else self.declaredVisibility(meta);
            const visibility = if (unavailable) cjo.Format.Visibility.private else try self.effectiveVisibility(i);
            const flags = self.defFlags(meta, kind);
            defs[i] = .{
                .id = self.localDefId(i),
                .kind = kind,
                .name = try self.db.strings.internStatic(meta.name),
                .origin = null,
                .source_file = null,
                .declared_vis = mapVisibility(declared),
                .effective_vis = mapVisibility(visibility),
                .owner = owner_def,
                .doc = null,
                .flags = flags,
                .type_param_names = type_param_names,
                .members = &.{},
                .is_header_decl = true,
                .macro_params = if (kind == .macro_) blk: {
                    const detail = switch (meta.detail) {
                        .func_ => |f| f,
                        else => break :blk 0,
                    };
                    break :blk @intCast(@min(detail.params.len, 255));
                } else 0,
                .builtin = builtinOf(meta),
                .annotation = try self.annotationMeta(meta),
            };
        }
        self.state.defs = defs;

        // 3. 由容器 body 构建成员列表。
        i = 0;
        while (i < file.decl_count) : (i += 1) {
            const meta = &file.decl_meta[i];
            const body: []const u32 = switch (meta.detail) {
                .nominal => |nominal| nominal.body,
                .extend_ => |extend_| extend_.body,
                else => continue,
            };
            if (body.len == 0) continue;
            var members_buf: std.ArrayListUnmanaged(DefId) = .empty;
            for (body) |member| {
                if (member >= file.decl_count) return errors.map(error.InvalidDeclRecord);
                if (file.decl_meta[member].attrs.is_experiment_only and !self.set.experimental()) continue;
                try members_buf.append(scratch, self.localDefId(member));
            }
            defs[i].members = try a.dupe(DefId, members_buf.items);
        }

        // 4. 装配名义头、类型别名头与可调用头。
        i = 0;
        while (i < file.decl_count) : (i += 1) {
            const meta = &file.decl_meta[i];
            if (meta.attrs.is_experiment_only and !self.set.experimental()) continue;
            switch (kindOfDef(defs[i].kind)) {
                .nominal => try self.buildNominalHeader(i, meta),
                .type_alias => try self.buildTypeAliasHeader(i, meta),
                .callable => try self.buildCallableHeader(i, meta),
                else => {},
            }
            switch (meta.kind) {
                .prop_ => if (meta.type_index) |type_index| {
                    const ty = try self.decodeType(type_index);
                    try self.state.prop_types.put(a, i, ty);
                } else {
                    try self.state.prop_types.put(a, i, TypeInterner.err_ty);
                },
                .var_, .var_with_pattern => {
                    const entry_kind = defs[i].kind;
                    if (entry_kind == .enum_variant) {
                        const owner_ty = if (meta.owner_index) |owner| try self.ownerSelfType(owner) else TypeInterner.err_ty;
                        try self.state.explicit_var_types.put(a, i, owner_ty);
                    } else if (entry_kind == .field or entry_kind == .variable or entry_kind == .constant) {
                        const ty = if (meta.type_index) |type_index|
                            try self.decodeType(type_index)
                        else
                            TypeInterner.err_ty;
                        try self.state.explicit_var_types.put(a, i, ty);
                    }
                },
                .func_ => if (defs[i].kind == .enum_variant) {
                    if (meta.detail == .func_) {
                        // 带载荷枚举构造器作为可调用声明处理。
                    } else {
                        const owner_ty = if (meta.owner_index) |owner| try self.ownerSelfType(owner) else TypeInterner.err_ty;
                        try self.state.explicit_var_types.put(a, i, owner_ty);
                    }
                },
                else => {},
            }
        }

        try self.buildExtends();
        try self.capExtendMemberVisibility();
        try self.buildTopExports();
        try self.buildEnumCtors();
        try self.buildMemberToOwners();
        try self.buildDirectDeps();
    }

    /// 返回本包内声明的稳定 `DefId`。
    fn localDefId(self: *const Loader, index: u32) DefId {
        return .{ .pkg = self.pkg, .pkg_gen = 1, .idx = index };
    }

    /// 驻留声明泛型形参名称列表。
    fn typeParamNames(self: *Loader, meta: *const cjo.DeclMeta) PlatformError![]const InternedId {
        const generic = meta.generic orelse return &.{};
        const names = try self.a.alloc(InternedId, generic.type_params.len);
        for (names, 0..) |*slot, j| {
            const param_index = generic.type_params[j];
            const name = if (param_index < self.file.decl_count)
                self.file.decl_meta[param_index].name
            else
                "";
            slot.* = try self.db.strings.internStatic(name);
        }
        return names;
    }

    /// 返回声明书写或语法默认的可见性；接口成员固定为 `public`。
    fn declaredVisibility(self: *const Loader, meta: *const cjo.DeclMeta) cjo.Format.Visibility {
        if (meta.owner_index) |owner| {
            if (self.file.decl_meta[owner].kind == .interface_) return .public;
        }
        return meta.attrs.visibility;
    }

    /// 计算声明经外层容器封顶后的有效可见性。
    fn effectiveVisibility(self: *Loader, index: u32) PlatformError!cjo.Format.Visibility {
        if (self.eff_vis[index]) |cached| return cached;
        const meta = &self.file.decl_meta[index];
        var vis = self.declaredVisibility(meta);
        if (meta.owner_index) |owner| {
            self.eff_vis[index] = vis;
            vis = vis.min(try self.effectiveVisibility(owner));
        }
        self.eff_vis[index] = vis;
        return vis;
    }

    /// 把声明属性与详情转换为 `DefFlags`。
    fn defFlags(self: *Loader, meta: *const cjo.DeclMeta, kind: SymbolKind) DefFlags {
        const attrs = meta.attrs;
        var flags = DefFlags{
            .is_static = attrs.is_static,
            .is_open = attrs.is_open,
            .is_sealed = attrs.is_sealed,
            .is_abstract = attrs.is_abstract,
            .is_override = attrs.is_override,
            .is_redef = attrs.is_redef,
            .is_mut = attrs.is_mut,
            .is_const = false,
            .is_unsafe = attrs.is_unsafe,
            .is_operator = attrs.is_operator,
            .is_foreign = attrs.is_foreign,
            .is_c = attrs.is_c,
            .is_variadic = false,
            .has_body = false,
        };
        switch (meta.detail) {
            .func_ => |func| {
                flags.is_const = func.is_const;
                flags.is_variadic = funcHasVariableLenArg(self.file, meta);
                const owner_kind = if (meta.owner_index) |owner| self.file.decl_meta[owner].kind else null;
                flags.has_body = if (attrs.is_abstract or attrs.is_foreign)
                    false
                else if (owner_kind) |ok| switch (ok) {
                    .interface_ => func.has_exported_body or attrs.is_default,
                    .enum_ => false,
                    else => kind != .finalizer,
                } else true;
            },
            .var_ => |var_| {
                flags.is_mut = attrs.is_mut or var_.is_var;
                flags.is_const = var_.is_const;
            },
            .prop => |prop| {
                flags.is_const = prop.is_const;
                flags.has_body = prop.getters.len > 0 or prop.setters.len > 0;
            },
            else => {},
        }
        return flags;
    }

    /// 从声明注解与属性构造 `AnnotationMeta`。
    fn annotationMeta(self: *Loader, meta: *const cjo.DeclMeta) PlatformError!AnnotationMeta {
        var result = AnnotationMeta{};
        result.is_intrinsic = meta.attrs.is_intrinsic;
        result.is_annotation_class = meta.attrs.is_annotation_class;
        switch (meta.detail) {
            .func_ => |func| {
                result.is_fast_native = func.is_fast_native;
                result.overflow = switch (func.overflow_policy) {
                    2 => .wrapping,
                    3 => .throwing,
                    4 => .saturating,
                    else => .default,
                };
            },
            .nominal => |nominal| {
                if (nominal.annotation_targets) |targets| {
                    result.annotation_targets = targets;
                    result.is_annotation_class = result.is_annotation_class or true;
                }
            },
            else => {},
        }
        for (meta.annotations) |anno| {
            switch (anno.kind) {
                .frozen => result.is_frozen = true,
                .annotation => {
                    result.is_annotation_class = true;
                    if (result.annotation_targets == 0) result.annotation_targets = 0xFFFF;
                },
                .deprecated => {
                    var info = DeprecatedInfo{};
                    for (anno.args) |arg| {
                        switch (arg.value) {
                            .string => {
                                if (std.mem.eql(u8, arg.name, "since")) {
                                    info.since = try self.db.strings.internStatic(arg.value.string);
                                    continue;
                                }
                                if (arg.name.len > 0 and !std.mem.eql(u8, arg.name, "message")) continue;
                                if (info.message == null) info.message = try self.db.strings.internStatic(arg.value.string);
                            },
                            .boolean => {
                                if (std.mem.eql(u8, arg.name, "strict")) info.strict = arg.value.boolean;
                            },
                            else => {},
                        }
                    }
                    result.deprecated = info;
                },
                else => {},
            }
        }
        if (result.is_annotation_class and result.annotation_targets == 0) {
            result.annotation_targets = 0xFFFF;
        }
        return result;
    }

    /// 解码本包内的类型下标。
    fn decodeType(self: *Loader, type_index: u32) PlatformError!TypeId {
        return self.decoder.decodeFileType(self.file_index, type_index);
    }

    /// 返回声明自身泛型形参的 `TypeParamRef` 列表。
    fn typeParamRefsOfDecl(self: *Loader, index: u32) []const TypeParamRef {
        if (index < self.type_param_refs.len) {
            if (self.type_param_refs[index]) |refs| return refs;
        }
        return &.{};
    }

    /// 解码声明泛型约束为 `GenericBoundSig` 列表。
    fn decodeWhereBounds(self: *Loader, meta: *const cjo.DeclMeta) PlatformError![]const GenericBoundSig {
        const generic = meta.generic orelse return &.{};
        if (generic.constraints.len == 0) return &.{};
        var list: std.ArrayListUnmanaged(GenericBoundSig) = .empty;
        for (generic.constraints) |constraint| {
            const subject = if (constraint.type_ref) |ref| try self.decodeType(ref) else TypeInterner.err_ty;
            const uppers = try self.a.alloc(TypeId, constraint.upper_bounds.len);
            for (uppers, 0..) |*slot, j| slot.* = try self.decodeType(constraint.upper_bounds[j]);
            try list.append(self.a, .{ .subject = subject, .upper_bounds = uppers });
        }
        return list.toOwnedSlice(self.a);
    }

    /// 构建名义类型继承与约束头。
    fn buildNominalHeader(self: *Loader, index: u32, meta: *const cjo.DeclMeta) PlatformError!void {
        const nominal = switch (meta.detail) {
            .nominal => |n| n,
            else => return errors.map(error.InvalidDeclRecord),
        };
        const supertypes = try self.a.alloc(TypeId, nominal.inherited.len);
        for (supertypes, 0..) |*slot, j| slot.* = try self.decodeType(nominal.inherited[j]);
        const header = try self.a.create(NominalHeader);
        header.* = .{
            .def = self.localDefId(index),
            .type_params = self.typeParamRefsOfDecl(index),
            .supertypes = supertypes,
            .where_bounds = try self.decodeWhereBounds(meta),
            .doc = null,
            .is_c_type = meta.attrs.is_c,
        };
        try self.state.nominal_headers.put(self.a, index, header);
    }

    /// 构建类型别名头。
    fn buildTypeAliasHeader(self: *Loader, index: u32, meta: *const cjo.DeclMeta) PlatformError!void {
        const alias = switch (meta.detail) {
            .type_alias => |t| t,
            else => return errors.map(error.InvalidDeclRecord),
        };
        const target = if (alias.target) |target_index| try self.decodeType(target_index) else TypeInterner.err_ty;
        const header = try self.a.create(TypeAliasHeader);
        header.* = .{
            .def = self.localDefId(index),
            .type_params = self.typeParamRefsOfDecl(index),
            .target = target,
            .doc = null,
        };
        try self.state.type_alias_headers.put(self.a, index, header);
    }

    /// 构建可调用声明头签名。
    fn buildCallableHeader(self: *Loader, index: u32, meta: *const cjo.DeclMeta) PlatformError!void {
        const kind = self.state.defs[index].kind;
        if (kind == .finalizer) {
            const sig = try self.a.create(CallableHeaderSig);
            sig.* = .{
                .owner = .{ .def = self.localDefId(index) },
                .type_params = &.{},
                .where_bounds = &.{},
                .params = &.{},
                .is_variadic = false,
                .explicit_ret = TypeInterner.prim(.unit),
            };
            try self.state.callable_headers.put(self.a, index, sig);
            return;
        }
        const func = switch (meta.detail) {
            .func_ => |f| f,
            else => return,
        };
        const is_ctor = kind == .constructor or kind == .primary_ctor;
        const is_enum_ctor = kind == .enum_variant;
        const owner_refs = if (is_ctor or is_enum_ctor) blk: {
            const owner = meta.owner_index orelse break :blk &.{};
            break :blk self.typeParamRefsOfDecl(owner);
        } else self.typeParamRefsOfDecl(index);

        const params = try self.a.alloc(CallableParamSig, func.params.len);
        for (params, 0..) |*slot, j| {
            const param_index = func.params[j];
            const param_meta = &self.file.decl_meta[param_index];
            const name_id: ?InternedId = if (is_enum_ctor or param_meta.name.len == 0 or std.mem.eql(u8, param_meta.name, "_"))
                null
            else
                try self.db.strings.internStatic(param_meta.name);
            const ty = if (param_meta.type_index) |type_index| try self.decodeType(type_index) else TypeInterner.err_ty;
            const param_detail = switch (param_meta.detail) {
                .param => |p| p,
                else => cjo.ParamDetail{ .is_named = false, .is_member_param = false, .has_default = false },
            };
            slot.* = .{
                .name = name_id,
                .ty = ty,
                .is_named = param_detail.is_named,
                .has_default = param_detail.has_default,
            };
        }

        var explicit_ret: ?TypeId = null;
        if (func.ret_type) |ret_index| {
            explicit_ret = try self.decodeType(ret_index);
        } else if (is_ctor) {
            const owner = meta.owner_index orelse return errors.map(error.InvalidDeclRecord);
            explicit_ret = if (meta.attrs.is_static) TypeInterner.prim(.unit) else try self.ownerSelfType(owner);
        } else if (is_enum_ctor) {
            const owner = meta.owner_index orelse return errors.map(error.InvalidDeclRecord);
            explicit_ret = try self.ownerSelfType(owner);
        } else {
            explicit_ret = try self.functionTypeReturn(meta);
        }

        const sig = try self.a.create(CallableHeaderSig);
        sig.* = .{
            .owner = .{ .def = self.localDefId(index) },
            .type_params = if (is_ctor or is_enum_ctor) owner_refs else self.typeParamRefsOfDecl(index),
            .where_bounds = if (is_ctor or is_enum_ctor) &.{} else try self.decodeWhereBounds(meta),
            .params = params,
            .is_variadic = funcHasVariableLenArg(self.file, meta),
            .explicit_ret = explicit_ret,
            .is_ctor = is_ctor and !meta.attrs.is_static,
            .is_enum_ctor = is_enum_ctor,
        };
        try self.state.callable_headers.put(self.a, index, sig);
    }

    /// 从声明的函数语义类型中取得返回类型，用于函数体未携带返回类型标注的情况。
    fn functionTypeReturn(self: *Loader, meta: *const cjo.DeclMeta) PlatformError!?TypeId {
        const type_index = meta.type_index orelse return null;
        const ty = self.file.typeAt(type_index) catch |err| return errors.map(err);
        if (ty.kind() != .func_) return null;
        const ret_index = ty.funcRet() catch |err| return errors.map(err);
        const index = ret_index orelse return null;
        return try self.decodeType(index);
    }

    /// 构造拥有者名义类型的具体类型（带自身类型形参）。
    fn ownerSelfType(self: *Loader, owner_index: u32) PlatformError!TypeId {
        const owner_def = self.localDefId(owner_index);
        const refs = self.typeParamRefsOfDecl(owner_index);
        const args = try self.a.alloc(TypeId, refs.len);
        for (refs, 0..) |ref, j| {
            args[j] = try self.db.types.intern(.{ .type_param = ref });
        }
        const list = try self.db.types.internList(args);
        return self.db.types.intern(.{ .nominal = .{ .def = owner_def, .args = list } });
    }

    /// 装配全部 `extend` 声明记录。
    fn buildExtends(self: *Loader) PlatformError!void {
        var list: std.ArrayListUnmanaged(ExtendEntry) = .empty;
        var i: u32 = 0;
        while (i < self.file.decl_count) : (i += 1) {
            const meta = &self.file.decl_meta[i];
            if (meta.attrs.is_experiment_only and !self.set.experimental()) continue;
            if (meta.kind != .extend_) continue;
            const extend_ = switch (meta.detail) {
                .extend_ => |e| e,
                else => continue,
            };
            const target_ty = if (extend_.target) |type_index| try self.decodeType(type_index) else TypeInterner.err_ty;
            const target_kind: ?ExtendTargetKind = switch (self.db.types.get(target_ty)) {
                .nominal => |n| blk: {
                    const target_entry = self.defEntryAny(n.def) catch break :blk null;
                    if (target_entry.kind == .interface_) break :blk null;
                    break :blk .{ .nominal = n.def };
                },
                .prim => |p| .{ .prim = p },
                .cpointer => .{ .builtin = .cpointer },
                .raw_array => .{ .builtin = .raw_array },
                .varray => .{ .builtin = .varray },
                .func => |f| if (f.is_cfunc) .{ .builtin = .cfunc } else null,
                else => null,
            };
            const tk = target_kind orelse continue;

            const implemented = try self.a.alloc(TypeId, extend_.implemented.len);
            for (implemented, 0..) |*slot, j| slot.* = try self.decodeType(extend_.implemented[j]);

            const def = self.state.defs[i];
            var member_ifaces: std.ArrayListUnmanaged(ExtendMemberIface) = .empty;
            for (def.members) |member_def| {
                const member_entry = self.state.defs[member_def.idx];
                var matched: ?DefId = null;
                for (implemented) |iface_ty| {
                    const nominal = switch (self.db.types.get(iface_ty)) {
                        .nominal => |n| n,
                        else => continue,
                    };
                    const iface_entry = self.defEntryAny(nominal.def) catch continue;
                    for (iface_entry.members) |iface_member| {
                        const iface_member_entry = self.defEntryAny(iface_member) catch continue;
                        if (iface_member_entry.name == member_entry.name) {
                            matched = nominal.def;
                            break;
                        }
                    }
                    if (matched != null) break;
                }
                try member_ifaces.append(self.a, .{ .member = member_def, .implemented_iface = matched });
            }

            const is_direct = implemented.len == 0;
            var export_vis: Visibility = .public;
            const constraint_types = try self.collectConstraintTypes(meta, &export_vis);
            switch (tk) {
                .nominal => |tdef| {
                    const target_entry = self.defEntryAny(tdef) catch null;
                    if (target_entry) |te| export_vis = Visibility.min(export_vis, te.effective_vis);
                },
                else => {},
            }
            const target_external = switch (tk) {
                .nominal => |tdef| tdef.pkg != self.pkg,
                else => true,
            };
            if (target_external) {
                var iface_vis: ?Visibility = null;
                for (implemented) |iface_ty| {
                    const nominal = switch (self.db.types.get(iface_ty)) {
                        .nominal => |n| n,
                        else => continue,
                    };
                    const iface_entry = self.defEntryAny(nominal.def) catch continue;
                    iface_vis = if (iface_vis) |current| current.max(iface_entry.effective_vis) else iface_entry.effective_vis;
                }
                if (iface_vis) |iv| export_vis = Visibility.min(export_vis, iv);
            }
            const is_exported = if (is_direct) switch (tk) {
                .nominal => |tdef| tdef.pkg == self.pkg or self.isStdCore(self.pkg),
                else => self.isStdCore(self.pkg),
            } else true;

            const where_bounds = try self.decodeWhereBounds(meta);
            try list.append(self.a, .{
                .def = def.id,
                .target_kind = tk,
                .target_ty = target_ty,
                .type_params = self.typeParamRefsOfDecl(i),
                .where_bounds = where_bounds,
                .implemented_interfaces = implemented,
                .member_ifaces = try member_ifaces.toOwnedSlice(self.a),
                .export_vis = export_vis,
                .is_direct = is_direct,
                .is_exported = is_exported,
                .constraint_types = constraint_types,
                .doc = null,
            });
        }
        self.state.extends = try list.toOwnedSlice(self.a);
    }

    /// 按被扩展目标类型的有效可见性封顶本包扩展成员的 `effective_vis`。
    fn capExtendMemberVisibility(self: *Loader) PlatformError!void {
        for (self.state.extends) |ext| {
            const target_def = switch (ext.target_kind) {
                .nominal => |d| d,
                .prim, .builtin => continue,
            };
            if (ext.def.idx >= self.state.defs.len) continue;
            const target_entry = self.defEntryAny(target_def) catch continue;
            const ext_entry = &self.defs_buf[ext.def.idx];
            for (ext_entry.members) |member_def| {
                if (member_def.pkg != self.pkg or member_def.idx >= self.defs_buf.len) continue;
                const member = &self.defs_buf[member_def.idx];
                member.effective_vis = Visibility.min(member.effective_vis, target_entry.effective_vis);
            }
        }
    }

    /// 收集 `where` 上界中的名义类型并收窄扩展导出可见性。
    fn collectConstraintTypes(self: *Loader, meta: *const cjo.DeclMeta, export_vis: *Visibility) PlatformError![]const DefId {
        const generic = meta.generic orelse return &.{};
        var out: std.ArrayListUnmanaged(DefId) = .empty;
        for (generic.constraints) |constraint| {
            for (constraint.upper_bounds) |bound_index| {
                const bound = try self.decodeType(bound_index);
                switch (self.db.types.get(bound)) {
                    .nominal => |n| {
                        try out.append(self.a, n.def);
                        const entry = self.defEntryAny(n.def) catch continue;
                        export_vis.* = Visibility.min(export_vis.*, entry.effective_vis);
                    },
                    else => {},
                }
            }
        }
        return out.toOwnedSlice(self.a);
    }

    /// 构建包顶层导出表与重导出条目。
    fn buildTopExports(self: *Loader) PlatformError!void {
        const a = self.a;
        var acc: std.AutoHashMapUnmanaged(InternedId, std.ArrayListUnmanaged(ExportEntry)) = .empty;
        defer {
            var it = acc.valueIterator();
            while (it.next()) |list| list.deinit(self.scratch);
            acc.deinit(self.scratch);
        }

        var i: u32 = 0;
        while (i < self.file.decl_count) : (i += 1) {
            const meta = &self.file.decl_meta[i];
            if (!meta.is_top_level or meta.name.len == 0) continue;
            if (meta.attrs.is_experiment_only and !self.set.experimental()) continue;
            if (meta.kind == .built_in or meta.kind == .invalid) continue;
            const name = try self.db.strings.internStatic(meta.name);
            const gop = try acc.getOrPut(self.scratch, name);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            try gop.value_ptr.append(self.scratch, .{
                .def = self.localDefId(i),
                .exported_name = name,
                .vis = mapVisibility(try self.effectiveVisibility(i)),
                .is_reexport = false,
                .source_file = null,
            });
        }

        // 非私有导入重导出。
        var file_index: u32 = 0;
        while (file_index < self.file.files.len) : (file_index += 1) {
            const specs = self.file.fileImports(file_index, self.scratch) catch |err| return errors.map(err);
            for (specs) |spec| {
                if (spec.reexport == .private) continue;
                try self.addReexport(&acc, spec);
            }
        }

        var it = acc.iterator();
        while (it.next()) |kv| {
            try self.state.top_exports.put(a, kv.key_ptr.*, try a.dupe(ExportEntry, kv.value_ptr.items));
        }
    }

    /// 把一条非私有导入项展开为包重导出条目。
    fn addReexport(self: *Loader, acc: *std.AutoHashMapUnmanaged(InternedId, std.ArrayListUnmanaged(ExportEntry)), spec: cjo.ImportSpec) PlatformError!void {
        const vis = mapVisibility(spec.reexport);
        const pkg_name = try self.joinPrefix(spec.prefix_paths);
        if (spec.identifier.len == 0) return;
        if (std.mem.eql(u8, spec.identifier, "*")) {
            if (pkg_name.len == 0) return;
            const target = self.set.findPackage(pkg_name) orelse return error.MissingDependency;
            const target_index = self.set.fileIndexOf(target) orelse return error.MissingDependency;
            var j: u32 = 0;
            while (j < target.decl_count) : (j += 1) {
                const meta = &target.decl_meta[j];
                if (!meta.is_top_level or meta.name.len == 0) continue;
                if (meta.attrs.is_experiment_only and !self.set.experimental()) continue;
                if (meta.attrs.visibility != .public) continue;
                if (@backingInt(vis) > @backingInt(mapVisibility(meta.attrs.visibility))) continue;
                const name = try self.db.strings.internStatic(meta.name);
                if (acc.contains(name)) continue;
                const resolved = cjo.Set.ResolvedDecl{ .package = target, .file_index = target_index, .decl_index = j };
                const def = try self.decoder.defIdOfResolved(resolved);
                const gop = try acc.getOrPut(self.scratch, name);
                if (!gop.found_existing) gop.value_ptr.* = .empty;
                try gop.value_ptr.append(self.scratch, .{
                    .def = def,
                    .exported_name = name,
                    .vis = vis,
                    .is_reexport = true,
                    .source_file = null,
                });
            }
            return;
        }
        if (pkg_name.len == 0) return;
        const target = self.set.findPackage(pkg_name) orelse return error.MissingDependency;
        const target_index = self.set.fileIndexOf(target) orelse return error.MissingDependency;
        const indices = target.topLevelDeclsNamed(spec.identifier);
        if (indices.len == 0) return;
        const exported_name = try self.db.strings.internStatic(spec.alias orelse spec.identifier);
        if (acc.contains(exported_name)) return;
        const gop = try acc.getOrPut(self.scratch, exported_name);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        for (indices) |decl_index| {
            const meta = &target.decl_meta[decl_index];
            if (meta.attrs.is_experiment_only and !self.set.experimental()) continue;
            if (@backingInt(vis) > @backingInt(mapVisibility(meta.attrs.visibility))) continue;
            const resolved = cjo.Set.ResolvedDecl{ .package = target, .file_index = target_index, .decl_index = decl_index };
            const def = try self.decoder.defIdOfResolved(resolved);
            try gop.value_ptr.append(self.scratch, .{
                .def = def,
                .exported_name = exported_name,
                .vis = vis,
                .is_reexport = true,
                .source_file = null,
            });
        }
    }

    /// 用点号连接包路径段。
    fn joinPrefix(self: *Loader, parts: []const []const u8) PlatformError![]const u8 {
        if (parts.len == 0) return "";
        var total: usize = 0;
        for (parts, 0..) |part, j| {
            total += part.len;
            if (j + 1 < parts.len) total += 1;
        }
        const buf = try self.scratch.alloc(u8, total);
        var at: usize = 0;
        for (parts, 0..) |part, j| {
            @memcpy(buf[at..][0..part.len], part);
            at += part.len;
            if (j + 1 < parts.len) {
                buf[at] = '.';
                at += 1;
            }
        }
        return buf;
    }

    /// 构建枚举构造器名称到声明句柄的索引。
    fn buildEnumCtors(self: *Loader) PlatformError!void {
        var acc: std.AutoHashMapUnmanaged(InternedId, std.ArrayListUnmanaged(DefId)) = .empty;
        defer {
            var it = acc.valueIterator();
            while (it.next()) |list| list.deinit(self.scratch);
            acc.deinit(self.scratch);
        }
        var i: u32 = 0;
        while (i < self.file.decl_count) : (i += 1) {
            const entry = self.state.defs[i];
            if (entry.kind != .enum_variant) continue;
            if (self.file.decl_meta[i].attrs.is_experiment_only and !self.set.experimental()) continue;
            const owner = entry.owner orelse continue;
            if (owner.pkg != self.pkg or owner.idx >= self.state.defs.len) continue;
            if (self.state.defs[owner.idx].kind != .enum_) continue;
            const gop = try acc.getOrPut(self.scratch, entry.name);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            try gop.value_ptr.append(self.scratch, entry.id);
        }
        var it = acc.iterator();
        while (it.next()) |kv| {
            try self.state.enum_ctors.put(self.a, kv.key_ptr.*, try self.a.dupe(DefId, kv.value_ptr.items));
        }
    }

    /// 构建成员名称到宿主类型列表的反向索引。
    fn buildMemberToOwners(self: *Loader) PlatformError!void {
        var acc: std.AutoHashMapUnmanaged(InternedId, std.ArrayListUnmanaged(DefId)) = .empty;
        defer {
            var it = acc.valueIterator();
            while (it.next()) |list| list.deinit(self.scratch);
            acc.deinit(self.scratch);
        }
        for (self.state.defs, 0..) |entry, idx| {
            if (self.file.decl_meta[idx].attrs.is_experiment_only and !self.set.experimental()) continue;
            const owner = entry.owner orelse continue;
            switch (entry.kind) {
                .method, .prop, .field => {},
                else => continue,
            }
            const gop = try acc.getOrPut(self.scratch, entry.name);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            var known = false;
            for (gop.value_ptr.items) |existing| {
                if (DefId.eql(existing, owner)) {
                    known = true;
                    break;
                }
            }
            if (!known) try gop.value_ptr.append(self.scratch, owner);
        }
        var it = acc.iterator();
        while (it.next()) |kv| {
            try self.state.member_to_owners.put(self.a, kv.key_ptr.*, try self.a.dupe(DefId, kv.value_ptr.items));
        }
    }

    /// 构建直接依赖包列表。
    fn buildDirectDeps(self: *Loader) PlatformError!void {
        var seen: std.AutoHashMapUnmanaged(PackageId, void) = .empty;
        defer seen.deinit(self.scratch);
        var list: std.ArrayListUnmanaged(PackageId) = .empty;
        for (self.file.imports) |name| {
            if (std.mem.eql(u8, name, self.file.package_name)) continue;
            const dep = try self.decoder.packageIdOf(name);
            if (dep == self.pkg) continue;
            if (seen.contains(dep)) continue;
            try seen.put(self.scratch, dep, {});
            try list.append(self.a, dep);
        }
        if (self.db.config.target.implicit_prelude) {
            if (self.db.types.known.std_core_pkg) |core_pkg| {
                if (core_pkg != self.pkg and !seen.contains(core_pkg)) {
                    try seen.put(self.scratch, core_pkg, {});
                    try list.append(self.a, core_pkg);
                }
            }
        }
        self.state.direct_deps = try list.toOwnedSlice(self.a);
    }

    /// 读取任意包的声明记录（同包读当前状态，跨包走 `Database`）。
    fn defEntryAny(self: *Loader, def: DefId) PlatformError!*const DefEntry {
        if (def.pkg == self.pkg) {
            if (def.pkg_gen != 1 or def.idx >= self.state.defs.len) return error.InvalidDefId;
            return &self.state.defs[def.idx];
        }
        return self.db.getDef(def);
    }

    /// 判定包是否为已绑定的 `std.core`。
    fn isStdCore(self: *Loader, pkg: PackageId) bool {
        const core = self.db.types.known.std_core_pkg orelse return false;
        return core == pkg;
    }
};

/// 判定声明类型是否为带变长参数的函数类型。
fn funcHasVariableLenArg(file: *const cjo.File, meta: *const cjo.DeclMeta) bool {
    const type_index = meta.type_index orelse return false;
    const ty = file.typeAt(type_index) catch return false;
    if (ty.kind() != .func_) return false;
    return ty.funcHasVariableLenArg();
}

/// 把 cjo 可见性映射为 `analysis` 可见性。
fn mapVisibility(vis: cjo.Format.Visibility) Visibility {
    return switch (vis) {
        .private => .private,
        .internal => .internal,
        .protected => .protected,
        .public => .public,
    };
}

/// 把 cjo 包访问级别映射为 `analysis` 可见性。
fn mapAccess(access: cjo.Format.PackageAccess) Visibility {
    return switch (access) {
        .public => .public,
        .protected => .protected,
        .internal => .internal,
    };
}

/// 提取声明详情中的内置类型归类。
fn builtinOf(meta: *const cjo.DeclMeta) ?BuiltinType {
    const detail = switch (meta.detail) {
        .builtin => |b| b,
        else => return null,
    };
    return switch (detail.builtin) {
        .raw_array => .raw_array,
        .varray => .varray,
        .cpointer => .cpointer,
        .cstring => .cstring,
        .cfunc => .cfunc,
        .copy => null,
    };
}

/// 对外暴露的声明种类映射，供 Provider 检索公开符号使用。
pub fn symbolKindOf(file: *const cjo.File, meta: *const cjo.DeclMeta) PlatformError!SymbolKind {
    const owner_kind: ?cjo.Format.DeclKind = if (meta.owner_index) |owner| file.decl_meta[owner].kind else null;
    return classify(meta, owner_kind);
}

/// 对声明种类做平台 `SymbolKind` 映射。
fn classify(meta: *const cjo.DeclMeta, owner_kind: ?cjo.Format.DeclKind) PlatformError!SymbolKind {
    return switch (meta.kind) {
        .class_ => .class_,
        .interface_ => .interface_,
        .struct_ => .struct_,
        .enum_ => .enum_,
        .extend_ => .extend_,
        .type_alias => .type_alias,
        .prop_ => .prop,
        .generic_param => .type_param,
        .this_param => .param,
        .func_param => .param,
        .var_with_pattern => .variable,
        .built_in => .builtin_type,
        .func_ => blk: {
            if (meta.attrs.is_macro_func) break :blk .macro_;
            if (meta.attrs.is_finalizer) break :blk .finalizer;
            if (meta.attrs.is_enum_constructor or owner_kind == .enum_) break :blk .enum_variant;
            if (meta.attrs.is_primary_constructor) break :blk .primary_ctor;
            if (meta.attrs.is_constructor) break :blk .constructor;
            if (meta.owner_index != null and owner_kind != null) break :blk .method;
            break :blk .func_;
        },
        .var_ => blk: {
            const var_ = switch (meta.detail) {
                .var_ => |v| v,
                else => cjo.VarDetail{ .is_var = false, .is_const = false, .is_member_param = false, .has_initializer = false, .demode = false },
            };
            if (meta.attrs.is_enum_constructor or owner_kind == .enum_) break :blk .enum_variant;
            if (meta.owner_index != null) break :blk .field;
            if (var_.is_const) break :blk .constant;
            break :blk .variable;
        },
        .invalid => errors.map(error.UnsupportedDeclKind),
        else => errors.map(error.UnsupportedDeclKind),
    };
}

/// 声明种类所属装配处理类别。
const KindClass = enum { nominal, type_alias, callable, other };

/// 返回 `DefEntry.kind` 对应的装配处理类别。
fn kindOfDef(kind: SymbolKind) KindClass {
    return switch (kind) {
        .class_, .interface_, .struct_, .enum_ => .nominal,
        .type_alias => .type_alias,
        .func_, .method, .constructor, .primary_ctor, .finalizer, .macro_, .enum_variant => .callable,
        else => .other,
    };
}
