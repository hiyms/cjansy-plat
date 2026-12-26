// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! lint 快速修复公共入口：校验诊断可修复性、按规则装配方案并冻结为 `common.QuickFix` 切片。

const std = @import("std");
const common = @import("common");
const analysis = @import("analysis");
const api = @import("../api.zig");
const registry_mod = @import("../registry.zig");
const schemes = @import("schemes.zig");

/// 修复适用场景；直接复用 `lint/src/api.zig` 的定义。
pub const Applicability = api.Applicability;

/// 面向诊断的候选修复方案类型；直接复用 `lint/src/api.zig` 的定义。
pub const Fix = api.Fix;

/// 按诊断重新推导候选修复方案。
///
/// 外层切片是候选方案，每个方案包含一段面向用户的说明与一组可整批应用的编辑；外层为空
/// 表示没有可用方案，方案内至少有一条编辑。同一方案内的编辑只作用于 `diagnostic.file`，
/// 按当前文本的 `(range.start, range.end)` 升序排列且互不重叠。诊断规则未登记、未标记
/// `fixable`、区间越界或文件不可编辑时返回空外层切片。
///
/// 快速修复方案表仅覆盖内置规则；动态规则在 `RuleRegistry.validate` 中被禁止设置
/// `fixable = true`，即使被发射也不会产出修复方案。
///
/// 指针内存约定：外层切片、每个方案的 `description`、编辑切片与每个 `new_text` 都由
/// `alloc` 分配；调用者按 `description`、`edit.new_text`、编辑切片、外层切片的次序逐层
/// 释放。
pub fn quickFix(
    alloc: std.mem.Allocator,
    diagnostic: common.Diagnostic,
    db: *analysis.Database,
    source_text: []const u8,
) api.LintError![]common.QuickFix {
    const id = diagnostic.id orelse return try alloc.alloc(common.QuickFix, 0);
    const rule = registry_mod.byId(id) orelse return try alloc.alloc(common.QuickFix, 0);
    if (!rule.meta.fixable) return try alloc.alloc(common.QuickFix, 0);

    const file = db.source.get(diagnostic.file) orelse return try alloc.alloc(common.QuickFix, 0);
    if (file.kind != .workspace) return try alloc.alloc(common.QuickFix, 0);
    if (diagnostic.range.start > diagnostic.range.end or diagnostic.range.end > source_text.len) {
        return try alloc.alloc(common.QuickFix, 0);
    }
    // 合成源诊断及其映射到调用点的条目都携带合成源 related 位置，修复应作用于真实源码，
    // 不对宏展开产物或调用点包裹代码生成编辑。
    if (db.source.expansionOrigin(diagnostic.file) != null) return try alloc.alloc(common.QuickFix, 0);
    for (diagnostic.related) |related| {
        const related_file = related.file orelse continue;
        if (db.source.expansionOrigin(related_file) != null) return try alloc.alloc(common.QuickFix, 0);
    }

    return assembleSchemes(alloc, diagnostic, db, source_text);
}

/// 已校验入口：调用方（`analysis/src/fix/QuickFix.zig` 经 lint 桥接）已完成文件可编辑性、
/// 区间落在源码内与合成源限制校验，本函数只检查规则登记与 `fixable` 标记并装配方案；
/// 与 `quickFix` 相同，仅从内置规则表查找可修复规则。
///
/// 指针内存约定与 `quickFix` 相同：外层切片、每个方案的 `description`、编辑切片与每个
/// `new_text` 都由 `alloc` 分配，调用者按 `description`、`edit.new_text`、编辑切片、
/// 外层切片的次序逐层释放。
///
/// 前置条件：`diagnostic.file` 已确认为工作区文件且不属于宏展开合成源，`diagnostic.range`
/// 已确认落在 `source_text` 范围内，`diagnostic.related` 中不包含合成源文件。
///
/// 错误集合：`OutOfMemory` 与 `InvalidRange` 透传，规则装配或回调协议错误映射为
/// `InvalidRuleState`，由调用方统一收敛。
pub fn quickFixValidated(
    alloc: std.mem.Allocator,
    diagnostic: common.Diagnostic,
    db: *analysis.Database,
    source_text: []const u8,
) api.LintError![]common.QuickFix {
    const id = diagnostic.id orelse return try alloc.alloc(common.QuickFix, 0);
    const rule = registry_mod.byId(id) orelse return try alloc.alloc(common.QuickFix, 0);
    if (!rule.meta.fixable) return try alloc.alloc(common.QuickFix, 0);
    return assembleSchemes(alloc, diagnostic, db, source_text);
}

