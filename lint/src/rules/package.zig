// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 包级阶段规则：跨文件导入使用汇总与 `opencj::unused_import` 诊断发射。

const std = @import("std");
const common = @import("common");
const frontend = @import("frontend");
const analysis = @import("analysis");
const api = @import("../api.zig");
const config_mod = @import("../config.zig");
const context_mod = @import("../context.zig");
const directive_mod = @import("../directive.zig");
const registry_mod = @import("../registry.zig");
const session_mod = @import("../session.zig");
const sink_mod = @import("../sink.zig");
const support = @import("support.zig");

const Config = config_mod.Config;
const DirectiveStore = directive_mod.DirectiveStore;
const LintContext = context_mod.LintContext;
const LintError = api.LintError;
const RuleContext = api.RuleContext;
const RuleRegistry = registry_mod.RuleRegistry;
const Sink = sink_mod.Sink;
const FlatImport = analysis.resolve_package.FlatImport;

/// 未使用导入规则的规则标识。
pub const rule_id = api.RuleId.unused_import.text();

/// 共享平台错误映射入口；实现位于 `support.zig`。
const mapPlatformError = support.mapPlatformError;

/// 当前文件全部实际使用位置的汇总，用于判定导入是否被引用。
const UsageSummary = struct {
    defs: std.ArrayListUnmanaged(analysis.DefId) = .empty,
    pkgs: std.ArrayListUnmanaged(analysis.PackageId) = .empty,
    macro_defs: std.ArrayListUnmanaged(analysis.DefId) = .empty,
    macro_input_ranges: std.ArrayListUnmanaged(common.TextRange) = .empty,
    /// 当前文件是否包含 `quote` 表达式（cjc 将 `std.ast` 导入视为已使用）。
    has_quote: bool = false,
    tokens: []const common.Token = &.{},
    source_text: []const u8 = "",

    /// 释放汇总内部容器。
    fn deinit(self: *UsageSummary, alloc: std.mem.Allocator) void {
        self.defs.deinit(alloc);
        self.pkgs.deinit(alloc);
        self.macro_defs.deinit(alloc);
        self.macro_input_ranges.deinit(alloc);
    }
};

/// 判断引用种类是否属于实际使用（排除声明自身、导入记录与命名参数标签）。
fn isUsageReferenceKind(kind: analysis.ReferenceKind) bool {
    return switch (kind) {
        .decl, .import_ref, .named_arg => false,
        else => true,
    };
}

/// 包级阶段回调：对当前文件未被使用的顶层导入发射 `unused import` 诊断。
pub fn onPackage(ctx: *RuleContext, _: *anyopaque, _: *const analysis.PackageState) LintError!void {
    const lint_ctx = ctx.lint_ctx orelse return;
    // cjc 在 --compile-macro 模式下不报告未使用导入。
    if (lint_ctx.db.config.compile_macro) return;
    const lowered = lint_ctx.lower(ctx.file) catch |err| return mapPlatformError(err);
    if (lowered.hir_file.imports.len == 0) return;
    const rd = lint_ctx.resolve(ctx.file) catch |err| return mapPlatformError(err);

    var usage = try collectUsage(ctx.alloc, lint_ctx.db, ctx.file, lowered);
    defer usage.deinit(ctx.alloc);

    const when_ctx: analysis.platform.Context = .{
        .db = lint_ctx.db,
        .file = ctx.file,
        .arena = ctx.alloc,
    };

    var flats: std.ArrayListUnmanaged(FlatImport) = .empty;
    defer flats.deinit(ctx.alloc);

    for (lowered.hir_file.imports) |imp| {
        const active = analysis.platform.isAnnotationsActive(when_ctx, imp.annotations) catch |err| return mapPlatformError(err);
        if (!active) continue;
        flats.clearRetainingCapacity();
        try flattenTopImport(ctx.alloc, when_ctx, imp, &flats);
        for (flats.items) |flat| {
            if (flat.modifier) |modifier| {
                if (modifier != .private) continue;
            }
            const used = try flatImportUsed(ctx.alloc, lint_ctx.db, rd, flat, &usage);
            if (used) continue;
            const content = try buildImportContent(ctx.alloc, lint_ctx.db, flat);
            defer ctx.alloc.free(content);
            const message = std.fmt.allocPrint(ctx.alloc, "unused import '{s}'", .{content}) catch return error.OutOfMemory;
            defer ctx.alloc.free(message);
            try ctx.emit(.{
                .rule_id = rule_id,
                .file = ctx.file,
                .range = flat.range,
                .message = message,
            });
        }
    }
}

