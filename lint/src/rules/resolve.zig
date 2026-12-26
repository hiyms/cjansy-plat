// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 导入与名称绑定阶段规则：导入冲突与导入被本包声明遮蔽的检测。

const std = @import("std");
const common = @import("common");
const frontend = @import("frontend");
const analysis = @import("analysis");
const api = @import("../api.zig");
const config_mod = @import("../config.zig");
const context_mod = @import("../context.zig");
const directive_mod = @import("../directive.zig");
const registry_mod = @import("../registry.zig");
const sink_mod = @import("../sink.zig");
const support = @import("support.zig");

const Config = config_mod.Config;
const DirectiveStore = directive_mod.DirectiveStore;
const LintContext = context_mod.LintContext;
const LintError = api.LintError;
const RuleContext = api.RuleContext;
const RuleRegistry = registry_mod.RuleRegistry;
const Sink = sink_mod.Sink;

/// 导入冲突规则的规则标识。
pub const conflict_import_rule_id = api.RuleId.suspicious_conflict_import.text();

/// 导入遮蔽规则的规则标识。
pub const shadowed_import_rule_id = api.RuleId.suspicious_shadowed_import.text();

/// 单条导入引入的绑定名及其源码位置。
const ImportBinding = struct {
    name: []const u8,
    name_range: common.TextRange,
};

/// 共享平台错误映射入口；实现位于 `support.zig`。
const mapPlatformError = support.mapPlatformError;

/// 名称绑定阶段回调：按当前规则标识分派到冲突或遮蔽检测。
///
/// 每条规则只发射自身诊断，不再通过冲突规则回调代发遮蔽诊断；runner 按活跃规则逐个调用时
/// 两种规则的诊断都会产出，失败隔离也按各自规则生效。
pub fn onResolveImports(
    ctx: *RuleContext,
    state: *anyopaque,
    rd: *const analysis.FileResolveData,
) LintError!void {
    switch (api.RuleId.fromText(ctx.rule_id) orelse return) {
        .suspicious_conflict_import => return onResolveConflict(ctx, state, rd),
        .suspicious_shadowed_import => return onResolveShadowed(ctx, state, rd),
        else => return,
    }
}

/// 名称绑定阶段回调：检测同一文件多条导入引入同名绑定且目标不同的冲突。
pub fn onResolveConflict(
    ctx: *RuleContext,
    _: *anyopaque,
    rd: *const analysis.FileResolveData,
) LintError!void {
    const lint_ctx = ctx.lint_ctx orelse return;
    const bindings = try collectBindings(ctx, lint_ctx);
    defer ctx.alloc.free(bindings);
    try emitConflictDiagnostics(ctx, lint_ctx, rd, bindings);
}

/// 同包同名顶层声明的汇总信息。
const SamePackageTopEntries = struct {
    /// 首个同包同名顶层声明；不存在时为 `null`。
    first: ?analysis.ExportEntry = null,
    /// 是否全部为函数或宏声明；无同名声明时按 cjc `IsAllFuncDecl` 语义为 `true`。
    all_func: bool = true,
};

/// 查询本包顶层同名声明及其是否全为函数/宏声明。
fn samePackageTopEntries(
    db: *analysis.Database,
    ps: *const analysis.PackageState,
    name_id: analysis.InternedId,
) LintError!SamePackageTopEntries {
    var result: SamePackageTopEntries = .{};
    for (ps.lookupTop(name_id)) |entry| {
        if (entry.is_reexport) continue;
        if (entry.def.pkg != ps.pkg_id) continue;
        if (result.first == null) result.first = entry;
        const def_entry = db.getDef(entry.def) catch |err| return mapPlatformError(err);
        if (def_entry.kind != .func_ and def_entry.kind != .macro_) result.all_func = false;
    }
    return result;
}

