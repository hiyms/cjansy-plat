// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 名义成员模型（`NominalModel`）构建器。
//!
//! 仅包含声明成员与名义继承成员（直接父类与实现的接口），不含文件级 `extend` 扩展成员。
//! 模型在 `buildPackageState` 内 eager 构建并分配于 `PackageState.arena`，包销毁时随之释放。

const std = @import("std");
const common = @import("common");
const ids = @import("../ids.zig");
const emitter = @import("../diag/Emitter.zig");
const pkg_state_mod = @import("../db/PackageState.zig");
const type_interner_mod = @import("../interner/TypeInterner.zig");
const db_mod = @import("../db/Database.zig");
const subtype_mod = @import("../typeck/subtype.zig");
const attrs_mod = @import("Attributes.zig");

const Database = db_mod.Database;
const DefEntry = pkg_state_mod.DefEntry;
const DefId = ids.DefId;
const InternedId = ids.InternedId;
const PackageState = pkg_state_mod.PackageState;
const SymbolKind = ids.SymbolKind;
const TypeId = ids.TypeId;
const TypeInterner = type_interner_mod.TypeInterner;
const TypeListId = ids.TypeListId;
const Visibility = ids.Visibility;

/// 成员接收者模式。
pub const ThisMode = enum(u8) {
    static_,
    immutable,
    mutable,
    const_,
};

/// 实例化的接口引用。
pub const IfaceInstance = struct {
    def: DefId,
    args: TypeListId,
};

/// 归一化后的名义成员签名。
pub const MemberSig = struct {
    def: DefId,
    kind: SymbolKind,
    name: InternedId,
    /// 已按拥有者类型形参与本类型继承实参替换后的成员类型（方法为函数类型，属性/字段为值类型）。
    ty: TypeId,
    this_mode: ThisMode,
    declared_vis: Visibility,
    from_iface: ?IfaceInstance = null,
    conflicting: bool = false,
    needs_impl: bool = false,
};

/// 派生声明成员与继承成员之间的配对关系。
pub const Relation = enum(u8) {
    overrides,
    redefines,
    implements,
    shadows,
    same_name_conflict,
    declares_new,
};

/// 单条成员配对记录。
pub const MemberPair = struct {
    derived: DefId,
    base: DefId,
    relation: Relation,
};

/// 单个名义类型（`class`/`struct`/`enum`/`interface`）的完整成员模型。
pub const NominalModel = struct {
    nominal: DefId,
    base_class: ?DefId = null,
    interfaces: []const IfaceInstance = &.{},
    declared: []const MemberSig = &.{},
    inherited: []const MemberSig = &.{},
    pairs: []const MemberPair = &.{},
    unimplemented: []const MemberSig = &.{},
    overload_conflicts: []const [2]DefId = &.{},
    inconsistent_signatures: []const MemberSig = &.{},
};

/// 计算成员的 `ThisMode`。
pub fn computeThisMode(entry: *const DefEntry) ThisMode {
    if (entry.flags.is_static) return .static_;
    if (entry.flags.is_const) return .const_;
    if (entry.flags.is_mut) return .mutable;
    return .immutable;
}

/// 为当前包内全部名义类型 eager 构建 `NominalModel` 并存入 `state.nominal_models`，
/// 同时执行值类型递归检测与 `extend` 成员遮蔽检测。
///
/// 指针内存约定：模型与诊断文本均分配在 `state.arena` 中，调用者不得单独释放。
pub fn buildPackageModels(
    db: *Database,
    state: *PackageState,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
) db_mod.PlatformError!void {
    const a = state.arena.allocator();

    // 1. 逐个名义类型构建模型（按需递归构建同包父类/接口模型，带三色防环）
    var building: std.AutoHashMapUnmanaged(u32, u8) = .empty;
    defer building.deinit(db.gpa);

    for (state.defs) |*entry| {
        if (!isNominalKind(entry.kind)) continue;
        _ = try buildOne(db, state, entry.id.idx, &building);
    }

    // 2. 值类型递归检测（`struct` 字段不可直接或间接包含自身）
    try checkValueTypeRecursion(db, a, state, diags);

    // 3. `extend` 成员不能遮蔽目标类型已声明的成员（非接口实现成员同名检查）
    try checkExtendShadows(db, a, state, diags);
}

