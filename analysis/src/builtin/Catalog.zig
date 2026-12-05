// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 不可变内置目录包 `$builtin`：为编译器直接创建的五个内置类型提供稳定 `DefId` 声明、
//! 名义类型头、包级元数据与 `KnownDefs` 句柄，并在 `Database.init` / `Database.gcTypes` 中安装。
//!
//! 内置类型的构造判定不在本模块建模：`typeck/checker.zig` 按 `DefEntry.builtin` 分派，
//! 构造约束由 `typeck/builtin_type.zig` 提供。

const std = @import("std");
const ids = @import("../ids.zig");
const pkg_state_mod = @import("../db/PackageState.zig");
const file_state_mod = @import("../db/FileState.zig");
const db_mod = @import("../db/Database.zig");

const BuiltinType = pkg_state_mod.BuiltinType;
const Database = db_mod.Database;
const DefEntry = pkg_state_mod.DefEntry;
const DefId = ids.DefId;
const ExportEntry = pkg_state_mod.ExportEntry;
const InternedId = ids.InternedId;
const NominalHeader = pkg_state_mod.NominalHeader;
const PackageState = pkg_state_mod.PackageState;
const PlatformError = file_state_mod.PlatformError;
const TypeId = ids.TypeId;
const TypeParamRef = ids.TypeParamRef;

/// 内置目录保留包路径段；含 `$`，源码导入语法无法书写，因此不能被用户导入或补全。
pub const package_segment = "$builtin";

/// 内置目录中单个内置类型的声明规格（名称、文档注释与类型形参个数）。
const BuiltinTypeSpec = struct {
    name: []const u8,
    doc: []const u8,
    kind: BuiltinType,
    is_generic: bool,
};

/// 内置目录导出的五个内置类型；数组顺序即 `DefId.idx` 分配顺序，安装重建时保持不变。
const type_specs = [_]BuiltinTypeSpec{
    .{
        .name = "RawArray",
        .doc = "连续内存原始数组类型 RawArray<T>。",
        .kind = .raw_array,
        .is_generic = true,
    },
    .{
        .name = "VArray",
        .doc = "固定长度值数组类型 VArray<T, $N>。",
        .kind = .varray,
        .is_generic = true,
    },
    .{
        .name = "CPointer",
        .doc = "C 互操作指针类型 CPointer<T>。",
        .kind = .cpointer,
        .is_generic = true,
    },
    .{
        .name = "CString",
        .doc = "C 互操作空终止字节字符串类型。",
        .kind = .cstring,
        .is_generic = false,
    },
    .{
        .name = "CFunc",
        .doc = "C 互操作函数类型 CFunc<...>。",
        .kind = .cfunc,
        .is_generic = true,
    },
};

/// 安装不可变内置目录；返回指针借用自 `Database.packages`，在 `gcTypes` 或 `deinit` 前有效，调用者不得释放。
///
/// 该包已存在时直接返回既有状态（幂等），不重建；`DefId` 在全部安装与重建中保持固定。
/// 失败时 `Database.packages` 与 `Database.types.known` 都不留下半成品。
pub fn install(db: *Database) PlatformError!*PackageState {
    const s_builtin = try db.strings.intern(package_segment);
    const pkg = try db.pkg_interner.internPackage(null, &.{s_builtin});
    if (db.packages.get(pkg)) |existing| return existing;

    const pkg_info = db.pkg_interner.getPackage(pkg);

    const state = try db.gpa.create(PackageState);
    errdefer db.gpa.destroy(state);
    state.* = .{
        .pkg_id = pkg,
        .module_id = pkg_info.module_id,
        .pkg_vis = .public,
        .is_preloaded = true,
        .is_bootstrap = false,
        .generation = 1,
        .arena = .init(db.gpa),
        .files = &.{},
    };
    errdefer state.deinit();

    const a = state.arena.allocator();
    var defs_buf: std.ArrayListUnmanaged(DefEntry) = .empty;

    var type_defs: [type_specs.len]DefId = undefined;
    for (type_specs, 0..) |spec, spec_idx| {
        const def_idx: u32 = @intCast(defs_buf.items.len);
        const def: DefId = .{ .pkg = pkg, .pkg_gen = state.generation, .idx = def_idx };
        const name_id = try db.strings.intern(spec.name);
        const doc_id = try db.strings.intern(spec.doc);
        switch (spec.kind) {
            .raw_array => db.types.setRawArrayDoc(doc_id),
            .varray => db.types.setVArrayDoc(doc_id),
            .cpointer => db.types.setCPointerDoc(doc_id),
            .cstring, .cfunc => {},
        }
        const type_param_names: []const InternedId = if (spec.is_generic)
            try a.dupe(InternedId, &.{try db.strings.intern("T")})
        else
            &.{};

        try defs_buf.append(a, .{
            .id = def,
            .kind = .builtin_type,
            .name = name_id,
            .origin = null,
            .source_file = null,
            .declared_vis = .public,
            .effective_vis = .public,
            .doc = doc_id,
            .type_param_names = type_param_names,
            .is_header_decl = true,
            .builtin = spec.kind,
        });
        type_defs[spec_idx] = def;

        const type_params: []const TypeParamRef = if (spec.is_generic)
            try a.dupe(TypeParamRef, &.{.{ .owner = .{ .def = def }, .index = 0 }})
        else
            &.{};
        const nh = try a.create(NominalHeader);
        nh.* = .{
            .def = def,
            .type_params = type_params,
            .supertypes = try ctypeSupertypes(db, a, spec.kind),
            .where_bounds = &.{},
            .doc = doc_id,
        };
        try state.nominal_headers.put(a, def_idx, nh);

        try state.top_exports.put(a, name_id, try a.dupe(ExportEntry, &.{.{
            .def = def,
            .exported_name = name_id,
            .vis = .public,
            .is_reexport = false,
            .source_file = null,
        }}));
    }

    state.defs = try defs_buf.toOwnedSlice(a);

    // 包状态提交之后才写 `KnownDefs`：任何失败都不会留下指向已销毁状态的句柄。
    try db.pkg_generations.put(db.gpa, pkg, state.generation);
    try db.packages.put(db.gpa, pkg, state);
    for (type_defs, 0..) |def, spec_idx| setKnownType(db, type_specs[spec_idx].kind, def);
    return state;
}

