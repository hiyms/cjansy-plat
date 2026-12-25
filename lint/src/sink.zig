// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 诊断发射器：级别映射、指令覆盖、`cap_lints`、去重、消息与相关位置内存托管及失败记录收集。

const std = @import("std");
const common = @import("common");
const analysis = @import("analysis");
const api = @import("api.zig");
const config_mod = @import("config.zig");
const context_mod = @import("context.zig");
const directive_mod = @import("directive.zig");
const registry_mod = @import("registry.zig");

const Config = config_mod.Config;
const DirectiveStore = directive_mod.DirectiveStore;
const Level = api.Level;
const LintDiagnostic = api.LintDiagnostic;
const LintError = api.LintError;
const LintResult = api.LintResult;
const RuleFailure = api.RuleFailure;
const RuleRegistry = registry_mod.RuleRegistry;

/// 去重键，包含消息文本以区分同一规则在同一区间产出的不同文案。
pub const DedupKey = struct {
    rule_id: []const u8,
    file: common.FileId,
    start: u32,
    end: u32,
    message: []const u8,
};

/// `DedupKey` 的哈希与相等比较上下文；按切片内容而非指针比较规则标识与消息文本。
pub const DedupContext = struct {
    /// 计算去重键的 64 位哈希值。
    pub fn hash(_: DedupContext, key: DedupKey) u64 {
        var hasher = std.hash.Wyhash.init(0);
        feedString(&hasher, key.rule_id);
        feedInt(&hasher, key.file.index);
        feedInt(&hasher, key.file.generation);
        feedInt(&hasher, key.start);
        feedInt(&hasher, key.end);
        feedString(&hasher, key.message);
        return hasher.final();
    }

    /// 比较两个去重键的内容是否相等。
    pub fn eql(_: DedupContext, a: DedupKey, b: DedupKey) bool {
        if (!std.mem.eql(u8, a.rule_id, b.rule_id)) return false;
        if (!common.FileId.eql(a.file, b.file)) return false;
        if (a.start != b.start or a.end != b.end) return false;
        return std.mem.eql(u8, a.message, b.message);
    }
};

/// 以 `DedupContext` 为上下文的去重哈希表类型。
pub const DedupMap = std.HashMapUnmanaged(DedupKey, void, DedupContext, std.hash_map.default_max_load_percentage);

