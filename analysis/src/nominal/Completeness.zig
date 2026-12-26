// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 名义类型成员实现完整性、抽象成员与终结器规则检查。

const std = @import("std");
const common = @import("common");
const ids = @import("../ids.zig");
const emitter = @import("../diag/Emitter.zig");
const pkg_state_mod = @import("../db/PackageState.zig");
const db_mod = @import("../db/Database.zig");
const attrs_mod = @import("Attributes.zig");
const model_mod = @import("Model.zig");
const subtype_mod = @import("../typeck/subtype.zig");

const Database = db_mod.Database;
const DefEntry = pkg_state_mod.DefEntry;
const DefId = ids.DefId;
const PackageState = pkg_state_mod.PackageState;

/// 对包内全部名义类型执行实现完整性、抽象成员与终结器检查。
///
/// 指针内存约定：诊断文本分配于 `state.arena`。
pub fn checkPackageCompleteness(
    db: *Database,
    state: *PackageState,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
) db_mod.PlatformError!void {
    const a = state.arena.allocator();

    for (state.defs) |*owner| {
        if (!model_mod.isNominalKind(owner.kind)) continue;
        const model = state.nominal_models.get(owner.id.idx) orelse continue;
        const attrs = attrs_mod.ofEntry(owner);
        const owner_origin = owner.origin orelse continue;
        const owner_fid = owner_origin.fileId();
        const owner_lowered = try db.lower(owner_fid);
        const owner_range = model_mod.memberOriginRange(owner_lowered, owner_origin);

        // 1. 抽象类禁止声明终结器 `~init`
        if (owner.kind == .class_ and attrs.abstractness == .abstract) {
            for (owner.members) |m_def| {
                const m_entry = state.getDef(m_def.idx) orelse continue;
                if (m_entry.kind == .finalizer) {
                    const m_orig = m_entry.origin orelse owner_origin;
                    const m_range = model_mod.memberOriginRange(owner_lowered, m_orig);
                    try emitter.emit(diags, a, owner_fid, m_range, .typeck, .sema_finalizer_forbidden_in_class);
                }
            }
        }

        // 2. 非抽象类不能声明 `abstract` 成员；抽象成员不能覆写已有默认实现的接口成员
        for (model.declared) |d_sig| {
            const d_entry = state.getDef(d_sig.def.idx) orelse continue;
            const needs_override_check = d_entry.flags.is_abstract or (owner.kind == .interface_ and !d_entry.flags.has_body);
            if (!needs_override_check) continue;
            const d_orig = d_entry.origin orelse owner_origin;
            const d_fid = d_orig.fileId();
            const d_lowered = try db.lower(d_fid);
            const d_range = model_mod.memberOriginRange(d_lowered, d_orig);

            if (owner.kind == .class_ and attrs.abstractness == .concrete) {
                try emitter.emit(diags, a, d_fid, d_range, .typeck, .sema_missing_func_body);
            }

            // 检查是否用抽象成员覆写了已有默认实现的接口成员
            for (model.pairs) |pair| {
                if (!DefId.eql(pair.derived, d_sig.def)) continue;
                const b_entry = if (pair.base.pkg == state.pkg_id)
                    state.getDef(pair.base.idx)
                else
                    db.getDef(pair.base) catch null;
                if (b_entry) |be| {
                    if (be.flags.has_body and !be.flags.is_abstract) {
                        try emitter.emit(diags, a, d_fid, d_range, .typeck, .sema_cannot_override_implemented_with_abstract);
                    }
                }
            }
        }

        // 2a. 子类型字段不得遮蔽父类型字段
        for (model.declared) |d_sig| {
            if (d_sig.kind != .field) continue;
            for (model.inherited) |i_sig| {
                if (i_sig.kind == .field and i_sig.name == d_sig.name) {
                    const d_entry = state.getDef(d_sig.def.idx) orelse continue;
                    const d_orig = d_entry.origin orelse owner_origin;
                    const d_fid = d_orig.fileId();
                    const d_lowered = try db.lower(d_fid);
                    const d_range = model_mod.memberOriginRange(d_lowered, d_orig);
                    try emitter.emit(diags, a, d_fid, d_range, .typeck, .sema_field_shadow_member);
                    break;
                }
            }
        }

        // 3. 多个父接口提供同名同签名默认实现时，子类型必须显式实现
        try checkDuplicateInheritedDefaults(db, a, state, owner, owner_fid, owner_range, diags);

        // 4. `struct`/`enum` 不能声明 `mut` 属性于不可变目标外的非法形态已由其他阶段检查，此处检查未实现义务
        if (owner.kind == .interface_) continue;
        if (model.unimplemented.len == 0) continue;

        if (owner.kind == .class_ and attrs.abstractness == .abstract) {
            // 抽象类允许保留未实现的实例抽象成员，但若存在未实现的静态成员需提示（仅检查显式标记 `static`）
            continue;
        }

        // 具体类、`struct`、`enum` 必须实现全部继承的抽象成员与接口成员
        var has_iface_unimpl = false;
        var has_class_unimpl = false;
        for (model.unimplemented) |u_sig| {
            if (u_sig.from_iface != null) {
                has_iface_unimpl = true;
            } else {
                has_class_unimpl = true;
            }
        }

        if (owner.kind == .class_) {
            if (has_iface_unimpl) {
                try emitter.emit(diags, a, owner_fid, owner_range, .typeck, .sema_interface_member_must_be_implemented);
            }
            if (has_class_unimpl) {
                try emitter.emit(diags, a, owner_fid, owner_range, .typeck, .sema_class_need_abstract_modifier_or_func_need_impl);
            }
        } else {
            try emitter.emit(diags, a, owner_fid, owner_range, .typeck, .sema_need_member_implementation);
        }
    }
}