/// 判断指定诊断区间对应的顶层导入当前是否仍未被本文件使用。
///
/// 与 `onPackage` 共享展平与使用汇总逻辑：仅在 `range` 精确匹配一条条件编译活跃且对当前
/// 文件可见（无修饰符或 `private`）的展平导入条目、且该导入未被使用时返回 `true`。
/// `--compile-macro` 模式、区间无法精确匹配或平台查询失败时保守返回 `false`，避免误删仍在
/// 使用的导入。平台错误除内存耗尽外映射为 `InvalidRuleState`，调用方通常按不成立处理。
pub fn importUnusedAtRange(
    alloc: std.mem.Allocator,
    db: *analysis.Database,
    file: common.FileId,
    lowered: *const frontend.LoweredFile,
    range: common.TextRange,
) LintError!bool {
    if (db.config.compile_macro) return false;
    if (lowered.hir_file.imports.len == 0) return false;
    const rd = db.resolve(file) catch |err| return mapPlatformError(err);

    var usage = try collectUsage(alloc, db, file, lowered);
    defer usage.deinit(alloc);

    var flatten_arena = std.heap.ArenaAllocator.init(alloc);
    defer flatten_arena.deinit();
    const flat_alloc = flatten_arena.allocator();
    const when_ctx: analysis.platform.Context = .{
        .db = db,
        .file = file,
        .arena = flat_alloc,
    };
    var flats: std.ArrayListUnmanaged(FlatImport) = .empty;
    defer flats.deinit(flat_alloc);
    for (lowered.hir_file.imports) |imp| {
        const active = analysis.platform.isAnnotationsActive(when_ctx, imp.annotations) catch |err| return mapPlatformError(err);
        if (!active) continue;
        flats.clearRetainingCapacity();
        try flattenTopImport(flat_alloc, when_ctx, imp, &flats);
        for (flats.items) |flat| {
            if (flat.range.start != range.start or flat.range.end != range.end) continue;
            if (flat.modifier) |modifier| {
                if (modifier != .private) return false;
            }
            const used = try flatImportUsed(alloc, db, rd, flat, &usage);
            return !used;
        }
    }
    return false;
}

/// 展平单条顶层导入；条件编译非活跃的导入项不会进入 `out`。
fn flattenTopImport(
    alloc: std.mem.Allocator,
    when_ctx: analysis.platform.Context,
    imp: common.ImportItem,
    out: *std.ArrayListUnmanaged(FlatImport),
) LintError!void {
    analysis.resolve_package.flattenImportItem(when_ctx, alloc, imp, null, null, &.{}, out) catch |err| return mapPlatformError(err);
}

