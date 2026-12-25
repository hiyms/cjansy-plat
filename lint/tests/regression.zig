// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! lint 子包回归测试入口：冻结清单、默认配置样例、配置优先级、指令预留、集合展开与漂移防护。

const std = @import("std");
const common = @import("common");
const lint = @import("lint");

const Config = lint.Config;
const Level = lint.Level;
const Rule = lint.Rule;
const RuleMeta = lint.RuleMeta;

/// 冻结清单中的一条 cjc 诊断 kind 与频次。
const FrozenKind = struct {
    kind: []const u8,
    count: u64,
};

/// 解析冻结清单文本；`kind` 切片借用自 `text`，返回切片内存由 `alloc` 分配。
fn parseFrozenKinds(alloc: std.mem.Allocator, text: []const u8) ![]const FrozenKind {
    var list: std.ArrayListUnmanaged(FrozenKind) = .empty;
    errdefer list.deinit(alloc);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0 or line[0] == '#') continue;
        var tokens = std.mem.tokenizeAny(u8, line, " \t");
        const kind = tokens.next() orelse return error.InvalidFixture;
        const count_text = tokens.next() orelse return error.InvalidFixture;
        if (tokens.next() != null) return error.InvalidFixture;
        const count = try std.fmt.parseInt(u64, count_text, 10);
        try list.append(alloc, .{ .kind = kind, .count = count });
    }
    return list.toOwnedSlice(alloc);
}

/// 判断规则元数据是否列出指定集合。
fn metaListsSet(meta: *const RuleMeta, set_name: []const u8) bool {
    for (meta.sets) |name| {
        if (std.mem.eql(u8, name, set_name)) return true;
    }
    return false;
}

test "默认规则集覆盖 missing_warning 清单与扩展规则" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const frozen = try parseFrozenKinds(arena.allocator(), @embedFile("fixtures/missing_warning_kinds.txt"));
    try std.testing.expectEqual(@as(usize, 25), frozen.len);
    try std.testing.expectEqual(@as(usize, 29), lint.registry.builtinRules().len);

    var total: u64 = 0;
    for (frozen, 0..) |entry, i| {
        try std.testing.expect(entry.count > 0);
        total += entry.count;
        for (frozen[0..i]) |previous| {
            try std.testing.expect(!std.mem.eql(u8, previous.kind, entry.kind));
        }

        const rule = lint.registry.byCjcKind(entry.kind) orelse return error.TestUnexpectedResult;
        try std.testing.expectEqualStrings(entry.kind, rule.meta.cjc_kind.?);
        try std.testing.expect(rule.meta.default_enabled);
        try std.testing.expectEqual(Level.warning, rule.meta.default_level);
        try std.testing.expect(std.mem.startsWith(u8, rule.meta.id, rule.meta.category.name()));
        try std.testing.expect(metaListsSet(&rule.meta, lint.registry.SetName.default));
        try std.testing.expectEqualStrings(rule.meta.id, lint.registry.byId(rule.meta.id).?.meta.id);
    }
    try std.testing.expectEqual(@as(u64, 65056), total);
    try std.testing.expect(lint.registry.byCjcKind("chir_dce_unreachable_if") == null);

    for (lint.registry.defaultRuleSet()) |rule| {
        if (rule.meta.cjc_kind) |kind| {
            try std.testing.expect(lint.registry.byCjcKind(kind) != null);
        } else {
            try std.testing.expect(rule.meta.fixable);
        }
    }
}