/// 继承的具体成员信息（用于检测多个父接口默认实现的同名同签名冲突）。
const InheritedConcreteMember = struct {
    def: DefId,
    name: ids.InternedId,
    kind: ids.SymbolKind,
    is_static: bool,
    ty: ids.TypeId,
};

/// 递归收集指定接口类型（含父接口）提供的具体成员，按接口定义实参替换泛型形参。
fn collectInterfaceConcreteMembers(
    db: *Database,
    state: *const PackageState,
    ty: ids.TypeId,
    out: *std.ArrayListUnmanaged(InheritedConcreteMember),
    visited: *std.AutoHashMapUnmanaged(DefId, void),
) db_mod.PlatformError!void {
    const data = db.types.get(ty);
    if (data != .nominal) return;
    const nom = data.nominal;
    if (visited.contains(nom.def)) return;
    try visited.put(db.gpa, nom.def, {});

    const ps = if (nom.def.pkg == state.pkg_id) state else db.packageState(nom.def.pkg) catch |err| switch (err) {
        error.FileCompacted => return err,
        else => return,
    };
    const entry = ps.getDef(nom.def.idx) orelse return;
    if (entry.kind != .interface_) return;
    const header = ps.nominal_headers.get(nom.def.idx);
    const tps: []const ids.TypeParamRef = if (header) |h| h.type_params else &.{};
    const args = db.types.getList(nom.args);

    const own_start = out.items.len;
    for (entry.members) |m_def| {
        const me = ps.getDef(m_def.idx) orelse continue;
        if (me.kind != .method and me.kind != .prop) continue;
        if (me.flags.is_abstract or !me.flags.has_body) continue;
        var m_ty = model_mod.memberTypeFromPackage(db, ps, me) catch continue;
        if (tps.len > 0 and args.len == tps.len) {
            m_ty = subtype_mod.substituteNominalParams(db, m_ty, tps, args) catch m_ty;
        }
        try out.append(db.gpa, .{
            .def = m_def,
            .name = me.name,
            .kind = me.kind,
            .is_static = me.flags.is_static,
            .ty = m_ty,
        });
    }
    const own_end = out.items.len;
    if (header) |h| {
        for (h.supertypes) |st_ty| {
            var inst = st_ty;
            if (tps.len > 0 and args.len == tps.len) {
                inst = subtype_mod.substituteNominalParams(db, st_ty, tps, args) catch st_ty;
            }
            try collectInterfaceConcreteMembers(db, state, inst, out, visited);
        }
    }
    // 子接口重新声明同名同签名成员时，父接口的具体成员被遮蔽，不再作为独立默认实现参与冲突判定。
    if (out.items.len > own_end and own_start < own_end) {
        var write = own_end;
        for (out.items[own_end..]) |cand| {
            var shadowed = false;
            for (out.items[own_start..own_end]) |own| {
                if (own.kind != cand.kind or own.is_static != cand.is_static or own.name != cand.name) continue;
                const same = if (own.kind == .method)
                    model_mod.sameMethodParamsAlpha(db, own.ty, cand.ty)
                else
                    own.ty == cand.ty;
                if (same) {
                    shadowed = true;
                    break;
                }
            }
            if (!shadowed) {
                out.items[write] = cand;
                write += 1;
            }
        }
        out.shrinkRetainingCapacity(write);
    }
}