/// 重新计算内置目录中依赖 `Database.types.known` 的父类型缓存。
///
/// `std.core` 由源码替换后，`known.ctype_iface` 指向新包中的声明，目录头部冻结的旧 `TypeId`
/// 会因世代不匹配失效；此处在原 `DefId` 上重建 `NominalHeader`，目录内容与句柄保持不变。
pub fn refreshSupertypes(db: *Database) PlatformError!void {
    const s_builtin = try db.strings.intern(package_segment);
    const pkg = try db.pkg_interner.internPackage(null, &.{s_builtin});
    const state = db.packages.get(pkg) orelse return;
    const a = state.arena.allocator();
    for (&type_specs, 0..) |*spec, spec_idx| {
        const old = state.nominal_headers.get(@intCast(spec_idx)) orelse continue;
        const nh = try a.create(NominalHeader);
        nh.* = .{
            .def = old.def,
            .type_params = old.type_params,
            .supertypes = try ctypeSupertypes(db, a, spec.kind),
            .where_bounds = old.where_bounds,
            .doc = old.doc,
            .is_c_type = old.is_c_type,
        };
        try state.nominal_headers.put(a, @intCast(spec_idx), nh);
    }
}

/// 按内置类型名称查找内置目录声明的稳定 `DefId`；非内置名称返回 `null`。
///
/// 名称清单由 `type_specs` 驱动，新增内置类型只需修改规格表。
pub fn typeDefByName(db: *Database, name: []const u8) ?DefId {
    for (&type_specs) |*spec| {
        if (!std.mem.eql(u8, name, spec.name)) continue;
        return knownHandleOf(db, spec.kind);
    }
    return null;
}

/// 按内置类型名称返回其内置类型种类；非内置名称返回 `null`。
///
/// 只查 `type_specs`，不访问 `Database`，供需要按名称判断内建构造形态的谓词使用。
pub fn typeKindByName(name: []const u8) ?BuiltinType {
    for (&type_specs) |*spec| {
        if (std.mem.eql(u8, name, spec.name)) return spec.kind;
    }
    return null;
}

/// 读取内置类型种类对应的 `KnownDefs` 句柄；句柄尚未安装时返回 `null`。
fn knownHandleOf(db: *Database, kind: BuiltinType) ?DefId {
    return switch (kind) {
        .raw_array => db.types.known.raw_array_type,
        .varray => db.types.known.varray_type,
        .cpointer => db.types.known.cpointer_type,
        .cstring => db.types.known.cstring_type,
        .cfunc => db.types.known.cfunc_type,
    };
}

/// 返回内置类型声明的父类型列表：`CPointer`、`CString`、`CFunc` 在 `std.core.CType` 可用时声明为 `CType`。
///
/// 返回切片分配于调用者传入的 `alloc`（内置目录 `PackageState.arena`），随目录状态一同释放。
fn ctypeSupertypes(
    db: *Database,
    alloc: std.mem.Allocator,
    kind: BuiltinType,
) PlatformError![]const TypeId {
    switch (kind) {
        .cpointer, .cstring, .cfunc => {},
        .raw_array, .varray => return &.{},
    }
    const ctype_def = db.types.known.ctype_iface orelse return &.{};
    const ctype_ty = try db.types.intern(.{ .nominal = .{ .def = ctype_def, .args = .empty } });
    return try alloc.dupe(TypeId, &.{ctype_ty});
}

/// 将内置类型声明句柄写入 `Database.types.known` 对应字段（`gcTypes` 重装后重新写入）。
fn setKnownType(db: *Database, kind: BuiltinType, def: DefId) void {
    switch (kind) {
        .raw_array => db.types.known.raw_array_type = def,
        .varray => db.types.known.varray_type = def,
        .cpointer => db.types.known.cpointer_type = def,
        .cstring => db.types.known.cstring_type = def,
        .cfunc => db.types.known.cfunc_type = def,
    }
}
