// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 名义成员覆写、重定义、重载冲突、可见性与 `@Deprecated` 继承检查。
//!
//! 全部判断基于 `NominalModel`（`declared`、`inherited`、`pairs`、`overload_conflicts`、
//! `inconsistent_signatures`），不再重复遍历继承链。

const std = @import("std");
const common = @import("common");
const ids = @import("../ids.zig");
const emitter = @import("../diag/Emitter.zig");
const pkg_state_mod = @import("../db/PackageState.zig");
const type_interner_mod = @import("../interner/TypeInterner.zig");
const db_mod = @import("../db/Database.zig");
const model_mod = @import("Model.zig");

const Database = db_mod.Database;
const DefEntry = pkg_state_mod.DefEntry;
const DefId = ids.DefId;
const NominalModel = model_mod.NominalModel;
const PackageState = pkg_state_mod.PackageState;
const TypeId = ids.TypeId;
const TypeInterner = type_interner_mod.TypeInterner;
const Visibility = ids.Visibility;

/// 对包内全部名义类型的 `NominalModel` 执行覆写与重载规则检查。
///
/// 指针内存约定：诊断文本分配于 `state.arena`。
pub fn checkPackageOverrides(
    db: *Database,
    state: *PackageState,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
) db_mod.PlatformError!void {
    const a = state.arena.allocator();

    for (state.defs) |*owner| {
        if (!model_mod.isNominalKind(owner.kind)) continue;
        const model = state.nominal_models.get(owner.id.idx) orelse continue;
        try checkOneModel(db, a, state, owner, model, diags);
    }
}

/// 检查单个 `NominalModel` 的全部覆写、重定义、重载与 `@Deprecated` 继承规则。
fn checkOneModel(
    db: *Database,
    a: std.mem.Allocator,
    state: *const PackageState,
    owner: *const DefEntry,
    model: *const NominalModel,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
) db_mod.PlatformError!void {
    // 1. 继承来源签名不一致
    if (model.inconsistent_signatures.len > 0) {
        if (owner.origin) |orig| {
            const fid = orig.fileId();
            const lowered = try db.lower(fid);
            const range = model_mod.memberOriginRange(lowered, orig);
            try emitter.emit(diags, a, fid, range, .typeck, .sema_inherited_member_inconsistent_type);
        }
    }

    // 2. 声明期重载冲突
    for (model.overload_conflicts) |pair| {
        const second = state.getDef(pair[1].idx) orelse continue;
        const first = state.getDef(pair[0].idx) orelse continue;
        const orig = second.origin orelse continue;
        const fid = orig.fileId();
        const lowered = try db.lower(fid);
        const range = model_mod.memberOriginRange(lowered, orig);
        if (first.flags.is_static != second.flags.is_static) {
            try emitter.emit(diags, a, fid, range, .typeck, .sema_overload_static_mix);
        } else {
            try emitter.emit(diags, a, fid, range, .typeck, .sema_overload_conflict);
        }
    }

    // 3. 逐声明成员检查 `override` / `redef` 标志与配对关系
    for (model.declared) |d_sig| {
        const d_entry = state.getDef(d_sig.def.idx) orelse continue;
        const orig = d_entry.origin orelse continue;
        const fid = orig.fileId();
        const lowered = try db.lower(fid);
        const range = model_mod.memberOriginRange(lowered, orig);

        // `redef` 不能用于实例成员
        if (d_entry.flags.is_redef and d_sig.this_mode != .static_) {
            try emitter.emit(diags, a, fid, range, .typeck, .sema_redef_on_instance);
        }

        var has_override_pair = false;
        var has_redef_pair = false;

        for (model.pairs) |pair| {
            if (!DefId.eql(pair.derived, d_sig.def)) continue;
            const b_sig = findInheritedSig(model, pair.base) orelse continue;
            const b_entry = lookupDef(db, state, pair.base) orelse continue;

            switch (pair.relation) {
                .same_name_conflict => {
                    if (d_sig.kind != b_sig.kind) {
                        try emitter.emit(diags, a, fid, range, .typeck, .sema_member_kind_naming_conflict);
                    } else {
                        try emitter.emit(diags, a, fid, range, .typeck, .sema_static_member_naming_conflict);
                    }
                },
                .overrides, .implements => {
                    has_override_pair = true;
                    // 基成员非接口且不可覆写时禁止 `override`（预编译抽象方法可能以 `!has_body` 呈现）
                    if (b_sig.from_iface == null and !b_entry.flags.is_open and !b_entry.flags.is_abstract and b_entry.flags.has_body) {
                        try emitter.emit(diags, a, fid, range, .typeck, .sema_cannot_override);
                    }
                    try checkPairedCompatibility(db, a, state, fid, range, owner, d_entry, d_sig, b_entry, b_sig, diags);
                },
                .redefines => {
                    has_redef_pair = true;
                    try checkPairedCompatibility(db, a, state, fid, range, owner, d_entry, d_sig, b_entry, b_sig, diags);
                },
                .shadows => {
                    // 仓颉中覆写父类 `open`/`abstract`（或无函数体抽象方法）成员时 `override` 修饰符可选；
                    // 仅当基类成员既非 `open` 也非 `abstract` 且已有实现体时才禁止覆写。
                    if (b_sig.from_iface == null) {
                        if (!b_entry.flags.is_open and !b_entry.flags.is_abstract and b_entry.flags.has_body) {
                            try emitter.emit(diags, a, fid, range, .typeck, .sema_cannot_override);
                        } else {
                            try checkPairedCompatibility(db, a, state, fid, range, owner, d_entry, d_sig, b_entry, b_sig, diags);
                        }
                    }
                },
                .declares_new => {},
            }
        }

        if (d_entry.flags.is_override and !has_override_pair) {
            try emitter.emit(diags, a, fid, range, .typeck, .sema_missing_overridden_func);
        }
        if (d_entry.flags.is_redef and d_sig.this_mode == .static_ and !has_redef_pair) {
            try emitter.emit(diags, a, fid, range, .typeck, .sema_missing_redefined_func);
        }
    }
}

