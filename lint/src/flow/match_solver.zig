// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! `match` 分支可达性与模式绑定求解器：统一常量选择器模式匹配、守卫求值与结构化不可达判定，
//! 供不可达模式、守卫后续分支与结构性不可达分支体规则复用。

const std = @import("std");
const common = @import("common");
const analysis = @import("analysis");
const pattern_mod = @import("pattern.zig");

const ConstValue = analysis.const_value.ConstValue;
const PatternBinding = pattern_mod.PatternBinding;
const MatchResult = pattern_mod.MatchResult;

/// 守卫与模式常量求值回调；`bindings` 非空时以模式绑定覆盖同名局部常量。
pub const Evaluator = struct {
    ctx: *anyopaque,
    /// 求值单个表达式；返回 `null` 表示当前不是精确常量。
    eval: *const fn (
        ctx: *anyopaque,
        expr: *const common.HirExpr,
        expected: ?analysis.PrimKind,
        bindings: []const PatternBinding,
    ) std.mem.Allocator.Error!?ConstValue,
};

/// 使用指定模式绑定求值表达式。
fn evalGuard(
    evaluator: Evaluator,
    expr: *const common.HirExpr,
    expected: ?analysis.PrimKind,
    bindings: []const PatternBinding,
) std.mem.Allocator.Error!?ConstValue {
    return evaluator.eval(evaluator.ctx, expr, expected, bindings);
}

/// 判断结构模式矩阵是否标记该分支整体不可达。
pub fn structuralCaseUnreachable(
    decisions: ?[]const pattern_mod.StructuralCaseDecision,
    idx: usize,
) bool {
    const list = decisions orelse return false;
    if (idx >= list.len) return false;
    return list[idx].case_unreachable;
}

/// 判断结构模式矩阵是否标记该分支指定或模式子模式不可达。
pub fn structuralAltUnreachable(
    decisions: ?[]const pattern_mod.StructuralCaseDecision,
    idx: usize,
    alt_idx: usize,
) bool {
    const list = decisions orelse return false;
    if (idx >= list.len) return false;
    const decision = list[idx];
    if (decision.case_unreachable) return true;
    return alt_idx < decision.alternatives.len and decision.alternatives[alt_idx];
}

/// 在模式列表中查找首个匹配选择器常量的分支并输出其绑定。
fn matchPatternsWithBindings(
    alloc: std.mem.Allocator,
    ctx: *const pattern_mod.PatternContext,
    patterns: []const common.HirPattern,
    value: ConstValue,
    out_bindings: *std.ArrayListUnmanaged(PatternBinding),
) std.mem.Allocator.Error!MatchResult {
    out_bindings.clearRetainingCapacity();
    var saw_unknown = false;
    var temp: std.ArrayListUnmanaged(PatternBinding) = .empty;
    defer temp.deinit(alloc);
    for (patterns) |*pat| {
        const result = try pattern_mod.matchPatternBind(alloc, ctx, pat, value, &temp);
        if (result == .matches) {
            out_bindings.clearRetainingCapacity();
            try out_bindings.appendSlice(alloc, temp.items);
            return .matches;
        }
        if (result == .unknown) saw_unknown = true;
    }
    return if (saw_unknown) .unknown else .not_matches;
}

/// 判断模式列表是否只包含通配符或简单绑定模式。
fn patternsIrrefutableSimple(patterns: []const common.HirPattern) bool {
    for (patterns) |*pattern| {
        switch (pattern.*) {
            .wildcard => {},
            .binding => {},
            else => return false,
        }
    }
    return true;
}

/// 把求值得到的守卫常量值归一化为布尔真值结论；非布尔或未知返回 `null`。
fn guardTruthOf(value: ?ConstValue) ?bool {
    const v = value orelse return null;
    if (v != .bool_) return null;
    return v.bool_;
}