/// 汇总当前文件所有使用位置：早绑定与晚绑定引用目标、宏调用定义与宏输入区间。
fn collectUsage(
    alloc: std.mem.Allocator,
    db: *analysis.Database,
    file: common.FileId,
    lowered: *const frontend.LoweredFile,
) LintError!UsageSummary {
    var usage: UsageSummary = .{};
    errdefer usage.deinit(alloc);

    const rd = db.resolve(file) catch |err| return mapPlatformError(err);
    for (rd.early_occurrences) |occ| {
        if (!isUsageReferenceKind(occ.kind)) continue;
        try appendTarget(alloc, &usage, occ.target);
    }
    for (lowered.lowered_items, 0..) |_, idx| {
        const item = common.ItemId.fromIndex(@intCast(idx));
        const tc = db.typeCheckItem(.{ .file = file, .item = item }) catch |err| return mapPlatformError(err);
        for (tc.late_occurrences) |occ| {
            if (!isUsageReferenceKind(occ.kind)) continue;
            try appendTarget(alloc, &usage, occ.target);
        }
    }
    const caller_src = db.fileContent(file) catch |err| return mapPlatformError(err);
    const macro_calls = context_mod.expansionCallsOf(db, file);
    for (macro_calls) |call| {
        switch (call.result) {
            .found => |found| if (call.name_range.start <= call.name_range.end and call.name_range.end <= caller_src.len) {
                const expected_name = caller_src[call.name_range.start..call.name_range.end];
                if (db.refreshMacroDefId(found, expected_name) catch |err| return mapPlatformError(err)) |current| {
                    usage.macro_defs.append(alloc, current) catch return error.OutOfMemory;
                }
            },
            else => {},
        }
    }
    try collectMacroInputRanges(alloc, lowered, &usage);
    for (lowered.lowered_items) |item| {
        for (item.exprs) |expr| {
            if (expr.* == .quote) {
                usage.has_quote = true;
                break;
            }
        }
    }

    const source_file = db.source.get(file) orelse return usage;
    usage.source_text = source_file.content();
    usage.tokens = context_mod.tokensOf(db, file) catch |err| return mapPlatformError(err);
    return usage;
}

/// 把引用目标追加到使用汇总的对应集合。
fn appendTarget(alloc: std.mem.Allocator, usage: *UsageSummary, target: analysis.SymbolRef) LintError!void {
    switch (target) {
        .def => |def| usage.defs.append(alloc, def) catch return error.OutOfMemory,
        .pkg => |pkg| usage.pkgs.append(alloc, pkg) catch return error.OutOfMemory,
        else => {},
    }
}

/// 收集当前文件全部宏调用输入与属性区间，供宏输入标识符使用判定。
fn collectMacroInputRanges(
    alloc: std.mem.Allocator,
    lowered: *const frontend.LoweredFile,
    usage: *UsageSummary,
) LintError!void {
    for (lowered.lowered_items) |item| {
        for (item.nodes) |node| {
            switch (node) {
                .expr => |expr| if (expr.* == .macro_call) try appendMacroCallRanges(alloc, &expr.macro_call.call, usage),
                .item => |hir_item| if (hir_item.* == .macro_expand) try appendMacroCallRanges(alloc, &hir_item.macro_expand.call, usage),
                .param => |param| if (param.* == .macro_call) try appendMacroCallRanges(alloc, &param.macro_call.call, usage),
                .variant => |variant| if (variant.* == .macro_call) try appendMacroCallRanges(alloc, &variant.macro_call.call, usage),
                else => {},
            }
        }
    }
}

/// 把宏调用的输入与属性区间追加到使用汇总。
fn appendMacroCallRanges(
    alloc: std.mem.Allocator,
    call: *const common.MacroCall,
    usage: *UsageSummary,
) LintError!void {
    if (call.input) |input_range| usage.macro_input_ranges.append(alloc, input_range) catch return error.OutOfMemory;
    if (call.attributes) |attr_range| usage.macro_input_ranges.append(alloc, attr_range) catch return error.OutOfMemory;
}

