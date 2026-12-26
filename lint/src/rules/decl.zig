// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 声明形态阶段规则：不可继承类中的 `open` 成员修饰符检测与
//! `opencj::suspicious_ignore_open` 诊断发射。

const std = @import("std");
const common = @import("common");
const frontend = @import("frontend");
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
const Rules = analysis.decl.Rules;

/// 规则标识，同时作为 `common.Diagnostic.id` 与 `common.DiagnosticSource.linter` 的取值。
pub const rule_id = api.RuleId.suspicious_ignore_open.text();

/// 共享平台错误映射入口；实现位于 `support.zig`。
const mapPlatformError = support.mapPlatformError;

/// 声明形态阶段回调：检查类成员在不可继承类中的 `open` 修饰符并发射诊断。
///
/// `lowered` 借用自 `Database.lower`，回调不持有其内存；诊断文本由 `ctx.sink` 复制托管。
pub fn onDecl(
    ctx: *RuleContext,
    _: *anyopaque,
    lowered: *const frontend.LoweredFile,
) LintError!void {
    const lint_ctx = ctx.lint_ctx orelse return;
    const tokens = lint_ctx.tokens(ctx.file) catch |err| return mapPlatformError(err);
    const when_ctx: analysis.platform.Context = .{
        .db = lint_ctx.db,
        .file = ctx.file,
        .arena = ctx.alloc,
    };
    for (lowered.hir_file.items) |*item| {
        try checkItem(ctx, &when_ctx, item, tokens);
    }
}

/// 递归检查顶层声明与容器成员中的类声明，按类是否可继承判定成员 `open` 修饰符。
fn checkItem(
    ctx: *RuleContext,
    when_ctx: *const analysis.platform.Context,
    item: *const common.HirItem,
    tokens: []const common.Token,
) LintError!void {
    if (!(analysis.platform.isItemActive(when_ctx.*, item) catch |err| return mapPlatformError(err))) return;

    switch (item.*) {
        .class => |*class_item| {
            const inheritable = hasModifier(class_item.modifiers, .open) or
                hasModifier(class_item.modifiers, .abstract);
            for (class_item.members) |*member| {
                if (!(analysis.platform.isItemActive(when_ctx.*, member) catch |err| return mapPlatformError(err))) continue;
                const actual = unwrapMacroItem(member);
                if (!(analysis.platform.isItemActive(when_ctx.*, actual) catch |err| return mapPlatformError(err))) continue;
                if (!inheritable) {
                    switch (actual.*) {
                        .func => |*func_item| {
                            try checkMember(
                                ctx,
                                func_item.modifiers,
                                annotationsEnd(func_item.annotations, actual.range().start),
                                actual.range(),
                                funcNameRange(func_item.name),
                                tokens,
                            );
                        },
                        .prop => |*prop_item| {
                            try checkMember(
                                ctx,
                                prop_item.modifiers,
                                annotationsEnd(prop_item.annotations, actual.range().start),
                                actual.range(),
                                prop_item.name.range,
                                tokens,
                            );
                        },
                        else => {},
                    }
                }
                try checkNestedItem(ctx, when_ctx, actual, tokens);
            }
        },
        .interface => |*interface_item| {
            for (interface_item.members) |*member| try checkNestedMember(ctx, when_ctx, member, tokens);
        },
        .struct_ => |*struct_item| {
            for (struct_item.members) |*member| try checkNestedMember(ctx, when_ctx, member, tokens);
        },
        .enum_ => |*enum_item| {
            for (enum_item.members) |*member| try checkNestedMember(ctx, when_ctx, member, tokens);
        },
        .extend_ => |*extend_item| {
            for (extend_item.members) |*member| try checkNestedMember(ctx, when_ctx, member, tokens);
        },
        .foreign => |*foreign_item| {
            for (foreign_item.members) |*member| try checkNestedMember(ctx, when_ctx, member, tokens);
        },
        .macro_expand => |*me| if (me.wrapped) |wrapped| try checkItem(ctx, when_ctx, wrapped, tokens),
        else => {},
    }
}

/// 逐层解开声明位置 `@Macro` 包装，返回实际声明节点。
fn unwrapMacroItem(item: *const common.HirItem) *const common.HirItem {
    var current = item;
    while (current.* == .macro_expand) {
        current = current.macro_expand.wrapped orelse break;
    }
    return current;
}

/// 解开成员位置的宏包装并在声明活跃时继续递归检查嵌套类。
fn checkNestedMember(
    ctx: *RuleContext,
    when_ctx: *const analysis.platform.Context,
    member: *const common.HirItem,
    tokens: []const common.Token,
) LintError!void {
    if (!(analysis.platform.isItemActive(when_ctx.*, member) catch |err| return mapPlatformError(err))) return;
    const actual = unwrapMacroItem(member);
    if (!(analysis.platform.isItemActive(when_ctx.*, actual) catch |err| return mapPlatformError(err))) return;
    try checkNestedItem(ctx, when_ctx, actual, tokens);
}

/// 仅在成员为可包含嵌套类的容器声明时继续递归检查。
fn checkNestedItem(
    ctx: *RuleContext,
    when_ctx: *const analysis.platform.Context,
    item: *const common.HirItem,
    tokens: []const common.Token,
) LintError!void {
    switch (item.*) {
        .class, .interface, .struct_, .enum_, .extend_, .foreign => try checkItem(ctx, when_ctx, item, tokens),
        else => {},
    }
}