/// 单个分支的守卫评估结论。
const GuardCaseEvaluation = struct {
    pattern_matched: bool = false,
    guard_truth: ?bool = null,
};

/// 评估单个 `match` 分支的模式匹配与守卫常量结果；`bindings` 作为模式绑定临时缓冲区。
fn evaluateGuardCase(
    alloc: std.mem.Allocator,
    pattern_ctx: ?*const pattern_mod.PatternContext,
    evaluator: Evaluator,
    selector_present: bool,
    selector_value: ?ConstValue,
    patterns: []const common.HirPattern,
    guard: *const common.HirExpr,
    bindings: *std.ArrayListUnmanaged(PatternBinding),
) std.mem.Allocator.Error!GuardCaseEvaluation {
    if (!selector_present) {
        return .{
            .pattern_matched = true,
            .guard_truth = guardTruthOf(try evalGuard(evaluator, guard, .bool_, &.{})),
        };
    }
    if (selector_value) |sv| {
        const ctx = pattern_ctx orelse return .{};
        const matched = try matchPatternsWithBindings(alloc, ctx, patterns, sv, bindings);
        if (matched != .matches) return .{};
        return .{
            .pattern_matched = true,
            .guard_truth = guardTruthOf(try evalGuard(evaluator, guard, .bool_, bindings.items)),
        };
    }
    if (!patternsIrrefutableSimple(patterns)) return .{};
    return .{
        .pattern_matched = true,
        .guard_truth = guardTruthOf(try evalGuard(evaluator, guard, .bool_, &.{})),
    };
}

/// 收集常量守卫为真导致后续不可达的 `match` 分支体区间；结果由 `alloc` 分配，非空时调用方须释放。
pub fn collectGuardUnreachableBodies(
    alloc: std.mem.Allocator,
    pattern_ctx: ?*const pattern_mod.PatternContext,
    evaluator: Evaluator,
    me: *const common.MatchExpr,
    selector_present: bool,
    selector_value: ?ConstValue,
) std.mem.Allocator.Error![]const common.TextRange {
    if (me.cases.len < 2) return alloc.alloc(common.TextRange, 0);
    var out: std.ArrayListUnmanaged(common.TextRange) = .empty;
    errdefer out.deinit(alloc);
    var guard_taken = false;
    var bindings_buf: std.ArrayListUnmanaged(PatternBinding) = .empty;
    defer bindings_buf.deinit(alloc);
    for (me.cases) |mc| {
        if (guard_taken) {
            const body = switch (mc) {
                .pattern => |pc| pc.body,
                .expr => |ec| ec.body,
            };
            try out.append(alloc, body.range);
            continue;
        }
        const pc = switch (mc) {
            .pattern => |value| value,
            .expr => continue,
        };
        const guard = pc.guard orelse continue;
        const evaluated = try evaluateGuardCase(
            alloc,
            pattern_ctx,
            evaluator,
            selector_present,
            selector_value,
            pc.patterns,
            guard,
            &bindings_buf,
        );
        if (!evaluated.pattern_matched) continue;
        const truth = evaluated.guard_truth orelse continue;
        if (!truth) continue;
        guard_taken = true;
    }
    return out.toOwnedSlice(alloc);
}

/// `match` 常量选择器与守卫求值求解上下文。
pub const AnalyzeContext = struct {
    alloc: std.mem.Allocator,
    db: *analysis.Database,
    file: common.FileId,
    item: common.ItemId,
    rd: *const analysis.FileResolveData,
    tc: *const analysis.ItemTypeckData,
    pattern_ctx: *const pattern_mod.PatternContext,
    evaluator: Evaluator,
    selector_value: ?ConstValue,
    selector_ty: ?analysis.TypeId,
    structural: ?[]const pattern_mod.StructuralCaseDecision,
};