/// 诊断发射器，负责级别映射、指令匹配、去重与文本内存托管。
pub const Sink = struct {
    alloc: std.mem.Allocator,
    config: *const Config,
    directives: *const DirectiveStore,
    rules: *const RuleRegistry,
    out: *std.ArrayListUnmanaged(common.Diagnostic),
    failures: ?*std.ArrayListUnmanaged(RuleFailure) = null,
    seen: ?*DedupMap = null,
    /// 可选数据库引用，用于从 `FileId` 解析诊断文件路径以应用路径覆盖；为 `null` 时跳过路径覆盖。
    db: ?*analysis.Database = null,

    /// 把一条规则诊断转换为 `common.Diagnostic` 并提交；配置与指令判定为 `off` 时静默丢弃。
    pub fn emit(self: *Sink, diag: LintDiagnostic) LintError!void {
        if (diag.range.start > diag.range.end) return error.InvalidRange;
        try self.rules.validate();
        const rule = self.rules.byId(diag.rule_id) orelse return error.InvalidRuleState;
        const meta = rule.meta;

        const path = self.pathOfFile(diag.file);
        const base_level = self.config.effectiveLevel(&meta, path) orelse return;
        const resolved_level = self.directives.resolve(self.rules, &meta, diag.file, diag.range, base_level);
        const final_level = self.config.capLint(resolved_level) orelse return;
        const severity = final_level.toSeverity() orelse return;

        const seen = try self.ensureSeen();
        const lookup_key: DedupKey = .{
            .rule_id = meta.id,
            .file = diag.file,
            .start = diag.range.start,
            .end = diag.range.end,
            .message = diag.message,
        };
        if (seen.contains(lookup_key)) return;

        const owned_message = try self.alloc.dupe(u8, diag.message);
        errdefer self.alloc.free(owned_message);

        const owned_related = try self.cloneRelated(diag.related);
        errdefer self.freeRelated(owned_related);

        const stored_key: DedupKey = .{
            .rule_id = meta.id,
            .file = diag.file,
            .start = diag.range.start,
            .end = diag.range.end,
            .message = owned_message,
        };
        try seen.put(self.alloc, stored_key, {});
        errdefer _ = seen.remove(lookup_key);

        try self.out.append(self.alloc, .{
            .id = meta.id,
            .file = diag.file,
            .range = diag.range,
            .severity = severity,
            .source = .{ .linter = meta.id },
            .message = owned_message,
            .related = owned_related,
        });
    }

    /// 记录单条规则失败，供测试与诊断面板观察。
    pub fn recordFailure(self: *Sink, failure: RuleFailure) LintError!void {
        const rule_id = try self.alloc.dupe(u8, failure.rule_id);
        errdefer self.alloc.free(rule_id);
        const message = try self.alloc.dupe(u8, failure.message);
        errdefer self.alloc.free(message);
        const failures = try self.ensureFailures();
        try failures.append(self.alloc, .{
            .rule_id = rule_id,
            .phase = failure.phase,
            .message = message,
            .range = failure.range,
        });
    }

    /// 从已收集的诊断与失败记录组装一次会话的结果；切片借用自 `Sink.alloc`。
    /// 结果中的 `fixes` 为预留兼容字段，当前恒为空切片。
    pub fn toLintResult(self: *const Sink) LintResult {
        return .{
            .diagnostics = self.out.items,
            .fixes = &.{},
            .failures = if (self.failures) |failures| failures.items else &.{},
        };
    }

    /// 释放 `Sink` 在 `alloc` 中托管的全部文本、容器与哈希表；不释放
    /// 调用方传入的 `out` 外层结构。
    ///
    /// 释放零长度切片与静态空切片安全；`seen`/`failures` 仅在非空时销毁。
    /// `out` 中每个诊断的消息、关联位置和缓冲区随之释放，调用后不得再使用 `toLintResult`。
    /// 对 arena 分配器调用同样安全（释放为空操作，由 arena 统一回收）。
    pub fn deinit(self: *Sink) void {
        for (self.out.items) |item| {
            if (item.message.len > 0) self.alloc.free(item.message);
            if (item.related.len > 0) {
                for (item.related) |related| {
                    if (related.message.len > 0) self.alloc.free(related.message);
                }
                self.alloc.free(item.related);
            }
        }
        self.out.deinit(self.alloc);
        if (self.seen) |map| {
            map.deinit(self.alloc);
            self.alloc.destroy(map);
            self.seen = null;
        }
        if (self.failures) |list| {
            for (list.items) |failure| {
                if (failure.rule_id.len > 0) self.alloc.free(failure.rule_id);
                if (failure.message.len > 0) self.alloc.free(failure.message);
            }
            list.deinit(self.alloc);
            self.alloc.destroy(list);
            self.failures = null;
        }
    }

    /// 按 `diag.file` 从可选数据库取得文件规范化路径；合成源沿展开来源回溯到调用点路径。
    fn pathOfFile(self: *const Sink, file: common.FileId) ?[]const u8 {
        const db = self.db orelse return null;
        return context_mod.filePathOf(db, file);
    }

    /// 惰性创建去重哈希表并返回其指针。
    fn ensureSeen(self: *Sink) LintError!*DedupMap {
        if (self.seen) |map| return map;
        const map = try self.alloc.create(DedupMap);
        map.* = .empty;
        self.seen = map;
        return map;
    }

    /// 惰性创建失败记录列表并返回其指针。
    fn ensureFailures(self: *Sink) LintError!*std.ArrayListUnmanaged(RuleFailure) {
        if (self.failures) |list| return list;
        const list = try self.alloc.create(std.ArrayListUnmanaged(RuleFailure));
        list.* = .empty;
        self.failures = list;
        return list;
    }

    /// 深拷贝诊断关联位置切片及其消息文本。
    fn cloneRelated(self: *Sink, related: []const common.RelatedInfo) LintError![]const common.RelatedInfo {
        if (related.len == 0) return &.{};
        const out = try self.alloc.alloc(common.RelatedInfo, related.len);
        var filled: usize = 0;
        errdefer {
            for (out[0..filled]) |item| self.alloc.free(item.message);
            self.alloc.free(out);
        }
        for (related, 0..) |item, i| {
            out[i] = item;
            out[i].message = try self.alloc.dupe(u8, item.message);
            filled = i + 1;
        }
        return out;
    }

    /// 释放 `cloneRelated` 创建的关联位置切片。
    fn freeRelated(self: *Sink, related: []const common.RelatedInfo) void {
        if (related.len == 0) return;
        for (related) |item| {
            if (item.message.len > 0) self.alloc.free(item.message);
        }
        self.alloc.free(related);
    }
};