/// 判定 `SymbolKind` 是否属于名义类型容器。
pub inline fn isNominalKind(kind: SymbolKind) bool {
    return kind == .class_ or kind == .struct_ or kind == .enum_ or kind == .interface_;
}

/// 递归构建单个同包名义类型的 `NominalModel`（`building` 映射：1=构建中，2=已完成）。
fn buildOne(
    db: *Database,
    state: *PackageState,
    def_idx: u32,
    building: *std.AutoHashMapUnmanaged(u32, u8),
) db_mod.PlatformError!?*const NominalModel {
    if (state.nominal_models.get(def_idx)) |cached| return cached;
    if (building.get(def_idx)) |st| {
        if (st == 1) return null; // 存在循环继承时截断
    }
    try building.put(db.gpa, def_idx, 1);

    const a = state.arena.allocator();
    const entry = state.getDef(def_idx) orelse return null;
    const nh = state.nominal_headers.get(def_idx);

    var base_class: ?DefId = null;
    var ifaces_buf: std.ArrayListUnmanaged(IfaceInstance) = .empty;
    var inherited_buf: std.ArrayListUnmanaged(MemberSig) = .empty;
    var inconsistent_buf: std.ArrayListUnmanaged(MemberSig) = .empty;

    // 1. 收集直接父类与实现接口的继承成员（按继承实参替换泛型形参）
    if (nh) |header| {
        for (header.supertypes) |st_ty| {
            const st_data = db.types.get(st_ty);
            if (st_data != .nominal) continue;
            const super_def = st_data.nominal.def;
            const super_args = st_data.nominal.args;
            const super_entry = lookupDef(db, state, super_def) orelse continue;

            const is_object = db.types.known.object_class != null and DefId.eql(super_def, db.types.known.object_class.?);
            if (super_entry.kind == .class_) {
                if (base_class == null) base_class = super_def;
                if (is_object) continue;
            } else if (super_entry.kind == .interface_) {
                try ifaces_buf.append(a, .{ .def = super_def, .args = super_args });
            } else {
                continue;
            }

            const super_model = try getOrBuildModel(db, state, super_def, building) orelse continue;
            const super_nh = if (super_def.pkg == state.pkg_id)
                state.nominal_headers.get(super_def.idx)
            else
                db.nominalHeaderOf(super_def) catch null;
            const super_tps: []const ids.TypeParamRef = if (super_nh) |snh| snh.type_params else &.{};
            const super_arg_slice = db.types.getList(super_args);

            const from_iface: ?IfaceInstance = if (super_entry.kind == .interface_)
                .{ .def = super_def, .args = super_args }
            else
                null;

            // 先并入父类的声明成员，再并入父类继承来的成员
            for (super_model.declared) |ms| {
                if (ms.declared_vis == .private) continue;
                try mergeInheritedSig(db, a, &inherited_buf, &inconsistent_buf, ms, super_tps, super_arg_slice, from_iface);
            }
            for (super_model.inherited) |ms| {
                if (ms.declared_vis == .private) continue;
                // 若该成员已在父类被具体实现，则不再重复继承未实现义务
                if (hasConcretePair(super_model.pairs, ms.def)) continue;
                try mergeInheritedSig(db, a, &inherited_buf, &inconsistent_buf, ms, super_tps, super_arg_slice, ms.from_iface orelse from_iface);
            }
        }
    }

    // 2. 收集本类型声明的成员
    var declared_buf: std.ArrayListUnmanaged(MemberSig) = .empty;
    for (entry.members) |m_def| {
        const m_entry = state.getDef(m_def.idx) orelse continue;
        if (m_entry.kind == .constructor or m_entry.kind == .primary_ctor or m_entry.kind == .finalizer) continue;
        const m_ty = try memberTypeOf(db, state, m_entry);
        const needs_impl = (entry.kind == .interface_ and !m_entry.flags.has_body) or m_entry.flags.is_abstract;
        try declared_buf.append(a, .{
            .def = m_def,
            .kind = m_entry.kind,
            .name = m_entry.name,
            .ty = m_ty,
            .this_mode = computeThisMode(m_entry),
            .declared_vis = m_entry.declared_vis,
            .from_iface = null,
            .conflicting = false,
            .needs_impl = needs_impl,
        });
    }

    // 3. 配对本类型声明成员与继承成员（配对键：名称 + 逐位形参类型 + this_mode，返回类型单独检查）
    var pairs_buf: std.ArrayListUnmanaged(MemberPair) = .empty;
    for (declared_buf.items) |d_sig| {
        const d_entry = state.getDef(d_sig.def.idx) orelse continue;
        for (inherited_buf.items) |i_sig| {
            if (d_sig.name != i_sig.name) continue;

            // 种类不同（字段/属性/方法同名）
            if (d_sig.kind != i_sig.kind) {
                try pairs_buf.append(a, .{ .derived = d_sig.def, .base = i_sig.def, .relation = .same_name_conflict });
                continue;
            }

            // 静态与实例同名冲突
            const d_static = d_sig.this_mode == .static_;
            const i_static = i_sig.this_mode == .static_;
            if (d_static != i_static) {
                try pairs_buf.append(a, .{ .derived = d_sig.def, .base = i_sig.def, .relation = .same_name_conflict });
                continue;
            }

            // 方法需匹配逐位形参类型（不含返回类型）；属性直接按名称配对
            if (d_sig.kind == .method and !sameMethodParams(db, d_sig.ty, i_sig.ty)) {
                continue;
            }

            const rel: Relation = if (d_static)
                .redefines
            else if (i_sig.from_iface != null or i_sig.needs_impl)
                (if (d_entry.flags.is_override) .overrides else .implements)
            else if (d_entry.flags.is_override)
                .overrides
            else
                .shadows;

            try pairs_buf.append(a, .{ .derived = d_sig.def, .base = i_sig.def, .relation = rel });
        }
    }

    // 4. 计算未实现成员列表
    var unimpl_buf: std.ArrayListUnmanaged(MemberSig) = .empty;
    for (inherited_buf.items) |i_sig| {
        if (!i_sig.needs_impl) continue;
        var implemented = false;
        for (pairs_buf.items) |pair| {
            if (!DefId.eql(pair.base, i_sig.def)) continue;
            if (pair.relation == .overrides or pair.relation == .implements or pair.relation == .redefines) {
                const d_entry = state.getDef(pair.derived.idx) orelse continue;
                if (!d_entry.flags.is_abstract) {
                    implemented = true;
                    break;
                }
            }
        }
        if (!implemented) {
            try unimpl_buf.append(a, i_sig);
        }
    }

    // 5. 计算声明期重载冲突（同类型内同名方法，参数类型列表相同）
    var conflicts_buf: std.ArrayListUnmanaged([2]DefId) = .empty;
    for (declared_buf.items, 0..) |a_sig, idx_a| {
        if (a_sig.kind != .method) continue;
        for (declared_buf.items[idx_a + 1 ..]) |b_sig| {
            if (b_sig.kind != .method or a_sig.name != b_sig.name) continue;
            if (sameMethodParams(db, a_sig.ty, b_sig.ty)) {
                try conflicts_buf.append(a, .{ a_sig.def, b_sig.def });
            }
        }
    }

    const model = try a.create(NominalModel);
    model.* = .{
        .nominal = entry.id,
        .base_class = base_class,
        .interfaces = try ifaces_buf.toOwnedSlice(a),
        .declared = try declared_buf.toOwnedSlice(a),
        .inherited = try inherited_buf.toOwnedSlice(a),
        .pairs = try pairs_buf.toOwnedSlice(a),
        .unimplemented = try unimpl_buf.toOwnedSlice(a),
        .overload_conflicts = try conflicts_buf.toOwnedSlice(a),
        .inconsistent_signatures = try inconsistent_buf.toOwnedSlice(a),
    };

    try state.nominal_models.put(a, def_idx, model);
    try building.put(db.gpa, def_idx, 2);
    return model;
}

