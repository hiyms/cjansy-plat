// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 语法阶段规则：跨行续接告警与冗余修饰符判定与诊断发射。

const std = @import("std");
const common = @import("common");
const frontend = @import("frontend");
const analysis = @import("analysis");
const api = @import("../api.zig");
const config_mod = @import("../config.zig");
const directive_mod = @import("../directive.zig");
const registry_mod = @import("../registry.zig");
const sink_mod = @import("../sink.zig");
const support = @import("support.zig");

const Config = config_mod.Config;
const DirectiveStore = directive_mod.DirectiveStore;
const LintError = api.LintError;
const RuleRegistry = registry_mod.RuleRegistry;
const Sink = sink_mod.Sink;
const Modifier = common.Modifier;
const Rules = analysis.decl.Rules;

/// 跨行续接换行诊断的规则标识。
pub const confusing_newline_rule_id = api.RuleId.style_confusing_newline.text();

/// 冗余修饰符诊断的规则标识。
pub const redundant_modifier_rule_id = api.RuleId.style_redundant_modifier.text();

/// 声明修饰符所在语法作用域的粗分类，直接复用前端 lint 钩子定义以避免重复枚举。
pub const ModifierScope = frontend.lint_hook.ModifierScope;

const ModifierMask = std.EnumSet(Modifier);

/// 检查跨换行续接表达式并发射 `opencj::style_confusing_newline` 诊断。
///
/// `first_nl_range` 为首个被跳过的 `nl` 词法单元区间，`hint_range` 为提示范围
/// `[前一非换行词法单元起点, 续接词法单元终点)`；`prev_text` 与 `next_text` 为换行前后两个
/// 非换行词法单元的源码文本，用于拼接与 cjc 一致的关联提示；消息与关联信息由 `sink` 托管。
pub fn checkConfusingNewline(
    sink: *Sink,
    file: common.FileId,
    first_nl_range: common.TextRange,
    hint_range: common.TextRange,
    prev_text: []const u8,
    next_text: []const u8,
) LintError!void {
    const related_message = std.fmt.allocPrint(
        sink.alloc,
        "possibly confusing line terminator between '{s}' and '{s}'",
        .{ prev_text, next_text },
    ) catch return error.OutOfMemory;
    defer sink.alloc.free(related_message);
    const related = [_]common.RelatedInfo{.{
        .file = file,
        .range = hint_range,
        .message = related_message,
    }};
    try sink.emit(.{
        .rule_id = confusing_newline_rule_id,
        .file = file,
        .range = first_nl_range,
        .message = "possibly confusing line terminator",
        .related = &related,
    });
}

/// 检查一次声明解析收集到的完整修饰符集合并发射 `opencj::style_redundant_modifier` 诊断。
///
/// `decl_kind` 为声明关键字对应的 `common.SyntaxKind`；`modifiers` 与 `mod_ranges`
/// 一一对应且按源码顺序排列；`decl_range` 为声明关键字 token 区间。`owner_abstract`
/// 为所属类是否带 `abstract` 修饰符，用于把 `class_body` 区分为抽象类体。
/// 指针内存约定：`modifiers`、`mod_ranges` 仅作只读借用；诊断数据由 `sink` 复制托管。
pub fn checkRedundantModifier(
    sink: *Sink,
    file: common.FileId,
    decl_kind: common.SyntaxKind,
    modifier_scope: ModifierScope,
    owner_abstract: bool,
    modifiers: []const Modifier,
    mod_ranges: []const common.TextRange,
    decl_range: common.TextRange,
) LintError!void {
    if (modifiers.len != mod_ranges.len) return error.InvalidRange;
    if (modifiers.len == 0) return;

    const kind = defKindOfSyntaxKind(decl_kind) orelse return;
    const scope = declScopeOf(modifier_scope, owner_abstract);
    const valid = validModifiers(kind, scope, modifiers);
    if (valid.count() == 0) return;

    var message_buffer: [192]u8 = undefined;
    var related_buffer: [192]u8 = undefined;
    var it = valid.iterator();
    while (it.next()) |mod| {
        const mod_range = firstModifierRange(modifiers, mod_ranges, mod) orelse return error.InvalidRange;
        const mod_name = Rules.modifierName(mod);
        const message = std.fmt.bufPrint(&message_buffer, "redundant modifier: '{s}'", .{mod_name}) catch unreachable;

        const rule = Rules.redundant(kind, scope, mod) orelse continue;
        var implied_emitted = false;
        var higher_it = rule.implied_by.iterator();
        while (higher_it.next()) |higher| {
            if (!valid.contains(higher)) continue;
            const higher_range = firstModifierRange(modifiers, mod_ranges, higher) orelse return error.InvalidRange;
            const higher_name = Rules.modifierName(higher);
            const related_message = std.fmt.bufPrint(&related_buffer, "'{s}' implies '{s}'", .{ higher_name, mod_name }) catch unreachable;
            try emitRedundant(sink, file, mod_range, message, higher_range, related_message);
            implied_emitted = true;
            break;
        }
        if (implied_emitted) continue;
        if (rule.always) {
            const related_message = if (rule.always_hint) |hint|
                hint
            else
                std.fmt.bufPrint(&related_buffer, "interface member implies '{s}'", .{mod_name}) catch unreachable;
            try emitRedundant(sink, file, mod_range, message, decl_range, related_message);
            continue;
        }
    }
}