/// 按已展平的导入绑定发射同名导入冲突诊断。
///
/// 同一文件内相同简单名重复导入且本包同名声明全为函数时，按出现顺序在第二次及之后报冲突。
fn emitConflictDiagnostics(
    ctx: *RuleContext,
    lint_ctx: *const LintContext,
    rd: *const analysis.FileResolveData,
    bindings: []const ImportBinding,
) LintError!void {
    const ps = lint_ctx.packageState(rd.pkg_id) catch |err| return mapPlatformError(err);
    var first_ranges: std.AutoHashMapUnmanaged(analysis.InternedId, common.TextRange) = .empty;
    defer first_ranges.deinit(ctx.alloc);

    for (bindings) |binding| {
        const name_id = lint_ctx.db.strings.lookup(binding.name) orelse continue;
        const entries = rd.explicit_imports.get(name_id) orelse continue;
        if (entries.len == 0) continue;

        const same_pkg = try samePackageTopEntries(lint_ctx.db, ps, name_id);
        if (!same_pkg.all_func) continue;

        if (first_ranges.get(name_id)) |first_range| {
            const message = std.fmt.allocPrint(
                ctx.alloc,
                "imported decl '{s}' is conflicted with other import",
                .{binding.name},
            ) catch return error.OutOfMemory;
            defer ctx.alloc.free(message);
            const related = [_]common.RelatedInfo{.{
                .file = ctx.file,
                .range = first_range,
                .message = "首次导入该名字的位置",
            }};
            try ctx.emit(.{
                .rule_id = conflict_import_rule_id,
                .file = ctx.file,
                .range = binding.name_range,
                .message = message,
                .related = &related,
            });
        } else {
            first_ranges.put(ctx.alloc, name_id, binding.name_range) catch return error.OutOfMemory;
        }
    }
}

/// 名称绑定阶段回调：检测导入绑定名与本包顶层声明同名的遮蔽情形。
pub fn onResolveShadowed(
    ctx: *RuleContext,
    _: *anyopaque,
    rd: *const analysis.FileResolveData,
) LintError!void {
    const lint_ctx = ctx.lint_ctx orelse return;
    const bindings = try collectBindings(ctx, lint_ctx);
    defer ctx.alloc.free(bindings);
    try emitShadowedDiagnostics(ctx, lint_ctx, rd, bindings);
}

/// 按已展平的导入绑定发射被本包顶层声明遮蔽的导入诊断。
fn emitShadowedDiagnostics(
    ctx: *RuleContext,
    lint_ctx: *const LintContext,
    rd: *const analysis.FileResolveData,
    bindings: []const ImportBinding,
) LintError!void {
    const ps = lint_ctx.packageState(rd.pkg_id) catch |err| return mapPlatformError(err);

    for (bindings) |binding| {
        const name_id = lint_ctx.db.strings.lookup(binding.name) orelse continue;
        const explicit = rd.explicit_imports.get(name_id) orelse continue;
        if (explicit.len == 0) continue;

        const same_pkg = try samePackageTopEntries(lint_ctx.db, ps, name_id);
        const entry = same_pkg.first orelse continue;
        if (same_pkg.all_func) continue;
        const decl_file = entry.source_file orelse ctx.file;
        const decl_rd = if (common.FileId.eql(decl_file, ctx.file))
            rd
        else
            lint_ctx.resolve(decl_file) catch |err| return mapPlatformError(err);
        const source_info = decl_rd.def_source_infos.get(entry.def) orelse continue;

        const message = std.fmt.allocPrint(
            ctx.alloc,
            "imported decl '{s}' is shadowed, it will be ignored by compiler",
            .{binding.name},
        ) catch return error.OutOfMemory;
        defer ctx.alloc.free(message);
        const decl_source = lint_ctx.db.fileContent(source_info.file) catch "";
        const decl_entry = lint_ctx.getDef(entry.def) catch continue;
        const decl_name_text = lint_ctx.db.strings.get(decl_entry.name);
        const decl_name_range = common.nameView(decl_name_text, source_info.name_range, decl_source, false).range;
        const related = [_]common.RelatedInfo{.{
            .file = source_info.file,
            .range = decl_name_range,
            .message = "本包同名顶层声明",
        }};
        try ctx.emit(.{
            .rule_id = shadowed_import_rule_id,
            .file = ctx.file,
            .range = binding.name_range,
            .message = message,
            .related = &related,
        });
    }
}