/// 获取指定名义类型的 `NominalModel`（同包递归构建，跨包从 `Database` 查询）。
fn getOrBuildModel(
    db: *Database,
    state: *PackageState,
    def: DefId,
    building: *std.AutoHashMapUnmanaged(u32, u8),
) db_mod.PlatformError!?*const NominalModel {
    if (def.pkg == state.pkg_id) {
        return buildOne(db, state, def.idx, building);
    }
    const other_ps = db.packageState(def.pkg) catch return null;
    if (other_ps.nominal_models.get(def.idx)) |m| return m;
    // 预编译包没有提前构建 nominal_models 时，现场只读收集其声明成员视图
    const a = state.arena.allocator();
    const other_entry = other_ps.getDef(def.idx) orelse return null;
    var declared_buf: std.ArrayListUnmanaged(MemberSig) = .empty;
    for (other_entry.members) |m_def| {
        const me = other_ps.getDef(m_def.idx) orelse continue;
        if (me.kind == .constructor or me.kind == .primary_ctor or me.kind == .finalizer) continue;
        const m_ty = try memberTypeFromPackage(db, other_ps, me);
        const needs_impl = (other_entry.kind == .interface_ and !me.flags.has_body) or me.flags.is_abstract;
        try declared_buf.append(a, .{
            .def = m_def,
            .kind = me.kind,
            .name = me.name,
            .ty = m_ty,
            .this_mode = computeThisMode(me),
            .declared_vis = me.declared_vis,
            .needs_impl = needs_impl,
        });
    }
    const stub = try a.create(NominalModel);
    stub.* = .{
        .nominal = def,
        .declared = try declared_buf.toOwnedSlice(a),
    };
    return stub;
}