/// 发射单条冗余修饰符诊断，关联区间指向隐含修饰符或声明起始。
fn emitRedundant(
    sink: *Sink,
    file: common.FileId,
    range: common.TextRange,
    message: []const u8,
    related_range: common.TextRange,
    related_message: []const u8,
) LintError!void {
    const related = [_]common.RelatedInfo{.{
        .file = file,
        .range = related_range,
        .message = related_message,
    }};
    try sink.emit(.{
        .rule_id = redundant_modifier_rule_id,
        .file = file,
        .range = range,
        .message = message,
        .related = &related,
    });
}

/// 将声明关键字语法类别映射为 `analysis.decl.Rules.DefKind`；未登记的声明类别返回 `null`。
fn defKindOfSyntaxKind(kind: common.SyntaxKind) ?Rules.DefKind {
    return switch (kind) {
        .class_decl => .class,
        .interface_decl => .interface,
        .struct_decl => .struct_,
        .enum_decl => .enum_,
        .extend_decl => .extend_,
        .func_decl => .func,
        .main_decl => .main_func,
        .macro_decl => .macro_decl,
        .var_decl => .variable,
        .prop_decl => .prop,
        .type_alias_decl => .type_alias,
        .init_decl => .ctor,
        .primary_ctor_decl => .primary_ctor,
        .finalizer_decl => .finalizer,
        .foreign_decl => .foreign,
        else => null,
    };
}

/// 将前端修饰符作用域与所属类抽象性映射为 `analysis.decl.Rules.DeclScope`。
fn declScopeOf(scope: ModifierScope, owner_abstract: bool) Rules.DeclScope {
    return switch (scope) {
        .top_level => .top_level,
        .class_body => if (owner_abstract) .abstract_class_body else .class_body,
        .interface_body => .interface_body,
        .other => .local_block,
    };
}

/// 按 `analysis/decl/Rules.zig` 第 1 至 3 步的重复、允许与冲突过滤计算有效修饰符集合。
fn validModifiers(kind: Rules.DefKind, scope: Rules.DeclScope, modifiers: []const Modifier) ModifierMask {
    var seen: ModifierMask = .empty;
    var traversed: ModifierMask = .empty;
    var valid: ModifierMask = .empty;

    for (modifiers) |mod| {
        if (seen.contains(mod)) continue;
        seen.insert(mod);

        if (kind == .variable and mod == .const_) continue;
        if (Rules.allowed(kind, scope, mod) != .allowed) continue;

        const conflict_mask = Rules.conflicts(kind, scope, mod);
        var has_collision = false;
        var conflict_it = conflict_mask.iterator();
        while (conflict_it.next()) |cm| {
            if (!traversed.contains(cm)) continue;
            has_collision = true;
            valid.remove(cm);
        }
        traversed.insert(mod);
        if (!has_collision) valid.insert(mod);
    }
    return valid;
}

/// 在按源码顺序排列的修饰符与区间切片中查找指定修饰符首次出现的 token 区间。
fn firstModifierRange(
    modifiers: []const Modifier,
    mod_ranges: []const common.TextRange,
    target: Modifier,
) ?common.TextRange {
    for (modifiers, mod_ranges) |mod, range| {
        if (mod == target) return range;
    }
    return null;
}

/// 共享测试用诊断发射器状态；实现位于 `support.zig`。
const TestSink = support.TestSink;

