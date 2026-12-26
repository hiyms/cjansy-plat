// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 未定义名字的修复：补导入（顶层符号或枚举类型）与就近更正。

const std = @import("std");
const common = @import("common");
const ids = @import("../ids.zig");
const db_mod = @import("../db/Database.zig");
const pkg_state_mod = @import("../db/PackageState.zig");
const string_interner_mod = @import("../interner/StringInterner.zig");
const specs = @import("../diag/Specs.zig");
const access_mod = @import("../resolve/access.zig");
const Imports = @import("Imports.zig");
const Schemes = @import("Schemes.zig");
const Text = @import("Text.zig");

const Database = db_mod.Database;
const InternedId = ids.InternedId;
const PackageId = ids.PackageId;
const PackageRelation = string_interner_mod.PackageRelation;
const PackageState = pkg_state_mod.PackageState;
const PlatformError = db_mod.PlatformError;
const SymbolKind = ids.SymbolKind;

/// 一条补导入候选：目标包与真正要写进 `import` 的名字。
const ImportPlan = struct {
    pkg: PackageId,
    name: []const u8,
};

/// 为“未定义名字”类诊断追加方案：先补导入，再就近更正。
///
/// 补导入只在候选包恰有一个时产出，标记为 `.machine_applicable`；就近更正只在可见符号里
/// 存在唯一最小码点编辑距离（1 到 2）的候选时产出，因可能猜错作者意图标记为
/// `.maybe_incorrect`。两个方案互相独立，可以同时存在。
pub fn appendSchemes(
    db: *Database,
    alloc: std.mem.Allocator,
    diagnostic: common.Diagnostic,
    schemes: *Schemes.QuickFixSchemeList,
) PlatformError!void {
    const spec = specs.byName(diagnostic.id.?) orelse return;
    const content = try db.fileContent(diagnostic.file);
    const range = diagnostic.range;
    if (!Text.isIdentifierSpan(content, range)) return;
    if (Text.prevNonSpace(content, range.start)) |prev| {
        if (prev == '.' or prev == '@') return;
    }
    const is_type_position = spec.id == .sema_undeclared_type_name;
    const written = content[range.start..range.end];

    try appendImportScheme(db, alloc, diagnostic, written, is_type_position, schemes);
    try appendRenameScheme(db, alloc, diagnostic, written, is_type_position, schemes);
}

