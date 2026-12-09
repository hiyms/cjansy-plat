// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 删除不成立的导入声明：顶层语句整行删除，分组导入只删出错子项。

const std = @import("std");
const common = @import("common");
const frontend = @import("frontend");
const db_mod = @import("../db/Database.zig");
const Schemes = @import("Schemes.zig");
const Text = @import("Text.zig");

const Database = db_mod.Database;
const PlatformError = db_mod.PlatformError;

/// 诊断区间命中的导入位置：顶层语句与从顶层分组到命中项的下标路径。
///
/// 路径为空表示命中顶层语句本身；路径非空时每一项是当前分组成员表中的下标。
const Located = struct {
    top: common.ImportItem,
    path: []const usize,
};

/// 嵌套分组的最大层数；更深的导入结构不再参与删除修复。
pub const max_group_depth: usize = 8;

/// 为“导入不成立”类诊断追加删除方案。
///
/// 诊断区间与某条导入语句或分组子项的区间完全相等时产出方案，否则不追加任何方案。
pub fn appendSchemes(
    db: *Database,
    alloc: std.mem.Allocator,
    diagnostic: common.Diagnostic,
    schemes: *Schemes.SchemeList,
) PlatformError!void {
    const lowered = try db.lower(diagnostic.file);
    const content = try db.fileContent(diagnostic.file);
    var path_buf: [max_group_depth]usize = undefined;
    const located = locateImport(lowered, diagnostic.range, &path_buf) orelse return;

    const edit = try removalEdit(alloc, content, located);
    var scheme: Schemes.Scheme = .empty;
    errdefer {
        alloc.free(edit.new_text);
        scheme.deinit(alloc);
    }
    try scheme.append(alloc, edit);
    try schemes.append(alloc, scheme);
}

/// 在 HIR 顶层导入表里递归查找与诊断区间完全相等的语句或嵌套分组子项。
fn locateImport(
    lowered: *const frontend.LoweredFile,
    range: common.TextRange,
    path_buf: *[max_group_depth]usize,
) ?Located {
    for (lowered.hir_file.imports) |item| {
        if (rangeEqual(item.range, range)) return .{ .top = item, .path = &.{} };
        if (findNested(item, range, path_buf, 0)) |depth| {
            return .{ .top = item, .path = path_buf[0..depth] };
        }
    }
    return null;
}

/// 在 `item` 的分组成员里递归查找目标区间，命中时把下标路径写入 `path_buf` 并返回路径长度。
fn findNested(
    item: common.ImportItem,
    range: common.TextRange,
    path_buf: *[max_group_depth]usize,
    depth: usize,
) ?usize {
    const subs = switch (item.kind) {
        .group => |subs| subs,
        else => return null,
    };
    if (depth >= path_buf.len) return null;
    for (subs, 0..) |sub, i| {
        path_buf[depth] = i;
        if (rangeEqual(sub.range, range)) return depth + 1;
        if (findNested(sub, range, path_buf, depth + 1)) |found| return found;
    }
    return null;
}

/// 判断两个区间是否相等。
inline fn rangeEqual(a: common.TextRange, b: common.TextRange) bool {
    return a.start == b.start and a.end == b.end;
}

/// 计算删除编辑：整行可删时连同行首缩进与行尾换行一起删除，否则只删语句本身。
///
/// 命中项是某层的唯一成员时逐层向上退化，直到某个分组仍有多余成员或到顶层语句为止。
fn removalEdit(alloc: std.mem.Allocator, content: []const u8, located: Located) PlatformError!common.Edit {
    const ChainEntry = struct { siblings: []const common.ImportItem, index: usize };
    var chain: [max_group_depth]ChainEntry = undefined;
    var item = located.top;
    for (located.path, 0..) |child_index, level| {
        const subs = switch (item.kind) {
            .group => |subs| subs,
            else => return emptyEdit(alloc, try statementRange(content, located.top.range)),
        };
        if (child_index >= subs.len) return emptyEdit(alloc, try statementRange(content, located.top.range));
        chain[level] = .{ .siblings = subs, .index = child_index };
        item = subs[child_index];
    }

    var level = located.path.len;
    while (level > 0) {
        level -= 1;
        const entry = chain[level];
        if (entry.siblings.len <= 1) continue;
        const sub = entry.siblings[entry.index];
        if (entry.index + 1 < entry.siblings.len) {
            return emptyEdit(alloc, .{ .start = sub.range.start, .end = entry.siblings[entry.index + 1].range.start });
        }
        return emptyEdit(alloc, .{ .start = entry.siblings[entry.index - 1].range.end, .end = sub.range.end });
    }
    return emptyEdit(alloc, try statementRange(content, located.top.range));
}