/// 读取当前文件 HIR 导入项并按源码顺序展开全部活跃的具名与别名绑定。
///
/// 返回切片由 `ctx.alloc` 分配，调用方负责释放；内部名字切片借用自 HIR 源文本。
fn collectBindings(ctx: *RuleContext, lint_ctx: *const LintContext) LintError![]const ImportBinding {
    const lowered = lint_ctx.lower(ctx.file) catch |err| return mapPlatformError(err);
    return collectActiveBindings(ctx.alloc, lint_ctx.db, ctx.file, ctx.source_text, lowered.hir_file.imports);
}

/// 按源码顺序把给定导入项展开为活跃的具名与别名绑定。
///
/// 返回切片由 `alloc` 分配，调用方负责释放；内部名字切片借用自 HIR 源文本。
fn collectActiveBindings(
    alloc: std.mem.Allocator,
    db: *analysis.Database,
    file: common.FileId,
    source_text: []const u8,
    imports: []const common.ImportItem,
) LintError![]const ImportBinding {
    const when_ctx: analysis.platform.Context = .{
        .db = db,
        .file = file,
        .arena = alloc,
    };
    var list: std.ArrayListUnmanaged(ImportBinding) = .empty;
    errdefer list.deinit(alloc);
    try collectImportItems(alloc, when_ctx, source_text, imports, &list);
    std.mem.sort(ImportBinding, list.items, {}, bindingLessThan);
    return list.toOwnedSlice(alloc) catch return error.OutOfMemory;
}

/// 递归展开导入项与分组子项，收集引入的绑定名与源码区间。
fn collectImportItems(
    alloc: std.mem.Allocator,
    when_ctx: analysis.platform.Context,
    source_text: []const u8,
    imports: []const common.ImportItem,
    out: *std.ArrayListUnmanaged(ImportBinding),
) LintError!void {
    for (imports) |imp| {
        const active = analysis.platform.isAnnotationsActive(when_ctx, imp.annotations) catch |err| return mapPlatformError(err);
        if (!active) continue;
        switch (imp.kind) {
            .single => |name| {
                out.append(alloc, .{
                    .name = name.text,
                    .name_range = common.nameView(name.text, name.range, source_text, false).range,
                }) catch return error.OutOfMemory;
            },
            .alias => |alias| {
                out.append(alloc, .{
                    .name = alias.alias.text,
                    .name_range = common.nameView(alias.alias.text, alias.alias.range, source_text, false).range,
                }) catch return error.OutOfMemory;
            },
            .glob => {},
            .group => |items| try collectImportItems(alloc, when_ctx, source_text, items, out),
        }
    }
}

/// 按绑定名区间起点排序导入绑定；起点相同时按区间终点排序。
fn bindingLessThan(_: void, a: ImportBinding, b: ImportBinding) bool {
    if (a.name_range.start != b.name_range.start) return a.name_range.start < b.name_range.start;
    return a.name_range.end < b.name_range.end;
}

/// 查找名称区间精确等于给定区间的导入绑定下标；未找到返回 `null`。
fn bindingIndexAtRange(bindings: []const ImportBinding, range: common.TextRange) ?usize {
    for (bindings, 0..) |binding, idx| {
        if (binding.name_range.start == range.start and binding.name_range.end == range.end) return idx;
    }
    return null;
}