/// 判断导入条目是否被本文件使用；公共与内部导入、宏包导入与无法解析的导入直接跳过。
fn flatImportUsed(
    alloc: std.mem.Allocator,
    db: *analysis.Database,
    rd: *const analysis.FileResolveData,
    flat: FlatImport,
    usage: *const UsageSummary,
) LintError!bool {
    switch (flat.kind) {
        .glob => {
            if (usage.has_quote and isStdAstPrefix(db, flat)) return true;
            const target_pkg = analysis.resolve_package.resolveImportPackage(db, flat.org, flat.prefix) orelse return true;
            return usageGlobPkg(db, usage, target_pkg);
        },
        .single, .alias => {
            const target_name_id = flat.target_name;
            const bind_name_id = if (flat.kind == .alias) flat.alias_name else flat.target_name;
            const entries = rd.explicit_imports.get(bind_name_id) orelse &.{};
            const pkg_imp = rd.explicit_pkg_imports.get(bind_name_id);

            var full_segs: std.ArrayListUnmanaged(analysis.InternedId) = .empty;
            defer full_segs.deinit(alloc);
            full_segs.appendSlice(alloc, flat.prefix) catch return error.OutOfMemory;
            full_segs.append(alloc, target_name_id) catch return error.OutOfMemory;

            const parent_pkg = if (flat.prefix.len > 0) analysis.resolve_package.resolveImportPackage(db, flat.org, flat.prefix) else null;
            const as_pkg = analysis.resolve_package.resolveImportPackage(db, flat.org, full_segs.items);
            if (parent_pkg == null and as_pkg == null and entries.len == 0 and pkg_imp == null) return true;

            const bind_text = db.strings.get(bind_name_id);
            if (entries.len > 0 and try allEntriesCallable(db, entries)) {
                if (try usageHasReferencedCallableName(db, usage, bind_name_id)) return true;
            }
            for (usage.defs.items) |def| {
                for (entries) |entry| {
                    if (analysis.DefId.eql(def, entry.def)) return true;
                }
                const entry = db.getDef(def) catch continue;
                if (entry.owner) |owner| {
                    for (entries) |entry_export| {
                        if (analysis.DefId.eql(owner, entry_export.def)) return true;
                    }
                }
            }
            for (usage.macro_defs.items) |def| {
                for (entries) |entry| {
                    if (analysis.DefId.eql(def, entry.def)) return true;
                }
            }
            if (pkg_imp) |pkg| {
                if (usageHasPkg(usage, pkg) or usageHasMacroPkg(usage, pkg)) return true;
            }
            if (as_pkg) |pkg| {
                if (usageHasPkg(usage, pkg) or usageHasMacroPkg(usage, pkg)) return true;
            }
            if (usageHasMacroInputName(usage, bind_text)) return true;

            if (entries.len == 0 and pkg_imp == null and as_pkg == null) {
                for (usage.defs.items) |def| {
                    const entry = db.getDef(def) catch continue;
                    if (entry.name == bind_name_id) return true;
                }
            }
            return false;
        },
    }
}

/// 判断导入前缀是否精确指向 `std.ast`（`quote` 表达式的内建依赖包）。
fn isStdAstPrefix(db: *analysis.Database, flat: FlatImport) bool {
    if (flat.prefix.len != 2) return false;
    const prev = db.strings.get(flat.prefix[0]);
    const last = db.strings.get(flat.prefix[1]);
    return std.mem.eql(u8, prev, "std") and std.mem.eql(u8, last, "ast");
}

/// 判断使用汇总中是否存在引用指定包的目标或宏输入标识符。
fn usageGlobPkg(
    db: *analysis.Database,
    usage: *const UsageSummary,
    target_pkg: analysis.PackageId,
) LintError!bool {
    const ps = db.packageState(target_pkg) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => null,
    };
    for (usage.pkgs.items) |pkg| {
        if (pkg == target_pkg) return true;
    }
    for (usage.defs.items) |def| {
        if (def.pkg == target_pkg) return true;
        const entry = db.getDef(def) catch continue;
        if (ps) |target_ps| {
            for (target_ps.lookupTop(entry.name)) |exp| {
                if (analysis.DefId.eql(exp.def, def)) return true;
            }
        }
    }
    for (usage.macro_defs.items) |def| {
        if (def.pkg == target_pkg) return true;
    }
    if (ps) |target_ps| {
        for (usage.tokens) |tok| {
            if (!tok.tag.isIdentLike()) continue;
            if (!tokenInMacroInput(usage, tok.span.start, tok.span.end)) continue;
            if (tokenIsMacroCallName(usage, tok.span.start)) continue;
            if (tok.span.start >= usage.source_text.len or tok.span.end > usage.source_text.len) continue;
            const text = usage.source_text[tok.span.start..tok.span.end];
            const name_id = db.strings.lookup(text) orelse continue;
            if (target_ps.lookupTop(name_id).len > 0) return true;
        }
    }
    return false;
}

