// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 诊断 quickfix 入口：按诊断 `id` 分派到规则族，并把各规则族产出的方案冻结成两层切片。

const std = @import("std");
const common = @import("common");
const db_mod = @import("../db/Database.zig");
const specs = @import("../diag/Specs.zig");
const ImportFixes = @import("ImportFixes.zig");
const ImplFixes = @import("ImplFixes.zig");
const NameFixes = @import("NameFixes.zig");
const Schemes = @import("Schemes.zig");

const Database = db_mod.Database;
const PlatformError = db_mod.PlatformError;

/// 按诊断生成可选修复方案集合。
///
/// 外层切片是候选方案，每个方案是一组可整批应用的编辑；外层为空表示没有可用方案，
/// 方案内至少有一条编辑。同一方案内的编辑只作用于 `diagnostic.file`，以该文件当前文本
/// 为基准、按 `(range.start, range.end)` 升序排列且互不重叠。
///
/// 指针内存约定：外层切片、每个方案的编辑切片与每个 `new_text` 都由 `alloc` 分配；
/// 调用者按 `edit.new_text`、方案切片、外层切片的次序逐层 `alloc.free`。
pub fn quickFix(
    db: *Database,
    alloc: std.mem.Allocator,
    diagnostic: common.Diagnostic,
) PlatformError![][]common.Edit {
    const id = diagnostic.id orelse return try alloc.alloc([]common.Edit, 0);
    const spec = specs.byName(id) orelse return try alloc.alloc([]common.Edit, 0);

    // 诊断必须指向当前可编辑文件，且区间落在文件内容内。
    const file = db.source.get(diagnostic.file) orelse return try alloc.alloc([]common.Edit, 0);
    if (file.kind != .workspace) return try alloc.alloc([]common.Edit, 0);
    if (diagnostic.range.start > diagnostic.range.end) return try alloc.alloc([]common.Edit, 0);
    if (diagnostic.range.end > file.content().len) return try alloc.alloc([]common.Edit, 0);

    var schemes: Schemes.SchemeList = .empty;
    errdefer Schemes.deinitSchemes(alloc, &schemes);

    switch (spec.id) {
        .sema_package_import_self,
        .sema_import_package_unresolved,
        .sema_import_cycle,
        .sema_import_package_inaccessible,
        => try ImportFixes.appendSchemes(db, alloc, diagnostic, &schemes),

        .sema_undeclared_identifier,
        .sema_undeclared_type_name,
        => try NameFixes.appendSchemes(db, alloc, diagnostic, &schemes),

        .sema_interface_member_must_be_implemented,
        .sema_class_need_abstract_modifier_or_func_need_impl,
        .sema_need_member_implementation,
        => try ImplFixes.appendSchemes(db, alloc, diagnostic, &schemes),

        else => {},
    }

    const frozen = try Schemes.freezeSchemes(alloc, &schemes);
    schemes.deinit(alloc);
    return frozen;
}