/// 检查已配对的派生与基成员的返回类型、可见性、属性类型/`mut`、`struct × interface` 的 `mut` 与 `@Deprecated` 继承。
fn checkPairedCompatibility(
    db: *Database,
    a: std.mem.Allocator,
    state: *const PackageState,
    fid: common.FileId,
    range: common.TextRange,
    owner: *const DefEntry,
    d_entry: *const DefEntry,
    d_sig: model_mod.MemberSig,
    b_entry: *const DefEntry,
    b_sig: model_mod.MemberSig,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
) db_mod.PlatformError!void {
    // 1. 可见性不能收窄
    if (visibilityRank(d_sig.declared_vis) < visibilityRank(b_sig.declared_vis)) {
        try emitter.emit(diags, a, fid, range, .typeck, .sema_weak_visibility);
    }

    // 2. 属性类型与 `mut` 一致性
    if (d_sig.kind == .prop) {
        if (d_sig.ty != TypeInterner.err_ty and b_sig.ty != TypeInterner.err_ty and d_sig.ty != b_sig.ty) {
            try emitter.emit(diags, a, fid, range, .typeck, .sema_override_property_type_mismatch);
        }
        if (d_entry.flags.is_mut != b_entry.flags.is_mut) {
            try emitter.emit(diags, a, fid, range, .typeck, .sema_property_mut_mismatch);
        }
    }

    // 3. 方法返回类型协变/相等与 `This` 保持
    if (d_sig.kind == .method) {
        const d_data = db.types.get(d_sig.ty);
        const b_data = db.types.get(b_sig.ty);
        if (d_data == .func and b_data == .func) {
            const d_ret = d_data.func.ret;
            const b_ret = b_data.func.ret;
            if (d_ret != TypeInterner.err_ty and b_ret != TypeInterner.err_ty and d_ret != b_ret) {
                if (db.types.get(b_ret) == .class_this and db.types.get(d_ret) != .class_this) {
                    try emitter.emit(diags, a, fid, range, .typeck, .sema_inherit_not_return_this);
                } else if (!isReturnSubtypeInPackage(db, state, owner.id, d_ret, b_ret)) {
                    try emitter.emit(diags, a, fid, range, .typeck, .sema_return_type_incompatible);
                }
            }
        }

        // `struct` 实现接口函数时 `mut` 必须一致
        if (owner.kind == .struct_ and b_sig.from_iface != null) {
            if (d_entry.flags.is_mut != b_entry.flags.is_mut) {
                try emitter.emit(diags, a, fid, range, .typeck, .sema_incompatible_mut_modifier_between_struct_and_interface);
            }
        }
    }

    // 4. `@Deprecated` 继承三条规则
    if (b_entry.annotation.deprecated) |b_dep| {
        if (d_entry.annotation.deprecated) |d_dep| {
            if (b_dep.strict and !d_dep.strict) {
                try emitter.emit(diags, a, fid, range, .typeck, .sema_deprecation_weakening);
            }
        } else {
            if (b_dep.strict) {
                try emitter.emit(diags, a, fid, range, .typeck, .sema_deprecation_override_error);
            } else {
                try emitter.emit(diags, a, fid, range, .typeck, .sema_deprecation_override_warning);
            }
        }
    }
}

