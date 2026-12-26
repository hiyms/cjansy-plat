// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! lint 指令的数据结构与匹配器：当前尚无任何代码从源码产出 `Directive` 或 `ForbidRange` 条目，
//! 会话与解析钩子均构造空 `DirectiveStore`；结构与匹配逻辑预留供后续指令解析接入，
//! `DirectiveStore.resolve` 对空集合走快速返回，避免每条诊断进行空表匹配。

const std = @import("std");
const common = @import("common");
const api = @import("api.zig");
const registry_mod = @import("registry.zig");

const Category = api.Category;
const Level = api.Level;
const RuleMeta = api.RuleMeta;
const RuleRegistry = registry_mod.RuleRegistry;

/// 指令来源；annotation 分支当前不产出条目，预留给未来的 `@!Lint` 解析。
pub const DirectiveSource = enum(u8) {
    comment,
    annotation,
};

/// 指令动作。
pub const DirectiveAction = enum(u8) {
    ignore,
    allow,
    warn,
    deny,
    forbid,

    /// 转换为配置级别；`ignore` 与 `allow` 表示抑制，返回 `null`。
    pub inline fn toLevel(self: DirectiveAction) ?Level {
        return switch (self) {
            .ignore, .allow => null,
            .warn => .warning,
            .deny, .forbid => .err,
        };
    }
};

/// 指令作用域。
pub const DirectiveScope = enum(u8) {
    next_line,
    item,
    block_begin,
    block_end,
    file,
};

/// 单条指令的选择目标；集合作为指令目标时取内置集合的完整标识。
pub const DirectiveTarget = union(enum) {
    all,
    category: Category,
    set: []const u8,
    rule: []const u8,

    /// 判断目标是否命中给定规则；`set` 分支按 `registry.bySetName` 展开后匹配。
    pub fn matches(
        self: DirectiveTarget,
        registry: *const RuleRegistry,
        meta: *const RuleMeta,
    ) bool {
        return switch (self) {
            .all => true,
            .category => |category| meta.category == category,
            .set => |name| blk: {
                const set = registry_mod.bySetName(name) orelse break :blk false;
                break :blk registry_mod.setContains(&set, registry, meta.id);
            },
            .rule => |id| std.mem.eql(u8, id, meta.id),
        };
    }
};

/// 已解析的 lint 抑制或启用指令。
pub const Directive = struct {
    source: DirectiveSource,
    action: DirectiveAction,
    scope: DirectiveScope,
    target: DirectiveTarget,
    file: common.FileId,
    /// 指令自身所在区间。
    directive_range: common.TextRange,
    /// 作用域覆盖区间：`next_line` 为下一代码行，`item` 为当前声明（注解所附着声明，或无后缀注释所在及紧随其后的声明），`block_begin` 为到配对 `block_end` 或文件末尾，`file` 为整个文件。
    effective_range: common.TextRange,
    /// 同一位置多条指令的解析序号，数值大者优先。
    order: u32,
};

/// `forbid` 指令所在文件、生效区间与目标；仅对同文件诊断生效。
pub const ForbidRange = struct {
    file: common.FileId,
    target: DirectiveTarget,
    effective_range: common.TextRange,
    order: u32,
};

/// 单文件的指令集合与匹配器。
pub const DirectiveStore = struct {
    entries: []const Directive = &.{},
    forbid_ranges: []const ForbidRange = &.{},

    /// 按诊断的规则元数据、文件与区间计算最终级别；`forbid` 命中时返回 `.err`。
    ///
    /// 当前无源码指令产出入口，会话默认传入空集合；`entries` 与 `forbid_ranges` 均为空时
    /// 直接返回 `base_level`，不进入匹配循环。
    pub fn resolve(
        self: *const DirectiveStore,
        registry: *const RuleRegistry,
        meta: *const RuleMeta,
        file: common.FileId,
        range: common.TextRange,
        base_level: ?Level,
    ) ?Level {
        if (base_level == null) return null;
        if (self.entries.len == 0 and self.forbid_ranges.len == 0) return base_level;

        for (self.forbid_ranges) |forbid_range| {
            if (!common.FileId.eql(forbid_range.file, file)) continue;
            if (!forbid_range.target.matches(registry, meta)) continue;
            if (!forbid_range.effective_range.contains(range.start)) continue;
            return .err;
        }

        var best_index: ?usize = null;
        for (self.entries, 0..) |entry, index| {
            if (!common.FileId.eql(entry.file, file)) continue;
            if (!entry.target.matches(registry, meta)) continue;
            if (!entry.effective_range.contains(range.start)) continue;
            if (best_index) |current| {
                if (entry.order < self.entries[current].order) continue;
            }
            best_index = index;
        }
        if (best_index) |index| return self.entries[index].action.toLevel();
        return base_level;
    }
};

test "空 DirectiveStore.resolve 直接返回基础级别" {
    const meta = api.RuleMeta{
        .id = "opencj::unused_variable",
        .cjc_kind = "chir_dce_unused_variable",
        .cjc_warn_group = "unused",
        .category = .unused,
        .sets = &.{},
        .min_phase = .flow,
    };
    const registry = RuleRegistry.init(&.{});
    const store: DirectiveStore = .{};
    const file = common.FileId{ .index = 1, .generation = 0 };
    const range = common.TextRange{ .start = 0, .end = 1 };
    try std.testing.expectEqual(@as(?Level, null), store.resolve(&registry, &meta, file, range, null));
    try std.testing.expectEqual(@as(?Level, .warning), store.resolve(&registry, &meta, file, range, .warning));
    try std.testing.expectEqual(@as(?Level, .err), store.resolve(&registry, &meta, file, range, .err));
}