/// 向去重哈希混入带长度前缀的字符串。
fn feedString(hasher: *std.hash.Wyhash, text: []const u8) void {
    const len: u64 = text.len;
    hasher.update(std.mem.asBytes(&len));
    hasher.update(text);
}

/// 向去重哈希混入整数。
fn feedInt(hasher: *std.hash.Wyhash, value: anytype) void {
    const as_u64: u64 = @intCast(value);
    hasher.update(std.mem.asBytes(&as_u64));
}

test "Sink.emit 拒绝设置 fixable 的动态规则" {
    const meta = api.RuleMeta{
        .id = "opencj::unused_dynamic_fixable",
        .cjc_kind = null,
        .cjc_warn_group = null,
        .category = .unused,
        .sets = &.{},
        .min_phase = .flow,
        .fixable = true,
    };
    const callbacks: api.Rule.Callbacks = .{};
    const dynamic_rules = [_]api.Rule{.{ .meta = meta, .callbacks = &callbacks }};
    const registry = RuleRegistry{ .builtin = &.{}, .dynamic = &dynamic_rules };
    const config: Config = .{};
    const directives: DirectiveStore = .{};
    var out: std.ArrayListUnmanaged(common.Diagnostic) = .empty;
    var sink = Sink{
        .alloc = std.testing.allocator,
        .config = &config,
        .directives = &directives,
        .rules = &registry,
        .out = &out,
    };
    try std.testing.expectError(error.InvalidRuleState, sink.emit(.{
        .rule_id = meta.id,
        .file = common.FileId{ .index = 1, .generation = 0 },
        .range = .{ .start = 0, .end = 1 },
        .message = "m",
    }));
}

test "Sink.deinit 释放诊断、关联位置、去重表与失败记录" {
    const gpa = std.testing.allocator;
    const config: Config = .{};
    const directives: DirectiveStore = .{};
    const registry = RuleRegistry.init(registry_mod.builtinRules());
    const file = common.FileId{ .index = 3, .generation = 0 };
    var out: std.ArrayListUnmanaged(common.Diagnostic) = .empty;
    var sink = Sink{
        .alloc = gpa,
        .config = &config,
        .directives = &directives,
        .rules = &registry,
        .out = &out,
    };

    const edits = [_]common.Edit{.{ .range = .{ .start = 0, .end = 1 }, .new_text = "z" }};
    const fixes = [_]api.Fix{.{ .message = "fix", .edits = &edits }};
    const related = [_]common.RelatedInfo{.{ .range = .{ .start = 1, .end = 2 }, .message = "decl" }};
    try sink.emit(.{
        .rule_id = "opencj::unused_variable",
        .file = file,
        .range = .{ .start = 0, .end = 2 },
        .message = "unused",
        .related = &related,
        .fixes = &fixes,
    });
    try sink.recordFailure(.{ .rule_id = "opencj::unused_variable", .phase = .flow, .message = "boom" });
    try std.testing.expectEqual(@as(usize, 1), sink.out.items.len);
    try std.testing.expect(sink.seen != null);
    try std.testing.expect(sink.failures != null);
    sink.deinit();
    try std.testing.expect(sink.seen == null and sink.failures == null);
}