/// 检查单个类成员的修饰符，在含 `open` 时确认其 token 存在并按成员声明起点单列发射诊断。
///
/// `annotations_end_offset` 为成员注解结束后的扫描起点，`member_range` 为成员声明区间，
/// `name_range` 为成员名区间；诊断区间取成员声明起点单列，与 cjc 一致。
/// `tokens` 借用自 `FileQueryState.tokens`，调用方不得释放。
fn checkMember(
    ctx: *RuleContext,
    modifiers: []const common.Modifier,
    annotations_end_offset: u32,
    member_range: common.TextRange,
    name_range: common.TextRange,
    tokens: []const common.Token,
) LintError!void {
    if (!hasModifier(modifiers, .open)) return;
    _ = findUniqueModifierRange(tokens, annotations_end_offset, name_range.start, .kw_open) orelse return;

    var message_buffer: [160]u8 = undefined;
    const message = std.fmt.bufPrint(
        &message_buffer,
        "the current member should not have '{s}' modifier because it is in a non-inheritable class",
        .{Rules.modifierName(.open)},
    ) catch unreachable;

    const single_end: u32 = @min(member_range.start + 1, ctx.source_text.len);
    try ctx.emit(.{
        .rule_id = rule_id,
        .file = ctx.file,
        .range = .{ .start = member_range.start, .end = @max(member_range.start, single_end) },
        .message = message,
    });
}

/// 返回函数名的源码区间；普通标识符与可重载运算符名均取其 `Name.range`。
fn funcNameRange(name: common.FuncName) common.TextRange {
    return switch (name) {
        .ident => |ident| ident.range,
        .operator => |op| op.range,
    };
}

/// 判断修饰符切片是否包含指定修饰符。
fn hasModifier(modifiers: []const common.Modifier, target: common.Modifier) bool {
    for (modifiers) |mod| {
        if (mod == target) return true;
    }
    return false;
}

/// 计算注解列表结束后的首个字节位置；无注解时返回声明起始字节。
fn annotationsEnd(annotations: []const common.Annotation, fallback: u32) u32 {
    var end = fallback;
    for (annotations) |annotation| {
        if (annotation.range.end > end) end = annotation.range.end;
    }
    return end;
}

/// 在给定字节区间内查找唯一一个指定词法单元的 token 区间；不存在或存在多个时返回 `null`。
///
/// `tokens` 按 `span.start` 升序排列；复用 `ranges.zig` 的二分定位首个起点不早于
/// `start_offset` 的 token，再扫描起点早于 `end_offset` 的 token 并筛出区间完整落在
/// `[start_offset, end_offset]` 内的命中。
fn findUniqueModifierRange(
    tokens: []const common.Token,
    start_offset: u32,
    end_offset: u32,
    tag: common.TokenTag,
) ?common.TextRange {
    var found: ?common.TextRange = null;
    var index = ranges_mod.lowerBoundTokenStart(tokens, start_offset);
    while (index < tokens.len and tokens[index].span.start < end_offset) : (index += 1) {
        const tok = tokens[index];
        if (tok.tag != tag) continue;
        if (tok.span.end > end_offset) continue;
        if (found != null) return null;
        found = .{ .start = tok.span.start, .end = tok.span.end };
    }
    return found;
}

/// 共享测试用诊断发射器状态；实现位于 `support.zig`。
const TestSink = support.TestSink;

test "ignore_open 在不可继承类成员上发射 open token 区间与消息" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\class Test {
        \\    open protected func f() {}
        \\    open prop p: Int64 { get() { 1 } }
        \\}
        \\open class Base {
        \\    open func g() {}
        \\}
        \\abstract class AbstractBase {
        \\    open func h() {}
        \\}
    ;
    const file = try db.addWorkspaceFile("/decl/ignore_open.cj", src, .{});
    const lowered = try db.lower(file);
    _ = try db.parse(file);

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
        .phase = .decl,
        .file = file,
        .version = 0,
        .source_text = src,
        .state = @ptrCast(&state_marker),
    };

    try onDecl(&rc, &state_marker, lowered);

    try std.testing.expectEqual(@as(usize, 2), state.out.items.len);
    const first_open_start: u32 = @intCast(std.mem.indexOf(u8, src, "open protected").?);
    const second_open_start: u32 = @intCast(std.mem.indexOf(u8, src, "open prop").?);
    try std.testing.expectEqual(common.TextRange{ .start = first_open_start, .end = first_open_start + 1 }, state.out.items[0].range);
    try std.testing.expectEqual(common.TextRange{ .start = second_open_start, .end = second_open_start + 1 }, state.out.items[1].range);
    try std.testing.expectEqualStrings(rule_id, state.out.items[0].id.?);
    try std.testing.expectEqualStrings(
        "the current member should not have 'open' modifier because it is in a non-inheritable class",
        state.out.items[0].message,
    );
    try std.testing.expectEqual(common.Severity.warning, state.out.items[0].severity);
    try std.testing.expect(common.DiagnosticSource.eql(.{ .linter = rule_id }, state.out.items[0].source));
}

test "ignore_open 忽略可继承类、接口与非 open 成员" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\interface I {
        \\    open func f(): Unit
        \\}
        \\class C {
        \\    func g() {}
        \\}
        \\class D {
        \\    @When[os == "Windows"]
        \\    open func h() {}
        \\}
    ;
    const file = try db.addWorkspaceFile("/decl/ignore_open_negative.cj", src, .{});
    const lowered = try db.lower(file);
    _ = try db.parse(file);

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
        .phase = .decl,
        .file = file,
        .version = 0,
        .source_text = src,
        .state = @ptrCast(&state_marker),
    };

    try onDecl(&rc, &state_marker, lowered);
    try std.testing.expectEqual(@as(usize, 0), state.out.items.len);
}