/// 判定两个成员是否具有相同的调用签名或属性类型。
fn sameMemberSignature(db: *Database, a: InheritedConcreteMember, b: InheritedConcreteMember) bool {
    if (a.kind != b.kind or a.is_static != b.is_static or a.name != b.name) return false;
    if (a.kind == .method) return model_mod.sameMethodParams(db, a.ty, b.ty);
    return a.ty == b.ty;
}

/// 检查当前名义类型是否拥有与继承冲突成员同签名的显式声明。
fn ownerDeclaresMember(
    db: *Database,
    state: *const PackageState,
    owner: *const DefEntry,
    inherited: InheritedConcreteMember,
) bool {
    for (owner.members) |m_def| {
        const me = state.getDef(m_def.idx) orelse continue;
        if (me.kind != inherited.kind or me.flags.is_static != inherited.is_static or me.name != inherited.name) continue;
        const m_ty = model_mod.memberTypeFromPackage(db, state, me) catch continue;
        if (inherited.kind == .method) {
            if (model_mod.sameMethodParams(db, m_ty, inherited.ty)) return true;
        } else if (m_ty == inherited.ty) {
            return true;
        }
    }
    return false;
}

/// 检测多个父接口默认实现同名同签名时当前类型是否缺少显式实现。
fn checkDuplicateInheritedDefaults(
    db: *Database,
    a: std.mem.Allocator,
    state: *const PackageState,
    owner: *const DefEntry,
    owner_fid: common.FileId,
    owner_range: common.TextRange,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
) db_mod.PlatformError!void {
    const nh = state.nominal_headers.get(owner.id.idx) orelse return;
    var members: std.ArrayListUnmanaged(InheritedConcreteMember) = .empty;
    defer members.deinit(db.gpa);
    var visited: std.AutoHashMapUnmanaged(DefId, void) = .empty;
    defer visited.deinit(db.gpa);
    for (nh.supertypes) |st_ty| {
        if (db.types.get(st_ty) != .nominal) continue;
        try collectInterfaceConcreteMembers(db, state, st_ty, &members, &visited);
    }
    var reported = false;
    for (members.items, 0..) |ma, i| {
        for (members.items[i + 1 ..]) |mb| {
            if (sameMemberSignature(db, ma, mb) and !DefId.eql(ma.def, mb.def)) {
                if (ownerDeclaresMember(db, state, owner, ma)) continue;
                try emitter.emit(diags, a, owner_fid, owner_range, .typeck, .sema_interface_member_must_be_implemented);
                reported = true;
                break;
            }
        }
        if (reported) break;
    }
}