/// 追加补导入方案：候选包恰有一个时写入一条导入语句，方案适用度为 `.machine_applicable`。
fn appendImportScheme(
    db: *Database,
    alloc: std.mem.Allocator,
    diagnostic: common.Diagnostic,
    written: []const u8,
    is_type_position: bool,
    schemes: *Schemes.QuickFixSchemeList,
) PlatformError!void {
    var packages: std.ArrayListUnmanaged(PackageId) = .empty;
    defer packages.deinit(db.gpa);
    try collectCandidatePackages(db, &packages);

    var plans: std.ArrayListUnmanaged(ImportPlan) = .empty;
    defer plans.deinit(db.gpa);

    const rd = try db.resolve(diagnostic.file);
    for (packages.items) |pkg| {
        if (pkg == rd.pkg_id) continue;
        // 候选包是被动枚举来的，与本次诊断无关的包构建失败不终止修复；内存耗尽仍需上抛。
        const ps = db.packageState(pkg) catch |err| switch (err) {
            error.OutOfMemory, error.FileCompacted => return err,
            else => continue,
        };
        if (!access_mod.canImportPackage(&db.pkg_interner, rd.pkg_id, pkg, ps.pkg_vis)) continue;
        const rel = db.pkg_interner.relation(rd.pkg_id, pkg);
        if (try topLevelPlan(db, ps, rel, written, is_type_position)) |plan| {
            try appendPlan(db, &plans, plan);
            continue;
        }
        if (is_type_position) continue;
        if (try enumCtorPlan(db, ps, rel, written)) |plan| try appendPlan(db, &plans, plan);
    }

    if (db.config.preload_provider) |prov| {
        const matches = try prov.vtable.searchExportedSymbols(prov.ptr, db, written, db.gpa);
        defer db.gpa.free(matches);
        for (matches) |match| {
            if (!std.mem.eql(u8, db.strings.get(match.name), written)) continue;
            if (match.pkg == rd.pkg_id) continue;
            if (is_type_position and !isTypeKind(match.kind)) continue;
            const ps = db.packageState(match.pkg) catch |err| switch (err) {
                error.OutOfMemory, error.FileCompacted => return err,
                else => continue,
            };
            if (!access_mod.canImportPackage(&db.pkg_interner, rd.pkg_id, match.pkg, ps.pkg_vis)) continue;
            const rel = db.pkg_interner.relation(rd.pkg_id, match.pkg);
            var visible = false;
            for (ps.lookupTop(match.name)) |entry| {
                if (!access_mod.isVisibleInRelation(entry.vis, rel)) continue;
                visible = true;
                break;
            }
            if (!visible) continue;
            try appendPlan(db, &plans, .{ .pkg = match.pkg, .name = written });
        }
    }

    if (plans.items.len != 1) return;
    const plan = plans.items[0];
    var scheme: Schemes.QuickFixScheme = .{ .applicability = .machine_applicable };
    errdefer Schemes.deinitQuickFixScheme(alloc, &scheme);
    const description = try std.fmt.allocPrint(alloc, "add import for `{s}`", .{plan.name});
    Schemes.setQuickFixDescriptionOwned(alloc, &scheme, description);
    try Imports.appendImportEdits(db, alloc, diagnostic.file, &.{.{ .pkg = plan.pkg, .name = plan.name }}, &scheme.edits);
    if (scheme.edits.items.len == 0) {
        Schemes.deinitQuickFixScheme(alloc, &scheme);
        return;
    }
    try schemes.append(alloc, scheme);
}

/// 收集可导入的候选包：已登记文件所属包与已加载包，按首次出现顺序去重。
fn collectCandidatePackages(db: *Database, out: *std.ArrayListUnmanaged(PackageId)) PlatformError!void {
    var it = db.source.iterator();
    while (it.next()) |entry| {
        if (db.isPreloadViewFile(entry.id)) continue;
        const pkg = try db.packageOfFile(entry.id);
        var exists = false;
        for (out.items) |existing| {
            if (existing == pkg) {
                exists = true;
                break;
            }
        }
        if (!exists) try out.append(db.gpa, pkg);
    }
    var pkg_it = db.packages.iterator();
    while (pkg_it.next()) |kv| {
        var exists = false;
        for (out.items) |existing| {
            if (existing == kv.key_ptr.*) {
                exists = true;
                break;
            }
        }
        if (!exists) try out.append(db.gpa, kv.key_ptr.*);
    }
}

/// 按顶层符号查一条补导入候选；类型位置只接受类型类符号。
fn topLevelPlan(
    db: *Database,
    ps: *const PackageState,
    rel: PackageRelation,
    written: []const u8,
    is_type_position: bool,
) PlatformError!?ImportPlan {
    const name_id = db.strings.lookup(written) orelse return null;
    for (ps.lookupTop(name_id)) |entry| {
        if (!access_mod.isVisibleInRelation(entry.vis, rel)) continue;
        const de = try db.getDef(entry.def);
        if (is_type_position and !isTypeKind(de.kind)) continue;
        return .{ .pkg = ps.pkg_id, .name = written };
    }
    return null;
}

/// 按枚举构造器查一条补导入候选：导入的名字是所属枚举类型，构造器随类型导入即可不加前缀使用。
fn enumCtorPlan(
    db: *Database,
    ps: *const PackageState,
    rel: PackageRelation,
    written: []const u8,
) PlatformError!?ImportPlan {
    const name_id = db.strings.lookup(written) orelse return null;
    const ctors = ps.enum_ctors.get(name_id) orelse return null;
    var found: ?ImportPlan = null;
    for (ctors) |ctor| {
        const entry = try db.getDef(ctor);
        if (!access_mod.isVisibleInRelation(entry.effective_vis, rel)) continue;
        const enum_def = entry.owner orelse continue;
        const enum_entry = try db.getDef(enum_def);
        const enum_name_id = enum_entry.name;
        var exported = false;
        for (ps.lookupTop(enum_name_id)) |already_exported| {
            if (!ids.DefId.eql(already_exported.def, enum_def)) continue;
            if (!access_mod.isVisibleInRelation(already_exported.vis, rel)) continue;
            exported = true;
            break;
        }
        if (!exported) continue;
        if (found != null) return null;
        found = .{ .pkg = ps.pkg_id, .name = db.strings.get(enum_name_id) };
    }
    return found;
}