/// 判断给定诊断区间处的导入绑定当前是否仍被本包顶层声明遮蔽。
///
/// 与 `onResolveShadowed` 的判定一致：区间必须精确匹配活跃导入绑定的名字区间，
/// 且本包存在非"全函数/宏"的同名顶层声明。找不到绑定、无同包声明或查询失败时返回 `false`。
pub fn importShadowedStillValid(
    alloc: std.mem.Allocator,
    db: *analysis.Database,
    file: common.FileId,
    lowered: *const frontend.LoweredFile,
    source_text: []const u8,
    range: common.TextRange,
) LintError!bool {
    const rd = db.resolve(file) catch |err| return mapPlatformError(err);
    const ps = db.packageState(rd.pkg_id) catch |err| return mapPlatformError(err);
    const bindings = try collectActiveBindings(alloc, db, file, source_text, lowered.hir_file.imports);
    defer alloc.free(bindings);
    const idx = bindingIndexAtRange(bindings, range) orelse return false;
    const binding = bindings[idx];
    const name_id = db.strings.lookup(binding.name) orelse return false;
    const explicit = rd.explicit_imports.get(name_id) orelse return false;
    if (explicit.len == 0) return false;
    const same_pkg = try samePackageTopEntries(db, ps, name_id);
    if (same_pkg.first == null) return false;
    return !same_pkg.all_func;
}

/// 判断给定诊断区间处的导入绑定当前是否仍构成同名导入冲突。
///
/// 与 `emitConflictDiagnostics` 的判定一致：区间必须精确匹配活跃导入绑定，且在同一绑定名
/// 的排序绑定中不是首个、存在显式导入条目并满足本包同名声明全为函数/宏。条件不成立或查询
/// 失败时返回 `false`，避免误删未冲突导入。
pub fn importConflictStillValid(
    alloc: std.mem.Allocator,
    db: *analysis.Database,
    file: common.FileId,
    lowered: *const frontend.LoweredFile,
    source_text: []const u8,
    range: common.TextRange,
) LintError!bool {
    const rd = db.resolve(file) catch |err| return mapPlatformError(err);
    const ps = db.packageState(rd.pkg_id) catch |err| return mapPlatformError(err);
    const bindings = try collectActiveBindings(alloc, db, file, source_text, lowered.hir_file.imports);
    defer alloc.free(bindings);
    const idx = bindingIndexAtRange(bindings, range) orelse return false;
    const binding = bindings[idx];
    var prior_same_name: usize = 0;
    for (bindings[0..idx]) |other| {
        if (std.mem.eql(u8, other.name, binding.name)) prior_same_name += 1;
    }
    if (prior_same_name == 0) return false;
    const name_id = db.strings.lookup(binding.name) orelse return false;
    const explicit = rd.explicit_imports.get(name_id) orelse return false;
    if (explicit.len == 0) return false;
    const same_pkg = try samePackageTopEntries(db, ps, name_id);
    return same_pkg.all_func;
}

/// 共享测试用诊断发射器状态；实现位于 `support.zig`。
const TestSink = support.TestSink;

