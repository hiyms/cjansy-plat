// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 前端 lint 钩子适配器：把 `Sink` 包装为 `frontend.lint_hook.LintHook`，回调直接转调词法与语法规则。

const std = @import("std");
const common = @import("common");
const frontend = @import("frontend");
const api = @import("api.zig");
const lex_rules = @import("rules/lex.zig");
const parse_rules = @import("rules/parse.zig");
const sink_mod = @import("sink.zig");

const LintError = api.LintError;
const Sink = sink_mod.Sink;

/// 由 `Sink` 构造前端 lint 钩子；返回的钩子借用 `sink`，调用方须保证 `sink` 在钩子使用期间有效。
pub fn fromSink(sink: *Sink) frontend.lint_hook.LintHook {
    return .{
        .ctx = @ptrCast(sink),
        .check_unsecure_unicode = checkUnsecureUnicode,
        .check_confusing_newline = checkConfusingNewline,
        .check_redundant_modifier = checkRedundantModifier,
    };
}

/// 将钩子上下文还原为 `Sink` 指针。
inline fn sinkFromCtx(ctx: *anyopaque) *Sink {
    return @ptrCast(@alignCast(ctx));
}

/// 转发不安全 Unicode 码点检查到 `lint.rules.lex.checkUnsecureUnicode`。
fn checkUnsecureUnicode(
    ctx: *anyopaque,
    file: common.FileId,
    cp: u21,
    byte_range: common.TextRange,
) LintError!void {
    return lex_rules.checkUnsecureUnicode(sinkFromCtx(ctx), file, cp, byte_range);
}

/// 转发跨行续接检查到 `lint.rules.parse.checkConfusingNewline`。
fn checkConfusingNewline(
    ctx: *anyopaque,
    file: common.FileId,
    first_nl_range: common.TextRange,
    hint_range: common.TextRange,
    prev_text: []const u8,
    next_text: []const u8,
) LintError!void {
    return parse_rules.checkConfusingNewline(sinkFromCtx(ctx), file, first_nl_range, hint_range, prev_text, next_text);
}

/// 转发冗余修饰符检查到 `lint.rules.parse.checkRedundantModifier`。
fn checkRedundantModifier(
    ctx: *anyopaque,
    file: common.FileId,
    decl_kind: common.SyntaxKind,
    modifier_scope: frontend.lint_hook.ModifierScope,
    owner_abstract: bool,
    modifiers: []const common.Modifier,
    mod_ranges: []const common.TextRange,
    decl_range: common.TextRange,
) LintError!void {
    return parse_rules.checkRedundantModifier(
        sinkFromCtx(ctx),
        file,
        decl_kind,
        modifier_scope,
        owner_abstract,
        modifiers,
        mod_ranges,
        decl_range,
    );
}

test "fromSink 适配器将词法与语法回调转发到真实规则 Sink" {
    const gpa = std.testing.allocator;
    const config: @import("config.zig").Config = .{};
    const directives: @import("directive.zig").DirectiveStore = .{};
    var registry = @import("registry.zig").RuleRegistry.init(@import("registry.zig").builtinRules());
    var out: std.ArrayListUnmanaged(common.Diagnostic) = .empty;
    defer out.deinit(gpa);
    var sink = Sink{
        .alloc = gpa,
        .config = &config,
        .directives = &directives,
        .rules = &registry,
        .out = &out,
    };
    defer {
        for (out.items) |diag| {
            gpa.free(diag.message);
            for (diag.related) |related| gpa.free(related.message);
            if (diag.related.len > 0) gpa.free(diag.related);
        }
        if (sink.seen) |map| {
            map.deinit(gpa);
            gpa.destroy(map);
        }
    }
    const file = common.FileId{ .index = 1, .generation = 0 };
    const hook = fromSink(&sink);

    try hook.unsecureCodepoint(file, 0xFFFD, .{ .start = 1, .end = 4 });
    try std.testing.expectEqual(@as(usize, 1), out.items.len);
    try std.testing.expectEqualStrings("opencj::style_unsecure_unicode", out.items[0].id.?);
    try std.testing.expectEqualStrings("unsecure character:\\u{FFFD}", out.items[0].message);

    try hook.confusingNewline(file, .{ .start = 9, .end = 10 }, .{ .start = 8, .end = 11 }, "1", "+");
    try std.testing.expectEqual(@as(usize, 2), out.items.len);
    try std.testing.expectEqualStrings("opencj::style_confusing_newline", out.items[1].id.?);

    const modifiers = [_]common.Modifier{.open};
    const ranges = [_]common.TextRange{.{ .start = 0, .end = 4 }};
    try hook.redundantModifier(file, .interface_decl, .top_level, false, &modifiers, &ranges, .{ .start = 5, .end = 14 });
    try std.testing.expectEqual(@as(usize, 3), out.items.len);
    try std.testing.expectEqualStrings("opencj::style_redundant_modifier", out.items[2].id.?);
}