/// 追加一条候选并去重。
fn appendPlan(db: *Database, plans: *std.ArrayListUnmanaged(ImportPlan), plan: ImportPlan) PlatformError!void {
    for (plans.items) |existing| {
        if (existing.pkg == plan.pkg and std.mem.eql(u8, existing.name, plan.name)) return;
    }
    try plans.append(db.gpa, plan);
}

/// 判断符号种类是否可作为类型名导入。
fn isTypeKind(kind: SymbolKind) bool {
    return switch (kind) {
        .class_, .struct_, .enum_, .interface_, .type_alias, .builtin_type => true,
        else => false,
    };
}

/// 判断符号种类是否可作为普通标识符的更正候选。
fn isRenameCandidate(kind: SymbolKind) bool {
    return switch (kind) {
        .package, .module, .extend_, .constructor, .primary_ctor, .finalizer => false,
        else => true,
    };
}

/// 追加就近更正方案：取可见符号里唯一最小码点编辑距离（1 到 2）的候选作为替换文本。
///
/// 最近名称可能不符合作者意图，方案适用度为 `.maybe_incorrect`。
fn appendRenameScheme(
    db: *Database,
    alloc: std.mem.Allocator,
    diagnostic: common.Diagnostic,
    written: []const u8,
    is_type_position: bool,
    schemes: *Schemes.QuickFixSchemeList,
) PlatformError!void {
    const scope_view = (try db.scopeAt(diagnostic.file, diagnostic.range.start)) orelse return;
    const visible = try scope_view.collectVisibleSymbols(db.gpa, diagnostic.range.start);
    defer db.gpa.free(visible);

    var best_label: ?[]const u8 = null;
    var best_distance: usize = 3;
    var ambiguous = false;
    for (visible) |candidate| {
        if (is_type_position) {
            if (!isTypeKind(candidate.kind)) continue;
        } else if (!isRenameCandidate(candidate.kind)) continue;
        if (std.mem.eql(u8, candidate.label, written)) continue;
        const distance = Text.codePointEditDistance(written, candidate.label, 2);
        if (distance > 2) continue;
        if (distance < best_distance) {
            best_distance = distance;
            best_label = candidate.label;
            ambiguous = false;
        } else if (distance == best_distance) {
            if (best_label) |label| {
                if (!std.mem.eql(u8, label, candidate.label)) ambiguous = true;
            }
        }
    }
    if (best_label == null or ambiguous) return;

    var scheme: Schemes.QuickFixScheme = .{ .applicability = .maybe_incorrect };
    errdefer Schemes.deinitQuickFixScheme(alloc, &scheme);
    const description = try std.fmt.allocPrint(alloc, "replace `{s}` with `{s}`", .{ written, best_label.? });
    Schemes.setQuickFixDescriptionOwned(alloc, &scheme, description);
    const replacement = try alloc.dupe(u8, best_label.?);
    scheme.edits.append(alloc, .{
        .range = diagnostic.range,
        .new_text = replacement,
    }) catch |err| {
        alloc.free(replacement);
        return err;
    };
    try schemes.append(alloc, scheme);
}