/// `match` 不可达模式求解结果；`pattern_ranges` 由 `alloc` 分配，非空时须调用 `deinit` 释放。
pub const AnalyzeResult = struct {
    pattern_ranges: []const common.TextRange,
    last_wildcard_warned: bool = false,

    /// 释放求解结果持有的模式区间切片。
    pub fn deinit(self: AnalyzeResult, alloc: std.mem.Allocator) void {
        if (self.pattern_ranges.len > 0) alloc.free(self.pattern_ranges);
    }
};

/// 求解选择器值未知的 `match` 不可达模式区间。
fn analyzeUnknownSelector(
    ctx: AnalyzeContext,
    me: *const common.MatchExpr,
    out: *std.ArrayListUnmanaged(common.TextRange),
) std.mem.Allocator.Error!void {
    const alloc = ctx.alloc;
    const sel_ty = ctx.selector_ty orelse return;
    if (pattern_mod.containsTypeParam(ctx.db, sel_ty) catch false) {
        for (me.cases, 0..) |mc, idx| {
            if (structuralCaseUnreachable(ctx.structural, idx)) continue;
            const pc = switch (mc) {
                .pattern => |value| value,
                .expr => continue,
            };
            for (pc.patterns, 0..) |*pat, pi| {
                if (structuralAltUnreachable(ctx.structural, idx, pi)) continue;
                if (pat.* != .typed) continue;
                const tp = pat.typed;
                const pat_ty = (ctx.rd.resolved_types.get(.{ .item = ctx.item, .hir = tp.ty.id() }) orelse
                    ctx.tc.typeOf(tp.ty.id())) orelse continue;
                if (pattern_mod.typePatternDefinitelyUnreachable(ctx.db, ctx.file, sel_ty, pat_ty)) {
                    try out.append(alloc, pat.range());
                }
            }
        }
    }
    var guard_true_seen = false;
    for (me.cases, 0..) |mc, idx| {
        if (structuralCaseUnreachable(ctx.structural, idx)) continue;
        const pc = switch (mc) {
            .pattern => |value| value,
            .expr => continue,
        };
        if (guard_true_seen) {
            for (pc.patterns, 0..) |*pat, pi| {
                if (structuralAltUnreachable(ctx.structural, idx, pi)) continue;
                try out.append(alloc, pat.range());
            }
            continue;
        }
        if (pc.guard) |guard| {
            const guard_value = try evalGuard(ctx.evaluator, guard, .bool_, &.{});
            if (guardTruthOf(guard_value)) |truth| {
                if (truth and pattern_mod.isIrrefutableListCtx(ctx.pattern_ctx, pc.patterns)) {
                    guard_true_seen = true;
                }
            }
        }
    }
}

/// 单个分支模式下匹配评估的临时缓冲集合。
const CaseMatchBuffers = struct {
    bindings: std.ArrayListUnmanaged(PatternBinding) = .empty,
    matched_bindings: std.ArrayListUnmanaged(PatternBinding) = .empty,
    fail_indices: std.ArrayListUnmanaged(usize) = .empty,
    matched_indices: std.ArrayListUnmanaged(usize) = .empty,
    chosen_indices: std.ArrayListUnmanaged(usize) = .empty,

    /// 释放全部缓冲区。
    fn deinit(self: *CaseMatchBuffers, alloc: std.mem.Allocator) void {
        self.bindings.deinit(alloc);
        self.matched_bindings.deinit(alloc);
        self.fail_indices.deinit(alloc);
        self.matched_indices.deinit(alloc);
        self.chosen_indices.deinit(alloc);
    }
};

/// 单个分支模式下匹配评估的结论。
const CaseMatchResult = struct {
    evaluated_any: bool = false,
    had_match: bool = false,
    any_unknown: bool = false,
};