test "Sink.deinit 对 arena 分配器安全" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const config: Config = .{};
    const directives: DirectiveStore = .{};
    const registry = RuleRegistry.init(registry_mod.builtinRules());
    var out: std.ArrayListUnmanaged(common.Diagnostic) = .empty;
    var sink = Sink{
        .alloc = alloc,
        .config = &config,
        .directives = &directives,
        .rules = &registry,
        .out = &out,
    };
    try sink.emit(.{
        .rule_id = "opencj::unused_variable",
        .file = common.FileId{ .index = 4, .generation = 0 },
        .range = .{ .start = 0, .end = 1 },
        .message = "arena",
    });
    try sink.recordFailure(.{ .rule_id = "opencj::unused_variable", .phase = .flow, .message = "arena failure" });
    sink.deinit();
}

test "Sink.emit 映射级别、深拷贝文本、去重且不收集 fixes 预留字段" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const meta = api.RuleMeta{
        .id = "opencj::unused_variable",
        .cjc_kind = "chir_dce_unused_variable",
        .cjc_warn_group = "unused",
        .category = .unused,
        .sets = &.{registry_mod.SetName.default},
        .min_phase = .flow,
    };
    const callbacks: api.Rule.Callbacks = .{};
    const rule = api.Rule{
        .meta = meta,
        .callbacks = &callbacks,
        .state_layout = .{ .size = 0, .@"align" = 1 },
    };
    const dynamic_rules = [_]api.Rule{rule};
    const registry = RuleRegistry{ .builtin = &.{}, .dynamic = &dynamic_rules };
    const directives: DirectiveStore = .{};
    const config: Config = .{};
    var out: std.ArrayListUnmanaged(common.Diagnostic) = .empty;
    var sink = Sink{
        .alloc = alloc,
        .config = &config,
        .directives = &directives,
        .rules = &registry,
        .out = &out,
    };

    const file = common.FileId{ .index = 7, .generation = 0 };
    var message_buffer = [_]u8{ 'h', 'i' };
    const edits = [_]common.Edit{.{ .range = .{ .start = 0, .end = 1 }, .new_text = "z" }};
    const fixes = [_]api.Fix{.{ .message = "fix me", .edits = &edits }};
    const related = [_]common.RelatedInfo{.{ .range = .{ .start = 1, .end = 2 }, .message = "declared here" }};
    const diag: LintDiagnostic = .{
        .rule_id = meta.id,
        .file = file,
        .range = .{ .start = 3, .end = 5 },
        .message = message_buffer[0..],
        .related = &related,
        .fixes = &fixes,
    };
    try sink.emit(diag);
    try sink.emit(diag);
    message_buffer[0] = 'X';
    try sink.emit(.{
        .rule_id = meta.id,
        .file = file,
        .range = .{ .start = 3, .end = 5 },
        .message = message_buffer[0..],
    });

    const result = sink.toLintResult();
    try std.testing.expectEqual(@as(usize, 2), result.diagnostics.len);
    try std.testing.expectEqualStrings("hi", result.diagnostics[0].message);
    try std.testing.expectEqual(common.Severity.warning, result.diagnostics[0].severity);
    try std.testing.expectEqualStrings(meta.id, result.diagnostics[0].id.?);
    try std.testing.expectEqual(@as(usize, 1), result.diagnostics[0].related.len);
    try std.testing.expectEqualStrings("declared here", result.diagnostics[0].related[0].message);
    try std.testing.expectEqual(@as(usize, 0), result.fixes.len);
    try std.testing.expectEqual(@as(usize, 0), result.failures.len);

    try std.testing.expectError(error.InvalidRange, sink.emit(.{
        .rule_id = meta.id,
        .file = file,
        .range = .{ .start = 5, .end = 3 },
        .message = "bad",
    }));
    try std.testing.expectError(error.InvalidRuleState, sink.emit(.{
        .rule_id = "opencj::unused_missing",
        .file = file,
        .range = .{ .start = 0, .end = 1 },
        .message = "bad",
    }));
}