/// 判断导入条目对应的导出声明是否全部为函数或宏声明。
fn allEntriesCallable(db: *analysis.Database, entries: []const analysis.ExportEntry) LintError!bool {
    for (entries) |entry| {
        const def_entry = db.getDef(entry.def) catch |err| return mapPlatformError(err);
        if (def_entry.kind != .func_ and def_entry.kind != .macro_) return false;
    }
    return entries.len > 0;
}

/// 判断本文件是否存在与导入绑定名同名的函数/宏引用，用于重载候选集视为使用导入。
fn usageHasReferencedCallableName(
    db: *analysis.Database,
    usage: *const UsageSummary,
    bind_name_id: analysis.InternedId,
) LintError!bool {
    for (usage.defs.items) |def| {
        const def_entry = db.getDef(def) catch continue;
        if (def_entry.name != bind_name_id) continue;
        if (def_entry.kind == .func_ or def_entry.kind == .macro_) return true;
    }
    return false;
}

/// 判断宏调用解析到的定义是否属于指定包。
fn usageHasMacroPkg(usage: *const UsageSummary, pkg: analysis.PackageId) bool {
    for (usage.macro_defs.items) |def| {
        if (def.pkg == pkg) return true;
    }
    return false;
}

/// 判断使用汇总中是否存在目标包引用。
fn usageHasPkg(usage: *const UsageSummary, pkg: analysis.PackageId) bool {
    for (usage.pkgs.items) |used_pkg| {
        if (used_pkg == pkg) return true;
    }
    return false;
}

/// 判断标识符 token 是否位于宏调用名位置（`@name`，含转义后仍带 `@` 的引用）。
fn tokenIsMacroCallName(usage: *const UsageSummary, start: u32) bool {
    if (start == 0 or start > usage.source_text.len) return false;
    return usage.source_text[start - 1] == '@';
}

/// 判断宏输入区间内是否出现同名标识符。
fn usageHasMacroInputName(usage: *const UsageSummary, name: []const u8) bool {
    for (usage.tokens) |tok| {
        if (!tok.tag.isIdentLike()) continue;
        if (!tokenInMacroInput(usage, tok.span.start, tok.span.end)) continue;
        if (tokenIsMacroCallName(usage, tok.span.start)) continue;
        if (tok.span.start >= usage.source_text.len or tok.span.end > usage.source_text.len) continue;
        const text = usage.source_text[tok.span.start..tok.span.end];
        if (std.mem.eql(u8, text, name)) return true;
    }
    return false;
}

/// 判断 token 区间是否位于任意宏调用输入或属性区间内。
fn tokenInMacroInput(usage: *const UsageSummary, start: u32, end: u32) bool {
    for (usage.macro_input_ranges.items) |range| {
        if (range.start <= start and end <= range.end) return true;
    }
    return false;
}

