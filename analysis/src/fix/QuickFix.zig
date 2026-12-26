// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 诊断 quickfix 入口：按诊断 `id` 分派到规则族，并把各规则族产出的方案冻结为 `common.QuickFix` 切片。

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
/// 外层切片是候选方案，每个方案包含一段面向用户的说明与一组可整批应用的编辑；外层为空
/// 表示没有可用方案，方案内至少有一条编辑。同一方案内的编辑只作用于 `diagnostic.file`，
/// 以该文件当前文本为基准、按 `(range.start, range.end)` 升序排列且互不重叠。
/// 诊断 `id` 先由 `Specs.byName` 反查：命中 `Specs` 时由分析侧规则族生成方案，已登记但
/// `switch` 未覆盖的 `id` 返回空切片；`Specs` 未登记的 `id` 经 lint 桥接转发到已校验的
/// lint 修复入口，是否产出方案由 lint 规则登记与 `fixable` 标记决定（未挂载桥接时返回空切片）。
/// 诊断文件不是工作区文件（含只读外部文件、宏展开合成源与预编译视图）、区间非法或任一关联
/// 文件是宏展开合成源时返回空外层切片。工作区文件不携带展开来源，因此无需再单独检查诊断
/// 文件自身的 `expansionOrigin`。
///
/// 指针内存约定：外层切片、每个方案的 `description`、编辑切片与每个 `new_text` 都由
/// `alloc` 分配；调用者按 `description`、`edit.new_text`、编辑切片、外层切片的次序逐层
/// `alloc.free`。
pub fn quickFix(
    db: *Database,
    alloc: std.mem.Allocator,
    diagnostic: common.Diagnostic,
) PlatformError![]common.QuickFix {
    // 诊断文件已压缩为符号态时优先返回 FileCompacted，先于诊断 id 与文件类型检查。
    if (db.source.get(diagnostic.file) == null) return try alloc.alloc(common.QuickFix, 0);
    if (db.file_states.get(diagnostic.file)) |fs| {
        if (fs.residence == .symbol_only) return error.FileCompacted;
    }
    const id = diagnostic.id orelse return try alloc.alloc(common.QuickFix, 0);

    // 诊断必须指向当前可编辑文件，且区间落在文件内容内。
    const file = db.source.get(diagnostic.file) orelse return try alloc.alloc(common.QuickFix, 0);
    if (file.kind != .workspace) return try alloc.alloc(common.QuickFix, 0);
    if (diagnostic.range.start > diagnostic.range.end) return try alloc.alloc(common.QuickFix, 0);
    if (diagnostic.range.end > file.content().len) return try alloc.alloc(common.QuickFix, 0);
    for (diagnostic.related) |related| {
        const related_file = related.file orelse continue;
        if (db.source.expansionOrigin(related_file) != null) return try alloc.alloc(common.QuickFix, 0);
    }

    const spec = specs.byName(id) orelse {
        return db.lintQuickFix(alloc, diagnostic, file.content());
    };

    var schemes: Schemes.QuickFixSchemeList = .empty;
    errdefer Schemes.deinitQuickFixSchemes(alloc, &schemes);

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

    const frozen = try Schemes.freezeQuickFixSchemes(alloc, &schemes);
    Schemes.deinitQuickFixSchemes(alloc, &schemes);
    return frozen;
}

test "quickFix 未挂载 lint 桥接时对未登记规则标识返回空切片" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();
    const src = "func b(): Unit {}\n";
    const file = try db.addWorkspaceFile("/app/quickfix_no_lint.cj", src, .{});
    const fixes = try db.quickFix(gpa, .{
        .id = "opencj::unused_import",
        .file = file,
        .range = .{ .start = 0, .end = 4 },
        .severity = .warning,
        .source = .{ .linter = "opencj::unused_import" },
        .message = "unused import",
    });
    defer gpa.free(fixes);
    try std.testing.expectEqual(@as(usize, 0), fixes.len);
}

test "quickFix 对只读外部文件与预编译视图文件返回空切片" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();
    const src = "class A {}\n";
    const external = try db.addExternalFile("/dep/ext.cj", src, .{});
    const view = try db.addPreloadViewFile(src);
    for ([_]common.FileId{ external, view }) |fid| {
        const fixes = try db.quickFix(gpa, .{
            .id = "sema_undeclared_identifier",
            .file = fid,
            .range = .{ .start = 0, .end = 5 },
            .severity = .err,
            .source = .name_res,
            .message = "undeclared identifier",
        });
        defer gpa.free(fixes);
        try std.testing.expectEqual(@as(usize, 0), fixes.len);
    }
}
