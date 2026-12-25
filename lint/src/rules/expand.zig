// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 宏展开阶段规则：使用带 `@Deprecated` 宏定义的告警发射。

const std = @import("std");
const common = @import("common");
const analysis = @import("analysis");
const api = @import("../api.zig");
const config_mod = @import("../config.zig");
const context_mod = @import("../context.zig");
const directive_mod = @import("../directive.zig");
const ranges_mod = @import("../ranges.zig");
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

/// 规则标识，同时作为 `common.Diagnostic.id` 与 `common.DiagnosticSource.linter` 的取值。
pub const rule_id = api.RuleId.deprecated_macro_usage.text();

/// 共享平台错误映射入口；实现位于 `support.zig`。
const mapPlatformError = support.mapPlatformError;

/// 宏展开阶段回调：对解析到带 `@Deprecated` 宏定义的调用点发射诊断。
///
/// `calls` 借用自 `FileQueryState.macro_calls`，回调不持有其内存；`strict == true` 的废弃
/// 宏定义跳过，位置区间取调用起点 `@` 至宏名末尾。
pub fn onExpand(
    ctx: *RuleContext,
    _: *anyopaque,
    calls: []const analysis.file_state.MacroCallResolution,
) LintError!void {
    if (calls.len == 0) return;
    const lint_ctx = ctx.lint_ctx orelse return;
    const tokens = lint_ctx.tokens(ctx.file) catch |err| return mapPlatformError(err);

    for (calls) |call| {
        const found_def = switch (call.result) {
            .found => |found| found,
            else => continue,
        };
        if (call.name_range.start > call.name_range.end or call.name_range.end > ctx.source_text.len) continue;
        const expected_name = ctx.source_text[call.name_range.start..call.name_range.end];
        const def = (lint_ctx.db.refreshMacroDefId(found_def, expected_name) catch |err| return mapPlatformError(err)) orelse continue;
        const entry = lint_ctx.getDef(def) catch |err| return mapPlatformError(err);
        const deprecated = entry.annotation.deprecated orelse continue;
        if (deprecated.strict) continue;

        const db = lint_ctx.db;
        const name = db.strings.get(entry.name);
        const since: ?[]const u8 = if (deprecated.since) |id| db.strings.get(id) else null;
        const custom_message: ?[]const u8 = if (deprecated.message) |id| db.strings.get(id) else null;

        // 与 cjc `CheckDeprecatedMacrosUsage` / `ExtractArgumentsOfDeprecatedAnno` 一致：
        // `since` 缺省为 `.`、提供时为 ` since <text>`，`message` 缺省为单个空格、提供时为
        // ` <text>`；两段末尾为字母或数字时各补一个句点。
        const since_text = if (since) |value| std.fmt.allocPrint(
            ctx.alloc,
            " since {s}{s}",
            .{ value, if (needsTrailingPeriod(value)) "." else "" },
        ) catch return error.OutOfMemory else try ctx.alloc.dupe(u8, ".");
        defer ctx.alloc.free(since_text);
        const message_text = if (custom_message) |value| std.fmt.allocPrint(
            ctx.alloc,
            " {s}{s}",
            .{ value, if (needsTrailingPeriod(value)) "." else "" },
        ) catch return error.OutOfMemory else try ctx.alloc.dupe(u8, " ");
        defer ctx.alloc.free(message_text);
        const message = std.fmt.allocPrint(
            ctx.alloc,
            "macro '{s}' is deprecated{s}{s}",
            .{ name, since_text, message_text },
        ) catch return error.OutOfMemory;
        defer ctx.alloc.free(message);

        const start = macroCallStart(tokens, call.name_range);
        try ctx.emit(.{
            .rule_id = rule_id,
            .file = ctx.file,
            .range = .{ .start = start, .end = call.name_range.end },
            .message = message,
        });
    }
}

/// 判定废弃消息末尾是否需补句点：末尾为字母或数字时补 `.`，与 cjc 拼接规则一致。
fn needsTrailingPeriod(text: []const u8) bool {
    if (text.len == 0) return false;
    return std.ascii.isAlphanumeric(text[text.len - 1]);
}

/// 从宏名区间向前定位调用起始 `@` 的字节位置；无法定位时退回宏名起点。
///
/// `tokens` 按 `span.start` 升序排列；先二分定位到起点等于 `name_range.start` 的候选 token，
/// 再向前跨过路径分隔符与标识符。返回字节位置，`tokens` 仅作只读借用。
fn macroCallStart(tokens: []const common.Token, name_range: common.TextRange) u32 {
    var name_idx: ?usize = null;
    var search = ranges_mod.lowerBoundTokenStart(tokens, name_range.start);
    while (search < tokens.len and tokens[search].span.start == name_range.start) : (search += 1) {
        if (tokens[search].span.end == name_range.end) {
            name_idx = search;
            break;
        }
    }
    var idx = name_idx orelse return name_range.start;
    while (idx > 0) {
        const prev = tokens[idx - 1];
        switch (prev.tag) {
            .at, .at_excl => return prev.span.start,
            .dot, .double_colon, .identifier, .package_identifier, .dollar_identifier => idx -= 1,
            else => break,
        }
    }
    return name_range.start;
}

/// 共享测试用诊断发射器状态；实现位于 `support.zig`。
const TestSink = support.TestSink;