test "Sink.emit 应用配置、指令、路径覆盖与失败记录" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const meta = api.RuleMeta{
        .id = "opencj::unused_variable",
        .cjc_kind = "chir_dce_unused_variable",
        .cjc_warn_group = "unused",
        .category = .unused,
        .sets = &.{registry_mod.SetName.default},
        .min_phase = .flow,
    };
    const callbacks: api.Rule.Callbacks = .{};
    const rule = api.Rule{
        .meta = meta,
        .callbacks = &callbacks,
        .state_layout = .{ .size = 0, .@"align" = 1 },
    };
    const dynamic_rules = [_]api.Rule{rule};
    const registry = RuleRegistry{ .builtin = &.{}, .dynamic = &dynamic_rules };
    const full_range = common.TextRange{ .start = 0, .end = 100 };
    const entries = [_]directive_mod.Directive{.{
        .source = .comment,
        .action = .ignore,
        .scope = .item,
        .target = .{ .rule = meta.id },
        .file = common.FileId{ .index = 0, .generation = 0 },
        .directive_range = .{ .start = 0, .end = 1 },
        .effective_range = full_range,
        .order = 1,
    }};
    const directives = DirectiveStore{ .entries = &entries };
    const cli = [_]config_mod.CliOverride{.{ .target = meta.id, .level = .err }};
    const overrides = [_]config_mod.PathOverride{.{
        .path_glob = "**/generated/**",
        .disable = &.{meta.id},
    }};
    var config: Config = .{
        .cap_lints = .warning,
        .cli_overrides = &cli,
        .overrides = &overrides,
    };
    var db = try analysis.Database.init(std.testing.allocator, .{});
    defer db.deinit();
    const file = try db.addWorkspaceFile("/proj/generated/a.cj", "func f() {}\n", .{});

    var out: std.ArrayListUnmanaged(common.Diagnostic) = .empty;
    var sink = Sink{
        .alloc = alloc,
        .config = &config,
        .directives = &directives,
        .rules = &registry,
        .out = &out,
        .db = &db,
    };

    try sink.emit(.{
        .rule_id = meta.id,
        .file = file,
        .range = .{ .start = 0, .end = 3 },
        .message = "m",
    });
    try std.testing.expectEqual(@as(usize, 0), out.items.len);

    config.cap_lints = null;
    config.overrides = &.{};
    const quiet_directives: DirectiveStore = .{};
    sink.directives = &quiet_directives;
    try sink.emit(.{
        .rule_id = meta.id,
        .file = file,
        .range = .{ .start = 0, .end = 3 },
        .message = "m",
    });
    try std.testing.expectEqual(@as(usize, 1), out.items.len);
    try std.testing.expectEqual(common.Severity.err, out.items[0].severity);

    config.cap_lints = .warning;
    try sink.emit(.{
        .rule_id = meta.id,
        .file = file,
        .range = .{ .start = 4, .end = 6 },
        .message = "m",
    });
    try std.testing.expectEqual(@as(usize, 2), out.items.len);
    try std.testing.expectEqual(common.Severity.warning, out.items[1].severity);

    config.enabled = false;
    try sink.emit(.{
        .rule_id = meta.id,
        .file = file,
        .range = .{ .start = 7, .end = 8 },
        .message = "m",
    });
    try std.testing.expectEqual(@as(usize, 2), out.items.len);

    try sink.recordFailure(.{
        .rule_id = meta.id,
        .phase = .flow,
        .message = "boom",
        .range = .{ .start = 0, .end = 1 },
    });
    const result = sink.toLintResult();
    try std.testing.expectEqual(@as(usize, 1), result.failures.len);
    try std.testing.expectEqualStrings("boom", result.failures[0].message);
    try std.testing.expectEqual(api.Phase.flow, result.failures[0].phase);
}