/// 评估单个分支的模式列表，填充匹配与失败下标及首个匹配绑定。
fn evaluateCasePatterns(
    ctx: AnalyzeContext,
    pc: common.PatternCase,
    idx: usize,
    selector_value: ConstValue,
    buffers: *CaseMatchBuffers,
) std.mem.Allocator.Error!CaseMatchResult {
    buffers.matched_indices.clearRetainingCapacity();
    buffers.fail_indices.clearRetainingCapacity();
    buffers.matched_bindings.clearRetainingCapacity();
    var result: CaseMatchResult = .{};
    for (pc.patterns, 0..) |*pat, pi| {
        if (structuralAltUnreachable(ctx.structural, idx, pi)) continue;
        result.evaluated_any = true;
        const matched = try pattern_mod.matchPatternBind(
            ctx.alloc,
            ctx.pattern_ctx,
            pat,
            selector_value,
            &buffers.bindings,
        );
        switch (matched) {
            .matches => {
                if (!result.had_match) {
                    result.had_match = true;
                    try buffers.matched_bindings.appendSlice(ctx.alloc, buffers.bindings.items);
                }
                try buffers.matched_indices.append(ctx.alloc, pi);
            },
            .unknown => result.any_unknown = true,
            .not_matches => try buffers.fail_indices.append(ctx.alloc, pi),
        }
    }
    return result;
}