/// 在包构建阶段执行无重入的返回类型协变判定（不调用 `db.resolve`/`db.packageState(state.pkg_id)`）。
fn isReturnSubtypeInPackage(
    db: *Database,
    state: *const PackageState,
    owner_def: DefId,
    sub: TypeId,
    sup: TypeId,
) bool {
    if (sub == sup) return true;
    if (sub == TypeInterner.err_ty or sup == TypeInterner.err_ty) return true;
    if (sub == TypeInterner.nothing_ty) return true;
    const sub_data = db.types.get(sub);
    const sup_data = db.types.get(sup);
    if (sub_data == .quest or sup_data == .quest) return true;

    const sup_def: DefId = switch (sup_data) {
        .nominal => |n| n.def,
        .class_this => |d| d,
        else => return false,
    };
    if (db.types.known.any_iface) |any_def| {
        if (DefId.eql(sup_def, any_def)) return true;
    }
    if (db.types.known.object_class) |obj_def| {
        if (DefId.eql(sup_def, obj_def)) {
            const sub_def_opt: ?DefId = switch (sub_data) {
                .nominal => |n| n.def,
                .class_this => owner_def,
                else => null,
            };
            if (sub_def_opt) |sd| {
                if (lookupDef(db, state, sd)) |se| {
                    if (se.kind == .class_) return true;
                }
            }
        }
    }

    const start_def: DefId = switch (sub_data) {
        .nominal => |n| n.def,
        .class_this => owner_def,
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

/// 在 `NominalModel.inherited` 中按 `DefId` 查找成员签名。
fn findInheritedSig(model: *const NominalModel, def: DefId) ?model_mod.MemberSig {
    for (model.inherited) |s| {
        if (DefId.eql(s.def, def)) return s;
    }
    return null;
}

/// 查找 `DefEntry`（同包直读，跨包通过 `Database`）。
fn lookupDef(db: *Database, state: *const PackageState, def: DefId) ?*const DefEntry {
    if (def.pkg == state.pkg_id) return state.getDef(def.idx);
    return db.getDef(def) catch null;
}

/// 将可见性映射为严格单调的宽度排序值（`private < internal < protected < public`）。
inline fn visibilityRank(vis: Visibility) u8 {
    return switch (vis) {
        .private => 0,
        .internal => 1,
        .protected => 2,
        .public => 3,
    };
}
