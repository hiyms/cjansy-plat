// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 按阶段调度 lint 规则、分配与释放规则私有状态，并隔离记录单条规则失败。

const std = @import("std");
const common = @import("common");
const frontend = @import("frontend");
const analysis = @import("analysis");
const api = @import("api.zig");
const config_mod = @import("config.zig");
const context_mod = @import("context.zig");
const directive_mod = @import("directive.zig");
const registry_mod = @import("registry.zig");
const sink_mod = @import("sink.zig");

const Config = config_mod.Config;
const DirectiveStore = directive_mod.DirectiveStore;
const FlowView = context_mod.FlowView;
const LintContext = context_mod.LintContext;
const LintError = api.LintError;
const Phase = api.Phase;
const Rule = api.Rule;
const RuleContext = api.RuleContext;
const RuleRegistry = registry_mod.RuleRegistry;
const Sink = sink_mod.Sink;

/// 单阶段上下文，包含规则集合、配置、指令集合、直接查询入口与本阶段分析产物。
pub const PhaseContext = struct {
    lint_ctx: ?*const LintContext = null,
    rules: *const RuleRegistry,
    config: *const Config,
    directives: *const DirectiveStore,
    file: common.FileId,
    version: u32,
    item: ?common.ItemId = null,
    source_text: []const u8,
    /// 可选的可写行索引缓存；调用方保证其可写且生命周期覆盖阶段执行期，规则 `positionOf` 会更新其惰性换行缓存。
    line_index: ?*common.LineIndex = null,
    /// `line_index` 惰性换行缓存的分配器；必须与 `LineIndex.deinit` 使用的分配器一致。
    /// 为 `null` 时回退到 `lint_ctx.db.gpa`，无 `lint_ctx` 时回退到 `runPhaseWithRules` 的 `alloc`。
    line_index_alloc: ?std.mem.Allocator = null,
    hir: ?*const frontend.LoweredFile = null,
    resolve: ?*const analysis.FileResolveData = null,
    expansion: []const analysis.file_state.MacroCallResolution = &.{},
    item_typeck: ?*const analysis.ItemTypeckData = null,
    package: ?*const analysis.PackageState = null,
    flow: ?*const FlowView = null,
};

/// 按阶段执行活跃规则，仅用于 `.decl` 至 `.flow` 阶段；规则失败被记录为 `RuleFailure`，不终止后续规则。
///
/// 内部从 `ctx.rules` 展开规则切片到 `alloc` 并在返回前释放；多次调用方应使用
/// `runPhaseWithRules` 复用预先展开的规则切片。
pub fn runPhase(
    alloc: std.mem.Allocator,
    phase: Phase,
    ctx: *const PhaseContext,
    sink: *Sink,
) LintError!void {
    switch (phase) {
        .lex, .parse => return,
        else => {},
    }

    const all_rules = try ctx.rules.allRules(alloc);
    defer alloc.free(all_rules);
    try runPhaseWithRules(alloc, phase, ctx, all_rules, sink);
}

/// 使用调用方预先展开的规则切片 `all_rules` 执行单个阶段，仅用于 `.decl` 至 `.flow` 阶段。
///
/// 规则私有状态按阶段从 `alloc` 分配并在规则回调结束后释放；规则失败被记录为
/// `RuleFailure`，不终止后续规则。
pub fn runPhaseWithRules(
    alloc: std.mem.Allocator,
    phase: Phase,
    ctx: *const PhaseContext,
    all_rules: []const Rule,
    sink: *Sink,
) LintError!void {
    switch (phase) {
        .lex, .parse => return,
        else => {},
    }

    try ctx.rules.validate();
    const path = phaseFilePath(ctx);
    const line_index_alloc = ctx.line_index_alloc orelse if (ctx.lint_ctx) |lint_ctx| lint_ctx.db.gpa else alloc;

    for (all_rules) |rule| {
        if (@backingInt(rule.meta.min_phase) > @backingInt(phase)) continue;
        if (ctx.config.effectiveLevel(&rule.meta, path) == null) continue;
        if (!hasPhaseCallback(rule, phase)) continue;

        const alignment = try stateAlignment(rule.state_layout.@"align");
        const state_size: usize = @max(rule.state_layout.size, 1);
        const state_ptr = alloc.rawAlloc(state_size, alignment, @returnAddress()) orelse return error.OutOfMemory;
        defer alloc.rawFree(state_ptr[0..state_size], alignment, @returnAddress());

        const state: *anyopaque = @ptrCast(state_ptr);
        var rc: RuleContext = .{
            .alloc = alloc,
            .lint_ctx = ctx.lint_ctx,
            .sink = sink,
            .config = ctx.config,
            .rules = ctx.rules,
            .rule_id = rule.meta.id,
            .phase = phase,
            .file = ctx.file,
            .version = ctx.version,
            .item = ctx.item,
            .source_text = ctx.source_text,
            .line_index = ctx.line_index,
            .line_index_alloc = line_index_alloc,
            .state = state,
        };
        var initialized = false;
        defer if (initialized) {
            if (rule.callbacks.finish) |finish_cb| finish_cb(&rc, state);
        };

        if (rule.callbacks.init) |init_cb| {
            init_cb(&rc, state) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => {
                    try recordRuleFailure(sink, rule.meta.id, phase, err);
                    continue;
                },
            };
        }
        initialized = true;
        invokePhaseCallback(rule, phase, &rc, state, ctx) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => try recordRuleFailure(sink, rule.meta.id, phase, err),
        };
    }
}