/// 查找 `DefEntry`（优先同包，跨包走 `Database.getDef`）。
fn lookupDef(db: *Database, state: *const PackageState, def: DefId) ?*const DefEntry {
    if (def.pkg == state.pkg_id) return state.getDef(def.idx);
    return db.getDef(def) catch null;
}

/// 合并一条继承成员签名到 `inherited_buf`，检测多路径继承的签名冲突。
fn mergeInheritedSig(
    db: *Database,
    a: std.mem.Allocator,
    inherited_buf: *std.ArrayListUnmanaged(MemberSig),
    inconsistent_buf: *std.ArrayListUnmanaged(MemberSig),
    raw: MemberSig,
    super_tps: []const ids.TypeParamRef,
    super_args: []const TypeId,
    from_iface: ?IfaceInstance,
) db_mod.PlatformError!void {
    const subst_ty = if (super_tps.len > 0 and super_args.len > 0)
        try subtype_mod.substituteNominalParams(db, raw.ty, super_tps, super_args)
    else
        raw.ty;
    var sig = raw;
    sig.ty = subst_ty;
    sig.from_iface = from_iface;

    for (inherited_buf.items) |*existing| {
        if (existing.name != sig.name) continue;
        if (DefId.eql(existing.def, sig.def)) return;
        if (existing.kind == sig.kind and existing.this_mode == sig.this_mode) {
            if (existing.kind == .method and sameMethodParams(db, existing.ty, sig.ty)) {
                if (existing.ty != sig.ty) {
                    existing.conflicting = true;
                    sig.conflicting = true;
                    try inconsistent_buf.append(a, sig);
                }
                return;
            }
            if (existing.kind == .prop and existing.ty != sig.ty) {
                existing.conflicting = true;
                sig.conflicting = true;
                try inconsistent_buf.append(a, sig);
                return;
            }
        }
    }
    try inherited_buf.append(a, sig);
}

