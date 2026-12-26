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
    try checkExtendShadowAgainstInterfaces(db, a, state, diags);
    try checkExtendShadowAcrossExtends(db, a, state, diags);
    try checkExtendMemberOverloads(db, a, state, diags);

    // 3a. 检查构造器之间重载签名冲突
    try checkConstructorOverloads(db, a, state, diags);

    // 4. 同目标重复实现同一接口（含单个 extend 重复声明与目标类型已有接口实现）
    try checkDuplicateExtendInterfaces(db, a, state, diags);
    try checkExtendInterfaceDefaultConflicts(db, a, state, diags);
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
                try mergeInheritedSig(db, state, a, &inherited_buf, &inconsistent_buf, ms, super_tps, super_arg_slice, from_iface);
            }
            for (super_model.inherited) |ms| {
                if (ms.declared_vis == .private) continue;
                // 若该成员已在父类被具体实现，则不再重复继承未实现义务
                if (hasConcretePair(super_model.pairs, ms.def)) continue;
                try mergeInheritedSig(db, state, a, &inherited_buf, &inconsistent_buf, ms, super_tps, super_arg_slice, ms.from_iface orelse from_iface);
            }
            // 父类/父接口的 `extend` 具体成员同样构成继承的具体实现（含约束上界与泛型实参匹配）。
            if (entry.origin) |orig| {
                const ext_file = orig.fileId();
                for (state.extends) |ext| {
                    if (ext.target_kind != .nominal) continue;
                    const matched = (try subtype_mod.matchExtendTarget(db, a, ext_file, st_ty, ext)) orelse continue;
                    defer a.free(matched);
                    const ext_entry = state.getDef(ext.def.idx) orelse continue;
                    for (ext_entry.members) |em_def| {
                        const em = state.getDef(em_def.idx) orelse continue;
                        if (em.kind == .constructor or em.kind == .primary_ctor or em.kind == .finalizer) continue;
                        if (em.flags.is_abstract or !em.flags.has_body) continue;
                        var em_ty = memberTypeFromPackage(db, state, em) catch continue;
                        if (ext.type_params.len > 0 and matched.len == ext.type_params.len) {
                            em_ty = subtype_mod.substituteNominalParams(db, em_ty, ext.type_params, matched) catch em_ty;
                        }
                        try mergeInheritedSig(db, state, a, &inherited_buf, &inconsistent_buf, .{
                            .def = em_def,
                            .kind = em.kind,
                            .name = em.name,
                            .ty = em_ty,
                            .this_mode = computeThisMode(em),
                            .declared_vis = em.declared_vis,
                            .from_iface = null,
                            .conflicting = false,
                            .needs_impl = false,
                        }, &.{}, &.{}, null);
                    }
                }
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

    // 若当前类型显式声明的成员返回类型可统一冲突的父接口签名，则不存在不一致。
    if (inconsistent_buf.items.len > 0) {
        var kept: usize = 0;
        for (inconsistent_buf.items) |sig| {
            if (declaredUnifiesConflict(db, state, declared_buf.items, sig)) continue;
            inconsistent_buf.items[kept] = sig;
            kept += 1;
        }
        inconsistent_buf.shrinkRetainingCapacity(kept);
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
            if (d_sig.kind == .method and !sameMethodParamsAlpha(db, d_sig.ty, i_sig.ty)) {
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
            // 其他父类型已提供同名同签名的具体实现时，同样满足抽象成员义务。
            for (inherited_buf.items) |other| {
                if (DefId.eql(other.def, i_sig.def)) continue;
                if (other.kind != i_sig.kind or other.name != i_sig.name or other.needs_impl) continue;
                if ((other.this_mode == .static_) != (i_sig.this_mode == .static_)) continue;
                if (other.kind == .method) {
                    if (!sameMethodParamsAlpha(db, other.ty, i_sig.ty)) continue;
                    const od = db.types.get(other.ty);
                    const idata = db.types.get(i_sig.ty);
                    if (od == .func and idata == .func and
                        (od.func.ret == TypeInterner.err_ty or idata.func.ret == TypeInterner.err_ty or
                            typeSubtypeSimple(db, state, od.func.ret, idata.func.ret)))
                    {
                        implemented = true;
                        break;
                    }
                } else if (other.ty == i_sig.ty) {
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
            if (sameMethodParamsAlpha(db, a_sig.ty, b_sig.ty) or
                ((a_sig.this_mode == .static_) != (b_sig.this_mode == .static_)))
            {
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
    const other_ps = db.packageState(def.pkg) catch |err| switch (err) {
        error.FileCompacted => return err,
        else => return null,
    };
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
    state: *const PackageState,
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
        if (existing.kind == sig.kind and
            (existing.this_mode == .static_) != (sig.this_mode == .static_))
        {
            existing.conflicting = true;
            sig.conflicting = true;
            try inconsistent_buf.append(a, sig);
            return;
        }
        if (existing.kind == sig.kind and existing.this_mode == sig.this_mode) {
            if (existing.kind == .method and sameMethodParams(db, existing.ty, sig.ty)) {
                if (existing.ty != sig.ty and !methodReturnUncertain(db, existing.ty, sig.ty)) {
                    if (!methodReturnsCompatible(db, state, existing.ty, sig.ty)) {
                        existing.conflicting = true;
                        sig.conflicting = true;
                        try inconsistent_buf.append(a, sig);
                    }
                }
                // 多个父接口提供同名同签名成员时保留全部基成员，供约束与返回类型逐对比对。
                continue;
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

/// 判定两个方法类型的返回类型是否协变兼容（任一方为另一方子类型或 `Nothing`）。
fn methodReturnsCompatible(db: *Database, state: *const PackageState, a_ty: TypeId, b_ty: TypeId) bool {
    const a_data = db.types.get(a_ty);
    const b_data = db.types.get(b_ty);
    if (a_data != .func or b_data != .func) return false;
    return typeSubtypeSimple(db, state, a_data.func.ret, b_data.func.ret) or
        typeSubtypeSimple(db, state, b_data.func.ret, a_data.func.ret);
}

/// 判定当前类型是否声明了同名同参数且返回类型可统一冲突签名的成员。
fn declaredUnifiesConflict(db: *Database, state: *const PackageState, declared: []const MemberSig, conflict: MemberSig) bool {
    const c_data = db.types.get(conflict.ty);
    for (declared) |d| {
        if (d.kind != conflict.kind or d.name != conflict.name) continue;
        if ((d.this_mode == .static_) != (conflict.this_mode == .static_)) continue;
        if (conflict.kind == .method) {
            if (!sameMethodParamsAlpha(db, d.ty, conflict.ty)) continue;
            const d_data = db.types.get(d.ty);
            if (d_data != .func or c_data != .func) continue;
            if (d_data.func.ret == TypeInterner.err_ty or c_data.func.ret == TypeInterner.err_ty) return true;
            if (typeSubtypeSimple(db, state, d_data.func.ret, c_data.func.ret)) return true;
        } else if (d.ty == conflict.ty) {
            return true;
        }
    }
    return false;
}

/// 判定 `sub` 是否为 `sup` 的子类型（仅按名义继承链做结构判定，供模型构建阶段使用）。
fn typeSubtypeSimple(db: *Database, state: *const PackageState, sub: TypeId, sup: TypeId) bool {
    if (sub == sup) return true;
    if (sub == TypeInterner.err_ty or sup == TypeInterner.err_ty) return true;
    if (sub == TypeInterner.nothing_ty) return true;
    const sub_data = db.types.get(sub);
    const sup_data = db.types.get(sup);
    if (sub_data == .quest or sup_data == .quest) return true;
    const sup_def: DefId = switch (sup_data) {
        .nominal => |n| n.def,
        else => return false,
    };
    if (db.types.known.any_iface) |any_def| {
        if (DefId.eql(sup_def, any_def)) return true;
    }
    const start_def: DefId = switch (sub_data) {
        .nominal => |n| n.def,
        else => return false,
    };
    if (DefId.eql(start_def, sup_def)) return true;

    var visited: [32]DefId = undefined;
    var visited_len: usize = 0;
    var stack: [32]DefId = undefined;
    var stack_len: usize = 1;
    stack[0] = start_def;
    while (stack_len > 0) {
        stack_len -= 1;
        const cur = stack[stack_len];
        if (DefId.eql(cur, sup_def)) return true;
        var seen = false;
        for (visited[0..visited_len]) |v| {
            if (DefId.eql(v, cur)) {
                seen = true;
                break;
            }
        }
        if (seen) continue;
        if (visited_len < visited.len) {
            visited[visited_len] = cur;
            visited_len += 1;
        }
        const nh = if (cur.pkg == state.pkg_id)
            state.nominal_headers.get(cur.idx)
        else
            db.nominalHeaderOf(cur) catch null;
        if (nh) |h| {
            for (h.supertypes) |st| {
                if (db.types.get(st) == .nominal and stack_len < stack.len) {
                    stack[stack_len] = db.types.get(st).nominal.def;
                    stack_len += 1;
                }
            }
        }
    }
    return false;
}

/// 判定两个方法类型是否因省略返回类型而无法比较返回类型差异。
fn methodReturnUncertain(db: *Database, a_ty: TypeId, b_ty: TypeId) bool {
    const a_data = db.types.get(a_ty);
    const b_data = db.types.get(b_ty);
    if (a_data != .func or b_data != .func) return false;
    return a_data.func.ret == TypeInterner.err_ty or b_data.func.ret == TypeInterner.err_ty;
}

/// 从指定 `PackageState` 取得成员类型。
pub fn memberTypeFromPackage(db: *Database, ps: *const PackageState, entry: *const DefEntry) db_mod.PlatformError!TypeId {
    switch (entry.kind) {
        .method => {
            const ch = ps.callable_headers.get(entry.id.idx) orelse return TypeInterner.err_ty;
            var param_tys: std.ArrayListUnmanaged(TypeId) = .empty;
            defer param_tys.deinit(db.gpa);
            for (ch.params) |p| try param_tys.append(db.gpa, p.ty);
            const params_list = try db.types.internList(param_tys.items);
            const ret_ty = ch.explicit_ret orelse TypeInterner.err_ty;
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

/// 判定两个函数类型的形参列表是否 α 等价（忽略泛型形参的具体归属声明）。
pub fn sameMethodParamsAlpha(db: *Database, a_ty: TypeId, b_ty: TypeId) bool {
    if (a_ty == TypeInterner.err_ty or b_ty == TypeInterner.err_ty) return false;
    const da = db.types.get(a_ty);
    const db_data = db.types.get(b_ty);
    if (da != .func or db_data != .func) return false;
    const pa = db.types.getList(da.func.params);
    const pb = db.types.getList(db_data.func.params);
    if (pa.len != pb.len) return false;
    for (pa, pb) |ta, tb| {
        if (!typeAlphaEqual(db, ta, tb, 0)) return false;
    }
    return true;
}

/// 判定两个可调用声明头部的形参类型列表是否 α 等价。
pub fn callableParamsAlphaEqual(db: *Database, a: []const pkg_state_mod.CallableParamSig, b: []const pkg_state_mod.CallableParamSig) bool {
    if (a.len != b.len) return false;
    for (a, b) |pa, pb| {
        if (!typeAlphaEqual(db, pa.ty, pb.ty, 0)) return false;
    }
    return true;
}

/// 递归判定两个类型在忽略类型形参所属声明时是否一致。
fn typeAlphaEqual(db: *Database, a: TypeId, b: TypeId, depth: u8) bool {
    if (a == b) return true;
    if (depth > 8 or a == TypeInterner.err_ty or b == TypeInterner.err_ty) return false;
    const da = db.types.get(a);
    const db_data = db.types.get(b);
    if (da == .type_param and db_data == .type_param) {
        if (da.type_param.index != db_data.type_param.index) return false;
        return typeParamOwnerCategory(db, da.type_param) == typeParamOwnerCategory(db, db_data.type_param);
    }
    if (@backingInt(std.meta.activeTag(da)) != @backingInt(std.meta.activeTag(db_data))) return false;
    return switch (da) {
        .nominal => |na| db_data == .nominal and DefId.eql(na.def, db_data.nominal.def) and typeListsAlphaEqual(db, na.args, db_data.nominal.args, depth + 1),
        .tuple => |ta| db_data == .tuple and typeListsAlphaEqual(db, ta, db_data.tuple, depth + 1),
        .func => |fa| blk: {
            if (db_data != .func) break :blk false;
            const fb = db_data.func;
            if (fa.is_cfunc != fb.is_cfunc) break :blk false;
            if (!typeListsAlphaEqual(db, fa.params, fb.params, depth + 1)) break :blk false;
            break :blk typeAlphaEqual(db, fa.ret, fb.ret, depth + 1);
        },
        .varray => |va| db_data == .varray and va.len == db_data.varray.len and typeAlphaEqual(db, va.elem, db_data.varray.elem, depth + 1),
        .cpointer => |p| db_data == .cpointer and typeAlphaEqual(db, p, db_data.cpointer, depth + 1),
        .raw_array => |p| db_data == .raw_array and typeAlphaEqual(db, p, db_data.raw_array, depth + 1),
        .class_this => |d| db_data == .class_this and DefId.eql(d, db_data.class_this),
        .prim => |p| db_data == .prim and p == db_data.prim,
        .ideal_int, .ideal_float, .quest, .err => a == b,
        else => false,
    };
}

/// 返回类型形参所属声明的类别编号（名义类型/可调用/局部），用于 α 等价时区分外层类型形参与成员自有形参。
fn typeParamOwnerCategory(db: *Database, tp: ids.TypeParamRef) u8 {
    return switch (tp.owner) {
        .def => |d| blk: {
            const entry = db.getDef(d) catch break :blk 0;
            break :blk if (isNominalKind(entry.kind)) 1 else 2;
        },
        .local => 3,
    };
}

/// 判定两个类型列表逐位 α 等价。
fn typeListsAlphaEqual(db: *Database, a_id: TypeListId, b_id: TypeListId, depth: u8) bool {
    if (a_id == b_id) return true;
    const la = db.types.getList(a_id);
    const lb = db.types.getList(b_id);
    if (la.len != lb.len) return false;
    for (la, lb) |ta, tb| {
        if (!typeAlphaEqual(db, ta, tb, depth)) return false;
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

/// 判定两个已内化类型是否可统一（类型形参可匹配任意类型；用于泛型 extend 与具体声明的重复判定）。
fn typesUnifiable(db: *Database, a: TypeId, b: TypeId, depth: u8) bool {
    if (depth > 8) return false;
    if (a == b) return true;
    const da = db.types.get(a);
    const db_data = db.types.get(b);
    if (da == .err or db_data == .err) return true;
    if (da == .type_param or db_data == .type_param) return true;
    switch (da) {
        .nominal => |na| switch (db_data) {
            .nominal => |nb| {
                if (!DefId.eql(na.def, nb.def)) return false;
                const la = db.types.getList(na.args);
                const lb = db.types.getList(nb.args);
                if (la.len != lb.len) return false;
                for (la, lb) |xa, xb| {
                    if (!typesUnifiable(db, xa, xb, depth + 1)) return false;
                }
                return true;
            },
            else => return false,
        },
        .prim => |pa| switch (db_data) {
            .prim => |pb| return pa == pb,
            else => return false,
        },
        else => return false,
    }
}

/// 检查本包 `extend` 声明中的重复接口实现：单个 extend 内重复、同目标多个 extend 重复、与目标类型已有接口重复。
fn checkDuplicateExtendInterfaces(
    db: *Database,
    a: std.mem.Allocator,
    state: *const PackageState,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
) db_mod.PlatformError!void {
    const Key = struct { target: TypeId, iface: TypeId };
    var seen: std.AutoHashMapUnmanaged(Key, void) = .empty;
    defer seen.deinit(db.gpa);

    for (state.extends) |ext| {
        if (ext.implemented_interfaces.len == 0) continue;
        const ext_entry = state.getDef(ext.def.idx) orelse continue;
        const origin = ext_entry.origin orelse continue;
        const fid = origin.fileId();
        const lowered = try db.lower(fid);
        const range = memberOriginRange(lowered, origin);

        const target_supertypes: []const TypeId = blk: {
            switch (ext.target_kind) {
                .nominal => |target_def| {
                    const ps = if (target_def.pkg == state.pkg_id) state else db.packageState(target_def.pkg) catch break :blk &.{};
                    const nh = ps.nominal_headers.get(target_def.idx) orelse break :blk &.{};
                    break :blk nh.supertypes;
                },
                else => break :blk &.{},
            }
        };
        const target_tps: []const ids.TypeParamRef = blk: {
            switch (ext.target_kind) {
                .nominal => |target_def| {
                    const ps = if (target_def.pkg == state.pkg_id) state else db.packageState(target_def.pkg) catch break :blk &.{};
                    const nh = ps.nominal_headers.get(target_def.idx) orelse break :blk &.{};
                    break :blk nh.type_params;
                },
                else => break :blk &.{},
            }
        };
        const target_args: []const TypeId = switch (db.types.get(ext.target_ty)) {
            .nominal => |n| db.types.getList(n.args),
            else => &.{},
        };

        var local_seen: std.AutoHashMapUnmanaged(TypeId, void) = .empty;
        defer local_seen.deinit(db.gpa);
        for (ext.implemented_interfaces) |iface_ty| {
            const iface_data = db.types.get(iface_ty);
            if (iface_data != .nominal) continue;
            var duplicate = local_seen.contains(iface_ty);
            if (!duplicate) {
                try local_seen.put(db.gpa, iface_ty, {});
                if ((try seen.getOrPut(db.gpa, .{ .target = ext.target_ty, .iface = iface_ty })).found_existing) {
                    duplicate = true;
                }
            }
            if (!duplicate) {
                for (target_supertypes) |st_ty| {
                    const inst_st = if (target_tps.len > 0 and target_args.len == target_tps.len)
                        subtype_mod.substituteNominalParams(db, st_ty, target_tps, target_args) catch st_ty
                    else
                        st_ty;
                    if (inst_st == iface_ty) {
                        duplicate = true;
                        break;
                    }
                    if (typesUnifiable(db, inst_st, iface_ty, 0)) {
                        duplicate = true;
                        break;
                    }
                }
            }
            // 同一被扩展名义类型上的另一个 extend 已实现相同（或可统一为相同的）接口实例。
            if (!duplicate) {
                for (state.extends) |other| {
                    if (other.def.idx == ext.def.idx) continue;
                    if (other.target_kind != .nominal or ext.target_kind != .nominal) continue;
                    if (!DefId.eql(other.target_kind.nominal, ext.target_kind.nominal)) continue;
                    const other_args: []const TypeId = switch (db.types.get(other.target_ty)) {
                        .nominal => |n| db.types.getList(n.args),
                        else => &.{},
                    };
                    if (other_args.len != target_args.len) continue;
                    var target_match = true;
                    for (other_args, target_args) |oa, ta| {
                        if (!typesUnifiable(db, oa, ta, 0)) {
                            target_match = false;
                            break;
                        }
                    }
                    if (!target_match) continue;
                    for (other.implemented_interfaces) |other_iface| {
                        if (typesUnifiable(db, other_iface, iface_ty, 0)) {
                            duplicate = true;
                            break;
                        }
                    }
                    if (duplicate) break;
                }
            }
            if (duplicate) {
                try emitter.emit(diags, a, fid, range, .typeck, .sema_extend_duplicate_interface);
            }
        }
    }
}

/// 比较两个构造器的形参类型序列是否相同（忽略返回、名称与默认值）。
fn sameConstructorParams(db: *Database, a_def: DefId, b_def: DefId) bool {
    const sa = db.callableHeaderSig(.{ .def = a_def }) catch return false;
    const sb = db.callableHeaderSig(.{ .def = b_def }) catch return false;
    if (sa.params.len != sb.params.len) return false;
    for (sa.params, sb.params) |pa, pb| {
        if (pa.ty != pb.ty) return false;
    }
    return true;
}

/// 检查同一类型内构造器与主构造器之间的参数签名冲突。
fn checkConstructorOverloads(
    db: *Database,
    a: std.mem.Allocator,
    state: *const PackageState,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
) db_mod.PlatformError!void {
    for (state.defs) |entry| {
        if (!isNominalKind(entry.kind)) continue;
        var ctors: std.ArrayListUnmanaged(DefId) = .empty;
        defer ctors.deinit(db.gpa);
        for (entry.members) |m_def| {
            const me = state.getDef(m_def.idx) orelse continue;
            if (me.kind == .constructor or me.kind == .primary_ctor) {
                if (me.flags.is_static) continue;
                try ctors.append(db.gpa, m_def);
            }
        }
        for (ctors.items, 0..) |da, i| {
            for (ctors.items[i + 1 ..]) |db_def| {
                if (!sameConstructorParams(db, da, db_def)) continue;
                const de = state.getDef(db_def.idx) orelse continue;
                const orig = de.origin orelse continue;
                const fid = orig.fileId();
                const lowered = try db.lower(fid);
                const range = memberOriginRange(lowered, orig);
                try emitter.emit(diags, a, fid, range, .typeck, .sema_overload_conflict);
            }
        }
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
        const target_ps: *const PackageState = if (target_def.pkg == state.pkg_id) state else db.packageState(target_def.pkg) catch |err| switch (err) {
            error.FileCompacted => return err,
            else => continue,
        };
        const target_model = target_ps.nominal_models.get(target_def.idx);
        const target_tps: []const ids.TypeParamRef = if (target_ps.nominal_headers.get(target_def.idx)) |nh| nh.type_params else &.{};
        const target_args: []const TypeId = switch (db.types.get(ext.target_ty)) {
            .nominal => |n| db.types.getList(n.args),
            else => &.{},
        };
        const ext_entry = state.getDef(ext.def.idx) orelse continue;
        for (ext_entry.members) |m_def| {
            const m_entry = state.getDef(m_def.idx) orelse continue;
            if (m_entry.kind != .method and m_entry.kind != .prop) continue;
            const m_ty = try memberTypeOf(db, state, m_entry);

            var shadowed = false;
            if (target_model) |tm| {
                for (tm.declared) |orig| {
                    if (orig.name != m_entry.name or orig.declared_vis == .private) continue;
                    const orig_ty = if (target_tps.len > 0 and target_args.len == target_tps.len)
                        subtype_mod.substituteNominalParams(db, orig.ty, target_tps, target_args) catch orig.ty
                    else
                        orig.ty;
                    const static_mismatch = (orig.this_mode == .static_) != m_entry.flags.is_static;
                    const matched = static_mismatch or (m_entry.kind != orig.kind) or
                        (m_entry.kind == .prop) or
                        (m_entry.kind == .method and sameMethodParamsAlpha(db, m_ty, orig_ty));
                    if (matched) {
                        shadowed = true;
                        break;
                    }
                }
                if (!shadowed) {
                    for (tm.inherited) |orig| {
                        if (orig.name != m_entry.name or orig.declared_vis == .private) continue;
                        const orig_ty = if (target_tps.len > 0 and target_args.len == target_tps.len)
                            subtype_mod.substituteNominalParams(db, orig.ty, target_tps, target_args) catch orig.ty
                        else
                            orig.ty;
                        const static_mismatch = (orig.this_mode == .static_) != m_entry.flags.is_static;
                        const matched = static_mismatch or (m_entry.kind != orig.kind) or
                            (m_entry.kind == .prop) or
                            (m_entry.kind == .method and sameMethodParamsAlpha(db, m_ty, orig_ty));
                        if (matched) {
                            shadowed = true;
                            break;
                        }
                    }
                }
            } else if (target_ps.getDef(target_def.idx)) |target_entry| {
                for (target_entry.members) |orig_def| {
                    const orig_entry = target_ps.getDef(orig_def.idx) orelse continue;
                    if (orig_entry.name != m_entry.name or orig_entry.declared_vis == .private) continue;
                    if (orig_entry.kind != .method and orig_entry.kind != .prop) continue;
                    const orig_ty = memberTypeFromPackage(db, target_ps, orig_entry) catch continue;
                    const orig_ty_sub = if (target_tps.len > 0 and target_args.len == target_tps.len)
                        subtype_mod.substituteNominalParams(db, orig_ty, target_tps, target_args) catch orig_ty
                    else
                        orig_ty;
                    const static_mismatch = orig_entry.flags.is_static != m_entry.flags.is_static;
                    const matched = static_mismatch or (m_entry.kind != orig_entry.kind) or
                        (m_entry.kind == .prop) or
                        (m_entry.kind == .method and sameMethodParamsAlpha(db, m_ty, orig_ty_sub));
                    if (matched) {
                        shadowed = true;
                        break;
                    }
                }
            }
            if (!shadowed) continue;
            const origin = m_entry.origin orelse continue;
            const fid = origin.fileId();
            const lowered = try db.lower(fid);
            const range = memberOriginRange(lowered, origin);
            try emitter.emit(diags, a, fid, range, .typeck, .sema_extend_member_shadow);
        }
    }
}

/// 检查 `extend` 成员是否遮蔽被扩展类型通过接口默认实现已获得的同名成员，以及同一目标其他 `extend`
/// 通过接口默认实现获得的成员。
fn checkExtendShadowAgainstInterfaces(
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
        const ext_entry = state.getDef(ext.def.idx) orelse continue;
        const target_ps = if (target_def.pkg == state.pkg_id) state else db.packageState(target_def.pkg) catch |err| switch (err) {
            error.FileCompacted => return err,
            else => null,
        };
        for (ext_entry.members) |m_def| {
            const m_entry = state.getDef(m_def.idx) orelse continue;
            if (m_entry.kind != .method and m_entry.kind != .prop) continue;
            const m_ty = memberTypeOf(db, state, m_entry) catch continue;
            var shadowed = false;
            if (target_ps != null) {
                if (db.nominalHeaderOf(target_def)) |hdr| {
                    for (hdr.supertypes) |st_ty| {
                        const st_data = db.types.get(st_ty);
                        if (st_data != .nominal) continue;
                        const ips = if (st_data.nominal.def.pkg == state.pkg_id) state else db.packageState(st_data.nominal.def.pkg) catch |err| switch (err) {
                            error.FileCompacted => return err,
                            else => continue,
                        };
                        const ientry = ips.getDef(st_data.nominal.def.idx) orelse continue;
                        if (ientry.kind != .interface_) continue;
                        for (ientry.members) |im_def| {
                            const im = ips.getDef(im_def.idx) orelse continue;
                            if (im.kind != m_entry.kind or im.flags.is_static != m_entry.flags.is_static or im.name != m_entry.name) continue;
                            if (im.flags.is_abstract or !im.flags.has_body) continue;
                            const im_ty = memberTypeFromPackage(db, ips, im) catch continue;
                            const same = if (m_entry.kind == .method) sameMethodParamsAlpha(db, m_ty, im_ty) else m_ty == im_ty;
                            if (same) {
                                shadowed = true;
                                break;
                            }
                        }
                        if (shadowed) break;
                    }
                } else |_| {}
            }
            if (!shadowed) {
                for (state.extends) |other| {
                    if (other.def.idx == ext.def.idx or other.target_ty != ext.target_ty) continue;
                    for (other.implemented_interfaces) |iface_ty| {
                        const d = db.types.get(iface_ty);
                        if (d != .nominal) continue;
                        const ips = if (d.nominal.def.pkg == state.pkg_id) state else db.packageState(d.nominal.def.pkg) catch |err| switch (err) {
                            error.FileCompacted => return err,
                            else => continue,
                        };
                        const ientry = ips.getDef(d.nominal.def.idx) orelse continue;
                        for (ientry.members) |im_def| {
                            const im = ips.getDef(im_def.idx) orelse continue;
                            if (im.kind != m_entry.kind or im.flags.is_static != m_entry.flags.is_static or im.name != m_entry.name) continue;
                            if (im.flags.is_abstract or !im.flags.has_body) continue;
                            const im_ty = memberTypeFromPackage(db, ips, im) catch continue;
                            const same = if (m_entry.kind == .method) sameMethodParamsAlpha(db, m_ty, im_ty) else m_ty == im_ty;
                            if (same) {
                                shadowed = true;
                                break;
                            }
                        }
                        if (shadowed) break;
                    }
                    if (shadowed) break;
                }
            }
            if (!shadowed) continue;
            const origin = m_entry.origin orelse continue;
            const fid = origin.fileId();
            const lowered = try db.lower(fid);
            const range = memberOriginRange(lowered, origin);
            try emitter.emit(diags, a, fid, range, .typeck, .sema_extend_member_shadow);
        }
    }
}

/// 判定指定 extend 或目标类型是否已声明与成员签名匹配的具体实现。
fn extendOrTargetImplementsMember(
    db: *Database,
    state: *const PackageState,
    ext_def: DefId,
    target_ty: TypeId,
    name: InternedId,
    kind: SymbolKind,
    is_static: bool,
    m_ty: TypeId,
) bool {
    const checkEntry = struct {
        fn run(d: *Database, ps: *const PackageState, entry_def: DefId, n: InternedId, k: SymbolKind, st: bool, ty: TypeId) bool {
            const oe = ps.getDef(entry_def.idx) orelse return false;
            for (oe.members) |md| {
                const me = ps.getDef(md.idx) orelse continue;
                if (me.kind != k or me.flags.is_static != st or me.name != n) continue;
                if (me.flags.is_abstract or !me.flags.has_body) continue;
                const mem_ty = memberTypeFromPackage(d, ps, me) catch continue;
                if (k == .method) {
                    if (sameMethodParams(d, mem_ty, ty)) return true;
                } else if (mem_ty == ty) return true;
            }
            return false;
        }
    };
    const ext_entry = state.getDef(ext_def.idx) orelse return false;
    if (checkEntry.run(db, state, ext_entry.id, name, kind, is_static, m_ty)) return true;
    const data = db.types.get(target_ty);
    if (data != .nominal) return false;
    const ps = if (data.nominal.def.pkg == state.pkg_id) state else db.packageState(data.nominal.def.pkg) catch return false;
    return checkEntry.run(db, ps, data.nominal.def, name, kind, is_static, m_ty);
}

/// 判定接口 `child` 是否继承自 `ancestor`（沿 `nominal_headers` 父接口链）。
fn interfaceInherits(db: *Database, child: DefId, ancestor: DefId, depth: u8) bool {
    if (depth > 12) return false;
    const ce = db.getDef(child) catch return false;
    if (ce.kind != .interface_) return false;
    const nh = db.nominalHeaderOf(child) catch return false;
    for (nh.supertypes) |st| {
        const sd = db.types.get(st);
        if (sd != .nominal) continue;
        if (DefId.eql(sd.nominal.def, ancestor)) return true;
        if (interfaceInherits(db, sd.nominal.def, ancestor, depth + 1)) return true;
    }
    return false;
}

/// 检查同一目标类型上多个 `extend` 实现不同接口时，接口默认成员同名同签名需要显式实现。
fn checkExtendInterfaceDefaultConflicts(
    db: *Database,
    a: std.mem.Allocator,
    state: *const PackageState,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
) db_mod.PlatformError!void {
    for (state.extends, 0..) |ext1, i| {
        for (state.extends[i + 1 ..]) |ext2| {
            if (ext1.target_ty != ext2.target_ty) continue;
            for (ext1.implemented_interfaces) |if1| {
                const d1 = db.types.get(if1);
                if (d1 != .nominal) continue;
                const ps1 = if (d1.nominal.def.pkg == state.pkg_id) state else db.packageState(d1.nominal.def.pkg) catch |err| switch (err) {
                    error.FileCompacted => return err,
                    else => continue,
                };
                const e1 = ps1.getDef(d1.nominal.def.idx) orelse continue;
                for (ext2.implemented_interfaces) |if2| {
                    const d2 = db.types.get(if2);
                    if (d2 != .nominal) continue;
                    const ps2 = if (d2.nominal.def.pkg == state.pkg_id) state else db.packageState(d2.nominal.def.pkg) catch |err| switch (err) {
                        error.FileCompacted => return err,
                        else => continue,
                    };
                    const e2 = ps2.getDef(d2.nominal.def.idx) orelse continue;
                    if (interfaceInherits(db, d1.nominal.def, d2.nominal.def, 0) or
                        interfaceInherits(db, d2.nominal.def, d1.nominal.def, 0)) continue;
                    for (e1.members) |m1_def| {
                        const m1 = ps1.getDef(m1_def.idx) orelse continue;
                        if (m1.kind != .method and m1.kind != .prop) continue;
                        if (m1.flags.is_abstract or !m1.flags.has_body) continue;
                        const t1 = memberTypeFromPackage(db, ps1, m1) catch continue;
                        for (e2.members) |m2_def| {
                            const m2 = ps2.getDef(m2_def.idx) orelse continue;
                            if (m2.kind != m1.kind or m2.flags.is_static != m1.flags.is_static or m2.name != m1.name) continue;
                            if (m2.flags.is_abstract or !m2.flags.has_body) continue;
                            const t2 = memberTypeFromPackage(db, ps2, m2) catch continue;
                            const same = if (m1.kind == .method) sameMethodParamsAlpha(db, t1, t2) else t1 == t2;
                            if (!same) continue;
                            if (extendOrTargetImplementsMember(db, state, ext1.def, ext1.target_ty, m1.name, m1.kind, m1.flags.is_static, t1)) continue;
                            if (extendOrTargetImplementsMember(db, state, ext2.def, ext1.target_ty, m1.name, m1.kind, m1.flags.is_static, t1)) continue;
                            const ext_entry = state.getDef(ext1.def.idx) orelse continue;
                            const orig = ext_entry.origin orelse continue;
                            const fid = orig.fileId();
                            const lowered = try db.lower(fid);
                            const range = memberOriginRange(lowered, orig);
                            try emitter.emit(diags, a, fid, range, .typeck, .sema_interface_member_must_be_implemented);
                        }
                    }
                }
            }
        }
    }
}

/// 检查同一 `extend` 体内方法成员的同名同签名重载冲突。
fn checkExtendMemberOverloads(
    db: *Database,
    a: std.mem.Allocator,
    state: *const PackageState,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
) db_mod.PlatformError!void {
    for (state.extends) |ext| {
        const ext_entry = state.getDef(ext.def.idx) orelse continue;
        var methods: std.ArrayListUnmanaged(struct { def: DefId, name: InternedId, is_static: bool, ty: TypeId }) = .empty;
        defer methods.deinit(db.gpa);
        for (ext_entry.members) |m_def| {
            const me = state.getDef(m_def.idx) orelse continue;
            if (me.kind != .method and me.kind != .func_) continue;
            const m_ty = memberTypeFromPackage(db, state, me) catch continue;
            for (methods.items) |prev| {
                if (prev.name != me.name or prev.is_static != me.flags.is_static) continue;
                if (!sameMethodParamsAlpha(db, prev.ty, m_ty)) continue;
                const orig = me.origin orelse continue;
                const fid = orig.fileId();
                const lowered = try db.lower(fid);
                const range = memberOriginRange(lowered, orig);
                try emitter.emit(diags, a, fid, range, .typeck, .sema_overload_conflict);
                break;
            }
            try methods.append(db.gpa, .{ .def = m_def, .name = me.name, .is_static = me.flags.is_static, .ty = m_ty });
        }
    }
}

/// 检查同一目标的多个 `extend` 之间是否声明同名同签名成员。
fn checkExtendShadowAcrossExtends(
    db: *Database,
    a: std.mem.Allocator,
    state: *const PackageState,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
) db_mod.PlatformError!void {
    for (state.extends, 0..) |ext, i| {
        for (state.extends[i + 1 ..]) |other| {
            if (ext.target_ty != other.target_ty) {
                // 同一泛型目标不同实例化的两个 extend 若通过接口获得同名同签名默认成员，也构成遮蔽。
                if (ext.target_kind == .nominal and other.target_kind == .nominal and
                    DefId.eql(ext.target_kind.nominal, other.target_kind.nominal))
                {
                    const e1 = state.getDef(ext.def.idx) orelse continue;
                    var pair_hit = false;
                    for (ext.implemented_interfaces) |it1| {
                        const d1 = db.types.get(it1);
                        if (d1 != .nominal) continue;
                        const ps1 = if (d1.nominal.def.pkg == state.pkg_id) state else db.packageState(d1.nominal.def.pkg) catch |err| switch (err) {
                            error.FileCompacted => return err,
                            else => continue,
                        };
                        const ie1 = ps1.getDef(d1.nominal.def.idx) orelse continue;
                        for (other.implemented_interfaces) |it2| {
                            const d2 = db.types.get(it2);
                            if (d2 != .nominal) continue;
                            if (!DefId.eql(d1.nominal.def, d2.nominal.def)) continue;
                            const ps2 = if (d2.nominal.def.pkg == state.pkg_id) state else db.packageState(d2.nominal.def.pkg) catch |err| switch (err) {
                                error.FileCompacted => return err,
                                else => continue,
                            };
                            const ie2 = ps2.getDef(d2.nominal.def.idx) orelse continue;
                            for (ie1.members) |m1_def| {
                                const m1 = ps1.getDef(m1_def.idx) orelse continue;
                                if (m1.flags.is_abstract or !m1.flags.has_body) continue;
                                if (m1.kind != .method and m1.kind != .prop) continue;
                                var t1 = memberTypeFromPackage(db, ps1, m1) catch continue;
                                if (ps1.nominal_headers.get(d1.nominal.def.idx)) |h1| {
                                    if (h1.type_params.len > 0) {
                                        t1 = subtype_mod.substituteNominalParams(db, t1, h1.type_params, db.types.getList(d1.nominal.args)) catch t1;
                                    }
                                }
                                for (ie2.members) |m2_def| {
                                    const m2 = ps2.getDef(m2_def.idx) orelse continue;
                                    if (m2.flags.is_abstract or !m2.flags.has_body) continue;
                                    if (m2.kind != m1.kind or m2.flags.is_static != m1.flags.is_static or m2.name != m1.name) continue;
                                    var t2 = memberTypeFromPackage(db, ps2, m2) catch continue;
                                    if (ps2.nominal_headers.get(d2.nominal.def.idx)) |h2| {
                                        if (h2.type_params.len > 0) {
                                            t2 = subtype_mod.substituteNominalParams(db, t2, h2.type_params, db.types.getList(d2.nominal.args)) catch t2;
                                        }
                                    }
                                    const same = if (m1.kind == .method) sameMethodParamsAlpha(db, t1, t2) else t1 == t2;
                                    if (!same) continue;
                                    const orig = e1.origin orelse continue;
                                    const fid = orig.fileId();
                                    const lowered = try db.lower(fid);
                                    const range = memberOriginRange(lowered, orig);
                                    try emitter.emit(diags, a, fid, range, .typeck, .sema_extend_member_shadow);
                                    pair_hit = true;
                                    break;
                                }
                                if (pair_hit) break;
                            }
                            if (pair_hit) break;
                        }
                        if (pair_hit) break;
                    }
                }
                continue;
            }
            const oe = state.getDef(ext.def.idx) orelse continue;
            const othe = state.getDef(other.def.idx) orelse continue;
            for (othe.members) |om_def| {
                const ome = state.getDef(om_def.idx) orelse continue;
                if (ome.kind != .method and ome.kind != .prop and ome.kind != .field) continue;
                const om_ty = memberTypeFromPackage(db, state, ome) catch continue;
                for (oe.members) |em_def| {
                    const eme = state.getDef(em_def.idx) orelse continue;
                    if (eme.name != ome.name) continue;
                    // 两个 extend 的私有同名成员互不可见，cjc 允许并存（如宏生成的多段辅助 extend）。
                    if (ome.declared_vis == .private and eme.declared_vis == .private) continue;
                    if (eme.flags.is_static != ome.flags.is_static) {
                        const orig = ome.origin orelse continue;
                        const fid = orig.fileId();
                        const lowered = try db.lower(fid);
                        const range = memberOriginRange(lowered, orig);
                        try emitter.emit(diags, a, fid, range, .typeck, .sema_extend_member_shadow);
                        break;
                    }
                    if (eme.kind != ome.kind) continue;
                    const em_ty = memberTypeFromPackage(db, state, eme) catch continue;
                    const same = if (eme.kind == .method)
                        sameMethodParamsAlpha(db, em_ty, om_ty)
                    else
                        em_ty == om_ty;
                    if (!same) continue;
                    const orig = ome.origin orelse continue;
                    const fid = orig.fileId();
                    const lowered = try db.lower(fid);
                    const range = memberOriginRange(lowered, orig);
                    try emitter.emit(diags, a, fid, range, .typeck, .sema_extend_member_shadow);
                    break;
                }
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
