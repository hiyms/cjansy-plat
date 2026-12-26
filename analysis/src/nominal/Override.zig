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
const subtype_mod = @import("../typeck/subtype.zig");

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
        try checkTypeDeprecationInheritance(db, a, state, owner, diags);
    }
    try checkExtendMemberCompatibilities(db, a, state, diags);
}

/// 检查名义类型继承或实现 `@Deprecated` 父类型时的废弃严格度继承规则。
fn checkTypeDeprecationInheritance(
    db: *Database,
    a: std.mem.Allocator,
    state: *const PackageState,
    owner: *const DefEntry,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
) db_mod.PlatformError!void {
    const nh = state.nominal_headers.get(owner.id.idx) orelse return;
    const orig = owner.origin orelse return;
    const fid = orig.fileId();
    const lowered = try db.lower(fid);
    const range = model_mod.memberOriginRange(lowered, orig);
    for (nh.supertypes) |st_ty| {
        const sd = db.types.get(st_ty);
        if (sd != .nominal) continue;
        const b_entry = lookupDef(db, state, sd.nominal.def) orelse continue;
        const b_dep = b_entry.annotation.deprecated orelse continue;
        if (owner.annotation.deprecated) |d_dep| {
            if (b_dep.strict and !d_dep.strict) {
                try emitter.emit(diags, a, fid, range, .typeck, .sema_deprecation_weakening);
            }
        } else if (b_dep.strict) {
            try emitter.emit(diags, a, fid, range, .typeck, .sema_deprecation_override_error);
        } else {
            try emitter.emit(diags, a, fid, range, .typeck, .sema_deprecation_override_warning);
        }
    }
}

/// 递归比较 `extend` 成员与其实现接口成员的可变性与可见性兼容性。
fn checkExtendMemberCompatibilities(
    db: *Database,
    a: std.mem.Allocator,
    state: *const PackageState,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
) db_mod.PlatformError!void {
    for (state.extends) |ext| {
        const ext_entry = state.getDef(ext.def.idx) orelse continue;
        for (ext.implemented_interfaces) |iface_ty| {
            try checkExtendAgainstInterface(db, a, state, state, ext_entry, iface_ty, diags, 0);
        }
    }
}

