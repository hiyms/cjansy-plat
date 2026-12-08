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
            if (!d_entry.flags.is_abstract) continue;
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

        // 3. `struct`/`enum` 不能声明 `mut` 属性于不可变目标外的非法形态已由其他阶段检查，此处检查未实现义务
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