/// 构造空文本编辑（删除）。
fn emptyEdit(alloc: std.mem.Allocator, range: common.TextRange) PlatformError!common.Edit {
    return .{ .range = range, .new_text = try alloc.alloc(u8, 0) };
}

/// 计算整行删除区间；行首或行尾存在其它内容时退化为只删除语句区间。
fn statementRange(content: []const u8, range: common.TextRange) PlatformError!common.TextRange {
    const line_start = Text.lineStartOf(content, range.start);
    const line_end = Text.lineEndAfter(content, range.end);
    var tail_end = line_end;
    if (tail_end > range.end and content[tail_end - 1] == '\n') tail_end -= 1;
    if (tail_end > range.end and content[tail_end - 1] == '\r') tail_end -= 1;
    if (!Text.isBlankSpan(content, .{ .start = line_start, .end = range.start })) return range;
    if (!Text.isBlankSpan(content, .{ .start = range.end, .end = tail_end })) return range;
    return .{ .start = line_start, .end = line_end };
}

test "顶层导入整行删除" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const app = try db.addWorkspaceFile("/app/main.cj", "package app\nimport no.such.pkg.*\nfunc f() {}\n", .{});
    const item = (try db.lower(app)).hir_file.imports[0];
    var schemes: Schemes.SchemeList = .empty;
    defer Schemes.deinitSchemes(gpa, &schemes);

    try appendSchemes(&db, gpa, .{
        .id = "sema_import_package_unresolved",
        .file = app,
        .range = item.range,
        .severity = .err,
        .source = .name_res,
        .message = "",
    }, &schemes);

    try std.testing.expectEqual(@as(usize, 1), schemes.items.len);
    const edit = schemes.items[0].items[0];
    try std.testing.expectEqual(@as(usize, 0), edit.new_text.len);
    const content = try db.fileContent(app);
    try std.testing.expectEqualStrings("import no.such.pkg.*\n", content[edit.range.start..edit.range.end]);
}

test "分组导入删除首个与末个子项" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const dep = try db.addWorkspaceFile("/dep/lib.cj", "package dep\npublic func ok() {}\n", .{});
    _ = dep;
    const app = try db.addWorkspaceFile("/app/main.cj", "package app\nimport dep.{ok, missing}\n", .{});
    const item = (try db.lower(app)).hir_file.imports[0];
    const subs = switch (item.kind) {
        .group => |subs| subs,
        else => unreachable,
    };
    const content = try db.fileContent(app);

    var first: Schemes.SchemeList = .empty;
    defer Schemes.deinitSchemes(gpa, &first);
    try appendSchemes(&db, gpa, .{
        .id = "sema_import_package_unresolved",
        .file = app,
        .range = subs[0].range,
        .severity = .err,
        .source = .name_res,
        .message = "",
    }, &first);
    try std.testing.expectEqual(@as(usize, 1), first.items.len);
    try std.testing.expectEqualStrings("ok, ", content[first.items[0].items[0].range.start..first.items[0].items[0].range.end]);

    var last: Schemes.SchemeList = .empty;
    defer Schemes.deinitSchemes(gpa, &last);
    try appendSchemes(&db, gpa, .{
        .id = "sema_import_package_unresolved",
        .file = app,
        .range = subs[1].range,
        .severity = .err,
        .source = .name_res,
        .message = "",
    }, &last);
    try std.testing.expectEqual(@as(usize, 1), last.items.len);
    try std.testing.expectEqualStrings(", missing", content[last.items[0].items[0].range.start..last.items[0].items[0].range.end]);
}