test "唯一导出包命中时补具名导入" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    _ = try db.addWorkspaceFile("/dep/lib.cj", "package dep\npublic func helper() {}\n", .{});
    const app = try db.addWorkspaceFile("/app/main.cj", "package app\nfunc f() { helper() }\n", .{});
    const span = sourceSpan(try db.fileContent(app), "helper()", 6);

    var schemes: Schemes.QuickFixSchemeList = .empty;
    defer Schemes.deinitQuickFixSchemes(gpa, &schemes);
    try appendSchemes(&db, gpa, .{
        .id = "sema_undeclared_identifier",
        .file = app,
        .range = span,
        .severity = .err,
        .source = .name_res,
        .message = "",
    }, &schemes);

    try std.testing.expectEqual(@as(usize, 1), schemes.items.len);
    try std.testing.expectEqual(common.Applicability.machine_applicable, schemes.items[0].applicability);
    try std.testing.expectEqualStrings("add import for `helper`", schemes.items[0].description);
    try std.testing.expectEqualStrings("import dep.helper\n", schemes.items[0].edits.items[0].new_text);
}

test "多个包导出同名符号时不补导入" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    _ = try db.addWorkspaceFile("/a/lib.cj", "package a\npublic func helper() {}\n", .{});
    _ = try db.addWorkspaceFile("/b/lib.cj", "package b\npublic func helper() {}\n", .{});
    const app = try db.addWorkspaceFile("/app/main.cj", "package app\nfunc f() { helper() }\n", .{});
    const span = sourceSpan(try db.fileContent(app), "helper()", 6);

    var schemes: Schemes.QuickFixSchemeList = .empty;
    defer Schemes.deinitQuickFixSchemes(gpa, &schemes);
    try appendSchemes(&db, gpa, .{
        .id = "sema_undeclared_identifier",
        .file = app,
        .range = span,
        .severity = .err,
        .source = .name_res,
        .message = "",
    }, &schemes);
    try std.testing.expectEqual(@as(usize, 0), schemes.items.len);
}

test "枚举构造器按枚举类型导入" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    _ = try db.addWorkspaceFile("/dep/lib.cj", "package dep\npublic enum Color { Red, Green }\n", .{});
    const app = try db.addWorkspaceFile("/app/main.cj", "package app\nfunc f() { Red }\n", .{});
    const span = sourceSpan(try db.fileContent(app), "Red }", 3);

    var schemes: Schemes.QuickFixSchemeList = .empty;
    defer Schemes.deinitQuickFixSchemes(gpa, &schemes);
    try appendSchemes(&db, gpa, .{
        .id = "sema_undeclared_identifier",
        .file = app,
        .range = span,
        .severity = .err,
        .source = .name_res,
        .message = "",
    }, &schemes);

    try std.testing.expectEqual(@as(usize, 1), schemes.items.len);
    try std.testing.expectEqualStrings("import dep.Color\n", schemes.items[0].edits.items[0].new_text);
}

test "类型位置不接受枚举构造器与函数" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    _ = try db.addWorkspaceFile("/dep/lib.cj", "package dep\npublic enum Color { Red }\npublic func helper() {}\n", .{});
    const app = try db.addWorkspaceFile("/app/main.cj", "package app\nfunc f(x: Red) {}\n", .{});
    const span = sourceSpan(try db.fileContent(app), "Red)", 3);

    var schemes: Schemes.QuickFixSchemeList = .empty;
    defer Schemes.deinitQuickFixSchemes(gpa, &schemes);
    try appendSchemes(&db, gpa, .{
        .id = "sema_undeclared_type_name",
        .file = app,
        .range = span,
        .severity = .err,
        .source = .name_res,
        .message = "",
    }, &schemes);
    try std.testing.expectEqual(@as(usize, 0), schemes.items.len);
}