test "checkConfusingNewline 发射规则标识、首个换行区间与提示区间" {
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();

    var sink = state.sink();
    const file = common.FileId{ .index = 2, .generation = 1 };
    const first_nl = common.TextRange{ .start = 7, .end = 8 };
    const hint = common.TextRange{ .start = 4, .end = 13 };

    try checkConfusingNewline(&sink, file, first_nl, hint, "a", "+");

    try std.testing.expectEqual(@as(usize, 1), state.out.items.len);
    const diag = state.out.items[0];
    try std.testing.expectEqualStrings(confusing_newline_rule_id, diag.id.?);
    try std.testing.expectEqual(file, diag.file);
    try std.testing.expectEqual(first_nl, diag.range);
    try std.testing.expectEqual(common.Severity.warning, diag.severity);
    try std.testing.expect(common.DiagnosticSource.eql(.{ .linter = confusing_newline_rule_id }, diag.source));
    try std.testing.expectEqualStrings("possibly confusing line terminator", diag.message);
    try std.testing.expectEqual(@as(usize, 1), diag.related.len);
    try std.testing.expectEqual(file, diag.related[0].file.?);
    try std.testing.expectEqual(hint, diag.related[0].range);
    try std.testing.expectEqualStrings("possibly confusing line terminator between 'a' and '+'", diag.related[0].message);
}

test "checkRedundantModifier 覆盖接口、类与抽象类体矩阵及 {higher} 生成" {
    const Case = struct {
        decl_kind: common.SyntaxKind,
        scope: ModifierScope,
        owner_abstract: bool,
        modifiers: []const Modifier,
        ranges: []const common.TextRange,
        expected_range: common.TextRange,
        expected_related: common.TextRange,
        expected_message: []const u8,
    };
    const class_decl_range = common.TextRange{ .start = 20, .end = 25 };
    const cases = [_]Case{
        .{
            .decl_kind = .interface_decl,
            .scope = .top_level,
            .owner_abstract = false,
            .modifiers = &.{.open},
            .ranges = &.{.{ .start = 0, .end = 4 }},
            .expected_range = .{ .start = 0, .end = 4 },
            .expected_related = class_decl_range,
            .expected_message = "redundant modifier: 'open'",
        },
        .{
            .decl_kind = .func_decl,
            .scope = .interface_body,
            .owner_abstract = false,
            .modifiers = &.{.public},
            .ranges = &.{.{ .start = 4, .end = 10 }},
            .expected_range = .{ .start = 4, .end = 10 },
            .expected_related = class_decl_range,
            .expected_message = "redundant modifier: 'public'",
        },
        .{
            .decl_kind = .func_decl,
            .scope = .interface_body,
            .owner_abstract = false,
            .modifiers = &.{.open},
            .ranges = &.{.{ .start = 11, .end = 15 }},
            .expected_range = .{ .start = 11, .end = 15 },
            .expected_related = class_decl_range,
            .expected_message = "redundant modifier: 'open'",
        },
        .{
            .decl_kind = .prop_decl,
            .scope = .interface_body,
            .owner_abstract = false,
            .modifiers = &.{.public},
            .ranges = &.{.{ .start = 16, .end = 22 }},
            .expected_range = .{ .start = 16, .end = 22 },
            .expected_related = class_decl_range,
            .expected_message = "redundant modifier: 'public'",
        },
        .{
            .decl_kind = .class_decl,
            .scope = .top_level,
            .owner_abstract = false,
            .modifiers = &.{ .open, .abstract },
            .ranges = &.{ .{ .start = 0, .end = 4 }, .{ .start = 5, .end = 13 } },
            .expected_range = .{ .start = 0, .end = 4 },
            .expected_related = .{ .start = 5, .end = 13 },
            .expected_message = "redundant modifier: 'open'",
        },
        .{
            .decl_kind = .class_decl,
            .scope = .top_level,
            .owner_abstract = false,
            .modifiers = &.{ .open, .sealed, .abstract },
            .ranges = &.{
                .{ .start = 0, .end = 4 },
                .{ .start = 5, .end = 11 },
                .{ .start = 12, .end = 20 },
            },
            .expected_range = .{ .start = 0, .end = 4 },
            .expected_related = .{ .start = 5, .end = 11 },
            .expected_message = "redundant modifier: 'open'",
        },
        .{
            .decl_kind = .class_decl,
            .scope = .top_level,
            .owner_abstract = false,
            .modifiers = &.{ .public, .sealed },
            .ranges = &.{ .{ .start = 0, .end = 6 }, .{ .start = 7, .end = 13 } },
            .expected_range = .{ .start = 0, .end = 6 },
            .expected_related = .{ .start = 7, .end = 13 },
            .expected_message = "redundant modifier: 'public'",
        },
        .{
            .decl_kind = .func_decl,
            .scope = .class_body,
            .owner_abstract = true,
            .modifiers = &.{ .open, .abstract },
            .ranges = &.{ .{ .start = 0, .end = 4 }, .{ .start = 5, .end = 13 } },
            .expected_range = .{ .start = 0, .end = 4 },
            .expected_related = .{ .start = 5, .end = 13 },
            .expected_message = "redundant modifier: 'open'",
        },
    };

    for (cases) |case| {
        var state: TestSink = undefined;
        state.init();
        defer state.deinit();
        var sink = state.sink();
        const file = common.FileId{ .index = 4, .generation = 0 };

        try checkRedundantModifier(
            &sink,
            file,
            case.decl_kind,
            case.scope,
            case.owner_abstract,
            case.modifiers,
            case.ranges,
            class_decl_range,
        );

        try std.testing.expectEqual(@as(usize, 1), state.out.items.len);
        const diag = state.out.items[0];
        try std.testing.expectEqualStrings(redundant_modifier_rule_id, diag.id.?);
        try std.testing.expectEqual(case.expected_range, diag.range);
        try std.testing.expectEqualStrings(case.expected_message, diag.message);
        try std.testing.expectEqual(@as(usize, 1), diag.related.len);
        try std.testing.expectEqual(case.expected_related, diag.related[0].range);
    }
}