/// 判定 `pairs` 中是否已对 `base_def` 提供具体实现。
fn hasConcretePair(pairs: []const MemberPair, base_def: DefId) bool {
    for (pairs) |p| {
        if (DefId.eql(p.base, base_def) and (p.relation == .overrides or p.relation == .implements or p.relation == .redefines)) {
            return true;
        }
    }
    return false;
}

/// 取得当前包内成员的类型（方法为函数类型，属性为属性类型，字段为显式类型或 `err_ty`）。
fn memberTypeOf(db: *Database, state: *const PackageState, entry: *const DefEntry) db_mod.PlatformError!TypeId {
    return memberTypeFromPackage(db, state, entry);
}

/// 从指定 `PackageState` 取得成员类型。
fn memberTypeFromPackage(db: *Database, ps: *const PackageState, entry: *const DefEntry) db_mod.PlatformError!TypeId {
    switch (entry.kind) {
        .method => {
            const ch = ps.callable_headers.get(entry.id.idx) orelse return TypeInterner.err_ty;
            var param_tys: std.ArrayListUnmanaged(TypeId) = .empty;
            defer param_tys.deinit(db.gpa);
            for (ch.params) |p| try param_tys.append(db.gpa, p.ty);
            const params_list = try db.types.internList(param_tys.items);
            const ret_ty = ch.explicit_ret orelse TypeInterner.unit_ty;
            return try db.types.intern(.{ .func = .{ .params = params_list, .ret = ret_ty } });
        },
        .prop => return ps.prop_types.get(entry.id.idx) orelse TypeInterner.err_ty,
        .field => return ps.explicit_var_types.get(entry.id.idx) orelse TypeInterner.err_ty,
        else => return TypeInterner.err_ty,
    }
}

/// 判定两个函数类型的逐位形参类型是否一致（忽略返回类型；任一方为 `err_ty` 时返回 `false` 避免误配对）。
pub fn sameMethodParams(db: *Database, a_ty: TypeId, b_ty: TypeId) bool {
    if (a_ty == TypeInterner.err_ty or b_ty == TypeInterner.err_ty) return false;
    const da = db.types.get(a_ty);
    const db_data = db.types.get(b_ty);
    if (da != .func or db_data != .func) return false;
    const pa = db.types.getList(da.func.params);
    const pb = db.types.getList(db_data.func.params);
    if (pa.len != pb.len) return false;
    for (pa, pb) |ta, tb| {
        if (ta == TypeInterner.err_ty or tb == TypeInterner.err_ty) return false;
        if (ta != tb) return false;
    }
    return true;
}

/// 检测值类型（`struct`）字段直接或间接包含自身导致的无限大小递归。
fn checkValueTypeRecursion(
    db: *Database,
    a: std.mem.Allocator,
    state: *const PackageState,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
) db_mod.PlatformError!void {
    for (state.defs) |*entry| {
        if (entry.kind != .struct_) continue;
        const origin = entry.origin orelse continue;

        var visited: std.AutoHashMapUnmanaged(DefId, void) = .empty;
        defer visited.deinit(db.gpa);
        var stack: std.ArrayListUnmanaged(DefId) = .empty;
        defer stack.deinit(db.gpa);

        try pushStructFieldTypes(db, state, entry, &stack);
        var recursive = false;
        while (stack.items.len > 0) {
            const cur = stack.pop().?;
            if (DefId.eql(cur, entry.id)) {
                recursive = true;
                break;
            }
            if (visited.contains(cur)) continue;
            try visited.put(db.gpa, cur, {});
            const cur_entry = lookupDef(db, state, cur) orelse continue;
            if (cur_entry.kind != .struct_) continue;
            if (cur.pkg == state.pkg_id) {
                try pushStructFieldTypes(db, state, cur_entry, &stack);
            }
        }
        if (recursive) {
            const fid = origin.fileId();
            const lowered = try db.lower(fid);
            const item_idx = origin.itemId().index();
            const range = if (item_idx < lowered.hir_file.items.len) lowered.hir_file.items[item_idx].range() else common.TextRange{ .start = 0, .end = 0 };
            try emitter.emit(diags, a, fid, range, .typeck, .sema_value_type_recursive);
        }
    }
}