/// 按导入书写形式拼接诊断消息中的 `<content>`。
///
/// 指针内存约定：返回切片由 `alloc` 分配，调用者负责释放。
fn buildImportContent(
    alloc: std.mem.Allocator,
    db: *analysis.Database,
    flat: FlatImport,
) LintError![]const u8 {
    var buffer: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buffer.deinit(alloc);
    if (flat.org) |org_id| {
        buffer.appendSlice(alloc, db.strings.get(org_id)) catch return error.OutOfMemory;
        buffer.appendSlice(alloc, "::") catch return error.OutOfMemory;
    }
    for (flat.prefix, 0..) |seg_id, idx| {
        if (idx > 0) buffer.appendSlice(alloc, ".") catch return error.OutOfMemory;
        buffer.appendSlice(alloc, db.strings.get(seg_id)) catch return error.OutOfMemory;
    }
    switch (flat.kind) {
        .glob => {
            if (flat.prefix.len > 0) buffer.appendSlice(alloc, ".") catch return error.OutOfMemory;
            buffer.appendSlice(alloc, "*") catch return error.OutOfMemory;
        },
        .single => {
            if (flat.prefix.len > 0) buffer.appendSlice(alloc, ".") catch return error.OutOfMemory;
            buffer.appendSlice(alloc, db.strings.get(flat.target_name)) catch return error.OutOfMemory;
        },
        .alias => {
            if (flat.prefix.len > 0) buffer.appendSlice(alloc, ".") catch return error.OutOfMemory;
            buffer.appendSlice(alloc, db.strings.get(flat.target_name)) catch return error.OutOfMemory;
            buffer.appendSlice(alloc, " as ") catch return error.OutOfMemory;
            buffer.appendSlice(alloc, db.strings.get(flat.alias_name)) catch return error.OutOfMemory;
        },
    }
    return buffer.toOwnedSlice(alloc) catch return error.OutOfMemory;
}

/// 共享测试用诊断发射器状态；实现位于 `support.zig`。
const TestSink = support.TestSink;

/// 直接调用包级回调检查当前文件导入使用情况。
fn runPackageRule(
    db: *analysis.Database,
    file: common.FileId,
    source: []const u8,
    state: *TestSink,
) LintError!void {
    const pkg = db.packageOfFile(file) catch |err| return mapPlatformError(err);
    const ps = db.packageState(pkg) catch |err| return mapPlatformError(err);
    var sink = state.sink();
    var state_marker: u8 = 0;
    const lint_ctx: LintContext = .{
        .db = db,
        .alloc = state.arena.allocator(),
        .config = &state.config,
        .rules = &state.registry,
        .directives = &state.directives,
        .sink = &sink,
    };
    var rc: RuleContext = .{
        .alloc = state.arena.allocator(),
        .lint_ctx = &lint_ctx,
        .sink = &sink,
        .config = &state.config,
        .rules = &state.registry,
        .rule_id = rule_id,
        .phase = .package,
        .file = file,
        .version = 0,
        .source_text = source,
        .state = @ptrCast(&state_marker),
    };
    try onPackage(&rc, &state_marker, ps);
}

test "opencj::unused_import 对未使用的具名导入发射整条导入区间与内容" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    _ = try db.addWorkspaceFile("/p/a.cj", "package p\npublic func f(): Unit {}\n", .{});
    const src =
        \\package app
        \\import p.f
        \\func b(): Unit {}
        \\
    ;
    const file = try db.addWorkspaceFile("/app/main.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runPackageRule(&db, file, src, &state);
    try std.testing.expectEqual(@as(usize, 1), state.out.items.len);
    const import_start: u32 = @intCast(std.mem.indexOf(u8, src, "import p.f").?);
    try std.testing.expectEqual(common.TextRange{ .start = import_start, .end = import_start + @as(u32, @intCast("import p.f".len)) }, state.out.items[0].range);
    try std.testing.expectEqualStrings("unused import 'p.f'", state.out.items[0].message);
    try std.testing.expectEqualStrings(rule_id, state.out.items[0].id.?);
}

test "opencj::unused_import 对被引用的具名、别名与通配符导入不发射诊断" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    _ = try db.addWorkspaceFile(
        "/p/a.cj",
        "package p\npublic func f(): Unit {}\npublic func g(): Unit {}\npublic enum E { | A | B }\n",
        .{},
    );
    const src =
        \\package app
        \\import p.f
        \\import p.g as gg
        \\import p.*
        \\func b(): Unit {
        \\    f()
        \\    gg()
        \\    let e = E.A
        \\}
        \\
    ;
    const file = try db.addWorkspaceFile("/app/used.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runPackageRule(&db, file, src, &state);
    try std.testing.expectEqual(@as(usize, 0), state.out.items.len);
}