test "集合成员展开与引用完整性" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const registry = lint.registry.RuleRegistry.init(lint.registry.builtinRules());
    try std.testing.expectEqual(@as(usize, 4), lint.registry.builtinSets().len);

    const Expectation = struct {
        name: []const u8,
        count: usize,
    };
    const expectations = [_]Expectation{
        .{ .name = lint.registry.SetName.default, .count = 29 },
        .{ .name = lint.registry.SetName.dead_code, .count = 15 },
        .{ .name = lint.registry.SetName.refactor, .count = 8 },
        .{ .name = lint.registry.SetName.readability, .count = 10 },
    };
    for (expectations) |expectation| {
        const set = lint.registry.bySetName(expectation.name) orelse return error.TestUnexpectedResult;
        const expanded = try lint.registry.expandSet(alloc, &set, &registry);
        try std.testing.expectEqual(expectation.count, expanded.len);

        for (expanded, 0..) |rule, i| {
            if (i > 0) {
                try std.testing.expect(std.mem.lessThan(u8, expanded[i - 1].meta.id, rule.meta.id));
            }
            try std.testing.expect(metaListsSet(&rule.meta, expectation.name));
            try std.testing.expect(lint.registry.setContains(&set, &registry, rule.meta.id));
        }

        for (lint.registry.builtinRules()) |rule| {
            const listed = metaListsSet(&rule.meta, expectation.name);
            try std.testing.expectEqual(listed, lint.registry.setContains(&set, &registry, rule.meta.id));
            var expanded_member = false;
            for (expanded) |member| {
                if (std.mem.eql(u8, member.meta.id, rule.meta.id)) {
                    expanded_member = true;
                    break;
                }
            }
            try std.testing.expectEqual(listed, expanded_member);
        }
    }

    const default_set = lint.registry.bySetName(lint.registry.SetName.default).?;
    const expanded_default = try lint.registry.expandSet(alloc, &default_set, &registry);
    const default_rules = lint.registry.defaultRuleSet();
    try std.testing.expectEqual(@as(usize, 29), default_rules.len);
    for (expanded_default, default_rules) |expanded_rule, default_rule| {
        try std.testing.expectEqualStrings(expanded_rule.meta.id, default_rule.meta.id);
    }
}

test "default_config.json 解析、默认规则集与路径覆盖" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cfg = try Config.parse(arena.allocator(), @embedFile("fixtures/default_config.json"));
    try std.testing.expect(cfg.enabled);
    try std.testing.expectEqual(@as(?Level, .warning), cfg.global_default);
    try std.testing.expectEqual(@as(?Level, .err), cfg.cap_lints);
    try std.testing.expectEqual(@as(usize, 0), cfg.enable.len);
    try std.testing.expectEqual(@as(usize, 0), cfg.disable.len);
    try std.testing.expectEqual(@as(usize, 0), cfg.rules.len);
    try std.testing.expectEqual(@as(usize, 3), cfg.sets.len);
    try std.testing.expectEqual(@as(usize, 4), cfg.categories.len);
    try std.testing.expectEqual(@as(usize, 1), cfg.overrides.len);
    try std.testing.expectEqualStrings("**/generated/**", cfg.overrides[0].path_glob);
    try std.testing.expectEqual(@as(usize, 1), cfg.overrides[0].disable.len);
    try std.testing.expectEqual(@as(usize, 1), cfg.overrides[0].rules.len);

    for (lint.registry.builtinRules()) |rule| {
        try std.testing.expectEqual(@as(?Level, .warning), cfg.effectiveLevel(&rule.meta, null));
        try std.testing.expectEqual(@as(?Level, .warning), cfg.effectiveLevel(&rule.meta, "/repo/src/a.cj"));
    }
    const confusing_newline = lint.registry.byId("opencj::style_confusing_newline").?;
    const unused_import = lint.registry.byId("opencj::unused_import").?;
    const unsecure_unicode = lint.registry.byId("opencj::style_unsecure_unicode").?;
    try std.testing.expectEqual(@as(?Level, null), cfg.effectiveLevel(&confusing_newline.meta, "/repo/generated/a.cj"));
    try std.testing.expectEqual(@as(?Level, null), cfg.effectiveLevel(&unused_import.meta, "/repo/generated/a.cj"));
    try std.testing.expectEqual(@as(?Level, .warning), cfg.effectiveLevel(&unsecure_unicode.meta, "/repo/generated/a.cj"));
    try std.testing.expectEqual(@as(?Level, .err), cfg.capLint(.err));
}