test "补导入与就近更正同时产出" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    _ = try db.addWorkspaceFile("/dep/lib.cj", "package dep\npublic func helper() {}\n", .{});
    const app = try db.addWorkspaceFile(
        "/app/main.cj",
        "package app\nfunc f() {\n    func helpe() {}\n    helper()\n}\n",
        .{},
    );
    const span = sourceSpan(try db.fileContent(app), "helper(", 6);

    var schemes: Schemes.QuickFixSchemeList = .empty;
    defer Schemes.deinitQuickFixSchemes(gpa, &schemes);
    try appendSchemes(&db, gpa, .{
        .id = "sema_undeclared_identifier",
        .file = app,
        .range = span,
        .severity = .err,
        .source = .name_res,
        .message = "",
    }, &schemes);

    try std.testing.expectEqual(@as(usize, 2), schemes.items.len);
    try std.testing.expectEqual(common.Applicability.machine_applicable, schemes.items[0].applicability);
    try std.testing.expectEqual(common.Applicability.maybe_incorrect, schemes.items[1].applicability);
    try std.testing.expectEqualStrings("add import for `helper`", schemes.items[0].description);
    try std.testing.expectEqualStrings("import dep.helper\n", schemes.items[0].edits.items[0].new_text);
    try std.testing.expectEqualStrings("replace `helper` with `helpe`", schemes.items[1].description);
    try std.testing.expectEqualStrings("helpe", schemes.items[1].edits.items[0].new_text);
    try std.testing.expectEqual(span.start, schemes.items[1].edits.items[0].range.start);
    try std.testing.expectEqual(span.end, schemes.items[1].edits.items[0].range.end);
}

test "类型位置按唯一导出类型补具名导入" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    _ = try db.addWorkspaceFile("/dep/lib.cj", "package dep\npublic class Widget {}\n", .{});
    const app = try db.addWorkspaceFile("/app/main.cj", "package app\nfunc f(x: Widget) {}\n", .{});
    const span = sourceSpan(try db.fileContent(app), "Widget)", 6);

    var schemes: Schemes.QuickFixSchemeList = .empty;
    defer Schemes.deinitQuickFixSchemes(gpa, &schemes);
    try appendSchemes(&db, gpa, .{
        .id = "sema_undeclared_type_name",
        .file = app,
        .range = span,
        .severity = .err,
        .source = .name_res,
        .message = "",
    }, &schemes);

    try std.testing.expectEqual(@as(usize, 1), schemes.items.len);
    try std.testing.expectEqual(common.Applicability.machine_applicable, schemes.items[0].applicability);
    try std.testing.expectEqualStrings("import dep.Widget\n", schemes.items[0].edits.items[0].new_text);
}

test "编辑距离超过阈值时不产出更正方案" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const app = try db.addWorkspaceFile("/app/main.cj", "package app\nlet count = 1\nfunc main() { ct }\n", .{});
    const span = sourceSpan(try db.fileContent(app), "ct }", 2);

    var schemes: Schemes.QuickFixSchemeList = .empty;
    defer Schemes.deinitQuickFixSchemes(gpa, &schemes);
    try appendSchemes(&db, gpa, .{
        .id = "sema_undeclared_identifier",
        .file = app,
        .range = span,
        .severity = .err,
        .source = .name_res,
        .message = "",
    }, &schemes);
    try std.testing.expectEqual(@as(usize, 0), schemes.items.len);
}

test "宏名与点分成员不产出方案" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const app = try db.addWorkspaceFile("/app/main.cj", "package app\nfunc f() {\n    @Missing\n    x.Missing\n}\n", .{});
    const content = try db.fileContent(app);

    var at_schemes: Schemes.QuickFixSchemeList = .empty;
    defer Schemes.deinitQuickFixSchemes(gpa, &at_schemes);
    const at_span = sourceSpan(content, "Missing\n", 7);
    try appendSchemes(&db, gpa, .{
        .id = "sema_undeclared_identifier",
        .file = app,
        .range = at_span,
        .severity = .err,
        .source = .name_res,
        .message = "",
    }, &at_schemes);
    try std.testing.expectEqual(@as(usize, 0), at_schemes.items.len);

    var dot_schemes: Schemes.QuickFixSchemeList = .empty;
    defer Schemes.deinitQuickFixSchemes(gpa, &dot_schemes);
    const dot_span = sourceSpan(content, "Missing\n}\n", 7);
    try appendSchemes(&db, gpa, .{
        .id = "sema_undeclared_identifier",
        .file = app,
        .range = dot_span,
        .severity = .err,
        .source = .name_res,
        .message = "",
    }, &dot_schemes);
    try std.testing.expectEqual(@as(usize, 0), dot_schemes.items.len);
}