fn checkExtendAgainstInterface(
    db: *Database,
    a: std.mem.Allocator,
    state: *const PackageState,
    ext_state: *const PackageState,
    ext_entry: *const DefEntry,
    iface_ty: TypeId,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
    depth: u8,
) db_mod.PlatformError!void {
    if (depth > 8) return;
    const data = db.types.get(iface_ty);
    if (data != .nominal) return;
    const ips: *const PackageState = if (data.nominal.def.pkg == state.pkg_id) state else db.packageState(data.nominal.def.pkg) catch |err| switch (err) {
        error.FileCompacted => return err,
        else => return,
    };
    const ie = ips.getDef(data.nominal.def.idx) orelse return;
    for (ie.members) |im_def| {
        const im = ips.getDef(im_def.idx) orelse continue;
        if (im.kind != .method and im.kind != .prop and im.kind != .func_) continue;
        const im_ty = model_mod.memberTypeFromPackage(db, ips, im) catch continue;
        for (ext_entry.members) |em_def| {
            const em = ext_state.getDef(em_def.idx) orelse continue;
            if (em.name != im.name or em.kind != im.kind) continue;
            if (em.flags.is_static != im.flags.is_static) continue;
            const em_ty = model_mod.memberTypeFromPackage(db, ext_state, em) catch continue;
            if (im.kind != .prop and !model_mod.sameMethodParamsAlpha(db, em_ty, im_ty)) continue;
            const em_orig = em.origin orelse continue;
            const fid = em_orig.fileId();
            const lowered = try db.lower(fid);
            const range = model_mod.memberOriginRange(lowered, em_orig);
            if (visibilityRank(em.declared_vis) < visibilityRank(im.declared_vis)) {
                try emitter.emit(diags, a, fid, range, .typeck, .sema_weak_visibility);
            }
            if (im.kind == .prop and em.flags.is_mut != im.flags.is_mut) {
                try emitter.emit(diags, a, fid, range, .typeck, .sema_property_mut_mismatch);
            }
        }
    }
    const nh = ips.nominal_headers.get(data.nominal.def.idx) orelse return;
    for (nh.supertypes) |st| {
        try checkExtendAgainstInterface(db, a, state, ext_state, ext_entry, st, diags, depth + 1);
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
    if (effectiveHideOf(db, state, d_entry)) |d_checked| {
        if (effectiveHideOf(db, state, b_entry)) |b_checked| {
            if (d_checked != b_checked) {
                try emitter.emit(diags, a, fid, range, .typeck, .sema_weak_visibility);
            }
        } else {
            try emitter.emit(diags, a, fid, range, .typeck, .sema_weak_visibility);
        }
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
            const b_ret = resolveBaseReturnType(db, state, owner.id, b_entry, b_sig);
            if (d_ret != TypeInterner.err_ty and b_ret != TypeInterner.err_ty and d_ret != b_ret) {
                if (db.types.get(b_ret) == .class_this and db.types.get(d_ret) != .class_this) {
                    try emitter.emit(diags, a, fid, range, .typeck, .sema_inherit_not_return_this);
                } else if (!isReturnSubtypeInPackage(db, state, owner.id, d_ret, b_ret)) {
                    try emitter.emit(diags, a, fid, range, .typeck, .sema_return_type_incompatible);
                }
            }
        }

        // 泛型形参约束不得比基方法更严格
        if (d_sig.kind == .method and b_sig.kind == .method) {
            const d_hdr = db.callableHeaderSig(.{ .def = d_sig.def }) catch null;
            const b_hdr = db.callableHeaderSig(.{ .def = b_sig.def }) catch null;
            if (d_hdr != null and b_hdr != null) {
                const same_type_param_count = d_hdr.?.type_params.len == b_hdr.?.type_params.len;
                if (!same_type_param_count) {
                    try emitter.emit(diags, a, fid, range, .typeck, .sema_generic_constraint_not_looser);
                }
                const any_ty: ?TypeId = if (db.types.known.any_iface) |any_def|
                    (db.types.intern(.{ .nominal = .{ .def = any_def, .args = .empty } }) catch null)
                else
                    null;
                const constraint_reported = if (!same_type_param_count) true else blk_constraint: {
                    for (d_hdr.?.where_bounds) |d_wb| {
                        const d_sub = db.types.get(d_wb.subject);
                        if (d_sub != .type_param) continue;
                        const d_idx = d_sub.type_param.index;
                        var matched_base = false;
                        for (b_hdr.?.where_bounds) |b_wb| {
                            const b_sub = db.types.get(b_wb.subject);
                            if (b_sub != .type_param or b_sub.type_param.index != d_idx) continue;
                            matched_base = true;
                            if (b_wb.upper_bounds.len == 0) {
                                for (d_wb.upper_bounds) |ub_d| {
                                    const implied = if (any_ty) |at| ub_d == at else true;
                                    if (!implied) {
                                        try emitter.emit(diags, a, fid, range, .typeck, .sema_generic_constraint_not_looser);
                                        break :blk_constraint true;
                                    }
                                }
                                continue;
                            }
                            for (d_wb.upper_bounds) |ub_d| {
                                var implied = false;
                                for (b_wb.upper_bounds) |ub_b| {
                                    if (ub_b == ub_d or isReturnSubtypeInPackage(db, state, owner.id, ub_b, ub_d)) {
                                        implied = true;
                                        break;
                                    }
                                }
                                if (!implied) {
                                    try emitter.emit(diags, a, fid, range, .typeck, .sema_generic_constraint_not_looser);
                                    break :blk_constraint true;
                                }
                            }
                        }
                        // 父成员无显式 where 约束等价于 `T <: Any`。
                        if (!matched_base and d_wb.upper_bounds.len > 0) {
                            if (any_ty) |at| {
                                for (d_wb.upper_bounds) |ub_d| {
                                    if (ub_d == at) continue;
                                    if (isReturnSubtypeInPackage(db, state, owner.id, at, ub_d)) continue;
                                    try emitter.emit(diags, a, fid, range, .typeck, .sema_generic_constraint_not_looser);
                                    break :blk_constraint true;
                                }
                            } else {
                                try emitter.emit(diags, a, fid, range, .typeck, .sema_generic_constraint_not_looser);
                                break :blk_constraint true;
                            }
                        }
                    }
                    break :blk_constraint false;
                };
                if (!constraint_reported) {
                    for (d_hdr.?.params, 0..) |dp, i| {
                        if (i >= b_hdr.?.params.len) break;
                        const bp = b_hdr.?.params[i];
                        if (!dp.is_named and !bp.is_named) continue;
                        const names_match = dp.name == bp.name;
                        if (!dp.is_named or !bp.is_named or !names_match) {
                            try emitter.emit(diags, a, fid, range, .typeck, .sema_param_name_mismatch);
                            break;
                        }
                    }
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
pub fn isReturnSubtypeInPackage(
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
    if (sub_data == .type_param and sup_data == .type_param) {
        if (ids.TypeParamRef.eql(sub_data.type_param, sup_data.type_param)) return true;
        if (sub_data.type_param.index == sup_data.type_param.index) {
            const so = sub_data.type_param.owner;
            const po = sup_data.type_param.owner;
            if (so == .def and po == .def) {
                if (lookupDef(db, state, so.def)) |se| {
                    if (se.kind == .class_ or se.kind == .struct_ or se.kind == .enum_ or se.kind == .interface_) {
                        if (lookupDef(db, state, po.def)) |pe| {
                            if (pe.kind == .class_ or pe.kind == .struct_ or pe.kind == .enum_ or pe.kind == .interface_) return true;
                        }
                    }
                }
                // 方法自有的泛型形参属于不同定义，但同序号同名即 α 等价，返回类型可兼容。
                const s_callable = if (lookupDef(db, state, so.def)) |se| se.kind == .method or se.kind == .func_ else false;
                const p_callable = if (lookupDef(db, state, po.def)) |pe| pe.kind == .method or pe.kind == .func_ else false;
                if (s_callable and p_callable) return true;
            }
        }
        return false;
    }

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

/// 计算基成员在其所属泛型声明按 `owner_def` 的超类型实参替换后的返回类型；基方法无显式返回类型时使用推断结果。
fn resolveBaseReturnType(
    db: *Database,
    state: *const PackageState,
    owner_def: DefId,
    b_entry: *const DefEntry,
    b_sig: model_mod.MemberSig,
) TypeId {
    const data = db.types.get(b_sig.ty);
    if (data != .func) return TypeInterner.err_ty;
    var ret = data.func.ret;
    if (ret == TypeInterner.err_ty) {
        ret = db.returnTypeOf(b_sig.def) catch return TypeInterner.err_ty;
    }
    if (ret == TypeInterner.err_ty) return ret;
    const base_owner = b_entry.owner orelse return ret;
    const owner_entry = lookupDef(db, state, owner_def) orelse return ret;
    const owner_nh = if (owner_def.pkg == state.pkg_id)
        state.nominal_headers.get(owner_def.idx)
    else
        db.nominalHeaderOf(owner_def) catch null;
    const onh = owner_nh orelse return ret;
    for (onh.supertypes) |st| {
        const sd = db.types.get(st);
        if (sd != .nominal) continue;
        if (!DefId.eql(sd.nominal.def, base_owner)) continue;
        const base_nh = if (base_owner.pkg == state.pkg_id)
            state.nominal_headers.get(base_owner.idx)
        else
            db.nominalHeaderOf(base_owner) catch null;
        const bnh = base_nh orelse continue;
        const args = db.types.getList(sd.nominal.args);
        if (bnh.type_params.len == args.len) {
            return subtype_mod.substituteNominalParams(db, ret, bnh.type_params, args) catch ret;
        }
    }
    _ = owner_entry;
    return ret;
}

/// 在 `NominalModel.inherited` 中按 `DefId` 查找成员签名。
fn findInheritedSig(model: *const NominalModel, def: DefId) ?model_mod.MemberSig {
    for (model.inherited) |s| {
        if (DefId.eql(s.def, def)) return s;
    }
    return null;
}

/// 在已完成包状态构建后，取得派生方法对应基成员的已替换返回类型；无配对或返回类型未知时返回 `null`。
pub fn pairedBaseReturnType(
    db: *Database,
    state: *const PackageState,
    owner_def: DefId,
    method_def: DefId,
) db_mod.PlatformError!?TypeId {
    const ps = if (owner_def.pkg == state.pkg_id) state else try db.packageState(owner_def.pkg);
    const model = ps.nominal_models.get(owner_def.idx) orelse return null;
    for (model.pairs) |pair| {
        if (!DefId.eql(pair.derived, method_def)) continue;
        if (pair.relation != .overrides and pair.relation != .implements and pair.relation != .redefines and pair.relation != .shadows) continue;
        const b_sig = findInheritedSig(model, pair.base) orelse continue;
        const b_entry = lookupDef(db, state, pair.base) orelse continue;
        const resolved = resolveBaseReturnType(db, state, owner_def, b_entry, b_sig);
        if (resolved != TypeInterner.err_ty and resolved != TypeInterner.quest_ty) return resolved;
    }
    return null;
}

/// 查找 `DefEntry`（同包直读，跨包通过 `Database`）。
fn lookupDef(db: *Database, state: *const PackageState, def: DefId) ?*const DefEntry {
    if (def.pkg == state.pkg_id) return state.getDef(def.idx);
    return db.getDef(def) catch null;
}

/// 返回声明或所属类型上生效的 `@!Hide` 的 `isChecked` 值。
fn effectiveHideOf(db: *Database, state: *const PackageState, entry: *const DefEntry) ?bool {
    if (entry.annotation.has_hide) return entry.annotation.hide_checked;
    if (entry.owner) |owner| {
        if (lookupDef(db, state, owner)) |oe| {
            if (oe.annotation.has_hide) return oe.annotation.hide_checked;
        }
    }
    return null;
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