test "配置优先级按固定顺序合并并支持有序 CLI 覆盖层" {
    const variable = lint.registry.byId("opencj::unused_variable").?;
    const meta = &variable.meta;
    const sets = [_]lint.config.SetLevel{
        .{ .name = lint.registry.SetName.default, .level = .off },
        .{ .name = lint.registry.SetName.dead_code, .level = .warning },
    };
    const categories = [_]lint.config.CategoryLevel{.{ .category = .unused, .level = .err }};
    const disable_targets = [_][]const u8{lint.registry.SetName.dead_code};
    const enable_targets = [_][]const u8{variable.meta.id};
    const rules = [_]lint.config.RuleLevel{.{ .id = variable.meta.id, .level = .warning }};
    const rule_override = [_]lint.config.RuleLevel{.{ .id = variable.meta.id, .level = .warning }};
    const overrides = [_]lint.config.PathOverride{
        .{
            .path_glob = "**/generated/**",
            .disable = &disable_targets,
            .enable = &enable_targets,
            .sets = &sets,
            .categories = &categories,
            .rules = &rule_override,
        },
        .{
            .path_glob = "**/special/**",
            .disable = &disable_targets,
            .enable = &enable_targets,
        },
    };
    const cli = [_]lint.config.CliOverride{
        .{ .target = "opencj::unused", .level = .err },
        .{ .target = variable.meta.id, .level = .off },
        .{ .target = variable.meta.id, .level = .warning },
    };

    var cfg: Config = .{
        .global_default = .warning,
        .sets = &sets,
        .categories = &categories,
        .disable = &disable_targets,
        .enable = &enable_targets,
    };
    // 集合命中时后写覆盖先写；类别覆盖集合；disable 置空后 enable 恢复之前的基准级别。
    try std.testing.expectEqual(@as(?Level, .err), cfg.effectiveLevel(meta, null));

    cfg.rules = &rules;
    try std.testing.expectEqual(@as(?Level, .warning), cfg.effectiveLevel(meta, null));

    cfg.overrides = &overrides;
    try std.testing.expectEqual(@as(?Level, .warning), cfg.effectiveLevel(meta, "/repo/generated/a.cj"));
    try std.testing.expectEqual(@as(?Level, .warning), cfg.effectiveLevel(meta, "/repo/special/a.cj"));
    try std.testing.expectEqual(@as(?Level, .warning), cfg.effectiveLevel(meta, "/repo/src/a.cj"));

    cfg.cli_overrides = &cli;
    try std.testing.expectEqual(@as(?Level, .warning), cfg.effectiveLevel(meta, "/repo/src/a.cj"));

    const before_fingerprint = cfg.fingerprint();
    cfg.cap_lints = .warning;
    try std.testing.expectEqual(@as(?Level, .warning), cfg.capLint(.err));
    try std.testing.expectEqual(@as(?Level, .warning), cfg.capLint(.warning));
    try std.testing.expectEqual(@as(?Level, null), cfg.capLint(null));
    try std.testing.expect(cfg.fingerprint() != before_fingerprint);
    cfg.cap_lints = .off;
    try std.testing.expectEqual(@as(?Level, null), cfg.capLint(.warning));

    cfg.enabled = false;
    try std.testing.expectEqual(@as(?Level, null), cfg.effectiveLevel(meta, "/repo/generated/a.cj"));

    try std.testing.expect(lint.config.matchTarget(lint.registry.SetName.dead_code, meta));
    try std.testing.expect(lint.config.matchTarget("opencj::unused_*", meta));
    try std.testing.expect(!lint.config.matchTarget("opencj::style_*", meta));
    try std.testing.expect(lint.config.matchPathGlob("**/generated/**", "/repo/generated/a.cj"));
    try std.testing.expect(!lint.config.matchPathGlob("**/generated/**", "/repo/src/a.cj"));
}