/// 求解选择器值已知的 `match` 不可达模式区间，并返回是否对末分支通配符发出告警。
fn analyzeKnownSelector(
    ctx: AnalyzeContext,
    me: *const common.MatchExpr,
    out: *std.ArrayListUnmanaged(common.TextRange),
) std.mem.Allocator.Error!bool {
    const alloc = ctx.alloc;
    const selector_value = ctx.selector_value orelse return false;
    const selector_is_tuple = selector_value == .tuple;
    var selector_taken = false;
    var pending_next_pattern = false;
    var last_wildcard_warned = false;
    var buffers: CaseMatchBuffers = .{};
    defer buffers.deinit(alloc);

    for (me.cases, 0..) |mc, idx| {
        const pc = switch (mc) {
            .pattern => |value| value,
            .expr => continue,
        };
        if (pc.patterns.len == 0) continue;
        if (structuralCaseUnreachable(ctx.structural, idx)) {
            for (pc.patterns) |*pat| {
                if (pattern_mod.patternTopCtorMatchesValue(ctx.pattern_ctx, pat, selector_value, ctx.selector_ty)) {
                    selector_taken = true;
                    break;
                }
            }
            continue;
        }
        if (pending_next_pattern) {
            try out.append(alloc, pc.patterns[0].range());
            pending_next_pattern = false;
        }
        if (selector_taken) {
            for (pc.patterns, 0..) |*pat, pi| {
                if (structuralAltUnreachable(ctx.structural, idx, pi)) continue;
                try out.append(alloc, pat.range());
                if (idx + 1 == me.cases.len and pc.patterns.len == 1 and pat.* == .wildcard) {
                    last_wildcard_warned = true;
                }
            }
            continue;
        }

        const case_result = try evaluateCasePatterns(ctx, pc, idx, selector_value, &buffers);
        if (!case_result.evaluated_any) {
            for (pc.patterns, 0..) |*pat, pi| {
                if (structuralAltUnreachable(ctx.structural, idx, pi)) continue;
                if (pattern_mod.patternTopCtorMatchesValue(ctx.pattern_ctx, pat, selector_value, ctx.selector_ty)) {
                    selector_taken = true;
                    break;
                }
            }
            continue;
        }

        if (case_result.had_match) {
            var guard_truth: ?bool = null;
            if (pc.guard) |guard| {
                const guard_value = try evalGuard(ctx.evaluator, guard, .bool_, buffers.matched_bindings.items);
                guard_truth = guardTruthOf(guard_value);
            } else {
                guard_truth = true;
            }
            if (guard_truth) |truth| {
                if (truth) {
                    if (selector_is_tuple) {
                        for (buffers.matched_indices.items) |mi| {
                            if (structuralAltUnreachable(ctx.structural, idx, mi)) continue;
                            switch (pc.patterns[mi]) {
                                .tuple, .wildcard => try out.append(alloc, pc.patterns[mi].range()),
                                else => {},
                            }
                        }
                    }
                    selector_taken = true;
                } else {
                    pending_next_pattern = true;
                }
            }
            continue;
        }
        if (case_result.any_unknown) continue;
        if (buffers.fail_indices.items.len == 0) continue;

        var enum_top_match_fail = false;
        for (buffers.fail_indices.items) |fi| {
            if (pc.patterns[fi] != .enum_) continue;
            if (pattern_mod.patternTopCtorMatchesValue(ctx.pattern_ctx, &pc.patterns[fi], selector_value, ctx.selector_ty)) {
                enum_top_match_fail = true;
                break;
            }
        }
        if (enum_top_match_fail) {
            if (pc.patterns.len > 1) {
                for (buffers.fail_indices.items) |fi| {
                    if (pc.patterns[fi] != .enum_) continue;
                    if (!pattern_mod.patternTopCtorMatchesValue(ctx.pattern_ctx, &pc.patterns[fi], selector_value, ctx.selector_ty)) continue;
                    try out.append(alloc, pc.patterns[fi].range());
                }
            } else if (pattern_mod.patternPayloadHasContainer(&pc.patterns[0])) {
                try out.append(alloc, pc.patterns[0].range());
            }
            selector_taken = true;
            continue;
        }

        var all_const = pc.patterns.len > 1;
        for (pc.patterns) |*pat| {
            if (pat.* != .const_) {
                all_const = false;
                break;
            }
        }
        if (all_const) continue;

        buffers.chosen_indices.clearRetainingCapacity();
        for (buffers.fail_indices.items) |fi| {
            if (pattern_mod.patternTopCtorMatchesValue(ctx.pattern_ctx, &pc.patterns[fi], selector_value, ctx.selector_ty)) {
                try buffers.chosen_indices.append(alloc, fi);
            }
        }
        if (buffers.chosen_indices.items.len == 0 and pc.patterns.len == 1) {
            try buffers.chosen_indices.append(alloc, buffers.fail_indices.items[0]);
        }
        if (buffers.chosen_indices.items.len == 0) {
            try buffers.chosen_indices.appendSlice(alloc, buffers.fail_indices.items);
        }
        for (buffers.chosen_indices.items) |ci| {
            try out.append(alloc, pc.patterns[ci].range());
        }
        for (buffers.fail_indices.items) |fi| {
            if (pattern_mod.enumPatternHasBranchingPayload(&pc.patterns[fi])) {
                selector_taken = true;
                break;
            }
        }
        if (pc.guard != null and idx + 1 < me.cases.len) {
            switch (me.cases[idx + 1]) {
                .pattern => |next_pc| {
                    if (next_pc.patterns.len > 0 and !structuralCaseUnreachable(ctx.structural, idx + 1)) {
                        try out.append(alloc, next_pc.patterns[0].range());
                    }
                },
                .expr => {},
            }
        }
    }
    return last_wildcard_warned;
}

/// 求解一个 `match` 的全部不可达模式区间；结果切片由 `ctx.alloc` 分配。
pub fn analyzeMatch(
    ctx: AnalyzeContext,
    me: *const common.MatchExpr,
) std.mem.Allocator.Error!AnalyzeResult {
    var out: std.ArrayListUnmanaged(common.TextRange) = .empty;
    errdefer out.deinit(ctx.alloc);
    var last_wildcard_warned = false;
    if (ctx.selector_value == null) {
        try analyzeUnknownSelector(ctx, me, &out);
    } else {
        last_wildcard_warned = try analyzeKnownSelector(ctx, me, &out);
    }
    return .{
        .pattern_ranges = try out.toOwnedSlice(ctx.alloc),
        .last_wildcard_warned = last_wildcard_warned,
    };
}