test "macro_usage 对废弃宏调用发射 @ 至宏名区间与完整消息" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const macro_src =
        \\macro package demo.macros
        \\
        \\@Deprecated["DONTUSE", since: "1990", strict: false]
        \\public macro Macro(input: Tokens): Tokens {
        \\    input
        \\}
        \\
        \\@Deprecated["Use New", strict: true]
        \\public macro Strict(input: Tokens): Tokens {
        \\    input
        \\}
    ;
    _ = try db.addWorkspaceFile("/macros/m.cj", macro_src, .{});
    const caller_src =
        \\package app
        \\import demo.macros.*
        \\@Macro
        \\func foo() {}
        \\@Strict
        \\func bar() {}
        \\
    ;
    const file = try db.addWorkspaceFile("/app/call.cj", caller_src, .{});
    const pkg = try db.packageOfFile(file);
    _ = try db.packageState(pkg);
    const fs = db.file_states.get(file) orelse return error.MissingFileState;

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
        .rule_id = rule_id,
        .phase = .expand,
        .file = file,
        .version = 0,
        .source_text = caller_src,
        .state = @ptrCast(&state_marker),
    };

    try onExpand(&rc, &state_marker, fs.macro_calls);
    try std.testing.expectEqual(@as(usize, 1), state.out.items.len);
    const call_start: u32 = @intCast(std.mem.indexOf(u8, caller_src, "@Macro").?);
    try std.testing.expectEqual(common.TextRange{ .start = call_start, .end = call_start + 6 }, state.out.items[0].range);
    try std.testing.expectEqualStrings(rule_id, state.out.items[0].id.?);
    try std.testing.expectEqualStrings("macro 'Macro' is deprecated since 1990. DONTUSE.", state.out.items[0].message);
    try std.testing.expectEqual(common.Severity.warning, state.out.items[0].severity);
}

test "macro_usage 无 since 与自定义消息时按模板拼接" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const macro_src =
        \\macro package demo.macros
        \\
        \\@Deprecated["Use New"]
        \\public macro Macro(input: Tokens): Tokens {
        \\    input
        \\}
    ;
    _ = try db.addWorkspaceFile("/macros/m.cj", macro_src, .{});
    const caller_src =
        \\package app
        \\import demo.macros.*
        \\@Macro
        \\func foo() {}
        \\
    ;
    const file = try db.addWorkspaceFile("/app/call2.cj", caller_src, .{});
    const pkg = try db.packageOfFile(file);
    _ = try db.packageState(pkg);
    const fs = db.file_states.get(file) orelse return error.MissingFileState;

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
        .rule_id = rule_id,
        .phase = .expand,
        .file = file,
        .version = 0,
        .source_text = caller_src,
        .state = @ptrCast(&state_marker),
    };

    try onExpand(&rc, &state_marker, fs.macro_calls);
    try std.testing.expectEqual(@as(usize, 1), state.out.items.len);
    try std.testing.expectEqualStrings("macro 'Macro' is deprecated. Use New.", state.out.items[0].message);
}

test "macro_usage 无自定义消息保留单个空格且 since 尾句点不重复" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const macro_src =
        \\macro package demo.macros
        \\
        \\@Deprecated
        \\public macro Plain(input: Tokens): Tokens {
        \\    input
        \\}
        \\
        \\@Deprecated[message: "Use.", since: "1990."]
        \\public macro Punct(input: Tokens): Tokens {
        \\    input
        \\}
    ;
    _ = try db.addWorkspaceFile("/macros/m3.cj", macro_src, .{});
    const caller_src =
        \\package app
        \\import demo.macros.*
        \\@Plain
        \\func f() {}
        \\@Punct
        \\func g() {}
        \\
    ;
    const file = try db.addWorkspaceFile("/app/call3.cj", caller_src, .{});
    const pkg = try db.packageOfFile(file);
    _ = try db.packageState(pkg);
    const fs = db.file_states.get(file) orelse return error.MissingFileState;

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
        .rule_id = rule_id,
        .phase = .expand,
        .file = file,
        .version = 0,
        .source_text = caller_src,
        .state = @ptrCast(&state_marker),
    };

    try onExpand(&rc, &state_marker, fs.macro_calls);
    try std.testing.expectEqual(@as(usize, 2), state.out.items.len);
    try std.testing.expectEqualStrings("macro 'Plain' is deprecated. ", state.out.items[0].message);
    try std.testing.expectEqualStrings("macro 'Punct' is deprecated since 1990. Use.", state.out.items[1].message);
}

test "macroCallStart 二分定位宏名区间并向前回溯调用起点" {
    var tokens: [256]common.Token = undefined;
    for (&tokens, 0..) |*tok, index| {
        const start: u32 = @intCast(index * 4);
        tok.* = .{
            .tag = .identifier,
            .span = .{ .start = start, .end = start + 2 },
        };
    }
    const target = tokens[197];
    try std.testing.expectEqual(
        target.span.start,
        macroCallStart(&tokens, .{ .start = target.span.start, .end = target.span.end }),
    );
    try std.testing.expectEqual(
        target.span.start,
        macroCallStart(&tokens, .{ .start = target.span.start, .end = target.span.end + 1 }),
    );

    const path_tokens = [_]common.Token{
        .{ .tag = .at, .span = .{ .start = 10, .end = 11 } },
        .{ .tag = .identifier, .span = .{ .start = 11, .end = 14 } },
        .{ .tag = .double_colon, .span = .{ .start = 14, .end = 16 } },
        .{ .tag = .identifier, .span = .{ .start = 16, .end = 19 } },
    };
    try std.testing.expectEqual(@as(u32, 10), macroCallStart(&path_tokens, .{ .start = 16, .end = 19 }));
    try std.testing.expectEqual(@as(u32, 16), macroCallStart(&path_tokens, .{ .start = 16, .end = 20 }));
}