test "指令预留结构保持空集合并按目标与 forbid 判定" {
    const variable = lint.registry.byId("opencj::unused_variable").?;
    const registry = lint.registry.RuleRegistry.init(lint.registry.builtinRules());
    const empty: lint.directive.DirectiveStore = .{};
    try std.testing.expectEqual(@as(usize, 0), empty.entries.len);
    try std.testing.expectEqual(@as(usize, 0), empty.forbid_ranges.len);

    const file = commonFileId(1);
    const range: common.TextRange = .{ .start = 10, .end = 12 };
    try std.testing.expectEqual(
        @as(?Level, .warning),
        empty.resolve(&registry, &variable.meta, file, range, .warning),
    );
    try std.testing.expectEqual(
        @as(?Level, null),
        empty.resolve(&registry, &variable.meta, file, range, null),
    );

    try std.testing.expect((lint.directive.DirectiveTarget{ .all = {} }).matches(&registry, &variable.meta));
    try std.testing.expect((lint.directive.DirectiveTarget{ .category = .unused }).matches(&registry, &variable.meta));
    try std.testing.expect((lint.directive.DirectiveTarget{ .set = lint.registry.SetName.dead_code }).matches(&registry, &variable.meta));
    try std.testing.expect((lint.directive.DirectiveTarget{ .rule = variable.meta.id }).matches(&registry, &variable.meta));
    try std.testing.expect(!(lint.directive.DirectiveTarget{ .category = .style }).matches(&registry, &variable.meta));

    const full_range: common.TextRange = .{ .start = 0, .end = 100 };
    const entries = [_]lint.directive.Directive{.{
        .source = .comment,
        .action = .ignore,
        .scope = .next_line,
        .target = .{ .set = lint.registry.SetName.dead_code },
        .file = file,
        .directive_range = .{ .start = 0, .end = 1 },
        .effective_range = full_range,
        .order = 1,
    }};
    const store: lint.directive.DirectiveStore = .{ .entries = &entries };
    try std.testing.expectEqual(
        @as(?Level, null),
        store.resolve(&registry, &variable.meta, file, range, .warning),
    );
    const forbid_ranges = [_]lint.directive.ForbidRange{.{
        .file = file,
        .target = .{ .category = .unused },
        .effective_range = full_range,
        .order = 2,
    }};
    const forbid_store: lint.directive.DirectiveStore = .{ .entries = &entries, .forbid_ranges = &forbid_ranges };
    try std.testing.expectEqual(
        @as(?Level, .err),
        forbid_store.resolve(&registry, &variable.meta, file, range, .warning),
    );
}

/// 构造测试用文件标识。
fn commonFileId(index: u32) common.FileId {
    return .{ .index = index, .generation = 1 };
}

test "规则元数据与阶段回调及修复装配集合一致" {
    const expected_fixable = [_][]const u8{
        "opencj::style_confusing_newline",
        "opencj::style_redundant_modifier",
        "opencj::style_unsecure_unicode",
        "opencj::suspicious_ignore_open",
        "opencj::suspicious_conflict_import",
        "opencj::suspicious_shadowed_import",
        "opencj::suspicious_unreachable_pattern_sema",
        "opencj::suspicious_useless_exception_type",
        "opencj::unused_typealias_type_parameters",
        "opencj::unused_import",
        "opencj::unused_variable",
        "opencj::unused_function",
        "opencj::unused_expression",
        "opencj::unused_operator_result",
        "opencj::suspicious_unreachable_block_in_expression",
        "opencj::suspicious_unreachable_expression_hint",
        "opencj::suspicious_unreachable_pattern_chir",
        "opencj::style_const_naming",
        "opencj::style_type_naming",
        "opencj::style_lower_camel_naming",
        "opencj::suspicious_redundant_var",
    };

    var fixable_count: usize = 0;
    for (lint.registry.builtinRules()) |rule| {
        switch (rule.meta.min_phase) {
            .lex, .parse => {
                try std.testing.expect(rule.callbacks.init == null);
                try std.testing.expect(rule.callbacks.onDecl == null);
                try std.testing.expect(rule.callbacks.onResolve == null);
                try std.testing.expect(rule.callbacks.onExpand == null);
                try std.testing.expect(rule.callbacks.onTypeck == null);
                try std.testing.expect(rule.callbacks.onPackage == null);
                try std.testing.expect(rule.callbacks.onFlow == null);
                try std.testing.expect(rule.callbacks.finish == null);
            },
            .decl => try std.testing.expect(rule.callbacks.onDecl != null),
            .resolve => try std.testing.expect(rule.callbacks.onResolve != null),
            .expand => try std.testing.expect(rule.callbacks.onExpand != null),
            .typeck => try std.testing.expect(rule.callbacks.onTypeck != null),
            .package => try std.testing.expect(rule.callbacks.onPackage != null),
            .flow => try std.testing.expect(rule.callbacks.onFlow != null),
        }
        if (rule.meta.fixable) {
            fixable_count += 1;
            var listed = false;
            for (expected_fixable) |id| {
                if (std.mem.eql(u8, id, rule.meta.id)) {
                    listed = true;
                    break;
                }
            }
            try std.testing.expect(listed);
        }
    }
    try std.testing.expectEqual(expected_fixable.len, fixable_count);
    for (expected_fixable) |id| {
        const rule: Rule = lint.registry.byId(id) orelse return error.TestUnexpectedResult;
        try std.testing.expect(rule.meta.fixable);
    }
}
