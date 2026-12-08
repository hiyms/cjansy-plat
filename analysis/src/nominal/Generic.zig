// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 名义类型与成员声明的泛型上界校验。

const std = @import("std");
const common = @import("common");
const emitter = @import("../diag/Emitter.zig");
const pkg_state_mod = @import("../db/PackageState.zig");
const type_interner_mod = @import("../interner/TypeInterner.zig");
const db_mod = @import("../db/Database.zig");
const model_mod = @import("Model.zig");

const Database = db_mod.Database;
const PackageState = pkg_state_mod.PackageState;
const TypeInterner = type_interner_mod.TypeInterner;

/// 检查包内全部名义类型的 `where` 泛型约束上界合法性（上界不能是非可继承的 `struct`/`enum`/基础类型）。
///
/// 指针内存约定：诊断文本分配于 `state.arena`。
pub fn checkPackageGenerics(
    db: *Database,
    state: *PackageState,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
) db_mod.PlatformError!void {
    const a = state.arena.allocator();

    for (state.defs) |*entry| {
        if (!model_mod.isNominalKind(entry.kind)) continue;
        const nh = state.nominal_headers.get(entry.id.idx) orelse continue;
        if (nh.where_bounds.len == 0) continue;

        const orig = entry.origin orelse continue;
        const fid = orig.fileId();
        const lowered = try db.lower(fid);
        const range = model_mod.memberOriginRange(lowered, orig);

        for (nh.where_bounds) |gb| {
            var class_bound_count: usize = 0;
            for (gb.upper_bounds) |ub| {
                if (ub == TypeInterner.err_ty) continue;
                switch (db.types.get(ub)) {
                    .nominal => |n| {
                        const ub_entry = if (n.def.pkg == state.pkg_id)
                            state.getDef(n.def.idx)
                        else
                            db.getDef(n.def) catch null;
                        if (ub_entry) |ue| {
                            if (ue.kind == .class_) {
                                class_bound_count += 1;
                                if (class_bound_count > 1) {
                                    try emitter.emit(diags, a, fid, range, .typeck, .sema_upper_bound_must_be_class_or_interface);
                                }
                            } else if (ue.kind != .interface_) {
                                try emitter.emit(diags, a, fid, range, .typeck, .sema_upper_bound_must_be_class_or_interface);
                            }
                        }
                    },
                    .type_param => {},
                    else => {
                        try emitter.emit(diags, a, fid, range, .typeck, .sema_upper_bound_must_be_class_or_interface);
                    },
                }
            }
        }
    }
}