test "opencj::unused_import 对未使用的通配符导入发射 other.* 内容" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    _ = try db.addWorkspaceFile("/other/a.cj", "package other\npublic func h(): Unit {}\n", .{});
    const src =
        \\package app
        \\import other.*
        \\func b(): Unit {}
        \\
    ;
    const file = try db.addWorkspaceFile("/app/glob.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runPackageRule(&db, file, src, &state);
    try std.testing.expectEqual(@as(usize, 1), state.out.items.len);
    try std.testing.expectEqualStrings("unused import 'other.*'", state.out.items[0].message);
}

test "opencj::unused_import 跳过 public 重导出导入与非活跃 @When 导入" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    _ = try db.addWorkspaceFile("/p/a.cj", "package p\npublic func f(): Unit {}\n", .{});
    const src =
        \\package app
        \\public import p.f
        \\@When[os == "Windows"]
        \\import p.f
        \\func b(): Unit {}
        \\
    ;
    const file = try db.addWorkspaceFile("/app/reexport.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runPackageRule(&db, file, src, &state);
    try std.testing.expectEqual(@as(usize, 0), state.out.items.len);
}

test "opencj::unused_import 对包前缀导入按包名引用判定" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    _ = try db.addWorkspaceFile("/other/a.cj", "package other\npublic func h(): Unit {}\n", .{});
    const used_src =
        \\package app
        \\import other
        \\func b(): Unit { other.h() }
        \\
    ;
    const file1 = try db.addWorkspaceFile("/app/pkg_used.cj", used_src, .{});
    var state1: TestSink = undefined;
    state1.init();
    defer state1.deinit();
    try runPackageRule(&db, file1, used_src, &state1);
    try std.testing.expectEqual(@as(usize, 0), state1.out.items.len);

    const unused_src =
        \\package app
        \\import other
        \\func b(): Unit {}
        \\
    ;
    const file2 = try db.addWorkspaceFile("/app/pkg_unused.cj", unused_src, .{});
    var state2: TestSink = undefined;
    state2.init();
    defer state2.deinit();
    try runPackageRule(&db, file2, unused_src, &state2);
    try std.testing.expectEqual(@as(usize, 1), state2.out.items.len);
    try std.testing.expectEqualStrings("unused import 'other'", state2.out.items[0].message);
}

test "opencj::unused_import 对分组导入仅报告未使用子项的内容" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    _ = try db.addWorkspaceFile("/dep/a.cj", "package dep\npublic func ok(): Unit {}\npublic func other(): Unit {}\n", .{});
    const src =
        \\package app
        \\import dep.{ok, other}
        \\func b(): Unit { ok() }
        \\
    ;
    const file = try db.addWorkspaceFile("/app/group.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runPackageRule(&db, file, src, &state);
    try std.testing.expectEqual(@as(usize, 1), state.out.items.len);
    try std.testing.expectEqualStrings("unused import 'dep.other'", state.out.items[0].message);
    const other_start: u32 = @intCast(std.mem.indexOf(u8, src, "other}").?);
    try std.testing.expectEqual(common.TextRange{ .start = other_start, .end = other_start + @as(u32, @intCast("other".len)) }, state.out.items[0].range);
}

test "opencj::unused_import 对未使用的宏包通配符导入发射诊断" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    _ = try db.addWorkspaceFile("/mp/a.cj", "macro package mp\n\npublic macro M(input: Tokens): Tokens { input }\n", .{});
    const src =
        \\package app
        \\import mp.*
        \\func b(): Unit {}
        \\
    ;
    const file = try db.addWorkspaceFile("/app/macro_unused.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runPackageRule(&db, file, src, &state);
    try std.testing.expectEqual(@as(usize, 1), state.out.items.len);
    try std.testing.expectEqualStrings("unused import 'mp.*'", state.out.items[0].message);
}