test "conflict_import 对两条导入同名不同目标发射后出现的绑定名区间" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    _ = try db.addWorkspaceFile("/p1/a.cj", "package p1\npublic func foo(): Unit {}\n", .{});
    _ = try db.addWorkspaceFile("/p2/a.cj", "package p2\npublic func foo(): Unit {}\n", .{});
    const main_src =
        \\package app
        \\import p1.foo
        \\import p2.foo
        \\func main(): Unit {}
        \\
    ;
    const file = try db.addWorkspaceFile("/app/main.cj", main_src, .{});
    const rd = try db.resolve(file);

    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    var sink = state.sink();
    var state_marker: u8 = 0;
    const lint_ctx: LintContext = .{
        .db = &db,
        .alloc = gpa,
        .config = &state.config,
        .rules = &state.registry,
        .directives = &state.directives,
        .sink = &sink,
    };
    var rc: RuleContext = .{
        .alloc = gpa,
        .lint_ctx = &lint_ctx,
        .sink = &sink,
        .config = &state.config,
        .rules = &state.registry,
        .rule_id = conflict_import_rule_id,
        .phase = .resolve,
        .file = file,
        .version = 0,
        .source_text = main_src,
        .state = @ptrCast(&state_marker),
    };

    try onResolveConflict(&rc, &state_marker, rd);
    try std.testing.expectEqual(@as(usize, 1), state.out.items.len);
    const second_foo_start: u32 = @intCast(std.mem.lastIndexOf(u8, main_src, "foo").?);
    try std.testing.expectEqual(common.TextRange{ .start = second_foo_start, .end = second_foo_start + 3 }, state.out.items[0].range);
    try std.testing.expectEqualStrings(conflict_import_rule_id, state.out.items[0].id.?);
    try std.testing.expectEqualStrings("imported decl 'foo' is conflicted with other import", state.out.items[0].message);
    try std.testing.expectEqual(@as(usize, 1), state.out.items[0].related.len);
    const first_foo_start: u32 = @intCast(std.mem.indexOf(u8, main_src, "foo").?);
    try std.testing.expectEqual(common.TextRange{ .start = first_foo_start, .end = first_foo_start + 3 }, state.out.items[0].related[0].range);
}

test "conflict_import 对别名导入冲突按别名区间发射" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    _ = try db.addWorkspaceFile("/p1/a.cj", "package p1\npublic func foo(): Unit {}\n", .{});
    _ = try db.addWorkspaceFile("/p2/a.cj", "package p2\npublic func foo(): Unit {}\n", .{});
    const main_src =
        \\package app
        \\import p1.foo as pn
        \\import p2.foo as pn
        \\func main(): Unit {}
        \\
    ;
    const file = try db.addWorkspaceFile("/app/alias.cj", main_src, .{});
    const rd = try db.resolve(file);

    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    var sink = state.sink();
    var state_marker: u8 = 0;
    const lint_ctx: LintContext = .{
        .db = &db,
        .alloc = gpa,
        .config = &state.config,
        .rules = &state.registry,
        .directives = &state.directives,
        .sink = &sink,
    };
    var rc: RuleContext = .{
        .alloc = gpa,
        .lint_ctx = &lint_ctx,
        .sink = &sink,
        .config = &state.config,
        .rules = &state.registry,
        .rule_id = conflict_import_rule_id,
        .phase = .resolve,
        .file = file,
        .version = 0,
        .source_text = main_src,
        .state = @ptrCast(&state_marker),
    };

    try onResolveConflict(&rc, &state_marker, rd);
    try std.testing.expectEqual(@as(usize, 1), state.out.items.len);
    const second_pn_start: u32 = @intCast(std.mem.lastIndexOf(u8, main_src, "pn").?);
    try std.testing.expectEqual(common.TextRange{ .start = second_pn_start, .end = second_pn_start + 2 }, state.out.items[0].range);
    try std.testing.expectEqualStrings("imported decl 'pn' is conflicted with other import", state.out.items[0].message);
}