test "checkRedundantModifier 顶层 open interface 文案描述接口声明自身" {
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    var sink = state.sink();
    const file = common.FileId{ .index = 6, .generation = 0 };
    const decl_range = common.TextRange{ .start = 10, .end = 19 };

    try checkRedundantModifier(
        &sink,
        file,
        .interface_decl,
        .top_level,
        false,
        &.{.open},
        &.{.{ .start = 0, .end = 4 }},
        decl_range,
    );
    try std.testing.expectEqual(@as(usize, 1), state.out.items.len);
    try std.testing.expectEqualStrings("redundant modifier: 'open'", state.out.items[0].message);
    try std.testing.expectEqual(decl_range, state.out.items[0].related[0].range);
    try std.testing.expectEqualStrings("interface member implies 'open'", state.out.items[0].related[0].message);

    state.out.clearRetainingCapacity();
    try checkRedundantModifier(
        &sink,
        file,
        .interface_decl,
        .top_level,
        false,
        &.{ .open, .sealed },
        &.{ .{ .start = 1, .end = 5 }, .{ .start = 6, .end = 12 } },
        decl_range,
    );
    try std.testing.expectEqual(@as(usize, 1), state.out.items.len);
    try std.testing.expectEqual(common.TextRange{ .start = 6, .end = 12 }, state.out.items[0].related[0].range);
    try std.testing.expectEqualStrings("'sealed' implies 'open'", state.out.items[0].related[0].message);
}

test "checkRedundantModifier 过滤非法、冲突与重复修饰符" {
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    var sink = state.sink();
    const file = common.FileId{ .index = 5, .generation = 0 };

    // 非抽象类体不允许 abstract，open 不因非法的 abstract 而冗余。
    const non_abstract_mods = [_]Modifier{ .open, .abstract };
    const non_abstract_ranges = [_]common.TextRange{
        .{ .start = 0, .end = 4 },
        .{ .start = 5, .end = 13 },
    };
    try checkRedundantModifier(
        &sink,
        file,
        .func_decl,
        .class_body,
        false,
        &non_abstract_mods,
        &non_abstract_ranges,
        .{ .start = 20, .end = 24 },
    );
    try std.testing.expectEqual(@as(usize, 0), state.out.items.len);

    // 重复 public 只按首次出现发射一条，且 range 取首次出现的 token 区间。
    const dup_mods = [_]Modifier{ .public, .public, .sealed };
    const dup_ranges = [_]common.TextRange{
        .{ .start = 0, .end = 6 },
        .{ .start = 7, .end = 13 },
        .{ .start = 14, .end = 20 },
    };
    try checkRedundantModifier(
        &sink,
        file,
        .class_decl,
        .top_level,
        false,
        &dup_mods,
        &dup_ranges,
        .{ .start = 21, .end = 26 },
    );
    try std.testing.expectEqual(@as(usize, 1), state.out.items.len);
    try std.testing.expectEqual(common.TextRange{ .start = 0, .end = 6 }, state.out.items[0].range);
    try std.testing.expectEqualStrings("redundant modifier: 'public'", state.out.items[0].message);

    // 切片长度不一致按非法区间返回，不发射诊断。
    const mismatch_ranges = [_]common.TextRange{.{ .start = 0, .end = 4 }};
    try std.testing.expectError(
        error.InvalidRange,
        checkRedundantModifier(
            &sink,
            file,
            .interface_decl,
            .top_level,
            false,
            &[_]Modifier{ .open, .sealed },
            &mismatch_ranges,
            .{ .start = 10, .end = 15 },
        ),
    );
}