test "DirectiveAction 映射级别且目标匹配类别、集合与规则" {
    const meta = api.RuleMeta{
        .id = "opencj::unused_variable",
        .cjc_kind = "chir_dce_unused_variable",
        .cjc_warn_group = "unused",
        .category = .unused,
        .sets = &.{registry_mod.SetName.default},
        .min_phase = .flow,
    };
    try std.testing.expectEqual(@as(?Level, null), DirectiveAction.ignore.toLevel());
    try std.testing.expectEqual(@as(?Level, null), DirectiveAction.allow.toLevel());
    try std.testing.expectEqual(@as(?Level, .warning), DirectiveAction.warn.toLevel());
    try std.testing.expectEqual(@as(?Level, .err), DirectiveAction.deny.toLevel());
    try std.testing.expectEqual(@as(?Level, .err), DirectiveAction.forbid.toLevel());

    const callbacks: api.Rule.Callbacks = .{};
    const rule = api.Rule{
        .meta = meta,
        .callbacks = &callbacks,
        .state_layout = .{ .size = 0, .@"align" = 1 },
    };
    const dynamic_rules = [_]api.Rule{rule};
    const registry = RuleRegistry{ .builtin = &.{}, .dynamic = &dynamic_rules };
    try std.testing.expect((DirectiveTarget{ .all = {} }).matches(&registry, &meta));
    try std.testing.expect((DirectiveTarget{ .category = .unused }).matches(&registry, &meta));
    try std.testing.expect(!(DirectiveTarget{ .category = .style }).matches(&registry, &meta));
    try std.testing.expect((DirectiveTarget{ .set = registry_mod.SetName.default }).matches(&registry, &meta));
    try std.testing.expect((DirectiveTarget{ .rule = meta.id }).matches(&registry, &meta));
}

test "DirectiveStore.resolve 应用 forbid 优先与降序条目覆盖" {
    const meta = api.RuleMeta{
        .id = "opencj::unused_variable",
        .cjc_kind = "chir_dce_unused_variable",
        .cjc_warn_group = "unused",
        .category = .unused,
        .sets = &.{},
        .min_phase = .flow,
    };
    const registry = RuleRegistry.init(&.{});
    const file = common.FileId{ .index = 1, .generation = 0 };
    const other_file = common.FileId{ .index = 2, .generation = 0 };
    const full = common.TextRange{ .start = 0, .end = 100 };
    const entries = [_]Directive{
        .{
            .source = .comment,
            .action = .ignore,
            .scope = .item,
            .target = .{ .rule = meta.id },
            .file = file,
            .directive_range = .{ .start = 0, .end = 1 },
            .effective_range = full,
            .order = 1,
        },
        .{
            .source = .comment,
            .action = .warn,
            .scope = .item,
            .target = .{ .category = .unused },
            .file = file,
            .directive_range = .{ .start = 2, .end = 3 },
            .effective_range = full,
            .order = 2,
        },
    };
    const store = DirectiveStore{ .entries = &entries };
    try std.testing.expectEqual(@as(?Level, .warning), store.resolve(&registry, &meta, file, .{ .start = 10, .end = 12 }, .err));
    try std.testing.expectEqual(@as(?Level, .err), store.resolve(&registry, &meta, other_file, .{ .start = 10, .end = 12 }, .err));
    try std.testing.expectEqual(@as(?Level, .err), store.resolve(&registry, &meta, file, .{ .start = 101, .end = 102 }, .err));
    try std.testing.expectEqual(@as(?Level, null), store.resolve(&registry, &meta, file, .{ .start = 10, .end = 12 }, null));

    const forbid_ranges = [_]ForbidRange{.{
        .file = file,
        .target = .{ .category = .unused },
        .effective_range = full,
        .order = 0,
    }};
    const forbid_store = DirectiveStore{ .entries = &entries, .forbid_ranges = &forbid_ranges };
    try std.testing.expectEqual(@as(?Level, .err), forbid_store.resolve(&registry, &meta, file, .{ .start = 10, .end = 12 }, .warning));
    // forbid 仅作用于声明所在文件，其它文件保持基础级别。
    try std.testing.expectEqual(@as(?Level, .warning), forbid_store.resolve(&registry, &meta, other_file, .{ .start = 10, .end = 12 }, .warning));
}

test "DirectiveStore.resolve 按 order 最大值选取且不依赖数组顺序" {
    const meta = api.RuleMeta{
        .id = "opencj::unused_variable",
        .cjc_kind = "chir_dce_unused_variable",
        .cjc_warn_group = "unused",
        .category = .unused,
        .sets = &.{},
        .min_phase = .flow,
    };
    const registry = RuleRegistry.init(&.{});
    const file = common.FileId{ .index = 1, .generation = 0 };
    const full = common.TextRange{ .start = 0, .end = 100 };
    const entries = [_]Directive{
        .{
            .source = .comment,
            .action = .deny,
            .scope = .item,
            .target = .{ .rule = meta.id },
            .file = file,
            .directive_range = .{ .start = 0, .end = 1 },
            .effective_range = full,
            .order = 5,
        },
        .{
            .source = .comment,
            .action = .ignore,
            .scope = .item,
            .target = .{ .category = .unused },
            .file = file,
            .directive_range = .{ .start = 2, .end = 3 },
            .effective_range = full,
            .order = 2,
        },
    };
    const store = DirectiveStore{ .entries = &entries };
    try std.testing.expectEqual(@as(?Level, .err), store.resolve(&registry, &meta, file, .{ .start = 10, .end = 12 }, .warning));
    try std.testing.expectEqual(@as(?Level, .warning), store.resolve(&registry, &meta, file, .{ .start = 101, .end = 102 }, .warning));
}