test "opencj::unused_import 对同名函数重载候选引用视为使用导入" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    _ = try db.addWorkspaceFile("/p1/a.cj", "package p1\npublic func test(): Unit {}\n", .{});
    _ = try db.addWorkspaceFile("/p2/a.cj", "package p2\npublic func test(a: Int64): Unit {}\n", .{});
    const src =
        \\package app
        \\import p1.test as f
        \\import p2.test as f
        \\func f(a: Int64, b: Int64): Unit {}
        \\func main(): Unit { f(1, 1) }
        \\
    ;
    const file = try db.addWorkspaceFile("/app/callable_overload.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runPackageRule(&db, file, src, &state);
    try std.testing.expectEqual(@as(usize, 0), state.out.items.len);
}

test "lintPackage 接入 typeck 与 package 阶段规则并产出文件级诊断" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    var session = session_mod.Session.init(gpa, &db, .{});
    defer session.deinit();
    session.attach();
    _ = try db.addWorkspaceFile("/p/a.cj", "package p\npublic func f(): Unit {}\n", .{});
    const src =
        \\package app
        \\import p.f
        \\type Unused<T> = Array<Int8>
        \\func b(): Unit {
        \\  let a: Float16 = 1.9604645e-8
        \\}
        \\
    ;
    const file = try db.addWorkspaceFile("/app/lint_integration.cj", src, .{});
    _ = try session.lintPackage(file);
    const state = session.fileState(file) orelse return error.MissingLintState;
    var has_unused_import = false;
    var has_typealias = false;
    var has_float = false;
    for (state.diagnostics) |diag| {
        const id = diag.id orelse continue;
        if (std.mem.eql(u8, id, rule_id)) has_unused_import = true;
        if (std.mem.eql(u8, id, "opencj::unused_typealias_type_parameters")) has_typealias = true;
        if (std.mem.eql(u8, id, "opencj::suspicious_float_literal_too_small")) has_float = true;
    }
    try std.testing.expect(has_unused_import);
    try std.testing.expect(has_typealias);
    try std.testing.expect(has_float);
}

test "isStdAstPrefix 仅接受精确的 std.ast 前缀" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const std_id = try db.strings.intern("std");
    const ast_id = try db.strings.intern("ast");
    const other_id = try db.strings.intern("other");
    const std_ast = [_]analysis.InternedId{ std_id, ast_id };
    const single_ast = [_]analysis.InternedId{ast_id};
    const other_ast = [_]analysis.InternedId{ other_id, ast_id };
    try std.testing.expect(isStdAstPrefix(&db, .{
        .modifier = null,
        .org = null,
        .prefix = &std_ast,
        .kind = .glob,
        .range = .zero,
    }));
    try std.testing.expect(!isStdAstPrefix(&db, .{
        .modifier = null,
        .org = null,
        .prefix = &single_ast,
        .kind = .glob,
        .range = .zero,
    }));
    try std.testing.expect(!isStdAstPrefix(&db, .{
        .modifier = null,
        .org = null,
        .prefix = &other_ast,
        .kind = .glob,
        .range = .zero,
    }));
}

test "opencj::unused_import 在 compile-macro 模式下不报告未使用导入" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{ .compile_macro = true });
    defer db.deinit();
    _ = try db.addWorkspaceFile("/dep/a.cj", "package dep\npublic func ok(): Unit {}\n", .{});
    const src =
        \\package app
        \\import dep.*
        \\func b(): Unit {}
        \\
    ;
    const file = try db.addWorkspaceFile("/app/macro_mode.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runPackageRule(&db, file, src, &state);
    try std.testing.expectEqual(@as(usize, 0), state.out.items.len);
}