test "行尾存在其它内容时只删语句本身" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const app = try db.addWorkspaceFile("/app/main.cj", "package app\nimport no.such.pkg.* import dep.*\n", .{});
    const item = (try db.lower(app)).hir_file.imports[0];
    var schemes: Schemes.SchemeList = .empty;
    defer Schemes.deinitSchemes(gpa, &schemes);

    try appendSchemes(&db, gpa, .{
        .id = "sema_import_package_unresolved",
        .file = app,
        .range = item.range,
        .severity = .err,
        .source = .name_res,
        .message = "",
    }, &schemes);

    const edit = schemes.items[0].items[0];
    const content = try db.fileContent(app);
    try std.testing.expectEqualStrings("import no.such.pkg.*", content[edit.range.start..edit.range.end]);
}

test "分组只剩一个子项时删除整行" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const dep = try db.addWorkspaceFile("/dep/lib.cj", "package dep\npublic func only() {}\n", .{});
    _ = dep;
    const app = try db.addWorkspaceFile("/app/main.cj", "package app\nimport dep.{only}\nfunc f() {}\n", .{});
    const item = (try db.lower(app)).hir_file.imports[0];
    const subs = switch (item.kind) {
        .group => |subs| subs,
        else => unreachable,
    };

    var schemes: Schemes.SchemeList = .empty;
    defer Schemes.deinitSchemes(gpa, &schemes);
    try appendSchemes(&db, gpa, .{
        .id = "sema_import_package_unresolved",
        .file = app,
        .range = subs[0].range,
        .severity = .err,
        .source = .name_res,
        .message = "",
    }, &schemes);

    try std.testing.expectEqual(@as(usize, 1), schemes.items.len);
    const content = try db.fileContent(app);
    const edit = schemes.items[0].items[0];
    try std.testing.expectEqualStrings("import dep.{only}\n", content[edit.range.start..edit.range.end]);
}

test "真实分组子项诊断删除后仅保留其余子项" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    _ = try db.addWorkspaceFile("/dep/lib.cj", "package dep\npublic func ok() {}\n", .{});
    const app = try db.addWorkspaceFile("/app/main.cj", "package app\nimport dep.{ok, missing}\nfunc f() {}\n", .{});
    const diags = try db.allDiagnostics(gpa, app);
    defer gpa.free(diags);
    var target: ?common.Diagnostic = null;
    for (diags) |item| {
        const id = item.id orelse continue;
        if (!std.mem.eql(u8, id, "sema_import_package_unresolved")) continue;
        target = item;
        break;
    }
    try std.testing.expect(target != null);

    var schemes: Schemes.SchemeList = .empty;
    defer Schemes.deinitSchemes(gpa, &schemes);
    try appendSchemes(&db, gpa, target.?, &schemes);
    try std.testing.expectEqual(@as(usize, 1), schemes.items.len);

    try db.updateFile(app, schemes.items[0].items);
    try std.testing.expectEqualStrings("package app\nimport dep.{ok}\nfunc f() {}\n", try db.fileContent(app));
    const after = try db.allDiagnostics(gpa, app);
    defer gpa.free(after);
    try std.testing.expectEqual(@as(usize, 0), after.len);
}

test "诊断区间不匹配任何导入语句时不产出方案" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const app = try db.addWorkspaceFile("/app/main.cj", "package app\nfunc f() {}\n", .{});
    var schemes: Schemes.SchemeList = .empty;
    defer Schemes.deinitSchemes(gpa, &schemes);

    try appendSchemes(&db, gpa, .{
        .id = "sema_import_package_unresolved",
        .file = app,
        .range = .{ .start = 15, .end = 18 },
        .severity = .err,
        .source = .name_res,
        .message = "",
    }, &schemes);
    try std.testing.expectEqual(@as(usize, 0), schemes.items.len);
}