/// 将 `struct` 实例字段引用的名义类型压入遍历列表。
fn pushStructFieldTypes(
    db: *Database,
    state: *const PackageState,
    struct_entry: *const DefEntry,
    stack: *std.ArrayListUnmanaged(DefId),
) db_mod.PlatformError!void {
    for (struct_entry.members) |m_def| {
        const m_entry = state.getDef(m_def.idx) orelse continue;
        if (m_entry.kind != .field or m_entry.flags.is_static) continue;
        const ty = state.explicit_var_types.get(m_def.idx) orelse continue;
        try collectValueTypeDeps(db, ty, stack);
    }
}

/// 递归提取值类型字段（含元组与 `VArray`）中按值嵌入的名义类型。
fn collectValueTypeDeps(db: *Database, ty: TypeId, stack: *std.ArrayListUnmanaged(DefId)) db_mod.PlatformError!void {
    switch (db.types.get(ty)) {
        .nominal => |n| try stack.append(db.gpa, n.def),
        .tuple => |tl| {
            for (db.types.getList(tl)) |el| try collectValueTypeDeps(db, el, stack);
        },
        .varray => |va| try collectValueTypeDeps(db, va.elem, stack),
        else => {},
    }
}

/// 检查本包 `extend` 声明中的非接口成员是否遮蔽被扩展名义类型已有的同名同形参成员。
fn checkExtendShadows(
    db: *Database,
    a: std.mem.Allocator,
    state: *const PackageState,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
) db_mod.PlatformError!void {
    for (state.extends) |ext| {
        const target_def = switch (ext.target_kind) {
            .nominal => |d| d,
            else => continue,
        };
        const target_model = if (target_def.pkg == state.pkg_id)
            state.nominal_models.get(target_def.idx) orelse continue
        else blk: {
            const tps = db.packageState(target_def.pkg) catch continue;
            break :blk tps.nominal_models.get(target_def.idx) orelse continue;
        };
        const ext_entry = state.getDef(ext.def.idx) orelse continue;
        for (ext_entry.members) |m_def| {
            // 实现接口的成员不按遮蔽报错
            if (state.findImplementingInterface(ext.def, m_def) != null) continue;
            const m_entry = state.getDef(m_def.idx) orelse continue;
            if (m_entry.kind != .method and m_entry.kind != .prop) continue;
            const m_ty = try memberTypeOf(db, state, m_entry);

            for (target_model.declared) |orig| {
                if (orig.name != m_entry.name) continue;
                const shadowed = (m_entry.kind != orig.kind) or
                    (m_entry.kind == .prop) or
                    (m_entry.kind == .method and sameMethodParams(db, m_ty, orig.ty));
                if (!shadowed) continue;

                const origin = m_entry.origin orelse break;
                const fid = origin.fileId();
                const lowered = try db.lower(fid);
                const range = memberOriginRange(lowered, origin);
                try emitter.emit(diags, a, fid, range, .typeck, .sema_extend_member_shadow);
                break;
            }
        }
    }
}

/// 根据 `DefOrigin` 获取成员在当前 `LoweredFile` 中的字节区间。
pub fn memberOriginRange(lowered: *const @import("frontend").LoweredFile, origin: pkg_state_mod.DefOrigin) common.TextRange {
    const item_idx = origin.itemId().index();
    if (item_idx >= lowered.hir_file.items.len) return .{ .start = 0, .end = 0 };
    const top = &lowered.hir_file.items[item_idx];
    return switch (origin) {
        .member => |m| blk: {
            const members: []const common.HirItem = switch (top.*) {
                .class => |c| c.members,
                .struct_ => |s| s.members,
                .interface => |i| i.members,
                .enum_ => |e| e.members,
                .extend_ => |ex| ex.members,
                else => &.{},
            };
            break :blk if (m.member_idx < members.len) members[m.member_idx].range() else top.range();
        },
        else => top.range(),
    };
}