test "shadowed_import 对与本包顶层声明同名的导入发射诊断并指向声明名" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    _ = try db.addWorkspaceFile("/p1/a.cj", "package p1\npublic func foo(): Unit {}\n", .{});
    const main_src =
        \\package app
        \\import p1.foo
        \\var foo: Int64 = 1
        \\
    ;
    const file = try db.addWorkspaceFile("/app/shadow.cj", main_src, .{});
    const rd = try db.resolve(file);

    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    var sink = state.sink();
    var state_marker: u8 = 0;
    const lint_ctx: LintContext = .{
        .db = &db,
        .alloc = gpa,
        .config = &state.config,
        .rules = &state.registry,
        .directives = &state.directives,
        .sink = &sink,
    };
    var rc: RuleContext = .{
        .alloc = gpa,
        .lint_ctx = &lint_ctx,
        .sink = &sink,
        .config = &state.config,
        .rules = &state.registry,
        .rule_id = shadowed_import_rule_id,
        .phase = .resolve,
        .file = file,
        .version = 0,
        .source_text = main_src,
        .state = @ptrCast(&state_marker),
    };

    try onResolveShadowed(&rc, &state_marker, rd);
    try std.testing.expectEqual(@as(usize, 1), state.out.items.len);
    const import_foo_start: u32 = @intCast(std.mem.indexOf(u8, main_src, "foo").?);
    try std.testing.expectEqual(common.TextRange{ .start = import_foo_start, .end = import_foo_start + 3 }, state.out.items[0].range);
    try std.testing.expectEqualStrings(shadowed_import_rule_id, state.out.items[0].id.?);
    try std.testing.expectEqualStrings("imported decl 'foo' is shadowed, it will be ignored by compiler", state.out.items[0].message);
    try std.testing.expectEqual(@as(usize, 1), state.out.items[0].related.len);
    const local_foo_start: u32 = @intCast(std.mem.lastIndexOf(u8, main_src, "foo").?);
    try std.testing.expectEqual(common.TextRange{ .start = local_foo_start, .end = local_foo_start + 3 }, state.out.items[0].related[0].range);
}

test "shadowed_import 忽略无同名本包声明的导入" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    _ = try db.addWorkspaceFile("/p1/a.cj", "package p1\npublic func foo(): Unit {}\n", .{});
    const main_src =
        \\package app
        \\import p1.foo
        \\var bar: Int64 = 1
        \\
    ;
    const file = try db.addWorkspaceFile("/app/no_shadow.cj", main_src, .{});
    const rd = try db.resolve(file);

    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    var sink = state.sink();
    var state_marker: u8 = 0;
    const lint_ctx: LintContext = .{
        .db = &db,
        .alloc = gpa,
        .config = &state.config,
        .rules = &state.registry,
        .directives = &state.directives,
        .sink = &sink,
    };
    var rc: RuleContext = .{
        .alloc = gpa,
        .lint_ctx = &lint_ctx,
        .sink = &sink,
        .config = &state.config,
        .rules = &state.registry,
        .rule_id = shadowed_import_rule_id,
        .phase = .resolve,
        .file = file,
        .version = 0,
        .source_text = main_src,
        .state = @ptrCast(&state_marker),
    };

    try onResolveShadowed(&rc, &state_marker, rd);
    try std.testing.expectEqual(@as(usize, 0), state.out.items.len);
}

test "onResolveImports 按规则标识独立分派冲突与遮蔽诊断" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    _ = try db.addWorkspaceFile("/p1/a.cj", "package p1\npublic func foo(): Unit {}\npublic var bar: Int64 = 1\n", .{});
    _ = try db.addWorkspaceFile("/p2/a.cj", "package p2\npublic func foo(): Unit {}\n", .{});
    const main_src =
        \\package app
        \\import p1.foo
        \\import p2.foo
        \\import p1.bar
        \\var bar: Int64 = 1
        \\
    ;
    const file = try db.addWorkspaceFile("/app/main.cj", main_src, .{});
    const rd = try db.resolve(file);

    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    var sink = state.sink();
    var state_marker: u8 = 0;
    const lint_ctx: LintContext = .{
        .db = &db,
        .alloc = gpa,
        .config = &state.config,
        .rules = &state.registry,
        .directives = &state.directives,
        .sink = &sink,
    };
    var rc: RuleContext = .{
        .alloc = gpa,
        .lint_ctx = &lint_ctx,
        .sink = &sink,
        .config = &state.config,
        .rules = &state.registry,
        .rule_id = conflict_import_rule_id,
        .phase = .resolve,
        .file = file,
        .version = 0,
        .source_text = main_src,
        .state = @ptrCast(&state_marker),
    };

    try onResolveImports(&rc, &state_marker, rd);
    try std.testing.expectEqual(@as(usize, 1), state.out.items.len);
    try std.testing.expectEqualStrings(conflict_import_rule_id, state.out.items[0].id.?);

    rc.rule_id = shadowed_import_rule_id;
    try onResolveImports(&rc, &state_marker, rd);
    try std.testing.expectEqual(@as(usize, 2), state.out.items.len);
    try std.testing.expectEqualStrings(conflict_import_rule_id, state.out.items[0].id.?);
    try std.testing.expectEqualStrings(shadowed_import_rule_id, state.out.items[1].id.?);
}