/// 按规则登记装配修复方案并冻结为 `common.QuickFix` 切片。
fn assembleSchemes(
    alloc: std.mem.Allocator,
    diagnostic: common.Diagnostic,
    db: *analysis.Database,
    source_text: []const u8,
) api.LintError![]common.QuickFix {
    var list: schemes.SchemeList = .empty;
    errdefer schemes.deinitSchemes(alloc, &list);
    try schemes.appendSchemes(alloc, diagnostic, db, source_text, &list);

    const frozen = try common.freezeQuickFixSchemes(alloc, &list);
    schemes.deinitSchemes(alloc, &list);
    return frozen;
}

test "Applicability 重导出与无方案诊断返回空切片" {
    const gpa = std.testing.allocator;
    try std.testing.expectEqual(api.Applicability.machine_applicable, Applicability.machine_applicable);
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src = "func f(): Unit {}\n";
    const file = try db.addWorkspaceFile("/fix/api.cj", src, .{});

    const empty = try quickFix(gpa, .{
        .id = null,
        .file = file,
        .range = .{ .start = 0, .end = 1 },
        .severity = .warning,
        .source = .{ .linter = "" },
        .message = "",
    }, &db, src);
    defer gpa.free(empty);
    try std.testing.expectEqual(@as(usize, 0), empty.len);

    const non_fixable = try quickFix(gpa, .{
        .id = "opencj::unused_function_main",
        .file = file,
        .range = .{ .start = 0, .end = 1 },
        .severity = .warning,
        .source = .{ .linter = "opencj::unused_function_main" },
        .message = "",
    }, &db, src);
    defer gpa.free(non_fixable);
    try std.testing.expectEqual(@as(usize, 0), non_fixable.len);

    const out_of_range = try quickFix(gpa, .{
        .id = "opencj::unused_variable",
        .file = file,
        .range = .{ .start = 0, .end = src.len + 1 },
        .severity = .warning,
        .source = .{ .linter = "opencj::unused_variable" },
        .message = "",
    }, &db, src);
    defer gpa.free(out_of_range);
    try std.testing.expectEqual(@as(usize, 0), out_of_range.len);

    const external = try db.addExternalFile("/ext.cj", src, .{});
    const non_workspace = try quickFix(gpa, .{
        .id = "opencj::unused_variable",
        .file = external,
        .range = .{ .start = 0, .end = 1 },
        .severity = .warning,
        .source = .{ .linter = "opencj::unused_variable" },
        .message = "",
    }, &db, src);
    defer gpa.free(non_workspace);
    try std.testing.expectEqual(@as(usize, 0), non_workspace.len);
}

test "合成源相关诊断不产出 lint quickfix" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src = "func f(): Unit {\n    let x = 1\n}\n";
    const file = try db.addWorkspaceFile("/fix/synthetic_caller.cj", src, .{});
    const synthetic = try db.source.addExpansion("let y = 1\n", .{
        .file = file,
        .call_range = .{ .start = 0, .end = 1 },
        .macro_name = "M",
        .expansion_id = 0,
    }, .{});
    const x_start: u32 = @intCast(std.mem.indexOf(u8, src, "x = 1").?);
    const related = [_]common.RelatedInfo{.{
        .file = synthetic,
        .range = .{ .start = 0, .end = 1 },
        .message = "M",
    }};
    const fixes = try quickFix(gpa, .{
        .id = "opencj::unused_variable",
        .file = file,
        .range = .{ .start = x_start, .end = x_start + 1 },
        .severity = .warning,
        .source = .{ .linter = "opencj::unused_variable" },
        .message = "",
        .related = &related,
    }, &db, src);
    defer gpa.free(fixes);
    try std.testing.expectEqual(@as(usize, 0), fixes.len);
}