test "同一包内两个枚举同名构造器时不补导入" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    _ = try db.addWorkspaceFile(
        "/dep/lib.cj",
        "package dep\npublic enum Color { Red }\npublic enum Light { Red }\n",
        .{},
    );
    const app = try db.addWorkspaceFile("/app/main.cj", "package app\nfunc f() { Red }\n", .{});
    const span = sourceSpan(try db.fileContent(app), "Red }", 3);

    var schemes: Schemes.QuickFixSchemeList = .empty;
    defer Schemes.deinitQuickFixSchemes(gpa, &schemes);
    try appendSchemes(&db, gpa, .{
        .id = "sema_undeclared_identifier",
        .file = app,
        .range = span,
        .severity = .err,
        .source = .name_res,
        .message = "",
    }, &schemes);
    try std.testing.expectEqual(@as(usize, 0), schemes.items.len);
}

test "internal 包与当前包无关系时不补导入" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    _ = try db.addWorkspaceFile("/dep/lib.cj", "internal package org.dep\npublic func helper() {}\n", .{});
    const app = try db.addWorkspaceFile("/app/main.cj", "package app\nfunc f() { helper() }\n", .{});
    const span = sourceSpan(try db.fileContent(app), "helper()", 6);

    var schemes: Schemes.QuickFixSchemeList = .empty;
    defer Schemes.deinitQuickFixSchemes(gpa, &schemes);
    try appendSchemes(&db, gpa, .{
        .id = "sema_undeclared_identifier",
        .file = app,
        .range = span,
        .severity = .err,
        .source = .name_res,
        .message = "",
    }, &schemes);
    try std.testing.expectEqual(@as(usize, 0), schemes.items.len);
}

test "上一行注释以点或 @ 结尾不影响下一行未定义标识符产出方案" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    _ = try db.addWorkspaceFile("/dep/lib.cj", "package dep\npublic func helper() {}\n", .{});
    const app = try db.addWorkspaceFile(
        "/app/comment_prev.cj",
        "package app\nfunc f() {\n    // trailing dot.\n    helper()\n    // trailing at @\n    helper()\n}\n",
        .{},
    );
    const content = try db.fileContent(app);
    const first_start: u32 = @intCast(std.mem.indexOf(u8, content, "helper()").?);
    const first_span: common.TextRange = .{ .start = first_start, .end = first_start + 6 };
    const second_index = std.mem.indexOfPos(u8, content, first_start + 6, "helper()") orelse return error.TestUnexpectedResult;
    const second_start: u32 = @intCast(second_index);
    const second_span: common.TextRange = .{ .start = second_start, .end = second_start + 6 };

    var first_schemes: Schemes.QuickFixSchemeList = .empty;
    defer Schemes.deinitQuickFixSchemes(gpa, &first_schemes);
    try appendSchemes(&db, gpa, .{
        .id = "sema_undeclared_identifier",
        .file = app,
        .range = first_span,
        .severity = .err,
        .source = .name_res,
        .message = "",
    }, &first_schemes);
    try std.testing.expectEqual(@as(usize, 1), first_schemes.items.len);
    try std.testing.expectEqualStrings("add import for `helper`", first_schemes.items[0].description);

    var second_schemes: Schemes.QuickFixSchemeList = .empty;
    defer Schemes.deinitQuickFixSchemes(gpa, &second_schemes);
    try appendSchemes(&db, gpa, .{
        .id = "sema_undeclared_identifier",
        .file = app,
        .range = second_span,
        .severity = .err,
        .source = .name_res,
        .message = "",
    }, &second_schemes);
    try std.testing.expectEqual(@as(usize, 1), second_schemes.items.len);
    try std.testing.expectEqualStrings("add import for `helper`", second_schemes.items[0].description);
}

/// 返回 `needle` 在 `content` 中首次出现处、长度为 `len` 的区间（仅用于构造诊断区间）。
fn sourceSpan(content: []const u8, needle: []const u8, len: u32) common.TextRange {
    const start: u32 = @intCast(std.mem.indexOf(u8, content, needle).?);
    return .{ .start = start, .end = start + len };
}