test "conflict_import 对相同目标的重复具名导入按第二次出现发射冲突" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    _ = try db.addWorkspaceFile("/p1/a.cj", "package p1\npublic func foo(): Unit {}\n", .{});
    const main_src =
        \\package app
        \\import p1.foo
        \\import p1.foo
        \\func main(): Unit {}
        \\
    ;
    const file = try db.addWorkspaceFile("/app/dup.cj", main_src, .{});
    const rd = try db.resolve(file);

    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    var sink = state.sink();
    var state_marker: u8 = 0;
    const lint_ctx: LintContext = .{
        .db = &db,
        .alloc = gpa,
        .config = &state.config,
        .rules = &state.registry,
        .directives = &state.directives,
        .sink = &sink,
    };
    var rc: RuleContext = .{
        .alloc = gpa,
        .lint_ctx = &lint_ctx,
        .sink = &sink,
        .config = &state.config,
        .rules = &state.registry,
        .rule_id = conflict_import_rule_id,
        .phase = .resolve,
        .file = file,
        .version = 0,
        .source_text = main_src,
        .state = @ptrCast(&state_marker),
    };

    try onResolveConflict(&rc, &state_marker, rd);
    try std.testing.expectEqual(@as(usize, 1), state.out.items.len);
    const second_foo_start: u32 = @intCast(std.mem.lastIndexOf(u8, main_src, "foo").?);
    try std.testing.expectEqual(common.TextRange{ .start = second_foo_start, .end = second_foo_start + 3 }, state.out.items[0].range);
    try std.testing.expectEqualStrings("imported decl 'foo' is conflicted with other import", state.out.items[0].message);
}

test "shadowed_import 对本包同名声明全为函数重载时不发射并交由冲突规则处理" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    _ = try db.addWorkspaceFile("/p1/a.cj", "package p1\npublic func test(): Unit {}\n", .{});
    _ = try db.addWorkspaceFile("/p2/a.cj", "package p2\npublic func test(a: Int64): Unit {}\n", .{});
    const main_src =
        \\package app
        \\import p1.test as f
        \\import p2.test as f
        \\func f(a: Int64, b: Int64): Unit {}
        \\func main(): Unit { f(1, 1) }
        \\
    ;
    const file = try db.addWorkspaceFile("/app/func_conflict.cj", main_src, .{});
    const rd = try db.resolve(file);

    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    var sink = state.sink();
    var state_marker: u8 = 0;
    const lint_ctx: LintContext = .{
        .db = &db,
        .alloc = gpa,
        .config = &state.config,
        .rules = &state.registry,
        .directives = &state.directives,
        .sink = &sink,
    };
    var rc: RuleContext = .{
        .alloc = gpa,
        .lint_ctx = &lint_ctx,
        .sink = &sink,
        .config = &state.config,
        .rules = &state.registry,
        .rule_id = conflict_import_rule_id,
        .phase = .resolve,
        .file = file,
        .version = 0,
        .source_text = main_src,
        .state = @ptrCast(&state_marker),
    };

    try onResolveImports(&rc, &state_marker, rd);
    try std.testing.expectEqual(@as(usize, 1), state.out.items.len);
    try std.testing.expectEqualStrings(conflict_import_rule_id, state.out.items[0].id.?);
    const second_f_start: u32 = @intCast(std.mem.lastIndexOf(u8, main_src, "as f").? + 3);
    try std.testing.expectEqual(common.TextRange{ .start = second_f_start, .end = second_f_start + 1 }, state.out.items[0].range);
}
