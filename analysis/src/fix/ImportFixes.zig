// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 删除不成立的导入声明：复用 `common.import_edit` 的顶层整行与分组子项删除逻辑。

const std = @import("std");
const common = @import("common");
const db_mod = @import("../db/Database.zig");
const Schemes = @import("Schemes.zig");

const Database = db_mod.Database;
const PlatformError = db_mod.PlatformError;

/// 为 `sema_package_import_self`、`sema_import_package_unresolved`、`sema_import_cycle` 与
/// `sema_import_package_inaccessible` 四个导入不成立类诊断追加删除方案。
///
/// 诊断区间与某条导入语句、分组子项或其绑定名区间匹配时产出方案，否则不追加任何方案。
pub fn appendSchemes(
    db: *Database,
    alloc: std.mem.Allocator,
    diagnostic: common.Diagnostic,
    schemes: *Schemes.QuickFixSchemeList,
) PlatformError!void {
    const lowered = try db.lower(diagnostic.file);
    const content = try db.fileContent(diagnostic.file);
    const found = common.deleteImportAtRange(
        content,
        lowered.hir_file.imports,
        diagnostic.range,
    ) orelse return;

    var deletes_statement = false;
    for (lowered.hir_file.imports) |imp| {
        if (found.range.start <= imp.range.start and imp.range.end <= found.range.end) {
            deletes_statement = true;
            break;
        }
    }
    // 删除无法成立或循环的导入是从源文件消除错误的最小编辑，可自动安全应用。
    var scheme: Schemes.QuickFixScheme = .{ .applicability = .machine_applicable };
    errdefer Schemes.deinitQuickFixScheme(alloc, &scheme);
    try Schemes.setQuickFixDescription(alloc, &scheme, if (deletes_statement) "delete import statement" else "delete import item");
    const new_text = try alloc.alloc(u8, 0);
    scheme.edits.append(alloc, .{ .range = found.range, .new_text = new_text }) catch |err| {
        alloc.free(new_text);
        return err;
    };
    try schemes.append(alloc, scheme);
}

test "顶层导入整行删除" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const app = try db.addWorkspaceFile("/app/main.cj", "package app\nimport no.such.pkg.*\nfunc f() {}\n", .{});
    const item = (try db.lower(app)).hir_file.imports[0];
    var schemes: Schemes.QuickFixSchemeList = .empty;
    defer Schemes.deinitQuickFixSchemes(gpa, &schemes);

    try appendSchemes(&db, gpa, .{
        .id = "sema_import_package_unresolved",
        .file = app,
        .range = item.range,
        .severity = .err,
        .source = .name_res,
        .message = "",
    }, &schemes);

    try std.testing.expectEqual(@as(usize, 1), schemes.items.len);
    try std.testing.expectEqual(common.Applicability.machine_applicable, schemes.items[0].applicability);
    try std.testing.expectEqualStrings("delete import statement", schemes.items[0].description);
    const edit = schemes.items[0].edits.items[0];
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

    var first: Schemes.QuickFixSchemeList = .empty;
    defer Schemes.deinitQuickFixSchemes(gpa, &first);
    try appendSchemes(&db, gpa, .{
        .id = "sema_import_package_unresolved",
        .file = app,
        .range = subs[0].range,
        .severity = .err,
        .source = .name_res,
        .message = "",
    }, &first);
    try std.testing.expectEqual(@as(usize, 1), first.items.len);
    try std.testing.expectEqualStrings("ok, ", content[first.items[0].edits.items[0].range.start..first.items[0].edits.items[0].range.end]);

    var last: Schemes.QuickFixSchemeList = .empty;
    defer Schemes.deinitQuickFixSchemes(gpa, &last);
    try appendSchemes(&db, gpa, .{
        .id = "sema_import_package_unresolved",
        .file = app,
        .range = subs[1].range,
        .severity = .err,
        .source = .name_res,
        .message = "",
    }, &last);
    try std.testing.expectEqual(@as(usize, 1), last.items.len);
    try std.testing.expectEqualStrings(", missing", content[last.items[0].edits.items[0].range.start..last.items[0].edits.items[0].range.end]);
}

test "行尾存在其它内容时只删语句本身" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const app = try db.addWorkspaceFile("/app/main.cj", "package app\nimport no.such.pkg.* import dep.*\n", .{});
    const item = (try db.lower(app)).hir_file.imports[0];
    var schemes: Schemes.QuickFixSchemeList = .empty;
    defer Schemes.deinitQuickFixSchemes(gpa, &schemes);

    try appendSchemes(&db, gpa, .{
        .id = "sema_import_package_unresolved",
        .file = app,
        .range = item.range,
        .severity = .err,
        .source = .name_res,
        .message = "",
    }, &schemes);

    const edit = schemes.items[0].edits.items[0];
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

    var schemes: Schemes.QuickFixSchemeList = .empty;
    defer Schemes.deinitQuickFixSchemes(gpa, &schemes);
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
    const edit = schemes.items[0].edits.items[0];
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

    var schemes: Schemes.QuickFixSchemeList = .empty;
    defer Schemes.deinitQuickFixSchemes(gpa, &schemes);
    try appendSchemes(&db, gpa, target.?, &schemes);
    try std.testing.expectEqual(@as(usize, 1), schemes.items.len);

    try db.updateFile(app, schemes.items[0].edits.items);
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
    var schemes: Schemes.QuickFixSchemeList = .empty;
    defer Schemes.deinitQuickFixSchemes(gpa, &schemes);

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