/// 从 `lint_ctx` 所持数据库解析当前文件路径；合成源沿展开来源回溯到调用点路径。
fn phaseFilePath(ctx: *const PhaseContext) ?[]const u8 {
    const lint_ctx = ctx.lint_ctx orelse return null;
    return lint_ctx.filePath(ctx.file);
}

/// 判断规则是否在当前阶段提供了非空回调。
fn hasPhaseCallback(rule: Rule, phase: Phase) bool {
    return switch (phase) {
        .decl => rule.callbacks.onDecl != null,
        .resolve => rule.callbacks.onResolve != null,
        .expand => rule.callbacks.onExpand != null,
        .typeck => rule.callbacks.onTypeck != null,
        .package => rule.callbacks.onPackage != null,
        .flow => rule.callbacks.onFlow != null,
        else => false,
    };
}

/// 调用规则在当前阶段注册的回调，并按阶段读取对应产物。
fn invokePhaseCallback(
    rule: Rule,
    phase: Phase,
    rc: *RuleContext,
    state: *anyopaque,
    ctx: *const PhaseContext,
) LintError!void {
    switch (phase) {
        .decl => {
            std.debug.assert(ctx.hir != null);
            return rule.callbacks.onDecl.?(rc, state, ctx.hir.?);
        },
        .resolve => {
            std.debug.assert(ctx.resolve != null);
            return rule.callbacks.onResolve.?(rc, state, ctx.resolve.?);
        },
        .expand => {
            return rule.callbacks.onExpand.?(rc, state, ctx.expansion);
        },
        .typeck => {
            std.debug.assert(ctx.item_typeck != null);
            return rule.callbacks.onTypeck.?(rc, state, ctx.item_typeck.?);
        },
        .package => {
            std.debug.assert(ctx.package != null);
            return rule.callbacks.onPackage.?(rc, state, ctx.package.?);
        },
        .flow => {
            std.debug.assert(ctx.flow != null);
            return rule.callbacks.onFlow.?(rc, state, ctx.flow.?);
        },
        else => return,
    }
}

/// 把 `state_layout.align` 的字节数转换为分配器使用的 `std.mem.Alignment`。
fn stateAlignment(align_bytes: u29) LintError!std.mem.Alignment {
    const value: usize = align_bytes;
    if (value == 0 or (value & (value - 1)) != 0) return error.InvalidRuleState;
    return std.mem.Alignment.fromByteUnits(value);
}

/// 记录单条规则在当前阶段的失败。
fn recordRuleFailure(sink: *Sink, rule_id: []const u8, phase: Phase, err: LintError) LintError!void {
    try sink.recordFailure(.{
        .rule_id = rule_id,
        .phase = phase,
        .message = @errorName(err),
        .range = null,
    });
}

/// 测试用规则私有状态。
const TestState = struct {
    initialized: u32 = 0,
};

/// 测试用规则回调集。
const TestHooks = struct {
    /// 初始化状态并写入已初始化标记。
    fn init(_: *RuleContext, state: *anyopaque) LintError!void {
        const value: *TestState = @ptrCast(@alignCast(state));
        value.initialized = 1;
    }

    /// 在展开阶段发出诊断并验证状态已初始化。
    fn onExpand(ctx: *RuleContext, state: *anyopaque, _: []const analysis.file_state.MacroCallResolution) LintError!void {
        const value: *TestState = @ptrCast(@alignCast(state));
        if (value.initialized != 1) return error.InvalidRuleState;
        try ctx.emit(.{
            .rule_id = ctx.rule_id,
            .file = ctx.file,
            .range = .{ .start = 0, .end = 1 },
            .message = "from rule",
        });
    }

    /// 在展开阶段返回失败以验证失败隔离。
    fn failingExpand(_: *RuleContext, _: *anyopaque, _: []const analysis.file_state.MacroCallResolution) LintError!void {
        return error.InvalidRuleState;
    }

    /// 验证 finish 回调可被调用。
    fn finish(_: *RuleContext, _: *anyopaque) void {}
};

test "runPhase 按阶段筛选规则、隔离失败并释放规则状态" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const ok_callbacks: Rule.Callbacks = .{
        .init = TestHooks.init,
        .onExpand = TestHooks.onExpand,
        .finish = TestHooks.finish,
    };
    const failing_callbacks: Rule.Callbacks = .{
        .onExpand = TestHooks.failingExpand,
    };
    const skipped_callbacks: Rule.Callbacks = .{
        .onExpand = TestHooks.onExpand,
    };
    const ok_meta = api.RuleMeta{
        .id = "opencj::unused_variable",
        .cjc_kind = "chir_dce_unused_variable",
        .cjc_warn_group = "unused",
        .category = .unused,
        .sets = &.{registry_mod.SetName.default},
        .min_phase = .expand,
    };
    const failing_meta = api.RuleMeta{
        .id = "opencj::unused_function",
        .cjc_kind = "chir_dce_unused_function",
        .cjc_warn_group = "unused",
        .category = .unused,
        .sets = &.{registry_mod.SetName.default},
        .min_phase = .expand,
    };
    const skipped_meta = api.RuleMeta{
        .id = "opencj::suspicious_capture_shadow_variable",
        .cjc_kind = "sema_capture_has_shadow_variable",
        .cjc_warn_group = "semantics",
        .category = .suspicious,
        .sets = &.{registry_mod.SetName.default},
        .min_phase = .typeck,
    };
    const state_layout: Rule.StateLayout = .{ .size = @sizeOf(TestState), .@"align" = @alignOf(TestState) };
    const rules = [_]Rule{
        .{ .meta = failing_meta, .callbacks = &failing_callbacks, .state_layout = state_layout },
        .{ .meta = ok_meta, .callbacks = &ok_callbacks, .state_layout = state_layout },
        .{ .meta = skipped_meta, .callbacks = &skipped_callbacks, .state_layout = state_layout },
    };
    const registry = RuleRegistry{ .builtin = &.{}, .dynamic = &rules };
    const config: Config = .{};
    const directives: DirectiveStore = .{};
    var out: std.ArrayListUnmanaged(common.Diagnostic) = .empty;
    var sink = Sink{
        .alloc = alloc,
        .config = &config,
        .directives = &directives,
        .rules = &registry,
        .out = &out,
    };
    const ctx: PhaseContext = .{
        .rules = &registry,
        .config = &config,
        .directives = &directives,
        .file = common.FileId{ .index = 3, .generation = 0 },
        .version = 1,
        .source_text = "",
    };

    try runPhase(alloc, .expand, &ctx, &sink);
    try std.testing.expectEqual(@as(usize, 1), out.items.len);
    try std.testing.expectEqualStrings(ok_meta.id, out.items[0].id.?);
    const result = sink.toLintResult();
    try std.testing.expectEqual(@as(usize, 1), result.failures.len);
    try std.testing.expectEqualStrings(failing_meta.id, result.failures[0].rule_id);
    try std.testing.expectEqualStrings("InvalidRuleState", result.failures[0].message);

    out.clearRetainingCapacity();
    var disabled_config: Config = .{};
    const disabled_rules = [_]config_mod.RuleLevel{.{ .id = ok_meta.id, .level = .off }};
    disabled_config.rules = &disabled_rules;
    var disabled_ctx = ctx;
    disabled_ctx.config = &disabled_config;
    try runPhase(alloc, .expand, &disabled_ctx, &sink);
    try std.testing.expectEqual(@as(usize, 0), out.items.len);

    try runPhase(alloc, .lex, &ctx, &sink);
    try std.testing.expectEqual(@as(usize, 0), out.items.len);
}

/// 验证 `.flow` 阶段规则回调可读取 `PhaseContext.flow` 并发射诊断。
fn onFlowTestCallback(ctx: *RuleContext, _: *anyopaque, view: *const FlowView) LintError!void {
    if (view.item != ctx.item.?) return error.InvalidRuleState;
    try ctx.emit(.{
        .rule_id = ctx.rule_id,
        .file = ctx.file,
        .range = .{ .start = 0, .end = 1 },
        .message = "from flow",
    });
}

test "runPhase 在 .flow 阶段调度 onFlow 回调" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const flow_callbacks: Rule.Callbacks = .{ .onFlow = onFlowTestCallback };
    const meta = api.RuleMeta{
        .id = "opencj::unused_variable",
        .cjc_kind = "chir_dce_unused_variable",
        .cjc_warn_group = "unused",
        .category = .unused,
        .sets = &.{registry_mod.SetName.default},
        .min_phase = .flow,
    };
    const rules = [_]Rule{.{ .meta = meta, .callbacks = &flow_callbacks }};
    const registry = RuleRegistry{ .builtin = &.{}, .dynamic = &rules };
    const config: Config = .{};
    const directives: DirectiveStore = .{};
    var out: std.ArrayListUnmanaged(common.Diagnostic) = .empty;
    var sink = Sink{
        .alloc = alloc,
        .config = &config,
        .directives = &directives,
        .rules = &registry,
        .out = &out,
    };
    const item = common.ItemId.fromIndex(0);
    const view: FlowView = .{ .file = common.FileId{ .index = 1, .generation = 0 }, .item = item };
    const ctx: PhaseContext = .{
        .rules = &registry,
        .config = &config,
        .directives = &directives,
        .file = view.file,
        .version = 0,
        .item = item,
        .source_text = "",
        .flow = &view,
    };
    try runPhase(alloc, .flow, &ctx, &sink);
    try std.testing.expectEqual(@as(usize, 1), out.items.len);
    try std.testing.expectEqualStrings("from flow", out.items[0].message);
}
