// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 函数级控制流与数据流阶段规则：未使用变量、函数、表达式与运算符结果，以及不可达代码、
//! 不可达表达式、不可达模式与不可达函数诊断。

const std = @import("std");
const common = @import("common");
const frontend = @import("frontend");
const analysis = @import("analysis");
const api = @import("../api.zig");
const config_mod = @import("../config.zig");
const context_mod = @import("../context.zig");
const directive_mod = @import("../directive.zig");
const flow_mod = @import("../flow.zig");
const match_solver = @import("../flow/match_solver.zig");
const ranges_mod = @import("../ranges.zig");
const registry_mod = @import("../registry.zig");
const session_mod = @import("../session.zig");
const sink_mod = @import("../sink.zig");
const support_mod = @import("support.zig");

const Config = config_mod.Config;
const ConstEnv = context_mod.ConstEnv;
const ConstValue = analysis.const_value.ConstValue;
const DefId = analysis.DefId;
const LocalSymId = analysis.LocalSymId;
const DirectiveStore = directive_mod.DirectiveStore;
const FlowView = context_mod.FlowView;
const LintContext = context_mod.LintContext;
const LintError = api.LintError;
const LocalConst = flow_mod.LocalConst;
const RuleContext = api.RuleContext;
const RuleRegistry = registry_mod.RuleRegistry;
const Sink = sink_mod.Sink;
const TestSink = support_mod.TestSink;
const TextRange = common.TextRange;
const mapPlatformError = support_mod.mapPlatformError;

/// 未使用变量规则的规则标识。
pub const unused_variable_rule_id = api.RuleId.unused_variable.text();
/// 未使用函数规则的规则标识。
pub const unused_function_rule_id = api.RuleId.unused_function.text();
/// 未使用 main 函数规则的规则标识。
pub const unused_function_main_rule_id = api.RuleId.unused_function_main.text();
/// 未使用表达式规则的规则标识。
pub const unused_expression_rule_id = api.RuleId.unused_expression.text();
/// 未使用运算符结果规则的规则标识。
pub const unused_operator_result_rule_id = api.RuleId.unused_operator_result.text();
/// 不可达分支块规则的规则标识。
pub const unreachable_block_in_expression_rule_id = api.RuleId.suspicious_unreachable_block_in_expression.text();
/// 不可达右操作数规则标识。
pub const unreachable_expression_rule_id = api.RuleId.suspicious_unreachable_expression.text();
/// 不可达表达式提示规则的规则标识。
pub const unreachable_expression_hint_rule_id = api.RuleId.suspicious_unreachable_expression_hint.text();
/// 不可达子表达式规则的规则标识。
pub const unreachable_subexpression_rule_id = api.RuleId.suspicious_unreachable_subexpression.text();
/// 不可达函数规则的规则标识。
pub const unreachable_function_rule_id = api.RuleId.suspicious_unreachable_function.text();
/// 不可达模式（流分析）规则的规则标识。
pub const unreachable_pattern_chir_rule_id = api.RuleId.suspicious_unreachable_pattern_chir.text();

/// 当前规则所在的顶层声明项及其活跃状态；`inactive` 由 `ctx.alloc` 分配。
const ActiveItem = struct {
    lowered: *const frontend.LoweredFile,
    li: frontend.LoweredItem,
    inactive: []const TextRange,

    /// 释放 `inactive` 列表缓冲区；必须与 `activeItem` 使用的分配器一致。
    fn deinit(self: ActiveItem, alloc: std.mem.Allocator) void {
        if (self.inactive.len > 0) alloc.free(self.inactive);
    }
};

/// 读取当前规则正在处理的顶层声明项；项不存在或 `@When` 非活跃时返回 `null`。
///
/// 指针内存约定：返回的 `ActiveItem.inactive` 由 `ctx.alloc` 分配，调用方须在使用后
/// 调用 `ActiveItem.deinit(ctx.alloc)` 释放。
fn activeItem(ctx: *RuleContext, lint_ctx: *const LintContext) LintError!?ActiveItem {
    const item = ctx.item orelse return null;
    const lowered = lint_ctx.lower(ctx.file) catch |err| return mapPlatformError(err);
    if (item.index() >= lowered.lowered_items.len) return error.InvalidRuleState;
    const li = lowered.lowered_items[item.index()];
    const when_ctx: analysis.platform.Context = .{
        .db = lint_ctx.db,
        .file = ctx.file,
        .arena = ctx.alloc,
    };
    const active = analysis.platform.isItemActive(when_ctx, li.item) catch |err| return mapPlatformError(err);
    if (!active) return null;
    var inactive_list: std.ArrayListUnmanaged(TextRange) = .empty;
    analysis.platform.collectInactiveRanges(when_ctx, ctx.alloc, li, &inactive_list) catch |err| {
        inactive_list.deinit(ctx.alloc);
        return mapPlatformError(err);
    };
    const inactive = inactive_list.toOwnedSlice(ctx.alloc) catch |err| {
        inactive_list.deinit(ctx.alloc);
        return mapPlatformError(err);
    };
    return .{ .lowered = lowered, .li = li, .inactive = inactive };
}

/// 局部常量查询上下文；不保存自引用指针，调用方在同步求值调用栈上构造并传入 `ConstEnv`。
const LocalLookup = struct {
    locals: []const LocalConst,

    /// 在局部常量切片中按名称查询常量值。
    fn lookupLocal(ptr: *anyopaque, name: []const u8) ?ConstValue {
        const self: *const LocalLookup = @ptrCast(@alignCast(ptr));
        for (self.locals) |entry| {
            if (std.mem.eql(u8, entry.name, name)) return entry.value;
        }
        return null;
    }
};

/// 查找覆盖给定字节位置的最内层基本块；未找到返回 `null`。
fn findBlockAt(cfg: *const flow_mod.Cfg, offset: u32) ?*const flow_mod.cfg.Block {
    var best: ?*const flow_mod.cfg.Block = null;
    for (cfg.blocks) |*block| {
        if (offset < block.range.start or offset > block.range.end) continue;
        if (best) |current| {
            if (block.range.len() < current.range.len()) best = block;
        } else {
            best = block;
        }
    }
    return best;
}

/// 移除局部常量表中指定名称的条目。
fn removeLocalConst(list: *std.ArrayListUnmanaged(LocalConst), name: []const u8) void {
    var idx: usize = 0;
    while (idx < list.items.len) {
        if (std.mem.eql(u8, list.items[idx].name, name)) {
            _ = list.orderedRemove(idx);
            continue;
        }
        idx += 1;
    }
}

/// 以给定局部常量切片构造环境并求值单个表达式。
fn evalConstWithList(
    lint_ctx: *const LintContext,
    file: common.FileId,
    item: common.ItemId,
    locals: []const LocalConst,
    expr: *const common.HirExpr,
    expected: ?analysis.PrimKind,
) std.mem.Allocator.Error!?ConstValue {
    var lookup: LocalLookup = .{ .locals = locals };
    const env: ConstEnv = .{
        .ptr = &lookup,
        .lookupLocal = LocalLookup.lookupLocal,
    };
    return lint_ctx.evalExprConst(file, item, expr.id(), expected, &env);
}

/// 局部常量前缀求值桥接：把常量域语句转移中的表达式求值转交给 `LintContext` 查询。
const PrefixEvalBridge = struct {
    lint_ctx: *const LintContext,
    file: common.FileId,
    item: common.ItemId,

    /// 使用常量域传入的局部常量环境求值单个表达式。
    fn evalExpr(
        ptr: *anyopaque,
        expr: *const common.HirExpr,
        expected: ?analysis.PrimKind,
        env: *const ConstEnv,
    ) std.mem.Allocator.Error!?ConstValue {
        const self: *const PrefixEvalBridge = @ptrCast(@alignCast(ptr));
        return self.lint_ctx.evalExprConst(self.file, self.item, expr.id(), expected, env);
    }
};

/// 读取表达式位置所在基本块入口状态并应用前序语句转移后的局部常量表；结果由 `alloc` 分配。
///
/// 指针内存约定：返回切片由 `alloc` 分配，非空时调用方须在使用后释放。
fn localsAt(
    lint_ctx: *const LintContext,
    view: *const FlowView,
    file: common.FileId,
    item: common.ItemId,
    offset: u32,
    alloc: std.mem.Allocator,
) std.mem.Allocator.Error![]const LocalConst {
    const cfg = view.cfg orelse return alloc.alloc(LocalConst, 0);
    const domain = view.const_domain orelse return alloc.alloc(LocalConst, 0);
    const rd = lint_ctx.resolve(file) catch return alloc.alloc(LocalConst, 0);
    const tc = lint_ctx.typeCheckItem(file, item) catch return alloc.alloc(LocalConst, 0);
    var bridge: PrefixEvalBridge = .{
        .lint_ctx = lint_ctx,
        .file = file,
        .item = item,
    };
    const evaluator: flow_mod.ExprEvaluator = .{
        .ctx = &bridge,
        .evalExpr = PrefixEvalBridge.evalExpr,
    };
    return flow_mod.const_domain.localsAtOffset(
        alloc,
        lint_ctx.db,
        file,
        item,
        cfg,
        domain,
        rd,
        tc,
        evaluator,
        offset,
    );
}

/// 在表达式所在位置的有效局部常量环境下求值；无法确定返回 `null`。
fn evalConstAt(
    view: *const FlowView,
    lint_ctx: *const LintContext,
    file: common.FileId,
    item: common.ItemId,
    expr: *const common.HirExpr,
    expected: ?analysis.PrimKind,
) std.mem.Allocator.Error!?ConstValue {
    const locals = try localsAt(lint_ctx, view, file, item, expr.range().start, lint_ctx.alloc);
    defer if (locals.len > 0) lint_ctx.alloc.free(locals);
    return evalConstWithList(lint_ctx, file, item, locals, expr, expected);
}

/// 将模式绑定代入局部常量表：同名局部量被绑定值覆盖。
fn evalConstWithPatternBindings(
    view: *const FlowView,
    lint_ctx: *const LintContext,
    file: common.FileId,
    item: common.ItemId,
    expr: *const common.HirExpr,
    expected: ?analysis.PrimKind,
    bindings: []const flow_mod.pattern.PatternBinding,
) std.mem.Allocator.Error!?ConstValue {
    if (bindings.len == 0) return evalConstAt(view, lint_ctx, file, item, expr, expected);
    const base = try localsAt(lint_ctx, view, file, item, expr.range().start, lint_ctx.alloc);
    defer if (base.len > 0) lint_ctx.alloc.free(base);
    var list: std.ArrayListUnmanaged(LocalConst) = .empty;
    defer list.deinit(lint_ctx.alloc);
    try list.appendSlice(lint_ctx.alloc, base);
    for (bindings) |binding| {
        removeLocalConst(&list, binding.name);
        try list.append(lint_ctx.alloc, .{ .name = binding.name, .value = binding.value });
    }
    return evalConstWithList(lint_ctx, file, item, list.items, expr, expected);
}

/// 守卫与分支体常量求值桥接；无模式绑定时直接按局部环境求值，有绑定时覆盖同名局部量。
const GuardEvalBridge = struct {
    view: *const FlowView,
    lint_ctx: *const LintContext,
    file: common.FileId,
    item: common.ItemId,

    /// 求值守卫等表达式；`bindings` 非空时以模式绑定覆盖同名局部常量。
    fn eval(
        ptr: *anyopaque,
        expr: *const common.HirExpr,
        expected: ?analysis.PrimKind,
        bindings: []const flow_mod.pattern.PatternBinding,
    ) std.mem.Allocator.Error!?ConstValue {
        const self: *const GuardEvalBridge = @ptrCast(@alignCast(ptr));
        if (bindings.len == 0) return evalConstAt(self.view, self.lint_ctx, self.file, self.item, expr, expected);
        return evalConstWithPatternBindings(self.view, self.lint_ctx, self.file, self.item, expr, expected, bindings);
    }
};

/// 构造绑定当前调用上下文的 match 求解求值器；返回对象借用调用方栈变量。
fn makeGuardEvaluator(bridge: *const GuardEvalBridge) match_solver.Evaluator {
    return .{ .ctx = @constCast(bridge), .eval = GuardEvalBridge.eval };
}

/// 模式常量求值桥接上下文；持有 `localsAt` 返回的局部常量切片，不保存自引用指针。
const PatternEvalBridge = struct {
    lint_ctx: *const LintContext,
    file: common.FileId,
    item: common.ItemId,
    locals: []const LocalConst = &.{},

    /// 加载局部常量表并返回桥接结构；返回对象按值移交调用方。
    ///
    /// 指针内存约定：成功返回对象持有的 `locals` 由 `lint_ctx.alloc` 分配，调用方须调用 `deinit` 释放。
    fn init(
        view: *const FlowView,
        lint_ctx: *const LintContext,
        file: common.FileId,
        item: common.ItemId,
        offset: u32,
    ) std.mem.Allocator.Error!PatternEvalBridge {
        const locals = try localsAt(lint_ctx, view, file, item, offset, lint_ctx.alloc);
        return .{
            .lint_ctx = lint_ctx,
            .file = file,
            .item = item,
            .locals = locals,
        };
    }

    /// 释放桥接持有的局部常量切片。
    fn deinit(self: *PatternEvalBridge) void {
        if (self.locals.len > 0) self.lint_ctx.alloc.free(self.locals);
        self.locals = &.{};
    }

    /// 通过 `LintContext.evalExprConst` 求值模式中的字面量表达式；每次调用在栈上构造查询环境，避免持有自指针。
    fn evalExpr(ptr: *anyopaque, expr: *const common.HirExpr) std.mem.Allocator.Error!?ConstValue {
        const self: *const PatternEvalBridge = @ptrCast(@alignCast(ptr));
        var lookup: LocalLookup = .{ .locals = self.locals };
        const env: ConstEnv = .{
            .ptr = &lookup,
            .lookupLocal = LocalLookup.lookupLocal,
        };
        return self.lint_ctx.evalExprConst(self.file, self.item, expr.id(), null, &env);
    }
};

/// 判定表达式所在基本块在常量域下是否可达；缺少 CFG 或常量域时返回 `false`，
/// 位置未落在任何基本块时保守按可达返回 `true`。
fn blockReachable(view: *const FlowView, offset: u32) bool {
    const cfg = view.cfg orelse return false;
    const domain = view.const_domain orelse return false;
    const block = findBlockAt(cfg, offset) orelse return true;
    return domain.isBlockReachable(block.id);
}

/// 判定位置按 cjc DCE 可达口径是否位于可达基本块；缺少 CFG 时返回 `true`。
fn dceReachableAt(view: *const FlowView, offset: u32) bool {
    const cfg = view.cfg orelse return true;
    return cfg.dceReachableAt(offset);
}

/// 判断区间是否位于给定不可达区间列表中的任一区间内。
fn rangeInAny(range: TextRange, ranges: []const TextRange) bool {
    for (ranges) |outer| {
        if (range.start >= outer.start and range.end <= outer.end) return true;
    }
    return false;
}

/// 判断名称是否属于未使用变量规则的豁免命名。
fn isExemptName(name: []const u8) bool {
    return name.len == 0 or std.mem.eql(u8, name, "_") or std.mem.startsWith(u8, name, "__");
}

/// 判断局部符号是否为带 `let`/`var` 成员绑定的形参（主构造器成员参数）。
fn isMemberBindingParam(li: frontend.LoweredItem, local: flow_mod.LocalFacts) bool {
    const node = li.node(local.symbol.decl_key.hir) orelse return false;
    const param_ptr = switch (node) {
        .param => |ptr| ptr,
        else => return false,
    };
    const param = switch (param_ptr.*) {
        .param => |value| value,
        .macro_call => return false,
    };
    return param.binding != null;
}

/// 判断形参类型是否为 `Nothing`。
fn paramIsNothing(
    lint_ctx: *const LintContext,
    item: common.ItemId,
    rd: *const analysis.FileResolveData,
    tc: *const analysis.ItemTypeckData,
    param: *const common.Param,
) bool {
    const hp = switch (param.*) {
        .param => |value| value,
        .macro_call => return false,
    };
    const ty_node = hp.ty orelse return false;
    const ty = rd.resolved_types.get(.{ .item = item, .hir = ty_node.id() }) orelse
        (tc.typeOf(ty_node.id()) orelse return false);
    return switch (lint_ctx.db.types.get(ty)) {
        .prim => |prim| prim == .nothing,
        else => false,
    };
}

/// 判断局部符号是否为类型为 `Nothing` 的形参。
fn localIsNothingParam(
    lint_ctx: *const LintContext,
    item: common.ItemId,
    li: frontend.LoweredItem,
    rd: *const analysis.FileResolveData,
    tc: *const analysis.ItemTypeckData,
    local: flow_mod.LocalFacts,
) bool {
    const node = li.node(local.symbol.decl_key.hir) orelse return false;
    const param_ptr = switch (node) {
        .param => |ptr| ptr,
        else => return false,
    };
    return paramIsNothing(lint_ctx, item, rd, tc, param_ptr);
}

/// 判断形参表是否含有 `Nothing` 类型形参。
fn paramsHaveNothing(
    lint_ctx: *const LintContext,
    item: common.ItemId,
    rd: *const analysis.FileResolveData,
    tc: *const analysis.ItemTypeckData,
    params: []const common.Param,
) bool {
    for (params) |*param| {
        if (paramIsNothing(lint_ctx, item, rd, tc, param)) return true;
    }
    return false;
}

/// 判断控制流图根可调用体的形参表是否含有 `Nothing` 类型形参。
fn graphHasNothingParam(
    lint_ctx: *const LintContext,
    item: common.ItemId,
    li: frontend.LoweredItem,
    rd: *const analysis.FileResolveData,
    tc: *const analysis.ItemTypeckData,
    graph: flow_mod.cfg.Graph,
) bool {
    const node = li.node(graph.root_hir) orelse return false;
    return switch (node) {
        .item => |item_ptr| switch (item_ptr.*) {
            .func => |f| paramsHaveNothing(lint_ctx, item, rd, tc, f.params),
            .main => |m| paramsHaveNothing(lint_ctx, item, rd, tc, m.params),
            .init => |in| paramsHaveNothing(lint_ctx, item, rd, tc, in.params),
            .finalizer => |fin| paramsHaveNothing(lint_ctx, item, rd, tc, fin.params),
            .primary_ctor => |pc| paramsHaveNothing(lint_ctx, item, rd, tc, pc.params),
            .macro_ => |m| paramsHaveNothing(lint_ctx, item, rd, tc, m.params),
            .prop => |p| blk: {
                for (p.accessors) |acc| {
                    if (paramsHaveNothing(lint_ctx, item, rd, tc, acc.params)) break :blk true;
                }
                break :blk false;
            },
            else => false,
        },
        .prop_accessor => |acc| paramsHaveNothing(lint_ctx, item, rd, tc, acc.params),
        else => false,
    };
}

/// 判断局部声明所在的任意外层可调用体是否含有 `Nothing` 类型形参。
fn enclosingCallableHasNothingParam(
    lint_ctx: *const LintContext,
    item: common.ItemId,
    li: frontend.LoweredItem,
    view: *const FlowView,
    rd: *const analysis.FileResolveData,
    tc: *const analysis.ItemTypeckData,
    local: flow_mod.LocalFacts,
) bool {
    const cfg = view.cfg orelse return false;
    for (cfg.graphs) |graph| {
        if (local.decl_range.start < graph.decl_range.start or local.decl_range.start > graph.decl_range.end) continue;
        if (graphHasNothingParam(lint_ctx, item, li, rd, tc, graph)) return true;
    }
    return false;
}

/// 判断局部符号的显式或推导类型是否为 `VArray`。
fn isVArrayLocal(lint_ctx: *const LintContext, tc: *const analysis.ItemTypeckData, local: flow_mod.LocalFacts) bool {
    if (local.symbol.annotated_ty) |ty| {
        if (lint_ctx.db.types.get(ty) == .varray) return true;
    }
    if (tc.typeOf(local.symbol.decl_key.hir)) |ty| {
        if (lint_ctx.db.types.get(ty) == .varray) return true;
    }
    return false;
}

/// 判断静态类型判定 `value_ty is target_ty` 的结果是否可在编译期确定。
fn staticTypeTestDeterminable(
    lint_ctx: *const LintContext,
    file: common.FileId,
    value_ty: analysis.TypeId,
    target_ty: analysis.TypeId,
) bool {
    const value_data = lint_ctx.db.types.get(value_ty);
    const target_data = lint_ctx.db.types.get(target_ty);
    switch (value_data) {
        .err, .quest, .type_param, .class_this => return false,
        else => {},
    }
    switch (target_data) {
        .err, .quest, .type_param, .class_this => return false,
        else => {},
    }
    return flow_mod.pattern.typeTestDeterminable(lint_ctx.db, file, value_ty, target_ty) catch false;
}

/// 判断 `is` 表达式的操作数读取是否不影响编译期可确定的判定结果。
fn isExprOperandNotNeeded(
    lint_ctx: *const LintContext,
    file: common.FileId,
    item: common.ItemId,
    rd: *const analysis.FileResolveData,
    tc: *const analysis.ItemTypeckData,
    ie: *const common.IsExpr,
) bool {
    const operand_ty = tc.typeOf(ie.operand.id()) orelse return false;
    const target_ty = rd.resolved_types.get(.{ .item = item, .hir = ie.ty.id() }) orelse
        (tc.typeOf(ie.ty.id()) orelse return false);
    return staticTypeTestDeterminable(lint_ctx, file, operand_ty, target_ty);
}

/// 判断 `is` 操作数是否为指向可变局部变量的单段路径；此类读取在 cjc 中仅产生未消费 Load。
fn isMutableLocalPathOperand(
    rd: *const analysis.FileResolveData,
    item: common.ItemId,
    expr: *const common.HirExpr,
) bool {
    if (expr.* != .path) return false;
    const path = expr.path;
    if (path.segments.len != 1) return false;
    const sym = rd.early_bindings.get(.{ .item = item, .hir = path.id }) orelse return false;
    if (sym != .local) return false;
    const local = rd.getLocal(sym.local.idx) orelse return false;
    return local.is_mut;
}

/// 判断带绑定名称的类型模式是否在分支体中存在有效读取。
///
/// 绑定值未被读取时 cjc 的 CHIR 中 `Load` 无用户，选择器同样被判为未使用。
fn typedPatternBindingIsUsed(
    item: common.ItemId,
    rd: *const analysis.FileResolveData,
    tc: *const analysis.ItemTypeckData,
    name: common.Name,
) bool {
    var found: ?u32 = null;
    for (rd.locals, 0..) |*local, idx| {
        if (local.decl_key.item != item) continue;
        if (local.name_range.start != name.range.start or local.name_range.end != name.range.end) continue;
        found = @intCast(idx);
        break;
    }
    const idx = found orelse return false;
    for (tc.late_occurrences) |occ| {
        if (occ.target != .local) continue;
        if (occ.target.local.idx != idx) continue;
        if (occ.range.start < name.range.end) continue;
        if (occ.kind == .write or occ.kind == .decl) continue;
        return true;
    }
    for (rd.early_occurrences) |occ| {
        if (occ.target != .local) continue;
        if (occ.target.local.idx != idx) continue;
        if (occ.range.start < name.range.end) continue;
        if (occ.kind == .write or occ.kind == .decl) continue;
        return true;
    }
    return false;
}

/// 判断 `match` 选择器读取是否仅由编译期可确定的模式匹配使用。
fn matchSelectorNotNeeded(
    ctx: *RuleContext,
    lint_ctx: *const LintContext,
    item: common.ItemId,
    rd: *const analysis.FileResolveData,
    tc: *const analysis.ItemTypeckData,
    me: *const common.MatchExpr,
) LintError!bool {
    const selector = me.selector orelse return false;
    const selector_ty = tc.typeOf(selector.id()) orelse return false;
    const pattern_ctx: flow_mod.pattern.PatternContext = .{
        .db = lint_ctx.db,
        .file = ctx.file,
        .item = item,
        .rd = rd,
        .tc = tc,
    };
    const decisions = try flow_mod.pattern.analyzeStructuralMatchCases(ctx.alloc, &pattern_ctx, me, selector_ty);
    defer flow_mod.pattern.deinitStructuralMatchCases(ctx.alloc, decisions);
    for (me.cases, 0..) |mc, idx| switch (mc) {
        .expr => return false,
        .pattern => |pc| {
            if (pc.guard != null) return false;
            for (pc.patterns, 0..) |*pattern, pi| switch (pattern.*) {
                .wildcard => {},
                .binding => if (me.cases.len != 1 or !flow_mod.pattern.isIrrefutablePatternCtx(&pattern_ctx, pattern)) return false,
                .typed => |tp| {
                    // 带绑定名称且绑定值被读取时，选择器需要运行时转换出绑定值。
                    if (tp.name) |name| {
                        if (typedPatternBindingIsUsed(item, rd, tc, name)) return false;
                    }
                    // 类型模式本身不可达时 cjc 在 CHIR 阶段丢弃该 match，选择器的读取仍计入有效使用。
                    if (idx < decisions.len and (decisions[idx].case_unreachable or
                        (pi < decisions[idx].alternatives.len and decisions[idx].alternatives[pi]))) return false;
                    const pattern_ty = rd.resolved_types.get(.{ .item = item, .hir = tp.ty.id() }) orelse
                        (tc.typeOf(tp.ty.id()) orelse return false);
                    if (!staticTypeTestDeterminable(lint_ctx, ctx.file, selector_ty, pattern_ty)) return false;
                },
                else => return false,
            };
        },
    };
    return true;
}

/// 收集当前项内不影响有效读取的局部读取区间：静态可判定的 `is` 操作数、通配符或类型模式
/// 选择器、精确常量守卫以及精确常量 `let` 解构选择器。
fn collectNonEffectiveReadRanges(
    ctx: *RuleContext,
    lint_ctx: *const LintContext,
    view: *const FlowView,
    li: frontend.LoweredItem,
    inactive: []const TextRange,
    rd: *const analysis.FileResolveData,
    tc: *const analysis.ItemTypeckData,
    out: *std.ArrayListUnmanaged(TextRange),
) LintError!void {
    const item = ctx.item orelse return;
    for (li.exprs) |expr| {
        if (rangeInAny(expr.range(), inactive)) continue;
        switch (expr.*) {
            .is_expr => |ie| {
                if (isExprOperandNotNeeded(lint_ctx, ctx.file, item, rd, tc, &ie) and
                    isMutableLocalPathOperand(rd, item, ie.operand))
                {
                    try out.append(ctx.alloc, ie.operand.range());
                }
            },
            .match_expr => |me| {
                if (me.selector) |selector| {
                    if (try matchSelectorNotNeeded(ctx, lint_ctx, item, rd, tc, &me)) {
                        try out.append(ctx.alloc, selector.range());
                    }
                }
                for (me.cases) |mc| switch (mc) {
                    .pattern => |pc| {
                        if (pc.guard) |guard| {
                            const guard_value = evalConstAt(view, lint_ctx, ctx.file, item, guard, .bool_) catch return error.OutOfMemory;
                            if (guard_value) |value| {
                                if (value == .bool_) try out.append(ctx.alloc, guard.range());
                            }
                        }
                    },
                    .expr => {},
                };
            },
            .let_destructor => |ld| {
                var has_enum_pattern = false;
                for (ld.patterns) |*pat| {
                    if (pat.* == .enum_) {
                        has_enum_pattern = true;
                        break;
                    }
                }
                if (!has_enum_pattern) {
                    const value = evalConstAt(view, lint_ctx, ctx.file, item, expr, .bool_) catch return error.OutOfMemory;
                    if (value) |resolved| {
                        if (resolved == .bool_) try out.append(ctx.alloc, ld.value.range());
                    }
                }
            },
            .for_in_expr => |fi| {
                if (fi.guard) |guard| {
                    const guard_value = evalConstAt(view, lint_ctx, ctx.file, item, guard, .bool_) catch return error.OutOfMemory;
                    if (guard_value) |value| {
                        if (value == .bool_) try out.append(ctx.alloc, guard.range());
                    }
                }
            },
            else => {},
        }
    }
}

/// 检查顶层 `let`/`var`/`const` 绑定是否无引用。
fn checkTopLevelBindingUnused(
    ctx: *RuleContext,
    lint_ctx: *const LintContext,
    item: common.ItemId,
    li: frontend.LoweredItem,
    ps: *const analysis.PackageState,
) LintError!void {
    if (li.item.* != .binding) return;
    const file_defs = ps.file_defs.get(ctx.file) orelse &.{};
    const rd = lint_ctx.resolve(ctx.file) catch |err| return mapPlatformError(err);
    for (file_defs) |def_id| {
        const entry = lint_ctx.getDef(def_id) catch continue;
        const origin = entry.origin orelse continue;
        const matches_item = switch (origin) {
            .binding_var => |bv| common.FileId.eql(bv.file, ctx.file) and
                bv.item == item and bv.member_idx == null,
            .top_item => |ti| common.FileId.eql(ti.file, ctx.file) and ti.item == item,
            else => false,
        };
        if (!matches_item) continue;
        if (entry.kind != .variable and entry.kind != .constant) continue;
        if (entry.kind == .constant and (entry.effective_vis == .public or entry.declared_vis == .public)) continue;
        const def_name = lint_ctx.db.strings.get(entry.name);
        if (isExemptName(def_name)) continue;
        const info = rd.def_source_infos.get(def_id);
        const name_range = if (info) |value| value.name_range else li.item.range();

        const refs = lint_ctx.referencesTo(ctx.alloc, .{ .def = def_id }, false) catch |err| return mapPlatformError(err);
        defer ctx.alloc.free(refs);
        var referenced = false;
        for (refs) |loc| {
            if (common.FileId.eql(loc.file, ctx.file) and loc.range.start >= name_range.start and loc.range.end <= name_range.end) continue;
            if (common.FileId.eql(loc.file, ctx.file)) {
                if (rd.occurrenceAt(loc.range.start)) |occ| {
                    if (occ.target == .def and DefId.eql(occ.target.def, def_id) and occ.kind == .write) continue;
                }
            }
            referenced = true;
            break;
        }
        if (referenced) continue;

        const raw = common.nameView(def_name, name_range, ctx.source_text, false);
        const message = std.fmt.allocPrint(ctx.alloc, "unused variable:'{s}'", .{raw.display}) catch return error.OutOfMemory;
        defer ctx.alloc.free(message);
        try ctx.emit(.{
            .rule_id = unused_variable_rule_id,
            .file = ctx.file,
            .range = raw.range,
            .message = message,
        });
    }
}

/// 判断局部符号是否处于 cjc 不生成未使用变量告警的作用域（模式绑定、if-let 绑定与 catch 绑定）。
fn localScopeExemptFromUnused(rd: *const analysis.FileResolveData, local: flow_mod.LocalFacts) bool {
    if (local.symbol.scope_idx >= rd.scopes.len) return false;
    return switch (rd.scopes[local.symbol.scope_idx].kind) {
        .match_case, .if_let_branch, .while_let_branch, .catch_or_handle_clause => true,
        else => false,
    };
}

/// 判断局部符号是否位于某个可调用体声明范围内。
fn localInCallableGraph(view: *const FlowView, local: flow_mod.LocalFacts) bool {
    const cfg = view.cfg orelse return true;
    for (cfg.graphs) |graph| {
        if (local.decl_range.start >= graph.decl_range.start and local.decl_range.start <= graph.decl_range.end) return true;
    }
    return false;
}

/// 判断局部变量是否为数组类型 `for-in` 的循环变量（cjc 不告警此类未使用变量）。
fn localInArrayForIn(
    lint_ctx: *const LintContext,
    li: frontend.LoweredItem,
    tc: *const analysis.ItemTypeckData,
    local: flow_mod.LocalFacts,
) bool {
    for (li.exprs) |expr| {
        if (expr.* != .for_in_expr) continue;
        const fi = expr.for_in_expr;
        const pat_range = fi.pattern.range();
        if (local.name_range.start < pat_range.start or local.name_range.end > pat_range.end) continue;
        if (fi.iterable.* == .array_lit) return true;
        const iterable_ty = tc.typeOf(fi.iterable.id()) orelse continue;
        if (lint_ctx.db.types.get(iterable_ty) != .nominal) continue;
        const array_def = lint_ctx.db.types.known.array_struct orelse continue;
        if (DefId.eql(lint_ctx.db.types.get(iterable_ty).nominal.def, array_def)) return true;
    }
    return false;
}

/// 解析调用表达式的静态目标声明，无法确定返回 `null`。
fn callTargetDef(
    item: common.ItemId,
    rd: *const analysis.FileResolveData,
    tc: *const analysis.ItemTypeckData,
    call: *const common.CallExpr,
) ?analysis.DefId {
    if (tc.late_bindings.get(call.id)) |sym| {
        if (sym == .def) return sym.def;
    }
    if (rd.early_bindings.get(.{ .item = item, .hir = call.callee.id() })) |sym| {
        if (sym == .def) return sym.def;
    }
    return null;
}

/// 判断调用点顶层项是否已由宏展开产物完整替换；合成源会承担该项的局部变量诊断。
fn itemHasReplacingExpansion(lint_ctx: *const LintContext, file: common.FileId, item: common.ItemId) bool {
    if (lint_ctx.db.source.expansionOrigin(file) != null) return false;
    const fs = lint_ctx.db.file_states.get(file) orelse return false;
    if (item.index() >= fs.expansions.len) return false;
    const rec = fs.expansions[item.index()] orelse return false;
    return rec.replaces and !common.FileId.eql(rec.product_file, common.FileId.invalid);
}

/// 判断局部变量是否直接以 `throw` 表达式初始化（cjc 的 RaiseException 终止块不会为该变量生成
/// Debug 节点，故不报告未使用变量）。
fn localInitializedByThrowExpr(li: frontend.LoweredItem, local: flow_mod.LocalFacts) bool {
    if (local.is_mut) return false;
    for (li.nodes) |node| switch (node) {
        .stmt => |stmt| {
            if (stmt.* != .binding) continue;
            const binding = stmt.binding;
            if (binding.pattern.* != .binding) continue;
            if (!std.mem.eql(u8, binding.pattern.binding.name.text, local.name)) continue;
            if (local.name_range.start < binding.range.start or local.name_range.end > binding.range.end) continue;
            const init = binding.init orelse return false;
            return init.* == .throw_expr;
        },
        else => {},
    };
    return false;
}

/// 判断不可变局部变量是否以类构造器调用初始化（cjc 中 `let` 变量即构造器的 `this` 目标，
/// 其 CHIR 多出构造器调用用户，非调试模式下不告警）。
fn localInitializedByClassCtor(
    lint_ctx: *const LintContext,
    li: frontend.LoweredItem,
    item: common.ItemId,
    rd: *const analysis.FileResolveData,
    tc: *const analysis.ItemTypeckData,
    local: flow_mod.LocalFacts,
) bool {
    if (local.is_mut) return false;
    for (li.nodes) |node| switch (node) {
        .stmt => |stmt| {
            if (stmt.* != .binding) continue;
            const binding = stmt.binding;
            if (binding.pattern.* != .binding) continue;
            if (!std.mem.eql(u8, binding.pattern.binding.name.text, local.name)) continue;
            if (local.name_range.start < binding.range.start or local.name_range.end > binding.range.end) continue;
            const init = binding.init orelse return false;
            if (init.* != .call) return false;
            const def = callTargetDef(item, rd, tc, &init.call) orelse return false;
            const entry = lint_ctx.db.getDef(def) catch return false;
            switch (entry.kind) {
                .class_ => return true,
                .constructor, .primary_ctor => {
                    const owner = entry.owner orelse return false;
                    const owner_entry = lint_ctx.db.getDef(owner) catch return false;
                    return owner_entry.kind == .class_;
                },
                else => return false,
            }
        },
        else => {},
    };
    return false;
}

/// flow 阶段回调：检测无有效读取的局部变量与顶层变量绑定。
pub fn onFlowUnusedVariable(ctx: *RuleContext, _: *anyopaque, view: *const FlowView) LintError!void {
    const lint_ctx = ctx.lint_ctx orelse return;
    const item = ctx.item orelse return;
    const active = (try activeItem(ctx, lint_ctx)) orelse return;
    defer active.deinit(ctx.alloc);
    const def_use = view.def_use orelse return;
    const rd = lint_ctx.resolve(ctx.file) catch |err| return mapPlatformError(err);
    const tc = lint_ctx.typeCheckItem(ctx.file, item) catch |err| return mapPlatformError(err);
    const rd_pkg = lint_ctx.packageState(rd.pkg_id) catch |err| return mapPlatformError(err);

    var exclusions: std.ArrayListUnmanaged(TextRange) = .empty;
    defer exclusions.deinit(ctx.alloc);
    try collectNonEffectiveReadRanges(ctx, lint_ctx, view, active.li, active.inactive, rd, tc, &exclusions);

    const replaced_by_expansion = itemHasReplacingExpansion(lint_ctx, ctx.file, item);
    for (def_use.locals) |local| {
        if (replaced_by_expansion) continue;
        if (local.is_exempt) continue;
        if (local.kind == .local_func or local.kind == .resource) continue;
        if (localScopeExemptFromUnused(rd, local)) continue;
        if (local.is_param and active.li.item.* != .macro_ and !localInCallableGraph(view, local)) continue;
        if (isMemberBindingParam(active.li, local)) continue;
        const callable_has_nothing = enclosingCallableHasNothingParam(lint_ctx, item, active.li, view, rd, tc, local);
        if (local.is_param) {
            if (localIsNothingParam(lint_ctx, item, active.li, rd, tc, local)) continue;
        } else if (callable_has_nothing) {
            continue;
        }
        if (isVArrayLocal(lint_ctx, tc, local)) continue;
        if (!local.is_param and localInArrayForIn(lint_ctx, active.li, tc, local)) continue;
        if (!local.is_param and localInitializedByThrowExpr(active.li, local)) continue;
        if (!local.is_param and localInitializedByClassCtor(lint_ctx, active.li, item, rd, tc, local)) continue;

        var effective_reads: u32 = 0;
        if (!(local.is_param and callable_has_nothing)) {
            for (local.uses) |use_site| {
                switch (use_site.kind) {
                    .read, .read_write, .call => {
                        if (rangeInAny(use_site.range, exclusions.items)) continue;
                        effective_reads += 1;
                    },
                    .write, .decl => {},
                }
            }
        }
        if (effective_reads > 0) continue;

        const raw = common.nameView(local.name, local.name_range, ctx.source_text, local.is_param);
        const message = std.fmt.allocPrint(ctx.alloc, "unused variable:'{s}'", .{raw.display}) catch return error.OutOfMemory;
        defer ctx.alloc.free(message);
        try ctx.emit(.{
            .rule_id = unused_variable_rule_id,
            .file = ctx.file,
            .range = raw.range,
            .message = message,
        });
    }

    try checkTopLevelBindingUnused(ctx, lint_ctx, item, active.li, rd_pkg);
}

/// 判断声明条目是否归属于当前顶层项。
fn defBelongsToItem(entry: *const analysis.DefEntry, file: common.FileId, item: common.ItemId) bool {
    const origin = entry.origin orelse return false;
    return switch (origin) {
        .top_item => |payload| common.FileId.eql(payload.file, file) and payload.item == item,
        .member => |payload| common.FileId.eql(payload.file, file) and payload.item == item,
        .foreign_member => |payload| common.FileId.eql(payload.file, file) and payload.item == item,
        else => false,
    };
}

/// 判断声明条目是否属于函数、用户构造器或属性访问器候选；编译器添加的主构造器不参与。
fn functionCandidateKind(kind: analysis.SymbolKind) bool {
    return kind == .func_ or kind == .method or kind == .constructor or kind == .prop;
}

/// 判断当前产出形态是否需要保留外部可见函数（非 exe 输出跳过 external 声明）。
fn isNonExecutableOutput(lint_ctx: *const LintContext) bool {
    return lint_ctx.db.config.module.output_kind != .exe;
}

/// 判断可调用声明的 owner 是否为泛型类型（cjc 不报告泛型类型成员）。
fn ownerGenericExempt(lint_ctx: *const LintContext, entry: *const analysis.DefEntry) bool {
    const owner_id = entry.owner orelse return false;
    const owner = lint_ctx.getDef(owner_id) catch return true;
    return owner.type_param_names.len > 0;
}

/// 判断方法或属性访问器是否因显式 virtual/open 语义或祖先 vtable 槽位而豁免。
fn callableVirtualExempt(
    lint_ctx: *const LintContext,
    entry: *const analysis.DefEntry,
    ps: *const analysis.PackageState,
    flags: analysis.DefFlags,
    declared_vis: analysis.Visibility,
) bool {
    return callableVirtualExemptDepth(lint_ctx, entry, ps, flags, declared_vis, 0);
}

/// 以有限深度递归判定成员是否占据 vtable 槽位；`depth` 防止继承配对成环。
fn callableVirtualExemptDepth(
    lint_ctx: *const LintContext,
    entry: *const analysis.DefEntry,
    ps: *const analysis.PackageState,
    flags: analysis.DefFlags,
    declared_vis: analysis.Visibility,
    depth: u8,
) bool {
    if (depth > 8) return false;
    if (flags.is_static) {
        if (declared_vis == .private) return false;
    } else if (declared_vis != .public and declared_vis != .protected) {
        return false;
    }
    if (flags.is_open) return true;
    const owner_id = entry.owner orelse return false;
    const owner = lint_ctx.getDef(owner_id) catch return false;
    if (owner.kind == .interface_) return true;
    if (owner.kind != .class_) return false;
    const owner_inheritable = owner.flags.is_open or owner.flags.is_abstract;
    if (owner_inheritable and (flags.is_static or flags.is_abstract or flags.is_override)) return true;
    if (ps.nominal_models.get(owner_id.idx)) |model| {
        for (model.pairs) |pair| {
            if (!DefId.eql(pair.derived, entry.id)) continue;
            switch (pair.relation) {
                .overrides, .implements, .redefines => return true,
                .shadows => {
                    const base = lint_ctx.getDef(pair.base) catch continue;
                    if (callableVirtualExemptDepth(lint_ctx, base, ps, base.flags, base.declared_vis, depth + 1)) return true;
                },
                else => {},
            }
        }
    }
    if (entry.kind == .method and descendantInterfaceImplementer(lint_ctx, entry, ps, flags)) return true;
    return false;
}

/// 判断类模型的名义父类链是否经过指定祖先类型。
fn classModelDescendsFrom(
    ps: *const analysis.PackageState,
    model: anytype,
    ancestor: DefId,
) bool {
    var current = model.base_class;
    var guard: u8 = 0;
    while (current) |base| : (guard += 1) {
        if (DefId.eql(base, ancestor)) return true;
        if (guard >= 16) return false;
        const base_model = ps.nominal_models.get(base.idx) orelse return false;
        current = base_model.base_class;
    }
    return false;
}

/// 判断子孙类实现接口成员时是否复用当前方法作为 vtable 槽位实现。
fn descendantInterfaceImplementer(
    lint_ctx: *const LintContext,
    entry: *const analysis.DefEntry,
    ps: *const analysis.PackageState,
    flags: analysis.DefFlags,
) bool {
    const owner_id = entry.owner orelse return false;
    const owner = lint_ctx.getDef(owner_id) catch return false;
    if (owner.kind != .class_) return false;
    var it = ps.nominal_models.valueIterator();
    while (it.next()) |model_ptr| {
        const model = model_ptr.*;
        if (!DefId.eql(model.nominal, owner_id) and !classModelDescendsFrom(ps, model, owner_id)) continue;
        for (model.inherited) |sig| {
            if (sig.from_iface == null or sig.kind != .method) continue;
            if (sig.name != entry.name) continue;
            if ((sig.this_mode == .static_) != flags.is_static) continue;
            const iface_hdr = ps.callable_headers.get(sig.def.idx) orelse continue;
            const entry_hdr = ps.callable_headers.get(entry.id.idx) orelse continue;
            if (iface_hdr.params.len != entry_hdr.params.len) continue;
            return true;
        }
    }
    return false;
}

/// 判断声明条目是否因语言规则或注解而豁免未使用函数告警。
fn functionExempt(
    lint_ctx: *const LintContext,
    def_id: DefId,
    entry: *const analysis.DefEntry,
    ps: *const analysis.PackageState,
) bool {
    if (entry.origin == null or !entry.flags.has_body) return true;
    if (entry.kind == .finalizer) return true;
    if (entry.kind == .constructor) {
        const owner_id = entry.owner orelse return true;
        const owner = lint_ctx.getDef(owner_id) catch return true;
        // cjc 对 class 的构造器一律为 CLASS_CONSTRUCTOR 而豁免未使用告警，struct 构造器仍参与判定。
        if (owner.kind != .struct_) return true;
    }
    if (entry.flags.is_foreign) return true;
    if (entry.flags.is_c and entry.declared_vis == .public) return true;
    if (entry.flags.is_entry_main) return true;
    if (entry.annotation.is_intrinsic or entry.annotation.is_fast_native) return true;
    if (entry.annotation.calling_conv != .none) return true;
    if (entry.type_param_names.len > 0) return true;
    if (ps.callable_headers.get(def_id.idx)) |sig| {
        if (sig.type_params.len > 0) return true;
    }
    if (ownerGenericExempt(lint_ctx, entry)) return true;
    if (entry.kind == .method and callableVirtualExempt(lint_ctx, entry, ps, entry.flags, entry.declared_vis)) return true;
    if (isNonExecutableOutput(lint_ctx) and entry.effective_vis != .private) return true;
    return false;
}

/// 判断属性访问器是否因语言规则或注解而豁免未使用函数告警。
fn propAccessorsExempt(
    lint_ctx: *const LintContext,
    entry: *const analysis.DefEntry,
    ps: *const analysis.PackageState,
) bool {
    if (entry.flags.is_foreign) return true;
    if (entry.flags.is_c and entry.declared_vis == .public) return true;
    if (entry.annotation.is_intrinsic or entry.annotation.is_fast_native) return true;
    if (entry.annotation.calling_conv != .none) return true;
    if (ownerGenericExempt(lint_ctx, entry)) return true;
    if (callableVirtualExempt(lint_ctx, entry, ps, entry.flags, entry.declared_vis)) return true;
    if (isNonExecutableOutput(lint_ctx) and entry.effective_vis != .private) return true;
    return false;
}

/// 判断外层区间是否包含内层区间。
fn rangeContains(outer: TextRange, inner: TextRange) bool {
    return inner.start >= outer.start and inner.end <= outer.end;
}

/// 在降低产物中查找包含给定字节位置的最内层顶层声明项；未找到返回 `null`。
fn findItemAtOffset(lowered: *const frontend.LoweredFile, offset: u32) ?common.ItemId {
    var best: ?common.ItemId = null;
    var best_len: u32 = std.math.maxInt(u32);
    for (lowered.lowered_items, 0..) |li, idx| {
        const range = li.item.range();
        if (offset < range.start or offset > range.end) continue;
        const len = range.len();
        if (len < best_len) {
            best_len = len;
            best = common.ItemId.fromIndex(@intCast(idx));
        }
    }
    return best;
}

/// 判断调用表达式的直接被调用者名称区间是否包含给定引用区间。
fn isDirectCalleeTargetExpr(callee: *const common.HirExpr, ref_range: TextRange) bool {
    return switch (callee.*) {
        .path => |p| if (p.segments.len > 0) rangeContains(p.segments[p.segments.len - 1].name.range, ref_range) else false,
        .field => |f| rangeContains(f.name.range, ref_range),
        .optional => |o| isDirectCalleeTargetExpr(o.operand, ref_range),
        else => false,
    };
}

/// 判断引用区间是否指向调用表达式的直接被调用目标名称。
fn isDirectCalleeTarget(call: *const common.CallExpr, ref_range: TextRange) bool {
    return isDirectCalleeTargetExpr(call.callee, ref_range);
}

/// 判断调用实参列表中是否存在必然发散的实参。
fn callHasDivergingArg(
    db: *analysis.Database,
    tc: *const analysis.ItemTypeckData,
    call: *const common.CallExpr,
) bool {
    for (call.args) |arg| {
        if (flow_mod.cfg.exprAlwaysDiverges(db, tc, arg.value)) return true;
    }
    return false;
}

/// 返回包含给定引用区间的首个实参下标；未命中返回 `null`。
fn callArgIndexContaining(call: *const common.CallExpr, ref_range: TextRange) ?usize {
    for (call.args, 0..) |arg, idx| {
        if (rangeContains(arg.value.range(), ref_range)) return idx;
    }
    return null;
}

/// 遍历子表达式时检测当前引用之前是否存在发散子表达式。
const DivergenceBeforeRef = struct {
    db: *analysis.Database,
    tc: *const analysis.ItemTypeckData,
    ref_range: TextRange,
    blocked: bool = false,

    /// 按遍历顺序检查子表达式是否先于当前引用发散。
    fn visit(self: *@This(), child: *const common.HirExpr) anyerror!void {
        if (self.blocked) return;
        if (rangeContains(child.range(), self.ref_range)) {
            self.blocked = exprDivergesBeforeRef(self.db, self.tc, child, self.ref_range);
            return;
        }
        if (flow_mod.cfg.exprAlwaysDiverges(self.db, self.tc, child)) self.blocked = true;
    }
};

/// 判断语句块顺序求值是否在引用位置之前发散。
fn blockDivergesBeforeRef(
    db: *analysis.Database,
    tc: *const analysis.ItemTypeckData,
    block: *const common.BlockExpr,
    ref_range: TextRange,
) bool {
    for (block.stmts) |stmt| switch (stmt) {
        .expr => |es| {
            if (rangeContains(es.value.range(), ref_range)) return exprDivergesBeforeRef(db, tc, es.value, ref_range);
            if (flow_mod.cfg.exprAlwaysDiverges(db, tc, es.value)) return true;
        },
        .binding => |binding| if (binding.init) |init| {
            if (rangeContains(init.range(), ref_range)) return exprDivergesBeforeRef(db, tc, init, ref_range);
            if (flow_mod.cfg.exprAlwaysDiverges(db, tc, init)) return true;
        },
        .item => {},
    };
    if (block.tail) |tail| {
        if (rangeContains(tail.range(), ref_range)) return exprDivergesBeforeRef(db, tc, tail, ref_range);
    }
    return false;
}

/// 判断在表达式求值过程中，给定引用区间之前是否存在必然发散的子表达式。
fn exprDivergesBeforeRef(
    db: *analysis.Database,
    tc: *const analysis.ItemTypeckData,
    expr: *const common.HirExpr,
    ref_range: TextRange,
) bool {
    if (!rangeContains(expr.range(), ref_range)) return false;
    switch (expr.*) {
        .call => |call| {
            if (isDirectCalleeTarget(&call, ref_range)) return callHasDivergingArg(db, tc, &call);
            if (rangeContains(call.callee.range(), ref_range)) return exprDivergesBeforeRef(db, tc, call.callee, ref_range);
            if (flow_mod.cfg.exprAlwaysDiverges(db, tc, call.callee)) return true;
            if (callArgIndexContaining(&call, ref_range)) |idx| {
                var i: usize = 0;
                while (i < idx) : (i += 1) {
                    if (flow_mod.cfg.exprAlwaysDiverges(db, tc, call.args[i].value)) return true;
                }
                return exprDivergesBeforeRef(db, tc, call.args[idx].value, ref_range);
            }
            if (call.trailing_lambda) |tl| {
                if (rangeContains(tl.range(), ref_range)) return exprDivergesBeforeRef(db, tc, tl, ref_range);
            }
            return false;
        },
        .block => |blk| return blockDivergesBeforeRef(db, tc, &blk, ref_range),
        .if_expr => |ie| {
            if (rangeContains(ie.condition.range(), ref_range)) return exprDivergesBeforeRef(db, tc, ie.condition, ref_range);
            if (flow_mod.cfg.exprAlwaysDiverges(db, tc, ie.condition)) return true;
            if (rangeContains(ie.then_branch.range, ref_range)) return blockDivergesBeforeRef(db, tc, ie.then_branch, ref_range);
            if (ie.else_branch) |eb| return exprDivergesBeforeRef(db, tc, eb, ref_range);
            return false;
        },
        .match_expr => |me| {
            if (me.selector) |selector| {
                if (rangeContains(selector.range(), ref_range)) return exprDivergesBeforeRef(db, tc, selector, ref_range);
                if (flow_mod.cfg.exprAlwaysDiverges(db, tc, selector)) return true;
            }
            return false;
        },
        .while_expr => |we| {
            if (rangeContains(we.condition.range(), ref_range)) return exprDivergesBeforeRef(db, tc, we.condition, ref_range);
            if (flow_mod.cfg.exprAlwaysDiverges(db, tc, we.condition)) return true;
            if (rangeContains(we.body.range, ref_range)) return blockDivergesBeforeRef(db, tc, we.body, ref_range);
            return false;
        },
        .do_while_expr => |dw| {
            if (rangeContains(dw.body.range, ref_range)) return blockDivergesBeforeRef(db, tc, dw.body, ref_range);
            if (rangeContains(dw.condition.range(), ref_range)) return exprDivergesBeforeRef(db, tc, dw.condition, ref_range);
            return false;
        },
        .for_in_expr => |fi| {
            if (rangeContains(fi.iterable.range(), ref_range)) return exprDivergesBeforeRef(db, tc, fi.iterable, ref_range);
            if (flow_mod.cfg.exprAlwaysDiverges(db, tc, fi.iterable)) return true;
            if (fi.guard) |guard| {
                if (rangeContains(guard.range(), ref_range)) return exprDivergesBeforeRef(db, tc, guard, ref_range);
                if (flow_mod.cfg.exprAlwaysDiverges(db, tc, guard)) return true;
            }
            if (rangeContains(fi.body.range, ref_range)) return blockDivergesBeforeRef(db, tc, fi.body, ref_range);
            return false;
        },
        .try_expr => |te| {
            for (te.resources) |res| if (res.init) |init| {
                if (rangeContains(init.range(), ref_range)) return exprDivergesBeforeRef(db, tc, init, ref_range);
                if (flow_mod.cfg.exprAlwaysDiverges(db, tc, init)) return true;
            };
            if (rangeContains(te.body.range, ref_range)) return blockDivergesBeforeRef(db, tc, te.body, ref_range);
            return false;
        },
        .assign => |asg| {
            const first = if (asg.op == .assign) asg.rhs else asg.lhs;
            const second = if (asg.op == .assign) asg.lhs else asg.rhs;
            if (rangeContains(first.range(), ref_range)) return exprDivergesBeforeRef(db, tc, first, ref_range);
            if (flow_mod.cfg.exprAlwaysDiverges(db, tc, first)) return true;
            if (rangeContains(second.range(), ref_range)) return exprDivergesBeforeRef(db, tc, second, ref_range);
            return false;
        },
        .return_expr => |ret| if (ret.value) |value| return exprDivergesBeforeRef(db, tc, value, ref_range) else return false,
        .throw_expr => |th| return exprDivergesBeforeRef(db, tc, th.value, ref_range),
        .lambda, .jump => return false,
        else => {
            var state: DivergenceBeforeRef = .{ .db = db, .tc = tc, .ref_range = ref_range };
            flow_mod.cfg.forEachChildExpr(expr, &state, DivergenceBeforeRef.visit) catch {};
            return state.blocked;
        },
    }
}

/// 判断引用区间是否因发散调用、后续实参或求值顺序不可达而不计入有效引用。
fn referenceBlockedByDivergence(
    db: *analysis.Database,
    tc: *const analysis.ItemTypeckData,
    li: frontend.LoweredItem,
    ref_range: TextRange,
) bool {
    for (li.exprs) |expr| {
        if (!rangeContains(expr.range(), ref_range)) continue;
        if (exprDivergesBeforeRef(db, tc, expr, ref_range)) return true;
    }
    return false;
}

/// 判断引用区间是否位于常量 false 守卫的分支体内。
fn inConstantFalseGuardBody(
    lint_ctx: *const LintContext,
    view: *const FlowView,
    file: common.FileId,
    item: common.ItemId,
    ref_range: TextRange,
) LintError!bool {
    const cfg = view.cfg orelse return false;
    for (cfg.branches) |branch| {
        const guard = branch.guard orelse continue;
        const body_range = branch.then_range orelse continue;
        if (!rangeContains(body_range, ref_range)) continue;
        const value = evalConstAt(view, lint_ctx, file, item, guard, .bool_) catch return error.OutOfMemory;
        if (value) |resolved| {
            if (resolved == .bool_ and !resolved.bool_) return true;
        }
    }
    return false;
}

/// 判断引用所在基本块在常量域下是否可达；catch/handle 子句保留从可达 try 体异常边进入的可达性。
fn blockReachableForReference(
    cfg: *const flow_mod.Cfg,
    domain: *const flow_mod.ConstDomainState,
    block_id: flow_mod.cfg.BlockId,
) bool {
    if (domain.isBlockReachable(block_id)) return true;
    if (block_id.index() >= cfg.blocks.len) return true;
    const block = cfg.blocks[block_id.index()];
    if (block.source != .catch_clause and block.source != .handle_clause) return false;
    for (block.predecessors) |pred| {
        if (pred.index() >= cfg.blocks.len) continue;
        if (cfg.blocks[pred.index()].source == .try_body and domain.isBlockReachable(pred)) return true;
    }
    return false;
}

/// 判断单个引用位置在 cjc DCE 语义下是否仍构成对被引用声明的有效使用。
fn referenceLocationEffective(
    ctx: *RuleContext,
    lint_ctx: *const LintContext,
    loc: analysis.Location,
) LintError!bool {
    const lowered = lint_ctx.lower(loc.file) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return true,
    };
    const item = findItemAtOffset(lowered, loc.range.start) orelse return true;
    const li = lowered.lowered_items[item.index()];
    const view_opt = lint_ctx.flowView(loc.file, item) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return true,
    };
    const view = view_opt orelse return true;
    if (view.cfg) |cfg| {
        if (view.const_domain) |domain| {
            if (findBlockAt(cfg, loc.range.start)) |block| {
                if (!blockReachableForReference(cfg, domain, block.id)) return false;
            }
            for (cfg.branches, 0..) |branch, idx| {
                const decision = domain.branchDecision(@intCast(idx)) orelse continue;
                if (!decision.known) continue;
                switch (branch.kind) {
                    .logical_and, .logical_or, .coalescing => {
                        if (!decision.then_reachable) {
                            if (branch.then_range) |then_range| {
                                if (rangeContains(then_range, loc.range)) return false;
                            }
                        }
                    },
                    .optional_chain => {
                        if (!decision.then_reachable and branch.expr.* == .optional) {
                            const rest_start = branch.expr.optional.operand.range().end;
                            if (loc.range.start >= rest_start and loc.range.end <= branch.expr.range().end) return false;
                        }
                    },
                    else => {},
                }
            }
            if (try inConstantFalseGuardBody(lint_ctx, view, loc.file, item, loc.range)) return false;
        }
    }
    const tc = lint_ctx.typeCheckItem(loc.file, item) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return true,
    };
    if (referenceBlockedByDivergence(lint_ctx.db, tc, li, loc.range)) return false;
    _ = ctx;
    return true;
}

/// 判断声明条目是否存在仍有效的引用。
fn functionHasReference(
    ctx: *RuleContext,
    lint_ctx: *const LintContext,
    def_id: DefId,
) LintError!bool {
    const refs = lint_ctx.referencesTo(ctx.alloc, .{ .def = def_id }, false) catch |err| return mapPlatformError(err);
    defer ctx.alloc.free(refs);
    for (refs) |loc| {
        if (try referenceLocationEffective(ctx, lint_ctx, loc)) return true;
    }
    return false;
}

/// 判断局部函数是否存在仍有效的引用。
fn localFunctionHasReference(
    ctx: *RuleContext,
    lint_ctx: *const LintContext,
    local_id: LocalSymId,
) LintError!bool {
    const refs = lint_ctx.referencesTo(ctx.alloc, .{ .local = local_id }, false) catch |err| return mapPlatformError(err);
    defer ctx.alloc.free(refs);
    for (refs) |loc| {
        if (try referenceLocationEffective(ctx, lint_ctx, loc)) return true;
    }
    return false;
}

/// 判断两个字节区间是否完全相同。
fn rangeEqual(a: TextRange, b: TextRange) bool {
    return a.start == b.start and a.end == b.end;
}

/// 在降低产物中查找与声明区间对应的属性声明节点；未找到返回 `null`。
fn findPropItem(li: frontend.LoweredItem, decl_range: TextRange) ?*const common.PropItem {
    for (li.nodes) |node| switch (node) {
        .item => |item_ptr| if (item_ptr.* == .prop and rangeEqual(item_ptr.prop.range, decl_range)) return &item_ptr.prop,
        else => {},
    };
    return null;
}

/// 检测单个属性声明的 getter/setter 访问器是否未使用并按行报告。
fn reportUnusedPropAccessors(
    ctx: *RuleContext,
    lint_ctx: *const LintContext,
    entry: *const analysis.DefEntry,
    li: frontend.LoweredItem,
    decl_range: TextRange,
    ps: *const analysis.PackageState,
) LintError!void {
    if (propAccessorsExempt(lint_ctx, entry, ps)) return;
    const prop = findPropItem(li, decl_range) orelse return;
    if (prop.accessors.len == 0) return;

    var getter_used = false;
    var setter_used = false;
    const refs = lint_ctx.referencesWithKindTo(ctx.alloc, .{ .def = entry.id }, false) catch |err| return mapPlatformError(err);
    defer ctx.alloc.free(refs);
    for (refs) |ref| {
        if (!try referenceLocationEffective(ctx, lint_ctx, .{ .file = ref.file, .range = ref.range })) continue;
        switch (ref.kind) {
            .read, .call => getter_used = true,
            .write => setter_used = true,
            .read_write => {
                getter_used = true;
                setter_used = true;
            },
            .decl, .type_ref, .import_ref, .named_arg => {},
        }
    }
    if (getter_used and setter_used) return;

    for (prop.accessors) |acc| {
        const is_get = std.mem.eql(u8, acc.name.text, "get");
        if ((is_get and getter_used) or (!is_get and setter_used)) continue;
        const range: TextRange = .{ .start = acc.range.start, .end = acc.name.range.end };
        const message = std.fmt.allocPrint(ctx.alloc, "unused function:'{s}'", .{acc.name.text}) catch return error.OutOfMemory;
        defer ctx.alloc.free(message);
        try ctx.emit(.{
            .rule_id = unused_function_rule_id,
            .file = ctx.file,
            .range = range,
            .message = message,
        });
    }
}

/// flow 阶段回调：检测未使用的函数、方法、构造器、属性访问器与局部可调用定义。
pub fn onFlowUnusedFunction(ctx: *RuleContext, _: *anyopaque, view: *const FlowView) LintError!void {
    const lint_ctx = ctx.lint_ctx orelse return;
    const item = ctx.item orelse return;
    const active = (try activeItem(ctx, lint_ctx)) orelse return;
    defer active.deinit(ctx.alloc);
    const rd = lint_ctx.resolve(ctx.file) catch |err| return mapPlatformError(err);
    const ps = lint_ctx.packageState(rd.pkg_id) catch |err| return mapPlatformError(err);
    const tokens = lint_ctx.tokens(ctx.file) catch |err| return mapPlatformError(err);

    for (view.callable_defs) |callable| {
        if (callable.is_lambda) {
            if (callable.referenced or callable.is_exempt) continue;
        } else switch (callable.def) {
            .local => |local_id| {
                if (callable.is_exempt) continue;
                if (try localFunctionHasReference(ctx, lint_ctx, local_id)) continue;
            },
            .def, .lambda => continue,
        }
        const range: TextRange = .{ .start = callable.range.start, .end = callable.name_range.end };
        const display = common.nameView(callable.name, callable.name_range, ctx.source_text, false).display;
        const message = std.fmt.allocPrint(ctx.alloc, "unused function:'{s}'", .{display}) catch return error.OutOfMemory;
        defer ctx.alloc.free(message);
        try ctx.emit(.{
            .rule_id = unused_function_rule_id,
            .file = ctx.file,
            .range = range,
            .message = message,
        });
    }

    const file_defs = ps.file_defs.get(ctx.file) orelse &.{};
    for (file_defs) |def_id| {
        const entry = lint_ctx.getDef(def_id) catch continue;
        if (!defBelongsToItem(entry, ctx.file, item)) continue;
        if (!functionCandidateKind(entry.kind)) continue;
        const info = rd.def_source_infos.get(def_id) orelse continue;
        if (!common.FileId.eql(info.file, ctx.file)) continue;
        if (entry.kind == .prop) {
            try reportUnusedPropAccessors(ctx, lint_ctx, entry, active.li, info.decl_range, ps);
            continue;
        }
        if (functionExempt(lint_ctx, def_id, entry, ps)) continue;
        if (try functionHasReference(ctx, lint_ctx, def_id)) continue;
        const range = ranges_mod.declPrefixRange(tokens, info.decl_range, info.name_range);
        const name = lint_ctx.db.strings.get(entry.name);
        const display = common.nameView(name, info.name_range, ctx.source_text, false).display;
        const message = std.fmt.allocPrint(ctx.alloc, "unused function:'{s}'", .{display}) catch return error.OutOfMemory;
        defer ctx.alloc.free(message);
        try ctx.emit(.{
            .rule_id = unused_function_rule_id,
            .file = ctx.file,
            .range = range,
            .message = message,
        });
    }
}

/// flow 阶段回调：在库或宏包产出形态下检测未被使用的 `main` 函数。
pub fn onFlowUnusedFunctionMain(ctx: *RuleContext, _: *anyopaque, _: *const FlowView) LintError!void {
    const lint_ctx = ctx.lint_ctx orelse return;
    const active = (try activeItem(ctx, lint_ctx)) orelse return;
    defer active.deinit(ctx.alloc);
    const db = lint_ctx.db;
    const cfg = db.config;
    const rd = lint_ctx.resolve(ctx.file) catch |err| return mapPlatformError(err);
    const ps = lint_ctx.packageState(rd.pkg_id) catch |err| return mapPlatformError(err);
    const library_output = cfg.module.output_kind == .lib or cfg.module.output_kind == .macro_pkg;
    const macro_mode = ps.is_macro_pkg and cfg.compile_macro;
    if (!library_output and !macro_mode) return;
    const tokens = lint_ctx.tokens(ctx.file) catch |err| return mapPlatformError(err);

    const range: ?TextRange = switch (active.li.item.*) {
        .main => |m| ranges_mod.findTokenTagRange(tokens, m.range.start, m.range.end, .kw_main),
        .func => |*f| blk: {
            const name_range = switch (f.name) {
                .ident => |name| name.range,
                .operator => break :blk null,
            };
            if (!std.mem.eql(u8, switch (f.name) {
                .ident => |name| name.text,
                .operator => "",
            }, "main")) break :blk null;
            break :blk ranges_mod.declPrefixRange(tokens, f.range, name_range);
        },
        else => null,
    };
    const report_range = range orelse return;

    const file_defs = ps.file_defs.get(ctx.file) orelse &.{};
    for (file_defs) |def_id| {
        const entry = lint_ctx.getDef(def_id) catch continue;
        if (!defBelongsToItem(entry, ctx.file, active.li.id)) continue;
        if (!entry.flags.is_entry_main and entry.kind != .func_) continue;
        if (try functionHasReference(ctx, lint_ctx, def_id)) return;
        break;
    }

    const message = std.fmt.allocPrint(ctx.alloc, "unused function:'main'", .{}) catch return error.OutOfMemory;
    defer ctx.alloc.free(message);
    try ctx.emit(.{
        .rule_id = unused_function_main_rule_id,
        .file = ctx.file,
        .range = report_range,
        .message = message,
    });
}

/// 判断丢弃结果的运算符表达式是否满足 cjc 溢出与异常条件（NeverOverflowInfo 等价判定）。
fn operatorResultDiscardable(
    view: *const FlowView,
    lint_ctx: *const LintContext,
    file: common.FileId,
    item: common.ItemId,
    fact: flow_mod.SideEffectFact,
) LintError!bool {
    const policy = flow_mod.const_domain.inferOverflowPolicy(lint_ctx.db, file, fact.range.start);
    const constant_value = evalConstAt(view, lint_ctx, file, item, fact.expr, null) catch return error.OutOfMemory;
    const never_overflow = constant_value != null;
    switch (fact.expr.*) {
        .unary => |u| return u.op != .neg or
            policy == .wrapping or policy == .saturating or never_overflow,
        .binary => |b| return switch (b.op) {
            .div, .mod, .lshift, .rshift => never_overflow,
            .add, .sub, .mul, .exp => policy == .wrapping or policy == .saturating or never_overflow,
            .eq, .ne, .lt, .le, .gt, .ge, .bit_and, .bit_or, .bit_xor => true,
            else => false,
        },
        else => return false,
    }
}

/// 判断表达式是否为 cjc 丢弃结果时会告警的简单常量/字段/元组形态。
fn isDiscardableConstantExpr(expr: *const common.HirExpr) bool {
    return switch (expr.*) {
        .int_lit, .float_lit, .rune_lit, .string_lit, .bool_lit, .unit_lit, .tuple_lit, .field, .path => true,
        else => false,
    };
}

/// 收集结构上确定不可达的 match 分支体区间（如类型模式不兼容）。
fn collectStructurallyUnreachableMatchBodies(
    ctx: *RuleContext,
    lint_ctx: *const LintContext,
    view: *const FlowView,
    li: frontend.LoweredItem,
    inactive: []const TextRange,
    item: common.ItemId,
    rd: *const analysis.FileResolveData,
    tc: *const analysis.ItemTypeckData,
    out: *std.ArrayListUnmanaged(TextRange),
) LintError!void {
    for (li.exprs) |expr| {
        if (rangeInAny(expr.range(), inactive)) continue;
        if (expr.* != .match_expr) continue;
        const me = expr.match_expr;
        const selector = me.selector orelse continue;
        const sel_ty = tc.typeOf(selector.id()) orelse continue;
        var bridge = PatternEvalBridge.init(view, lint_ctx, ctx.file, item, expr.range().start) catch return error.OutOfMemory;
        defer bridge.deinit();
        const pattern_ctx: flow_mod.PatternContext = .{
            .db = lint_ctx.db,
            .file = ctx.file,
            .item = item,
            .rd = rd,
            .tc = tc,
            .evaluator = .{ .ctx = &bridge, .eval = PatternEvalBridge.evalExpr },
        };
        const decisions = flow_mod.pattern.analyzeStructuralMatchCases(ctx.alloc, &pattern_ctx, &me, sel_ty) catch return error.OutOfMemory;
        defer flow_mod.pattern.deinitStructuralMatchCases(ctx.alloc, decisions);
        for (me.cases, 0..) |mc, idx| {
            if (!match_solver.structuralCaseUnreachable(decisions, idx)) continue;
            const pc = switch (mc) {
                .pattern => |value| value,
                .expr => continue,
            };
            try out.append(ctx.alloc, pc.body.range);
        }
    }
}

/// 收集赋值左值链中下标深度、末级下标表达式与根路径。
const IndexChainInfo = struct {
    depth: u32 = 0,
    leaf_index: ?*const common.HirExpr = null,
    root_path: ?*const common.HirExpr = null,
};

/// 分析左值表达式的下标链结构，供发散右值的未使用表达式定位。
fn analyzeLValueIndexChain(lhs: *const common.HirExpr) IndexChainInfo {
    var info: IndexChainInfo = .{};
    var current = lhs;
    while (current.* == .index) {
        const idx = current.index;
        if (info.depth == 0 and idx.indices.len == 1) info.leaf_index = &idx.indices[0];
        info.depth += 1;
        current = idx.base;
    }
    while (true) switch (current.*) {
        .field => |f| current = f.base,
        .optional => |o| current = o.operand,
        else => break,
    };
    if (info.depth >= 2 and current.* == .path and current.path.segments.len >= 1) info.root_path = current;
    return info;
}

/// flow 阶段回调：检测结果未被消费的可丢弃表达式。
pub fn onFlowUnusedExpression(ctx: *RuleContext, _: *anyopaque, view: *const FlowView) LintError!void {
    const lint_ctx = ctx.lint_ctx orelse return;
    const active = (try activeItem(ctx, lint_ctx)) orelse return;
    defer active.deinit(ctx.alloc);
    const item = ctx.item orelse return;
    const rd = lint_ctx.resolve(ctx.file) catch |err| return mapPlatformError(err);
    const tc = lint_ctx.typeCheckItem(ctx.file, item) catch |err| return mapPlatformError(err);
    var unreachable_bodies: std.ArrayListUnmanaged(TextRange) = .empty;
    defer unreachable_bodies.deinit(ctx.alloc);
    try collectStructurallyUnreachableMatchBodies(ctx, lint_ctx, view, active.li, active.inactive, item, rd, tc, &unreachable_bodies);
    const facts = view.side_effects orelse return;
    for (facts) |fact| {
        if (fact.warning != .unused_expression) continue;
        if (fact.result_used) continue;
        if (fact.expr.* == .unit_lit and !fact.statement_level) continue;
        if (exprContainsControlTransfer(fact.expr, true)) continue;
        if (!dceReachableAt(view, fact.range.start)) continue;
        if (rangeInAny(fact.range, unreachable_bodies.items)) continue;
        try ctx.emit(.{
            .rule_id = unused_expression_rule_id,
            .file = ctx.file,
            .range = fact.range,
            .message = "unused expression",
        });
    }
    for (active.li.exprs) |expr| {
        if (rangeInAny(expr.range(), active.inactive)) continue;
        switch (expr.*) {
            .let_destructor => |ld| {
                if (ld.patterns.len == 0) continue;
                if (!flow_mod.pattern.isIrrefutableList(ld.patterns)) continue;
                if (!isDiscardableConstantExpr(ld.value)) continue;
                if (!blockReachable(view, ld.value.range().start)) continue;
                try ctx.emit(.{
                    .rule_id = unused_expression_rule_id,
                    .file = ctx.file,
                    .range = ld.value.range(),
                    .message = "unused expression",
                });
            },
            .array_lit => |al| {
                var first_diverging: ?usize = null;
                for (al.elements, 0..) |el, idx| {
                    if (flow_mod.cfg.exprAlwaysDiverges(lint_ctx.db, tc, el.value)) {
                        first_diverging = idx;
                        break;
                    }
                }
                const end_idx = first_diverging orelse continue;
                for (al.elements[0..end_idx]) |el| {
                    const child = el.value;
                    if (!isDiscardableConstantExpr(child)) continue;
                    if (!dceReachableAt(view, child.range().start)) continue;
                    try ctx.emit(.{
                        .rule_id = unused_expression_rule_id,
                        .file = ctx.file,
                        .range = child.range(),
                        .message = "unused expression",
                    });
                }
            },
            .assign => |asg| {
                if (!flow_mod.cfg.exprAlwaysDiverges(lint_ctx.db, tc, asg.rhs)) continue;
                const chain = analyzeLValueIndexChain(asg.lhs);
                if (chain.depth == 0) continue;
                if (chain.root_path) |root_path| {
                    try ctx.emit(.{
                        .rule_id = unused_expression_rule_id,
                        .file = ctx.file,
                        .range = root_path.range(),
                        .message = "unused expression",
                    });
                }
                if (chain.leaf_index) |leaf| {
                    if (!isDiscardableConstantExpr(leaf)) continue;
                    try ctx.emit(.{
                        .rule_id = unused_expression_rule_id,
                        .file = ctx.file,
                        .range = leaf.range(),
                        .message = "unused expression",
                    });
                }
            },
            else => {},
        }
    }
}

/// 判定一元运算符诊断名称：取负返回 `-`；其余按操作数静态类型推断，Bool 取反返回 `!`，其他类型返回 `~`。
///
/// 注：`!` 与 `~` 依据操作数静态类型推断，与 cjc `UnaryExprKind` 的语法判定存在差异；
/// 现有规则测试以该类型推断结果为准。
fn unaryOperatorName(
    lint_ctx: *const LintContext,
    file: common.FileId,
    item: common.ItemId,
    u: *const common.UnaryExpr,
) []const u8 {
    if (u.op == .neg) return "-";
    const tc = lint_ctx.typeCheckItem(file, item) catch return "!";
    const ty = tc.typeOf(u.operand.id()) orelse return "!";
    return switch (lint_ctx.db.types.get(ty)) {
        .prim => |prim| if (prim == .bool_) "!" else "~",
        else => "~",
    };
}

/// flow 阶段回调：检测结果未被使用的一元或二元运算符表达式。
pub fn onFlowUnusedOperatorResult(ctx: *RuleContext, _: *anyopaque, view: *const FlowView) LintError!void {
    const lint_ctx = ctx.lint_ctx orelse return;
    const item = ctx.item orelse return;
    const active = (try activeItem(ctx, lint_ctx)) orelse return;
    defer active.deinit(ctx.alloc);
    const facts = view.side_effects orelse return;
    for (facts) |fact| {
        if (fact.warning != .operator_result or fact.result_used) continue;
        if (!dceReachableAt(view, fact.range.start)) continue;
        if (!try operatorResultDiscardable(view, lint_ctx, ctx.file, item, fact)) continue;
        const op_range = fact.operator_range orelse continue;
        if (op_range.end > ctx.source_text.len or op_range.start > op_range.end) continue;
        const op_text = switch (fact.expr.*) {
            .unary => |u| unaryOperatorName(lint_ctx, ctx.file, item, &u),
            else => ctx.source_text[op_range.start..op_range.end],
        };
        const message = std.fmt.allocPrint(ctx.alloc, "unused result of the operator:'{s}'", .{op_text}) catch return error.OutOfMemory;
        defer ctx.alloc.free(message);
        try ctx.emit(.{
            .rule_id = unused_operator_result_rule_id,
            .file = ctx.file,
            .range = op_range,
            .message = message,
        });
    }
}

/// 判断区间是否由花括号包围的代码块。
fn isBracedBlock(source: []const u8, range: TextRange) bool {
    if (range.start >= range.end or range.end > source.len) return false;
    return source[range.start] == '{' and source[range.end - 1] == '}';
}

/// 发射不可达分支块诊断。
fn emitUnreachableBlock(ctx: *RuleContext, keyword: []const u8, range: TextRange) LintError!void {
    if (range.start >= range.end) return;
    const message = std.fmt.allocPrint(ctx.alloc, "unreachable block in '{s}' expression", .{keyword}) catch return error.OutOfMemory;
    defer ctx.alloc.free(message);
    try ctx.emit(.{
        .rule_id = unreachable_block_in_expression_rule_id,
        .file = ctx.file,
        .range = range,
        .message = message,
    });
}

/// 发射不可达模式诊断。
fn emitUnreachablePattern(ctx: *RuleContext, range: TextRange) LintError!void {
    try ctx.emit(.{
        .rule_id = unreachable_pattern_chir_rule_id,
        .file = ctx.file,
        .range = range,
        .message = "unreachable pattern",
    });
}

/// 判断常量值是否为 Option 的 None 变体。
fn valueIsOptionNone(lint_ctx: *const LintContext, value: ConstValue) bool {
    const def = switch (value) {
        .enum_ctor => |v| v.def,
        .ctor => |v| v.def,
        else => return false,
    };
    const known = lint_ctx.db.types.known;
    if (known.option_none) |none_def| {
        if (DefId.eql(none_def, def)) return true;
    }
    if (lint_ctx.variantInfo(def) catch null) |info| return info.is_option_none;
    return false;
}

/// 判断常量值是否为 Option 的 Some 变体。
fn valueIsOptionSome(lint_ctx: *const LintContext, value: ConstValue) bool {
    const def = switch (value) {
        .enum_ctor => |v| v.def,
        .ctor => |v| v.def,
        else => return false,
    };
    const known = lint_ctx.db.types.known;
    if (known.option_some) |some_def| {
        if (DefId.eql(some_def, def)) return true;
    }
    if (lint_ctx.variantInfo(def) catch null) |info| return info.is_option_some;
    return false;
}

/// 处理 `match` 中常量守卫为真导致后续分支不可达的情形。
fn checkMatchGuardUnreachable(
    ctx: *RuleContext,
    lint_ctx: *const LintContext,
    view: *const FlowView,
    li: frontend.LoweredItem,
    inactive: []const TextRange,
) LintError!void {
    const item = ctx.item orelse return;
    var guard_bridge: GuardEvalBridge = .{ .view = view, .lint_ctx = lint_ctx, .file = ctx.file, .item = item };
    const evaluator = makeGuardEvaluator(&guard_bridge);
    for (li.exprs) |expr| {
        if (rangeInAny(expr.range(), inactive)) continue;
        const me = switch (expr.*) {
            .match_expr => |value| value,
            else => continue,
        };
        if (me.cases.len < 2) continue;
        const selector_present = me.selector != null;
        var selector_value: ?ConstValue = null;
        if (me.selector) |selector| {
            selector_value = evalConstAt(view, lint_ctx, ctx.file, item, selector, null) catch return error.OutOfMemory;
        }
        var bridge: PatternEvalBridge = .{ .lint_ctx = lint_ctx, .file = ctx.file, .item = item };
        var bridge_active = false;
        defer if (bridge_active) bridge.deinit();
        var pattern_ctx: flow_mod.PatternContext = undefined;
        var pattern_ctx_ptr: ?*const flow_mod.PatternContext = null;
        if (selector_present and selector_value != null) {
            bridge = PatternEvalBridge.init(view, lint_ctx, ctx.file, item, expr.range().start) catch return error.OutOfMemory;
            bridge_active = true;
            pattern_ctx = .{
                .db = lint_ctx.db,
                .file = ctx.file,
                .item = item,
                .rd = lint_ctx.resolve(ctx.file) catch |err| return mapPlatformError(err),
                .tc = lint_ctx.typeCheckItem(ctx.file, item) catch |err| return mapPlatformError(err),
                .evaluator = .{ .ctx = &bridge, .eval = PatternEvalBridge.evalExpr },
            };
            pattern_ctx_ptr = &pattern_ctx;
        }
        const body_ranges = match_solver.collectGuardUnreachableBodies(
            ctx.alloc,
            pattern_ctx_ptr,
            evaluator,
            &me,
            selector_present,
            selector_value,
        ) catch return error.OutOfMemory;
        defer if (body_ranges.len > 0) ctx.alloc.free(body_ranges);
        for (body_ranges) |range| try emitUnreachablePattern(ctx, range);
    }
}

/// 判断语句块是否不包含可执行内容（空块或仅 unit 尾表达式）。
fn blockIsEmpty(block: *const common.BlockExpr) bool {
    if (block.stmts.len != 0) return false;
    const tail = block.tail orelse return true;
    return tail.* == .unit_lit;
}

/// 判断 `if` 链最终是否以显式 `else { ... }` 块结束。
fn elseChainHasFinalBlock(else_branch: ?*const common.HirExpr) bool {
    var cur = else_branch orelse return false;
    while (cur.* == .if_expr) {
        cur = cur.if_expr.else_branch orelse return false;
    }
    return cur.* == .block;
}

/// 判断条件是否为顶层逻辑/空合并短路表达式；此类表达式在分支合并时不再沿用前序 `if` 位置。
fn isComplexBooleanCondition(cond: *const common.HirExpr) bool {
    return switch (cond.*) {
        .binary => |bin| bin.op == .logical_and or bin.op == .logical_or or bin.op == .coalescing,
        else => false,
    };
}

/// 取 `let` 条件的首个模式区间，作为不可达分支的 cjc 位置锚点。
fn firstLetPatternRange(cond: *const common.HirExpr) ?TextRange {
    if (cond.* != .let_destructor) return null;
    const ld = cond.let_destructor;
    if (ld.patterns.len == 0) return null;
    return ld.patterns[0].range();
}

/// 判断 `let` 条件是否仅由不可反驳模式组成。
fn letConditionIrrefutable(cond: *const common.HirExpr) bool {
    if (cond.* != .let_destructor) return false;
    return flow_mod.pattern.isIrrefutableList(cond.let_destructor.patterns);
}

/// 判断 `let` 条件是否包含枚举模式；cjc 对枚举模式的 `if-let` 分支位置单独处理。
fn letConditionHasEnumPattern(cond: *const common.HirExpr) bool {
    if (cond.* != .let_destructor) return false;
    for (cond.let_destructor.patterns) |*pat| {
        if (pat.* == .enum_) return true;
    }
    return false;
}

/// 递归判断表达式是否包含分支、循环、异常或嵌套控制转移节点。
fn exprHasControlLocal(expr: *const common.HirExpr) bool {
    switch (expr.*) {
        .if_expr, .match_expr, .while_expr, .do_while_expr, .for_in_expr, .try_expr, .lambda, .block, .return_expr, .throw_expr, .jump => return true,
        else => {},
    }
    const Walker = struct {
        /// 在子表达式中查找本地流程控制调用。
        fn visit(found: *bool, child: *const common.HirExpr) anyerror!void {
            if (!found.* and exprHasControlLocal(child)) found.* = true;
        }
    };
    var found = false;
    flow_mod.cfg.forEachChildExpr(expr, &found, Walker.visit) catch return true;
    return found;
}

/// 判断被调用函数体是否含流程控制或嵌套控制转移。
fn bodyHasControlLocal(body: *const common.BlockExpr) bool {
    for (body.stmts) |stmt| switch (stmt) {
        .expr => |es| {
            if (es.value.* == .return_expr) {
                if (es.value.return_expr.value) |value| {
                    if (exprHasControlLocal(value)) return true;
                }
            } else if (exprHasControlLocal(es.value)) {
                return true;
            }
        },
        .binding => |binding| {
            if (binding.init) |init| {
                if (exprHasControlLocal(init)) return true;
            }
        },
        .item => return true,
    };
    if (body.tail) |tail| {
        if (tail.* == .return_expr) {
            if (tail.return_expr.value) |value| {
                if (exprHasControlLocal(value)) return true;
            }
        } else if (exprHasControlLocal(tail)) {
            return true;
        }
    }
    return false;
}

/// 解析当前调用表达式的静态目标；无法确定时返回 `null`。
fn resolveCallDefLocal(wc: IfBlockWalkCtx, call: *const common.CallExpr) ?analysis.DefId {
    const rd = wc.lint_ctx.resolve(wc.file) catch return null;
    const tc = wc.lint_ctx.typeCheckItem(wc.file, wc.item) catch return null;
    const key: common.HirKey = .{ .item = wc.item, .hir = call.callee.id() };
    var sym = rd.early_bindings.get(key);
    if (sym == null) sym = tc.late_bindings.get(call.callee.id());
    const resolved = sym orelse return null;
    if (resolved != .def) return null;
    return resolved.def;
}

/// 判断被调用函数是否带有流程控制（此类调用的返回值不参与分支可达性常量判定，与 cjc 函数内分析范围一致）。
fn callHasControlFlow(wc: IfBlockWalkCtx, def: analysis.DefId) bool {
    const entry = wc.lint_ctx.db.getDef(def) catch return false;
    if (entry.kind != .func_ and entry.kind != .method) return false;
    const origin = entry.origin orelse return false;
    var file: common.FileId = undefined;
    var item_id: common.ItemId = undefined;
    var func_ptr: ?*const common.FuncItem = null;
    switch (origin) {
        .top_item => |ti| {
            file = ti.file;
            item_id = ti.item;
            const lf = wc.lint_ctx.db.lower(file) catch return false;
            if (item_id.index() >= lf.lowered_items.len) return false;
            const top = analysis.resolve_package.unwrapMacroItem(lf.lowered_items[item_id.index()].item);
            if (top.* == .func) func_ptr = &top.func;
        },
        .member => |mi| {
            file = mi.file;
            item_id = mi.item;
            const lf = wc.lint_ctx.db.lower(file) catch return false;
            if (item_id.index() >= lf.lowered_items.len) return false;
            const top = analysis.resolve_package.unwrapMacroItem(lf.lowered_items[item_id.index()].item);
            const member = analysis.resolve_package.getContainerMember(top, mi.member_idx) orelse return false;
            const member_item = analysis.resolve_package.unwrapMacroItem(member);
            if (member_item.* == .func) func_ptr = &member_item.func;
        },
        else => return false,
    }
    const func = func_ptr orelse return false;
    const body = func.body orelse return false;
    return bodyHasControlLocal(body);
}

/// 递归检查条件表达式中是否含流程控制函数调用。
fn conditionHasControlCall(wc: IfBlockWalkCtx, expr: *const common.HirExpr) bool {
    if (expr.* == .call) {
        if (resolveCallDefLocal(wc, &expr.call)) |def| {
            if (callHasControlFlow(wc, def)) return true;
        }
    }
    const Walker = struct {
        wc: IfBlockWalkCtx,

        /// 递归检测子表达式是否包含流程控制调用。
        fn visit(self: *@This(), child: *const common.HirExpr) anyerror!void {
            if (conditionHasControlCall(self.wc, child)) return error.ControlCall;
        }
    };
    var walker = Walker{ .wc = wc };
    flow_mod.cfg.forEachChildExpr(expr, &walker, Walker.visit) catch return true;
    return false;
}

/// `if` 分支遍历上下文。
const IfBlockWalkCtx = struct {
    ctx: *RuleContext,
    lint_ctx: *const LintContext,
    view: *const FlowView,
    file: common.FileId,
    item: common.ItemId,
    inactive: []const TextRange = &.{},
};

/// 判断表达式中是否嵌套包含 `let` 模式条件。
fn exprContainsLetDestructor(expr: *const common.HirExpr) bool {
    if (expr.* == .let_destructor) return true;
    const Walker = struct {
        /// 在子表达式中查找嵌套的 `let` 模式条件。
        fn visit(found: *bool, child: *const common.HirExpr) anyerror!void {
            if (!found.* and exprContainsLetDestructor(child)) found.* = true;
        }
    };
    var found = false;
    flow_mod.cfg.forEachChildExpr(expr, &found, Walker.visit) catch return true;
    return found;
}

/// 求值普通 `if` 条件；无法确定或含流程控制函数调用时返回 `null`。
fn evalIfCondition(wc: IfBlockWalkCtx, cond: *const common.HirExpr) LintError!?bool {
    if (cond.* != .let_destructor and exprContainsLetDestructor(cond)) return null;
    if (conditionHasControlCall(wc, cond)) return null;
    const value = evalConstAt(wc.view, wc.lint_ctx, wc.file, wc.item, cond, .bool_) catch return error.OutOfMemory;
    const cv = value orelse return null;
    if (cv != .bool_) return null;
    return cv.bool_;
}

/// 在当前块内顺序遍历语句并更新 cjc 的单次分支位置沿用状态。
fn walkBlockIfs(wc: IfBlockWalkCtx, block: *const common.BlockExpr, pending: *bool) LintError!void {
    for (block.stmts) |stmt| {
        if (rangeInAny(stmt.range(), wc.inactive)) continue;
        switch (stmt) {
            .expr => |es| try walkExprIfs(wc, es.value, pending),
            .binding => |binding| if (binding.init) |init| try walkExprIfs(wc, init, pending),
            .item => {},
        }
    }
    if (block.tail) |tail| {
        if (!rangeInAny(tail.range(), wc.inactive)) try walkExprIfs(wc, tail, pending);
    }
}

/// 遍历表达式中的 `if` 节点；不进入 lambda 体（由独立控制流图处理）。
fn walkExprIfs(wc: IfBlockWalkCtx, expr: *const common.HirExpr, pending: *bool) LintError!void {
    switch (expr.*) {
        .if_expr => try handleIfWalk(wc, expr, pending),
        .lambda => {},
        .block => |*blk| {
            var inner_pending = false;
            try walkBlockIfs(wc, blk, &inner_pending);
        },
        .match_expr => |me| {
            if (me.selector) |sel| {
                var sel_pending = false;
                try walkExprIfs(wc, sel, &sel_pending);
            }
            for (me.cases) |mc| switch (mc) {
                .pattern => |pc| {
                    if (pc.guard) |guard| {
                        var guard_pending = false;
                        try walkExprIfs(wc, guard, &guard_pending);
                    }
                    var body_pending = false;
                    try walkBlockIfs(wc, pc.body, &body_pending);
                },
                .expr => |ec| {
                    var val_pending = false;
                    try walkExprIfs(wc, ec.value, &val_pending);
                    var body_pending = false;
                    try walkBlockIfs(wc, ec.body, &body_pending);
                },
            };
        },
        .while_expr => |we| {
            var cond_pending = false;
            try walkExprIfs(wc, we.condition, &cond_pending);
            var body_pending = false;
            try walkBlockIfs(wc, we.body, &body_pending);
        },
        .do_while_expr => |dw| {
            var body_pending = false;
            try walkBlockIfs(wc, dw.body, &body_pending);
            var cond_pending = false;
            try walkExprIfs(wc, dw.condition, &cond_pending);
        },
        .for_in_expr => |fi| {
            var iter_pending = false;
            try walkExprIfs(wc, fi.iterable, &iter_pending);
            if (fi.guard) |guard| {
                var guard_pending = false;
                try walkExprIfs(wc, guard, &guard_pending);
            }
            var body_pending = false;
            try walkBlockIfs(wc, fi.body, &body_pending);
        },
        .try_expr => |te| {
            for (te.resources) |res| if (res.init) |init| {
                var res_pending = false;
                try walkExprIfs(wc, init, &res_pending);
            };
            var body_pending = false;
            try walkBlockIfs(wc, te.body, &body_pending);
            for (te.clauses) |cl| switch (cl) {
                .catch_ => |cc| {
                    var catch_pending = false;
                    try walkBlockIfs(wc, cc.body, &catch_pending);
                },
                .handle => |hc| {
                    var handle_pending = false;
                    try walkBlockIfs(wc, hc.body, &handle_pending);
                },
            };
            if (te.finally) |fin| {
                var fin_pending = false;
                try walkBlockIfs(wc, fin, &fin_pending);
            }
        },
        else => {
            const ChildCtx = struct {
                wc: IfBlockWalkCtx,
                pending: *bool,

                /// 递归遍历嵌套表达式中的 `if` 分支。
                fn visit(self: *@This(), child: *const common.HirExpr) anyerror!void {
                    try walkExprIfs(self.wc, child, self.pending);
                }
            };
            var child_ctx = ChildCtx{ .wc = wc, .pending = pending };
            flow_mod.cfg.forEachChildExpr(expr, &child_ctx, ChildCtx.visit) catch |err| return mapPlatformError(err);
        },
    }
}

/// 遍历声明项内字段/全局绑定初始化器中的 `if` 表达式。
fn walkItemIfs(wc: IfBlockWalkCtx, item: *const common.HirItem) LintError!void {
    if (rangeInAny(item.range(), wc.inactive)) return;
    switch (item.*) {
        .binding => |binding| if (binding.init) |init| {
            var pending = false;
            try walkExprIfs(wc, init, &pending);
        },
        .class => |*c| for (c.members) |*member| try walkItemIfs(wc, member),
        .struct_ => |*s| for (s.members) |*member| try walkItemIfs(wc, member),
        .interface => |*itf| for (itf.members) |*member| try walkItemIfs(wc, member),
        .enum_ => |*en| for (en.members) |*member| try walkItemIfs(wc, member),
        .extend_ => |*ext| for (ext.members) |*member| try walkItemIfs(wc, member),
        .foreign => |*fo| for (fo.members) |*member| try walkItemIfs(wc, member),
        .macro_expand => |*me| if (me.wrapped) |wrapped| try walkItemIfs(wc, wrapped),
        else => {},
    }
}

/// 处理单个 `if` 表达式的不可达分支定位与递归。
fn handleIfWalk(wc: IfBlockWalkCtx, expr: *const common.HirExpr, pending: *bool) LintError!void {
    const ctx = wc.ctx;
    if (!blockReachable(wc.view, expr.range().start)) return;
    const ie = expr.if_expr;
    const cond = ie.condition;
    const is_let = cond.* == .let_destructor;
    const then_range = ie.then_branch.range;
    const then_braced = isBracedBlock(ctx.source_text, then_range);
    const then_empty = blockIsEmpty(ie.then_branch);
    const irrefutable = is_let and letConditionIrrefutable(cond);
    const pattern_range = firstLetPatternRange(cond);
    const cond_value = evalIfCondition(wc, cond) catch |err| return err;

    if (pending.*) {
        if (isComplexBooleanCondition(cond)) {
            pending.* = false;
        } else {
            if (is_let) {
                if (!irrefutable) {
                    if (pattern_range) |range| try emitUnreachableBlock(ctx, "if", range);
                }
                if (ie.else_branch) |eb| switch (eb.*) {
                    .block => |*blk| {
                        if (!irrefutable) try emitUnreachableBlock(ctx, "if", blk.range);
                    },
                    .if_expr => |*nested| {
                        const ncond = nested.condition;
                        if (ncond.* == .let_destructor) {
                            const np_range = firstLetPatternRange(ncond);
                            if (!letConditionIrrefutable(ncond)) {
                                if (np_range) |range| try emitUnreachableBlock(ctx, "if", range);
                            }
                        } else {
                            const nval = try evalIfCondition(wc, ncond);
                            if (nval == false) {
                                try emitUnreachableBlock(ctx, "if", eb.range());
                                if (isBracedBlock(ctx.source_text, nested.then_branch.range)) {
                                    try emitUnreachableBlock(ctx, "if", nested.then_branch.range);
                                }
                                if (nested.else_branch) |neb| {
                                    if (neb.* == .block and isBracedBlock(ctx.source_text, neb.range())) {
                                        try emitUnreachableBlock(ctx, "if", neb.range());
                                    }
                                }
                            } else {
                                const nthen = nested.then_branch.range;
                                if (isBracedBlock(ctx.source_text, nthen)) try emitUnreachableBlock(ctx, "if", nthen);
                            }
                        }
                    },
                    else => {},
                };
                pending.* = then_empty;
            } else {
                if (then_braced) try emitUnreachableBlock(ctx, "if", then_range);
                if (ie.else_branch) |eb| switch (eb.*) {
                    .block => |*blk| {
                        if (isBracedBlock(ctx.source_text, blk.range)) try emitUnreachableBlock(ctx, "if", blk.range);
                    },
                    .if_expr => |*nested| {
                        const ncond = nested.condition;
                        if (ncond.* == .let_destructor) {
                            if (!letConditionIrrefutable(ncond)) {
                                if (firstLetPatternRange(ncond)) |range| try emitUnreachableBlock(ctx, "if", range);
                            }
                        } else {
                            const nval = try evalIfCondition(wc, ncond);
                            if (nval == false) {
                                try emitUnreachableBlock(ctx, "if", eb.range());
                                if (isBracedBlock(ctx.source_text, nested.then_branch.range)) {
                                    try emitUnreachableBlock(ctx, "if", nested.then_branch.range);
                                }
                                if (nested.else_branch) |neb| {
                                    if (neb.* == .block and isBracedBlock(ctx.source_text, neb.range())) {
                                        try emitUnreachableBlock(ctx, "if", neb.range());
                                    }
                                }
                            }
                        }
                    },
                    else => {},
                };
                const else_empty_block = if (ie.else_branch) |eb| (eb.* == .block and blockIsEmpty(&eb.block)) else false;
                const true_no_braced_else = cond_value == true and then_braced and !then_empty and
                    (ie.else_branch == null or (ie.else_branch.?.* == .if_expr and !elseChainHasFinalBlock(ie.else_branch)));
                pending.* = then_empty or else_empty_block or true_no_braced_else;
            }
            return;
        }
    }

    const walkThen = struct {
        /// 遍历 `if` 的 then 分支块。
        fn run(self_wc: IfBlockWalkCtx, blk: *const common.BlockExpr) LintError!void {
            var p = false;
            try walkBlockIfs(self_wc, blk, &p);
        }
    };
    const walkElseExpr = struct {
        /// 遍历 `if` 的 else 分支表达式。
        fn run(self_wc: IfBlockWalkCtx, eb: *const common.HirExpr) LintError!void {
            var p = false;
            try walkExprIfs(self_wc, eb, &p);
        }
    };

    if (is_let) {
        if (cond_value) |v| {
            if (!v) {
                const zero_arg_enum_pattern = blk: {
                    if (cond.let_destructor.patterns.len != 1) break :blk false;
                    const pat = cond.let_destructor.patterns[0];
                    break :blk pat == .enum_ and pat.enum_.args.len == 0;
                };
                if (!zero_arg_enum_pattern) {
                    if (pattern_range) |range| try emitUnreachableBlock(ctx, "if", range);
                }
                pending.* = false;
                if (ie.else_branch) |eb| try walkElseExpr.run(wc, eb);
                return;
            }
            if (ie.else_branch) |eb| switch (eb.*) {
                .block => {
                    pending.* = false;
                },
                .if_expr => |*nested| {
                    const ncond = nested.condition;
                    if (!irrefutable) {
                        if (ncond.* == .let_destructor) {
                            if (firstLetPatternRange(ncond)) |range| try emitUnreachableBlock(ctx, "if", range);
                            if (!elseChainHasFinalBlock(ie.else_branch)) {
                                if (pattern_range) |range| try emitUnreachableBlock(ctx, "if", range);
                            }
                        } else if (isBracedBlock(ctx.source_text, nested.then_branch.range)) {
                            try emitUnreachableBlock(ctx, "if", eb.range());
                        }
                    }
                    pending.* = !irrefutable and then_braced and !then_empty and
                        !elseChainHasFinalBlock(ie.else_branch);
                },
                else => {
                    pending.* = false;
                },
            } else {
                pending.* = !irrefutable and then_braced and !then_empty;
            }
            try walkThen.run(wc, ie.then_branch);
            return;
        }
        var then_pending = false;
        try walkBlockIfs(wc, ie.then_branch, &then_pending);
        if (ie.else_branch) |eb| try walkElseExpr.run(wc, eb);
        pending.* = false;
        return;
    }

    if (cond_value == false) {
        if (then_braced) try emitUnreachableBlock(ctx, "if", then_range);
        if (ie.else_branch) |eb| try walkElseExpr.run(wc, eb);
        pending.* = false;
        return;
    }
    if (cond_value == true) {
        try walkThen.run(wc, ie.then_branch);
        if (ie.else_branch) |eb| switch (eb.*) {
            .block => |*blk| {
                if (isBracedBlock(ctx.source_text, blk.range)) try emitUnreachableBlock(ctx, "if", blk.range);
                pending.* = false;
            },
            .if_expr => |*nested| {
                const ncond = nested.condition;
                const nested_let = ncond.* == .let_destructor;
                const nval = if (nested_let) null else try evalIfCondition(wc, ncond);
                if (nested_let) {
                    if (!letConditionIrrefutable(ncond)) {
                        if (firstLetPatternRange(ncond)) |range| try emitUnreachableBlock(ctx, "if", range);
                    }
                } else {
                    try emitUnreachableBlock(ctx, "if", eb.range());
                    if (nval == false) {
                        if (isBracedBlock(ctx.source_text, nested.then_branch.range)) {
                            try emitUnreachableBlock(ctx, "if", nested.then_branch.range);
                        }
                        if (nested.else_branch) |neb| {
                            if (neb.* == .block and isBracedBlock(ctx.source_text, neb.range())) {
                                try emitUnreachableBlock(ctx, "if", neb.range());
                            }
                        }
                    }
                }
                pending.* = then_braced and !then_empty and nval == false and !elseChainHasFinalBlock(ie.else_branch);
            },
            else => {
                pending.* = false;
            },
        } else {
            pending.* = then_braced and !then_empty;
        }
        return;
    }

    var then_pending = false;
    try walkBlockIfs(wc, ie.then_branch, &then_pending);
    if (ie.else_branch) |eb| try walkElseExpr.run(wc, eb);
    pending.* = false;
}

/// flow 阶段回调：检测常量条件使 `if`、`while`、`for_in` 或模式守卫分支不可达。
pub fn onFlowUnreachableBlockInExpression(ctx: *RuleContext, _: *anyopaque, view: *const FlowView) LintError!void {
    const lint_ctx = ctx.lint_ctx orelse return;
    const active = (try activeItem(ctx, lint_ctx)) orelse return;
    defer active.deinit(ctx.alloc);
    const cfg = view.cfg orelse return;
    const domain = view.const_domain orelse return;
    const item = ctx.item orelse return;
    const wc: IfBlockWalkCtx = .{
        .ctx = ctx,
        .lint_ctx = lint_ctx,
        .view = view,
        .file = ctx.file,
        .item = item,
        .inactive = active.inactive,
    };
    for (cfg.graphs) |graph| {
        var pending = false;
        try walkBlockIfs(wc, graph.body, &pending);
    }
    try walkItemIfs(wc, active.li.item);
    for (cfg.branches, 0..) |branch, idx| {
        const decision = domain.branchDecision(@intCast(idx)) orelse continue;
        if (!decision.known) continue;
        switch (branch.kind) {
            .if_branch => {},
            .while_loop => {
                const result = decision.bool_result orelse continue;
                if (!result) {
                    if (branch.then_range) |range| {
                        if (isBracedBlock(ctx.source_text, range)) try emitUnreachableBlock(ctx, branch.keyword, range);
                    }
                }
            },
            .for_in_loop => {
                if (branch.guard) |guard| {
                    const guard_value = evalConstAt(view, lint_ctx, ctx.file, item, guard, .bool_) catch return error.OutOfMemory;
                    if (guard_value) |gv| {
                        if (gv == .bool_ and !gv.bool_) {
                            if (branch.then_range) |range| {
                                if (isBracedBlock(ctx.source_text, range)) try emitUnreachableBlock(ctx, branch.keyword, range);
                            }
                        }
                    }
                }
                const result = decision.bool_result orelse continue;
                if (!result) {
                    if (branch.then_range) |range| {
                        if (isBracedBlock(ctx.source_text, range)) try emitUnreachableBlock(ctx, branch.keyword, range);
                    }
                }
            },
            else => {},
        }
    }
    try checkMatchGuardUnreachable(ctx, lint_ctx, view, active.li, active.inactive);
}

/// 跳过字符串或字符字面量并返回结束引号之后的位置。
fn skipQuoted(source: []const u8, start: usize) usize {
    const quote = source[start];
    var i = start + 1;
    while (i < source.len) : (i += 1) {
        if (source[i] == '\\') {
            i += 1;
            continue;
        }
        if (source[i] == quote) return i + 1;
    }
    return source.len;
}

/// 把表达式区间向外扩展到紧邻它的成对圆括号，用于 cjc 带括号操作数的告警区间。
fn rangeIncludingParens(source: []const u8, base: TextRange) TextRange {
    var start: usize = base.start;
    var end: usize = base.end;
    while (start > 0 and end <= source.len) {
        var p = start;
        while (p > 0 and std.ascii.isWhitespace(source[p - 1])) p -= 1;
        if (p == 0 or source[p - 1] != '(') break;
        const open = p - 1;
        var depth: i32 = 0;
        var close: ?usize = null;
        var i = open;
        while (i < source.len) {
            const ch = source[i];
            if (ch == '"' or ch == '\'') {
                i = skipQuoted(source, i);
                continue;
            }
            if (ch == '(') {
                depth += 1;
            } else if (ch == ')') {
                depth -= 1;
                if (depth == 0) {
                    close = i;
                    break;
                }
            }
            i += 1;
        }
        const close_pos = close orelse break;
        if (close_pos < end) break;
        var only_space = true;
        for (source[end..close_pos]) |ch| {
            if (!std.ascii.isWhitespace(ch)) {
                only_space = false;
                break;
            }
        }
        if (!only_space) break;
        start = open;
        end = close_pos + 1;
    }
    if (start > std.math.maxInt(u32) or end > std.math.maxInt(u32)) return base;
    return .{ .start = @intCast(start), .end = @intCast(end) };
}

/// 待发射的不可达表达式候选，按外层优先去重。
const UnreachableExpressionCandidate = struct {
    range: TextRange,
    branch_expr_range: TextRange,
    related_range: TextRange,
};

/// 候选按起点升序、同起点按区间长度降序排列，保证外层先于内层。
fn unreachableExprCandidateLessThan(_: void, a: UnreachableExpressionCandidate, b: UnreachableExpressionCandidate) bool {
    if (a.range.start != b.range.start) return a.range.start < b.range.start;
    if (a.range.end != b.range.end) return a.range.end > b.range.end;
    return a.branch_expr_range.start < b.branch_expr_range.start;
}

/// flow 阶段回调：检测由短路、空合并与可选链左操作数常量导致的不可达右操作数。
pub fn onFlowUnreachableExpression(ctx: *RuleContext, _: *anyopaque, view: *const FlowView) LintError!void {
    const lint_ctx = ctx.lint_ctx orelse return;
    const active = (try activeItem(ctx, lint_ctx)) orelse return;
    defer active.deinit(ctx.alloc);
    const cfg = view.cfg orelse return;
    const domain = view.const_domain orelse return;
    const hint = "any code following this expression is unreachable";

    var candidates: std.ArrayListUnmanaged(UnreachableExpressionCandidate) = .empty;
    defer candidates.deinit(ctx.alloc);
    for (cfg.branches, 0..) |branch, idx| {
        const decision = domain.branchDecision(@intCast(idx)) orelse continue;
        if (!decision.known) continue;
        if (branch.block) |block_id| {
            if (!domain.isBlockReachable(block_id)) continue;
        }
        if (branch.kind == .coalescing) {
            const cond_value = decision.condition_value orelse continue;
            const base_range: TextRange = if (valueIsOptionNone(lint_ctx, cond_value))
                branch.expr.range()
            else if (valueIsOptionSome(lint_ctx, cond_value)) blk: {
                if (branch.then_range) |rhs| break :blk rhs;
                continue;
            } else continue;
            const related_range = if (branch.condition) |cond| cond.range() else branch.expr.range();
            candidates.append(ctx.alloc, .{
                .range = rangeIncludingParens(ctx.source_text, base_range),
                .branch_expr_range = branch.expr.range(),
                .related_range = related_range,
            }) catch return error.OutOfMemory;
            continue;
        }
        if (decision.then_reachable) continue;
        switch (branch.kind) {
            .logical_and, .logical_or => {},
            else => continue,
        }
        const rhs = branch.then_range orelse continue;
        const related_range = if (branch.condition) |cond| cond.range() else branch.expr.range();
        candidates.append(ctx.alloc, .{
            .range = rangeIncludingParens(ctx.source_text, rhs),
            .branch_expr_range = branch.expr.range(),
            .related_range = related_range,
        }) catch return error.OutOfMemory;
    }
    std.mem.sort(UnreachableExpressionCandidate, candidates.items, {}, unreachableExprCandidateLessThan);
    var covered: std.ArrayListUnmanaged(TextRange) = .empty;
    defer covered.deinit(ctx.alloc);
    for (candidates.items) |candidate| {
        var suppressed = false;
        for (covered.items) |range| {
            if (rangeContains(range, candidate.branch_expr_range) or rangeContains(range, candidate.range)) {
                suppressed = true;
                break;
            }
        }
        if (suppressed) continue;
        covered.append(ctx.alloc, candidate.range) catch return error.OutOfMemory;
        const related = [_]common.RelatedInfo{.{
            .file = ctx.file,
            .range = candidate.related_range,
            .message = hint,
        }};
        try ctx.emit(.{
            .rule_id = unreachable_expression_rule_id,
            .file = ctx.file,
            .range = candidate.range,
            .message = "unreachable expression",
            .related = &related,
        });
    }

    const item = ctx.item orelse return;
    const ChainInfo = struct {
        operand: *const common.HirExpr,
        rest_start: u32,
        range: TextRange,
    };
    for (active.li.exprs) |expr| {
        if (rangeInAny(expr.range(), active.inactive)) continue;
        const operand_and_rest: ?ChainInfo = switch (expr.*) {
            .field => |f| blk: {
                if (f.base.* != .optional) break :blk null;
                break :blk .{ .operand = f.base.optional.operand, .rest_start = f.base.range().end, .range = f.range };
            },
            .call => |c| blk: {
                if (c.callee.* != .optional) break :blk null;
                break :blk .{ .operand = c.callee.optional.operand, .rest_start = c.callee.range().end, .range = c.range };
            },
            .index => |ix| blk: {
                if (ix.base.* != .optional) break :blk null;
                break :blk .{ .operand = ix.base.optional.operand, .rest_start = ix.base.range().end, .range = ix.range };
            },
            else => null,
        };
        const info = operand_and_rest orelse continue;
        if (info.rest_start >= info.range.end) continue;
        if (!blockReachable(view, info.range.start)) continue;
        const value = evalConstAt(view, lint_ctx, ctx.file, item, info.operand, null) catch return error.OutOfMemory;
        const resolved = value orelse continue;
        if (!valueIsOptionNone(lint_ctx, resolved)) continue;
        const related = [_]common.RelatedInfo{.{
            .file = ctx.file,
            .range = info.operand.range(),
            .message = hint,
        }};
        try ctx.emit(.{
            .rule_id = unreachable_expression_rule_id,
            .file = ctx.file,
            .range = .{ .start = info.rest_start, .end = info.range.end },
            .message = "unreachable expression",
            .related = &related,
        });
    }
}

/// 取不可达 `return` 语句在 cjc 中的提示锚点：复合返回表达式取表达式起点，简单值取 `return` 起点。
fn returnValueAnchor(expr: *const common.HirExpr) ?TextRange {
    if (expr.* != .return_expr) return null;
    const value = expr.return_expr.value orelse return null;
    return switch (value.*) {
        .binary, .if_expr, .match_expr, .block, .try_expr, .tuple_lit, .array_lit, .varray, .is_expr => value.range(),
        .unary => |u| if (u.operand.* != .int_lit and u.operand.* != .float_lit) value.range() else null,
        else => null,
    };
}

/// 取语句的首个可定位表达式区间：绑定取声明区间，表达式语句取表达式区间。
fn statementReportRange(stmt: common.HirStmt) ?TextRange {
    return switch (stmt) {
        .expr => |es| returnValueAnchor(es.value) orelse es.value.range(),
        .binding => |*binding| binding.range,
        .item => |*item| item.range(),
    };
}

/// 截取表达式树中满足条件的首个控制转移区间；不含 lambda 体。
fn findControlTransfer(expr: *const common.HirExpr, include_throw: bool) ?TextRange {
    switch (expr.*) {
        .jump => |j| return j.range,
        .return_expr => |r| return r.range,
        .throw_expr => |t| if (include_throw) return t.range,
        .lambda => return null,
        else => {},
    }
    const Ctx = struct {
        found: ?TextRange = null,
        include_throw: bool,

        /// 在子表达式树中查找首个控制转移区间。
        fn visit(self: *@This(), child: *const common.HirExpr) anyerror!void {
            if (self.found != null) return;
            self.found = findControlTransfer(child, self.include_throw);
        }
    };
    var ctx = Ctx{ .include_throw = include_throw };
    flow_mod.cfg.forEachChildExpr(expr, &ctx, Ctx.visit) catch {};
    return ctx.found;
}

/// 判断表达式树是否含控制转移节点；不进入 lambda 体。
fn exprContainsControlTransfer(expr: *const common.HirExpr, include_throw: bool) bool {
    return findControlTransfer(expr, include_throw) != null;
}

/// 在可达 CFG 中对不可达尾部区域与表达式内控制转移之后的子表达式发射提示诊断。
/// 表达式求值顺序扫描结果。
const ExprOrderOutcome = union(enum) {
    clean,
    hint: HintFinding,
    diverged: TextRange,
};

/// 表达式求值顺序中发现的不可达位置与触发它的控制转移区间。
const HintFinding = struct {
    range: TextRange,
    transfer: TextRange,
};

/// 扫描表达式内部求值顺序，返回首个不可达后续子表达式或控制转移。
fn scanExprOrder(expr: *const common.HirExpr) ExprOrderOutcome {
    switch (expr.*) {
        .lambda, .int_lit, .float_lit, .rune_lit, .string_lit, .bool_lit, .unit_lit, .wildcard, .path => return .clean,
        .jump => return .{ .diverged = expr.range() },
        .return_expr => |ret| {
            if (ret.value) |value| {
                if (value.* == .jump) return .clean;
                const out = scanExprOrder(value);
                switch (out) {
                    .hint => |h| return .{ .hint = h },
                    .diverged => |t| return .{ .diverged = t },
                    .clean => {},
                }
            }
            return .{ .diverged = expr.range() };
        },
        .throw_expr => |th| {
            const out = scanExprOrder(th.value);
            switch (out) {
                .hint => |h| return .{ .hint = h },
                .diverged => |t| return .{ .diverged = t },
                .clean => {},
            }
            return .{ .diverged = expr.range() };
        },
        .type_conv => |tc| {
            const out = scanExprOrder(tc.value);
            return switch (out) {
                .hint => |h| .{ .hint = h },
                .diverged => |t| .{ .diverged = t },
                .clean => .clean,
            };
        },
        .unary => |u| {
            const out = scanExprOrder(u.operand);
            return switch (out) {
                .hint => |h| .{ .hint = h },
                .diverged => |t| .{ .diverged = t },
                .clean => .clean,
            };
        },
        .is_expr => |ie| {
            const out = scanExprOrder(ie.operand);
            return switch (out) {
                .hint => |h| .{ .hint = h },
                .diverged => |t| .{ .diverged = t },
                .clean => .clean,
            };
        },
        .as_expr => |ae| {
            const out = scanExprOrder(ae.operand);
            return switch (out) {
                .hint => |h| .{ .hint = h },
                .diverged => |t| .{ .diverged = t },
                .clean => .clean,
            };
        },
        .optional => |op| {
            const out = scanExprOrder(op.operand);
            return switch (out) {
                .hint => |h| .{ .hint = h },
                .diverged => |t| .{ .diverged = t },
                .clean => .clean,
            };
        },
        .inc_dec => |id_e| {
            const out = scanExprOrder(id_e.operand);
            return switch (out) {
                .hint => |h| .{ .hint = h },
                .diverged => |t| .{ .diverged = t },
                .clean => .clean,
            };
        },
        .field => |f| {
            const out = scanExprOrder(f.base);
            return switch (out) {
                .hint => |h| .{ .hint = h },
                .diverged => |t| .{ .diverged = t },
                .clean => .clean,
            };
        },
        .let_destructor => |ld| {
            const out = scanExprOrder(ld.value);
            return switch (out) {
                .hint => |h| .{ .hint = h },
                .diverged => |t| .{ .diverged = t },
                .clean => .clean,
            };
        },
        .binary => |bin| {
            const lhs_out = scanExprOrder(bin.lhs);
            switch (lhs_out) {
                .hint => |h| return .{ .hint = h },
                .diverged => |t| return .{ .hint = .{ .range = bin.rhs.range(), .transfer = t } },
                .clean => {},
            }
            const rhs_out = scanExprOrder(bin.rhs);
            return switch (rhs_out) {
                .hint => |h| .{ .hint = h },
                .diverged => |t| .{ .diverged = t },
                .clean => .clean,
            };
        },
        .assign => |asg| {
            const first = if (asg.op == .logical_and_assign or asg.op == .logical_or_assign) asg.lhs else asg.rhs;
            const second = if (asg.op == .logical_and_assign or asg.op == .logical_or_assign) asg.rhs else asg.lhs;
            const first_out = scanExprOrder(first);
            switch (first_out) {
                .hint => |h| return .{ .hint = h },
                .diverged => |t| return .{ .hint = .{ .range = second.range(), .transfer = t } },
                .clean => {},
            }
            const second_out = scanExprOrder(second);
            return switch (second_out) {
                .hint => |h| .{ .hint = h },
                .diverged => |t| .{ .diverged = t },
                .clean => .clean,
            };
        },
        .index => |ix| {
            const base_out = scanExprOrder(ix.base);
            switch (base_out) {
                .hint => |h| return .{ .hint = h },
                .diverged => |t| {
                    if (ix.indices.len > 0) return .{ .hint = .{ .range = ix.indices[0].range(), .transfer = t } };
                    return .{ .diverged = t };
                },
                .clean => {},
            }
            for (ix.indices, 0..) |*id_expr, i| {
                const out = scanExprOrder(id_expr);
                switch (out) {
                    .hint => |h| return .{ .hint = h },
                    .diverged => |t| {
                        if (i + 1 < ix.indices.len) return .{ .hint = .{ .range = ix.indices[i + 1].range(), .transfer = t } };
                        return .{ .diverged = t };
                    },
                    .clean => {},
                }
            }
            return .clean;
        },
        .call => |c| {
            const callee_out = scanExprOrder(c.callee);
            switch (callee_out) {
                .hint => |h| return .{ .hint = h },
                .diverged => |t| return .{ .diverged = t },
                .clean => {},
            }
            for (c.args, 0..) |arg, i| {
                const out = scanExprOrder(arg.value);
                switch (out) {
                    .hint => |h| return .{ .hint = h },
                    .diverged => |t| {
                        if (i + 1 < c.args.len) return .{ .hint = .{ .range = c.args[i + 1].value.range(), .transfer = t } };
                        if (c.trailing_lambda) |tl| return .{ .hint = .{ .range = tl.range(), .transfer = t } };
                        return .{ .diverged = t };
                    },
                    .clean => {},
                }
            }
            return .clean;
        },
        .varray => |va| {
            for (va.args, 0..) |arg, i| {
                const out = scanExprOrder(arg.value);
                switch (out) {
                    .hint => |h| return .{ .hint = h },
                    .diverged => |t| {
                        if (i + 1 < va.args.len) return .{ .hint = .{ .range = va.args[i + 1].value.range(), .transfer = t } };
                        if (va.trailing_lambda) |tl| return .{ .hint = .{ .range = tl.range(), .transfer = t } };
                        return .{ .diverged = t };
                    },
                    .clean => {},
                }
            }
            return .clean;
        },
        .tuple_lit => |tl| {
            for (tl.elements, 0..) |*el, i| {
                const out = scanExprOrder(el);
                switch (out) {
                    .hint => |h| return .{ .hint = h },
                    .diverged => |t| {
                        if (i + 1 < tl.elements.len) return .{ .hint = .{ .range = tl.elements[i + 1].range(), .transfer = t } };
                        return .{ .diverged = t };
                    },
                    .clean => {},
                }
            }
            return .clean;
        },
        .array_lit => |al| {
            for (al.elements, 0..) |el, i| {
                const out = scanExprOrder(el.value);
                switch (out) {
                    .hint => |h| return .{ .hint = h },
                    .diverged => |t| {
                        if (i + 1 < al.elements.len) return .{ .hint = .{ .range = al.elements[i + 1].range, .transfer = t } };
                        return .{ .diverged = t };
                    },
                    .clean => {},
                }
            }
            return .clean;
        },
        .range_expr => |r| {
            var prev_diverged: ?TextRange = null;
            const parts = [_]?*const common.HirExpr{ r.start, r.end, r.step };
            for (parts) |part| {
                const e = part orelse continue;
                if (prev_diverged) |t| return .{ .hint = .{ .range = e.range(), .transfer = t } };
                const out = scanExprOrder(e);
                switch (out) {
                    .hint => |h| return .{ .hint = h },
                    .diverged => |t| prev_diverged = t,
                    .clean => {},
                }
            }
            if (prev_diverged) |t| return .{ .diverged = t };
            return .clean;
        },
        else => {},
    }
    if (findControlTransfer(expr, true)) |t| return .{ .diverged = t };
    return .clean;
}

/// 判断表达式本身是否属于 `unreachable '<kind>'` 子表达式规则负责报告的形态。
fn callIsConstructor(lint_ctx: *const LintContext, file: common.FileId, item: common.ItemId, call: *const common.CallExpr) bool {
    if (call.callee.* != .path) return false;
    if (call.callee.path.segments.len != 1) return false;
    const rd = lint_ctx.resolve(file) catch return false;
    const tc = lint_ctx.typeCheckItem(file, item) catch return false;
    const key: common.HirKey = .{ .item = item, .hir = call.callee.id() };
    var sym = rd.early_bindings.get(key);
    if (sym == null) sym = tc.late_bindings.get(call.callee.id());
    const resolved = sym orelse return false;
    if (resolved != .def) return false;
    const entry = lint_ctx.db.getDef(resolved.def) catch return false;
    return switch (entry.kind) {
        .constructor, .primary_ctor, .class_, .struct_ => true,
        else => false,
    };
}

/// 判断当前根表达式在默认上下文中是否由子表达式规则处理（因此不回退表达式提示）。
fn isSubexprHandledRoot(w: *const HintWalker, expr: *const common.HirExpr, inside_try: bool) bool {
    return switch (expr.*) {
        .call => |*c| !inside_try and !callIsConstructor(w.lint_ctx, w.file, w.item, c),
        .binary => |bin| bin.op != .logical_and and bin.op != .logical_or and bin.op != .coalescing,
        .unary => true,
        .assign => true,
        else => false,
    };
}

/// 表达式内部求值顺序提示遍历状态。
const HintWalker = struct {
    ctx: *RuleContext,
    lint_ctx: *const LintContext,
    view: *const FlowView,
    file: common.FileId,
    item: common.ItemId,
    hint_text: []const u8,
    inactive: []const TextRange = &.{},
    emitted: std.ArrayListUnmanaged(TextRange) = .empty,
    emitted_count: usize = 0,
    skip_reach_check: bool = false,

    /// 发射表达式内部不可达提示并记录已覆盖区间以去重。
    fn emitFinding(self: *HintWalker, range: TextRange, transfer: TextRange) LintError!void {
        if (range.start >= range.end) return;
        for (self.emitted.items) |existing| {
            if (existing.start == range.start and existing.end == range.end) return;
        }
        self.emitted.append(self.ctx.alloc, range) catch return error.OutOfMemory;
        const related = [_]common.RelatedInfo{.{
            .file = self.file,
            .range = transfer,
            .message = self.hint_text,
        }};
        try self.ctx.emit(.{
            .rule_id = unreachable_expression_hint_rule_id,
            .file = self.file,
            .range = range,
            .message = "unreachable expression",
            .related = &related,
        });
        self.emitted_count += 1;
    }
};

/// 对于节点为控制结构或带块的表达式，递归进入子表达式与语句块；其余按求值顺序扫描。
/// 遍历条件/迭代器表达式；整体求值发散时回退到外层控制表达式起点。
fn walkConditionHints(w: *HintWalker, enclosing_range: TextRange, cond: *const common.HirExpr, inside_try: bool) LintError!void {
    if (!w.skip_reach_check and !blockReachable(w.view, cond.range().start)) return;
    switch (scanExprOrder(cond)) {
        .hint => |h| try w.emitFinding(h.range, h.transfer),
        .diverged => |t| try w.emitFinding(enclosing_range, t),
        .clean => {
            if (isBlockBearingExpr(cond)) try walkExprHints(w, cond, inside_try);
        },
    }
}

/// 遍历含块控制结构及简单表达式内部的不可达提示。
fn walkExprHints(w: *HintWalker, expr: *const common.HirExpr, inside_try: bool) LintError!void {
    if (!w.skip_reach_check and !blockReachable(w.view, expr.range().start)) return;
    switch (expr.*) {
        .lambda => return,
        .block => |*blk| return walkBlockHints(w, blk, inside_try),
        .if_expr => |ie| {
            try walkConditionHints(w, expr.range(), ie.condition, inside_try);
            try walkBlockHints(w, ie.then_branch, inside_try);
            if (ie.else_branch) |eb| try walkExprHints(w, eb, inside_try);
            return;
        },
        .match_expr => |me| {
            if (me.selector) |sel| try walkConditionHints(w, expr.range(), sel, inside_try);
            for (me.cases) |mc| switch (mc) {
                .pattern => |pc| {
                    if (pc.guard) |guard| try walkExprHints(w, guard, inside_try);
                    try walkBlockHints(w, pc.body, inside_try);
                },
                .expr => |ec| {
                    try walkExprHints(w, ec.value, inside_try);
                    try walkBlockHints(w, ec.body, inside_try);
                },
            };
            return;
        },
        .while_expr => |we| {
            try walkConditionHints(w, expr.range(), we.condition, inside_try);
            try walkBlockHints(w, we.body, inside_try);
            return;
        },
        .do_while_expr => |dw| {
            try walkBlockHints(w, dw.body, inside_try);
            try walkConditionHints(w, expr.range(), dw.condition, inside_try);
            return;
        },
        .for_in_expr => |fi| {
            try walkConditionHints(w, expr.range(), fi.iterable, inside_try);
            if (fi.guard) |guard| try walkConditionHints(w, expr.range(), guard, inside_try);
            try walkBlockHints(w, fi.body, inside_try);
            return;
        },
        .try_expr => |te| {
            for (te.resources) |res| if (res.init) |init| try walkExprHints(w, init, inside_try);
            try walkBlockHints(w, te.body, true);
            for (te.clauses) |cl| switch (cl) {
                .catch_ => |cc| try walkBlockHints(w, cc.body, inside_try),
                .handle => |hc| try walkBlockHints(w, hc.body, inside_try),
            };
            if (te.finally) |fin| try walkBlockHints(w, fin, inside_try);
            return;
        },
        .synchronized => |sy| {
            try walkExprHints(w, sy.mutex, inside_try);
            try walkBlockHints(w, sy.body, inside_try);
            return;
        },
        .unsafe => |us| return walkBlockHints(w, us.body, inside_try),
        .str_interp => |si| {
            for (si.parts) |part| switch (part) {
                .text => {},
                .interpolation => |ip| try walkBlockHints(w, ip.body, inside_try),
            };
            return;
        },
        else => {},
    }
    try handleSimpleExprHint(w, expr, .statement, expr.range(), inside_try);
}

/// 表达式位置提示处理模式。
const HintExprMode = enum { statement, binding, tail };

/// 对单条简单表达式按求值顺序扫描并在合适位置发射不可达提示。
fn handleSimpleExprHint(
    w: *HintWalker,
    expr: *const common.HirExpr,
    mode: HintExprMode,
    fallback: TextRange,
    inside_try: bool,
) LintError!void {
    if (!w.skip_reach_check and !blockReachable(w.view, expr.range().start)) return;
    if (mode == .binding) {
        switch (expr.*) {
            .jump => return w.emitFinding(fallback, expr.range()),
            .return_expr => return w.emitFinding(fallback, expr.range()),
            .throw_expr => return w.emitFinding(fallback, expr.range()),
            else => {},
        }
    }
    if (expr.* == .return_expr) {
        if (expr.return_expr.value) |value| {
            _ = try emitValueControlDivergenceHint(w, value);
            switch (scanExprOrder(value)) {
                .clean => {},
                .hint => |h| try w.emitFinding(h.range, h.transfer),
                .diverged => |t| try w.emitFinding(value.range(), t),
            }
        }
        return;
    }
    if (expr.* == .jump or expr.* == .throw_expr) return;
    if (expr.* == .assign) return;
    if (expr.* == .unary) return;
    if (expr.* == .binary) {
        const bin = expr.binary;
        if (bin.op != .logical_and and bin.op != .logical_or and bin.op != .coalescing) return;
    }
    const outcome = scanExprOrder(expr);
    switch (outcome) {
        .clean => {},
        .hint => |h| try w.emitFinding(h.range, h.transfer),
        .diverged => |t| {
            if (isSubexprHandledRoot(w, expr, inside_try)) return;
            try w.emitFinding(expr.range(), t);
        },
    }
}

/// 返回语句顺序求值中首个发散控制转移的区间；未发散返回 `null`。
fn stmtDivergenceTransfer(stmt: common.HirStmt) ?TextRange {
    const expr = switch (stmt) {
        .expr => |es| es.value,
        .binding => |binding| binding.init orelse return null,
        .item => return null,
    };
    return switch (scanExprOrder(expr)) {
        .diverged => |t| t,
        else => null,
    };
}

/// 判断语句块是否存在发散语句之后的后续代码，返回发散转移区间。
fn blockDivergenceThenCode(block: *const common.BlockExpr) ?TextRange {
    var diverged: ?TextRange = null;
    for (block.stmts) |stmt| {
        if (diverged) |transfer| return transfer;
        diverged = stmtDivergenceTransfer(stmt);
    }
    if (diverged) |transfer| {
        if (block.tail != null) return transfer;
    }
    return null;
}

/// 对值上下文中的 `if`/`match` 表达式，检查分支内发散后仍有代码的情况并按控制表达式起点报告。
fn emitValueControlDivergenceHint(w: *HintWalker, expr: *const common.HirExpr) LintError!bool {
    const transfer: ?TextRange = switch (expr.*) {
        .if_expr => |ie| blk: {
            if (blockDivergenceThenCode(ie.then_branch)) |t| break :blk t;
            if (ie.else_branch) |eb| switch (eb.*) {
                .block => |*blk| if (blockDivergenceThenCode(blk)) |t| break :blk t,
                else => {},
            };
            break :blk null;
        },
        .match_expr => |me| blk: {
            for (me.cases) |mc| {
                const body = switch (mc) {
                    .pattern => |pc| pc.body,
                    .expr => |ec| ec.body,
                };
                if (blockDivergenceThenCode(body)) |t| break :blk t;
            }
            break :blk null;
        },
        else => null,
    };
    const t = transfer orelse return false;
    try w.emitFinding(expr.range(), t);
    return true;
}

/// 判断表达式是否为带子块的控制结构（其子块由 `walkExprHints` 递归处理）。
fn isBlockBearingExpr(expr: *const common.HirExpr) bool {
    return switch (expr.*) {
        .if_expr, .match_expr, .while_expr, .do_while_expr, .for_in_expr, .try_expr, .block, .synchronized, .unsafe, .str_interp => true,
        else => false,
    };
}

/// 顺序遍历语句块中的语句与尾表达式。
fn walkBlockHints(w: *HintWalker, block: *const common.BlockExpr, inside_try: bool) LintError!void {
    if (!w.skip_reach_check and !blockReachable(w.view, block.range.start)) return;
    for (block.stmts) |stmt| {
        if (rangeInAny(stmt.range(), w.inactive)) continue;
        switch (stmt) {
            .expr => |es| {
                if (isBlockBearingExpr(es.value)) {
                    try walkExprHints(w, es.value, inside_try);
                } else {
                    try handleSimpleExprHint(w, es.value, .statement, es.value.range(), inside_try);
                }
            },
            .binding => |binding| if (binding.init) |init| {
                if (init.* == .jump and binding.ty == null) {
                    // 未声明类型的局部绑定不生成 cjc 的绑定存储块，不在此处报告提示。
                } else if (isBlockBearingExpr(init)) {
                    _ = try emitValueControlDivergenceHint(w, init);
                    try walkExprHints(w, init, inside_try);
                } else {
                    try handleSimpleExprHint(w, init, .binding, binding.range, inside_try);
                }
            },
            .item => {},
        }
    }
    if (block.tail) |tail| {
        if (rangeInAny(tail.range(), w.inactive)) return;
        if (isBlockBearingExpr(tail)) {
            try walkExprHints(w, tail, inside_try);
        } else {
            try handleSimpleExprHint(w, tail, .tail, tail.range(), inside_try);
        }
    }
}

/// 遍历声明项内的字段/全局变量绑定初始化器，为无函数体的项发射不可达提示。
fn walkItemHints(w: *HintWalker, item: *const common.HirItem, inside_try: bool) LintError!void {
    if (rangeInAny(item.range(), w.inactive)) return;
    switch (item.*) {
        .binding => |binding| if (binding.init) |init| {
            if (isBlockBearingExpr(init)) {
                _ = try emitValueControlDivergenceHint(w, init);
                try walkExprHints(w, init, inside_try);
            } else {
                try handleSimpleExprHint(w, init, .binding, binding.range, inside_try);
            }
        },
        .class => |*c| for (c.members) |*member| try walkItemHints(w, member, inside_try),
        .struct_ => |*s| for (s.members) |*member| try walkItemHints(w, member, inside_try),
        .interface => |*itf| for (itf.members) |*member| try walkItemHints(w, member, inside_try),
        .enum_ => |*en| for (en.members) |*member| try walkItemHints(w, member, inside_try),
        .extend_ => |*ext| for (ext.members) |*member| try walkItemHints(w, member, inside_try),
        .foreign => |*fo| for (fo.members) |*member| try walkItemHints(w, member, inside_try),
        .macro_expand => |*me| if (me.wrapped) |wrapped| try walkItemHints(w, wrapped, inside_try),
        else => {},
    }
}

/// flow 阶段回调：检测由发散子表达式之后的代码、不可达基本块与表达式内部求值顺序引发的提示。
pub fn onFlowUnreachableExpressionHint(ctx: *RuleContext, _: *anyopaque, view: *const FlowView) LintError!void {
    const lint_ctx = ctx.lint_ctx orelse return;
    const active = (try activeItem(ctx, lint_ctx)) orelse return;
    defer active.deinit(ctx.alloc);
    const cfg = view.cfg orelse return;
    const item = ctx.item orelse return;
    const hint_text = "any code following this expression is unreachable";

    var walker: HintWalker = .{
        .ctx = ctx,
        .lint_ctx = lint_ctx,
        .view = view,
        .file = ctx.file,
        .item = item,
        .hint_text = hint_text,
        .inactive = active.inactive,
    };
    defer walker.emitted.deinit(ctx.alloc);

    var reachable_blocks: std.AutoHashMapUnmanaged(u32, void) = .empty;
    defer reachable_blocks.deinit(ctx.alloc);

    walker.skip_reach_check = true;
    try walkItemHints(&walker, active.li.item, false);
    walker.skip_reach_check = false;

    for (cfg.graphs, 0..) |graph, graph_index| {
        const before = walker.emitted_count;
        try walkBlockHints(&walker, graph.body, false);
        if (walker.emitted_count > before) continue;
        var has_subexpr_warning = false;
        for (active.li.exprs) |expr| {
            const range = expr.range();
            if (rangeInAny(range, active.inactive)) continue;
            if (range.start < graph.body.range.start or range.end > graph.body.range.end) continue;
            if (!exprContainsControlTransfer(expr, true)) continue;
            if (isSubexprHandledRoot(&walker, expr, false)) {
                has_subexpr_warning = true;
                break;
            }
        }
        if (has_subexpr_warning) continue;

        reachable_blocks.clearRetainingCapacity();
        var stack: std.ArrayListUnmanaged(u32) = .empty;
        defer stack.deinit(ctx.alloc);
        stack.append(ctx.alloc, graph.entry.index()) catch return error.OutOfMemory;
        reachable_blocks.put(ctx.alloc, graph.entry.index(), {}) catch return error.OutOfMemory;
        while (stack.items.len > 0) {
            const current = stack.pop().?;
            if (current >= cfg.blocks.len) continue;
            for (cfg.blocks[current].successors) |edge| {
                if (reachable_blocks.contains(edge.to.index())) continue;
                reachable_blocks.put(ctx.alloc, edge.to.index(), {}) catch return error.OutOfMemory;
                stack.append(ctx.alloc, edge.to.index()) catch return error.OutOfMemory;
            }
        }

        var dead_indices: std.ArrayListUnmanaged(u32) = .empty;
        defer dead_indices.deinit(ctx.alloc);
        for (cfg.blocks, 0..) |block, block_idx| {
            if (block.graph != graph_index) continue;
            if (reachable_blocks.contains(@intCast(block_idx))) continue;
            dead_indices.append(ctx.alloc, @intCast(block_idx)) catch return error.OutOfMemory;
        }
        std.mem.sort(u32, dead_indices.items, cfg, blockStartLessThan);

        var covered_until: u32 = 0;
        var have_covered = false;
        for (dead_indices.items) |block_idx| {
            const block = cfg.blocks[block_idx];
            const report_range = deadBlockFirstRange(block) orelse continue;
            if (have_covered and report_range.start < covered_until) continue;
            var preceding: ?TextRange = null;
            for (cfg.blocks) |other| {
                if (other.graph != graph_index) continue;
                if (!other.terminator.diverging) continue;
                const term_range = other.terminator.range;
                if (term_range.end > report_range.start) continue;
                if (preceding) |current| {
                    if (term_range.end > current.end) preceding = term_range;
                } else {
                    preceding = term_range;
                }
            }
            if (preceding) |related_range| {
                const related = [_]common.RelatedInfo{.{
                    .file = ctx.file,
                    .range = related_range,
                    .message = hint_text,
                }};
                try ctx.emit(.{
                    .rule_id = unreachable_expression_hint_rule_id,
                    .file = ctx.file,
                    .range = report_range,
                    .message = "unreachable expression",
                    .related = &related,
                });
            } else {
                try ctx.emit(.{
                    .rule_id = unreachable_expression_hint_rule_id,
                    .file = ctx.file,
                    .range = report_range,
                    .message = "unreachable expression",
                });
            }
            covered_until = if (have_covered) @max(covered_until, block.range.end) else block.range.end;
            have_covered = true;
        }
    }
}

/// 按块起始位置排序基本块下标。
fn blockStartLessThan(cfg: *const flow_mod.Cfg, a: u32, b: u32) bool {
    const ra = cfg.blocks[a].range;
    const rb = cfg.blocks[b].range;
    if (ra.start != rb.start) return ra.start < rb.start;
    return a < b;
}

/// 取不可达基本块中首个语句或控制表达式的区间；末尾为显式 `()` 时按 cjc 不报告。
fn deadBlockFirstRange(block: flow_mod.cfg.Block) ?TextRange {
    if (block.source != .unreachable_tail) return null;
    if (block.stmts.len > 0) {
        if (statementReportRange(block.stmts[0])) |range| return range;
    }
    if (block.control_expr) |expr| {
        if (expr.* == .unit_lit) return null;
        return returnValueAnchor(expr) orelse expr.range();
    }
    return null;
}

/// 取表达式在 `unreachable '<kind>'` 消息中的种类名。
fn exprKindName(expr: *const common.HirExpr) []const u8 {
    return switch (expr.*) {
        .call => "call",
        .binary, .unary => "operator",
        .assign => |asg| blk: {
            if (asg.lhs.* == .index or asg.lhs.* == .field) break :blk "call";
            if (exprContainsControlTransfer(asg.rhs, true)) {
                switch (asg.rhs.*) {
                    .binary => |b| if (b.op != .logical_and and b.op != .logical_or and b.op != .coalescing) break :blk "operator",
                    .unary => break :blk "operator",
                    .call => break :blk "call",
                    else => {},
                }
            }
            break :blk "assign";
        },
        .tuple_lit => "tuple",
        .array_lit => "array",
        .field => "field",
        .index => "index",
        .range_expr => "range",
        .is_expr => "is",
        .as_expr => "as",
        .type_conv => "type_conv",
        .let_destructor => "let",
        .optional => "optional",
        .inc_dec => "inc_dec",
        .varray => "varray",
        .path => "path",
        else => "expression",
    };
}

/// 判断调用中触发发散的实参之后是否还有后续求值实参。
fn callHasLaterArgAfterTransfer(call: *const common.CallExpr) bool {
    for (call.args, 0..) |arg, i| {
        if (!exprContainsControlTransfer(arg.value, true)) continue;
        if (i + 1 < call.args.len or call.trailing_lambda != null) return true;
    }
    return false;
}

/// 判断赋值表达式中是否包含需要 `unreachable '<kind>'` 整体报告的转移。
fn assignContainsHandledTransfer(asg: *const common.AssignExpr) bool {
    if (asg.lhs.* == .index or asg.lhs.* == .field) return true;
    if (!exprContainsControlTransfer(asg.rhs, true)) return false;
    return switch (asg.rhs.*) {
        .call, .unary => true,
        .binary => |b| b.op != .logical_and and b.op != .logical_or and b.op != .coalescing,
        else => false,
    };
}

/// 判断表达式是否属于需要继续下钻而不整体报告的控制流或控制转移节点。
fn isTransparentControlExpr(expr: *const common.HirExpr) bool {
    return switch (expr.*) {
        .block, .if_expr, .match_expr, .while_expr, .do_while_expr, .for_in_expr, .try_expr, .unsafe, .synchronized, .lambda, .return_expr, .throw_expr, .jump => true,
        else => false,
    };
}

/// 不可达子表达式遍历上下文。
const SubexprWalkCtx = struct {
    ctx: *RuleContext,
    lint_ctx: *const LintContext,
    view: *const FlowView,
    file: common.FileId,
    item: common.ItemId,
    inactive: []const TextRange,
};

/// 判断表达式静态类型是否为 `Nothing`。
fn subexprIsNothingType(w: *const SubexprWalkCtx, expr: *const common.HirExpr) bool {
    const tc = w.lint_ctx.typeCheckItem(w.file, w.item) catch return false;
    const ty = tc.typeOf(expr.id()) orelse return false;
    return switch (w.lint_ctx.db.types.get(ty)) {
        .prim => |prim| prim == .nothing,
        else => false,
    };
}

/// 计算不可达子表达式的主诊断区间：调用取被调者，运算符取操作符 token，赋值取左值定位。
fn subexprWarningRange(w: *const SubexprWalkCtx, expr: *const common.HirExpr) TextRange {
    const tokens: []const common.Token = w.lint_ctx.tokens(w.file) catch &.{};
    return switch (expr.*) {
        .call => |c| c.callee.range(),
        .binary => |b| blk: {
            if (subexprIsNothingType(w, b.lhs)) break :blk b.rhs.range();
            break :blk ranges_mod.operatorTokenRange(expr, tokens, b.lhs.range().end, b.rhs.range().start) orelse expr.range();
        },
        .unary => |u| ranges_mod.operatorTokenRange(expr, tokens, expr.range().start, u.operand.range().start) orelse expr.range(),
        .assign => expr.range(),
        else => expr.range(),
    };
}

/// 递归遍历语句块，寻找包含控制转移的外层表达式并发射 `unreachable '<kind>'`。
fn walkBlockForUnreachableSubexpr(w: *const SubexprWalkCtx, block: *const common.BlockExpr, inside_try: bool) LintError!void {
    for (block.stmts) |stmt| {
        if (rangeInAny(stmt.range(), w.inactive)) continue;
        switch (stmt) {
            .expr => |es| try inspectExprRootForUnreachableSubexpr(w, es.value, inside_try),
            .binding => |binding| if (binding.init) |init| try inspectExprRootForUnreachableSubexpr(w, init, inside_try),
            .item => {},
        }
    }
    if (block.tail) |tail| {
        if (!rangeInAny(tail.range(), w.inactive)) try inspectExprRootForUnreachableSubexpr(w, tail, inside_try);
    }
}

/// 检查单个表达式根；控制结构向下遍历其条件与语句块，值表达式含控制转移时按类别报告。
fn inspectExprRootForUnreachableSubexpr(
    w: *const SubexprWalkCtx,
    expr: *const common.HirExpr,
    inside_try: bool,
) LintError!void {
    if (rangeInAny(expr.range(), w.inactive)) return;
    if (isTransparentControlExpr(expr)) {
        switch (expr.*) {
            .block => |*blk| try walkBlockForUnreachableSubexpr(w, blk, inside_try),
            .if_expr => |*ie| {
                try inspectExprRootForUnreachableSubexpr(w, ie.condition, inside_try);
                try walkBlockForUnreachableSubexpr(w, ie.then_branch, inside_try);
                if (ie.else_branch) |eb| try inspectExprRootForUnreachableSubexpr(w, eb, inside_try);
            },
            .match_expr => |*me| {
                if (me.selector) |selector| try inspectExprRootForUnreachableSubexpr(w, selector, inside_try);
                for (me.cases) |mc| switch (mc) {
                    .pattern => |pc| {
                        if (pc.guard) |guard| try inspectExprRootForUnreachableSubexpr(w, guard, inside_try);
                        try walkBlockForUnreachableSubexpr(w, pc.body, inside_try);
                    },
                    .expr => |ec| {
                        try inspectExprRootForUnreachableSubexpr(w, ec.value, inside_try);
                        try walkBlockForUnreachableSubexpr(w, ec.body, inside_try);
                    },
                };
            },
            .while_expr => |*we| {
                try inspectExprRootForUnreachableSubexpr(w, we.condition, inside_try);
                try walkBlockForUnreachableSubexpr(w, we.body, inside_try);
            },
            .do_while_expr => |*dw| {
                try walkBlockForUnreachableSubexpr(w, dw.body, inside_try);
                try inspectExprRootForUnreachableSubexpr(w, dw.condition, inside_try);
            },
            .for_in_expr => |*fi| {
                try inspectExprRootForUnreachableSubexpr(w, fi.iterable, inside_try);
                if (fi.guard) |guard| try inspectExprRootForUnreachableSubexpr(w, guard, inside_try);
                try walkBlockForUnreachableSubexpr(w, fi.body, inside_try);
            },
            .try_expr => |*te| {
                for (te.resources) |res| if (res.init) |init| try inspectExprRootForUnreachableSubexpr(w, init, inside_try);
                try walkBlockForUnreachableSubexpr(w, te.body, true);
                for (te.clauses) |cl| switch (cl) {
                    .catch_ => |cc| try walkBlockForUnreachableSubexpr(w, cc.body, inside_try),
                    .handle => |hc| try walkBlockForUnreachableSubexpr(w, hc.body, inside_try),
                };
                if (te.finally) |fin| try walkBlockForUnreachableSubexpr(w, fin, inside_try);
            },
            .unsafe => |*us| try walkBlockForUnreachableSubexpr(w, us.body, inside_try),
            .synchronized => |*sy| {
                try inspectExprRootForUnreachableSubexpr(w, sy.mutex, inside_try);
                try walkBlockForUnreachableSubexpr(w, sy.body, inside_try);
            },
            .return_expr => |*ret| if (ret.value) |value| try inspectExprRootForUnreachableSubexpr(w, value, inside_try),
            .throw_expr => |*th| try inspectExprRootForUnreachableSubexpr(w, th.value, inside_try),
            .jump, .lambda => {},
            else => {},
        }
        return;
    }

    if (exprContainsControlTransfer(expr, true)) {
        if (blockReachable(w.view, expr.range().start)) {
            const is_call = expr.* == .call;
            const is_constructor = if (is_call) callIsConstructor(w.lint_ctx, w.file, w.item, &expr.call) else false;
            const call_deferred = if (is_call) callHasLaterArgAfterTransfer(&expr.call) else false;
            const is_operator = switch (expr.*) {
                .binary => |b| b.op != .logical_and and b.op != .logical_or and b.op != .coalescing,
                .unary => true,
                else => false,
            };
            const is_assign = if (expr.* == .assign) assignContainsHandledTransfer(&expr.assign) else false;
            if ((is_call and !is_constructor and !inside_try and !call_deferred) or is_operator or is_assign) {
                const message = std.fmt.allocPrint(w.ctx.alloc, "unreachable '{s}'", .{exprKindName(expr)}) catch return error.OutOfMemory;
                defer w.ctx.alloc.free(message);
                const main_range = subexprWarningRange(w, expr);
                const transfer_range = findControlTransfer(expr, true) orelse main_range;
                const related = [_]common.RelatedInfo{.{
                    .file = w.ctx.file,
                    .range = transfer_range,
                    .message = "any code following this expression is unreachable",
                }};
                try w.ctx.emit(.{
                    .rule_id = unreachable_subexpression_rule_id,
                    .file = w.ctx.file,
                    .range = main_range,
                    .message = message,
                    .related = &related,
                });
                return;
            }
        }
    }

    const ChildCtx = struct {
        w: *const SubexprWalkCtx,
        inside_try: bool,

        /// 递归检查子表达式的不可达子表达式。
        fn visit(raw: *@This(), child: *const common.HirExpr) anyerror!void {
            inspectExprRootForUnreachableSubexpr(raw.w, child, raw.inside_try) catch |err| return err;
        }
    };
    var child_ctx = ChildCtx{ .w = w, .inside_try = inside_try };
    flow_mod.cfg.forEachChildExpr(expr, &child_ctx, ChildCtx.visit) catch |err| return mapPlatformError(err);
}

/// flow 阶段回调：检测包含控制转移节点的外层表达式。
pub fn onFlowUnreachableSubexpression(ctx: *RuleContext, _: *anyopaque, view: *const FlowView) LintError!void {
    const lint_ctx = ctx.lint_ctx orelse return;
    const active = (try activeItem(ctx, lint_ctx)) orelse return;
    defer active.deinit(ctx.alloc);
    const cfg = view.cfg orelse return;
    const item = ctx.item orelse return;
    const w: SubexprWalkCtx = .{
        .ctx = ctx,
        .lint_ctx = lint_ctx,
        .view = view,
        .file = ctx.file,
        .item = item,
        .inactive = active.inactive,
    };
    for (cfg.graphs) |graph| {
        try walkBlockForUnreachableSubexpr(&w, graph.body, false);
    }
}

/// flow 阶段回调：检测形参类型为 `Nothing` 的函数声明。
pub fn onFlowUnreachableFunction(ctx: *RuleContext, _: *anyopaque, _: *const FlowView) LintError!void {
    const lint_ctx = ctx.lint_ctx orelse return;
    const item = ctx.item orelse return;
    const active = (try activeItem(ctx, lint_ctx)) orelse return;
    defer active.deinit(ctx.alloc);
    const rd = lint_ctx.resolve(ctx.file) catch |err| return mapPlatformError(err);
    const tc = lint_ctx.typeCheckItem(ctx.file, item) catch |err| return mapPlatformError(err);
    const when_ctx: analysis.platform.Context = .{
        .db = lint_ctx.db,
        .file = ctx.file,
        .arena = ctx.alloc,
    };
    for (active.lowered.lowered_items[item.index()].nodes) |node| {
        if (rangeInAny(node.range(), active.inactive)) continue;
        const param_ptr = switch (node) {
            .param => |ptr| ptr,
            else => continue,
        };
        const param = switch (param_ptr.*) {
            .param => |value| value,
            .macro_call => continue,
        };
        const active_param = analysis.platform.isParamActive(when_ctx, param_ptr) catch |err| return mapPlatformError(err);
        if (!active_param) continue;
        const param_name = param.name orelse continue;
        if (isExemptName(param_name.text)) continue;
        const ty_node = param.ty orelse continue;
        const ty = rd.resolved_types.get(.{ .item = item, .hir = ty_node.id() }) orelse
            (tc.typeOf(ty_node.id()) orelse continue);
        const is_nothing = switch (lint_ctx.db.types.get(ty)) {
            .prim => |prim| prim == .nothing,
            else => false,
        };
        if (!is_nothing) continue;
        try ctx.emit(.{
            .rule_id = unreachable_function_rule_id,
            .file = ctx.file,
            .range = param_name.range,
            .message = "unreachable function ",
        });
    }
}

/// 在同一语句序列中查找紧随给定 `match` 的下一条 `match` 表达式；仅当 CFG 延续块无中间语句时返回。
fn nextStatementMatch(view: *const FlowView, expr: *const common.HirExpr) ?*const common.HirExpr {
    const cfg = view.cfg orelse return null;
    for (cfg.blocks) |*block| {
        const control = block.control_expr orelse continue;
        if (control != expr and control.id() != expr.id()) continue;
        for (block.successors) |edge| {
            if (edge.kind != .fallthrough) continue;
            const succ = &cfg.blocks[edge.to.index()];
            if (succ.stmts.len != 0) continue;
            const next_expr = succ.control_expr orelse continue;
            if (next_expr.* != .match_expr) continue;
            if (next_expr.range().start < expr.range().end) continue;
            return next_expr;
        }
        return null;
    }
    return null;
}

/// 判断 `match` 是否包含嵌套枚举模式；这类分支按 cjc 逐层分支降级而非表匹配。
fn matchHasNestedEnumPattern(me: *const common.MatchExpr) bool {
    for (me.cases) |mc| switch (mc) {
        .pattern => |pc| {
            for (pc.patterns) |*pat| {
                if (flow_mod.pattern.patternHasNestedEnum(pat)) return true;
            }
        },
        .expr => {},
    };
    return false;
}

/// 读取 `match` 最后一个分支的语句块；无分支时返回 `null`。
fn lastMatchCaseBody(me: *const common.MatchExpr) ?*const common.BlockExpr {
    if (me.cases.len == 0) return null;
    return switch (me.cases[me.cases.len - 1]) {
        .pattern => |pc| pc.body,
        .expr => |ec| ec.body,
    };
}

/// 判断表达式树是否含 `as` 表达式；此类表达式的求值结果不作为 cjc 常量折叠选择器的依据。
fn selectorContainsAsExpr(expr: *const common.HirExpr) bool {
    if (expr.* == .as_expr) return true;
    const Ctx = struct {
        found: bool = false,

        /// 在子表达式中查找 `as` 表达式。
        fn visit(self: *@This(), child: *const common.HirExpr) anyerror!void {
            if (self.found) return;
            self.found = selectorContainsAsExpr(child);
        }
    };
    var ctx = Ctx{};
    flow_mod.cfg.forEachChildExpr(expr, &ctx, Ctx.visit) catch {};
    return ctx.found;
}

/// 判断 `match` 是否存在类型模式分支；cjc 对这类分支使用 `InstanceOf` 条件，常量选择器下不产出
/// `chir_unreachable_pattern`（不可达类型模式由 sema 规则负责）。
fn matchHasTypedPattern(me: *const common.MatchExpr) bool {
    for (me.cases) |mc| switch (mc) {
        .expr => {},
        .pattern => |pc| {
            for (pc.patterns) |*pat| {
                if (pat.* == .typed) return true;
            }
        },
    };
    return false;
}

/// flow 阶段回调：检测常量选择器下无法匹配的 `match` 模式或条件模式。
pub fn onFlowUnreachablePatternChir(ctx: *RuleContext, _: *anyopaque, view: *const FlowView) LintError!void {
    const lint_ctx = ctx.lint_ctx orelse return;
    const item = ctx.item orelse return;
    const active = (try activeItem(ctx, lint_ctx)) orelse return;
    defer active.deinit(ctx.alloc);
    const rd = lint_ctx.resolve(ctx.file) catch |err| return mapPlatformError(err);
    const tc = lint_ctx.typeCheckItem(ctx.file, item) catch |err| return mapPlatformError(err);
    var guard_bridge: GuardEvalBridge = .{ .view = view, .lint_ctx = lint_ctx, .file = ctx.file, .item = item };
    const evaluator = makeGuardEvaluator(&guard_bridge);

    for (active.li.exprs) |expr| {
        if (rangeInAny(expr.range(), active.inactive)) continue;
        const me = switch (expr.*) {
            .match_expr => |value| value,
            else => continue,
        };
        const selector = me.selector orelse continue;
        if (selectorContainsAsExpr(selector)) continue;
        const selector_opt = evalConstAt(view, lint_ctx, ctx.file, item, selector, null) catch return error.OutOfMemory;
        if (selector_opt != null and matchHasTypedPattern(&me)) continue;
        var bridge = PatternEvalBridge.init(view, lint_ctx, ctx.file, item, expr.range().start) catch return error.OutOfMemory;
        defer bridge.deinit();
        const pattern_ctx: flow_mod.PatternContext = .{
            .db = lint_ctx.db,
            .file = ctx.file,
            .item = item,
            .rd = rd,
            .tc = tc,
            .evaluator = .{ .ctx = &bridge, .eval = PatternEvalBridge.evalExpr },
        };
        const selector_ty_opt = tc.typeOf(selector.id());
        var structural: ?[]const flow_mod.pattern.StructuralCaseDecision = null;
        if (selector_ty_opt) |sel_ty| {
            structural = flow_mod.pattern.analyzeStructuralMatchCases(ctx.alloc, &pattern_ctx, &me, sel_ty) catch return error.OutOfMemory;
        }
        defer if (structural) |decisions| flow_mod.pattern.deinitStructuralMatchCases(ctx.alloc, decisions);
        const outcome = match_solver.analyzeMatch(.{
            .alloc = ctx.alloc,
            .db = lint_ctx.db,
            .file = ctx.file,
            .item = item,
            .rd = rd,
            .tc = tc,
            .pattern_ctx = &pattern_ctx,
            .evaluator = evaluator,
            .selector_value = selector_opt,
            .selector_ty = selector_ty_opt,
            .structural = structural,
        }, &me) catch return error.OutOfMemory;
        defer outcome.deinit(ctx.alloc);
        for (outcome.pattern_ranges) |range| try emitUnreachablePattern(ctx, range);
        if (outcome.last_wildcard_warned) {
            if (lastMatchCaseBody(&me)) |last_body| {
                if (blockIsEmpty(last_body)) {
                    if (nextStatementMatch(view, expr)) |next_expr| {
                        const next_me = next_expr.match_expr;
                        if (matchHasNestedEnumPattern(&next_me)) {
                            for (next_me.cases) |nmc| switch (nmc) {
                                .pattern => |npc| {
                                    for (npc.patterns) |*npat| try emitUnreachablePattern(ctx, npat.range());
                                },
                                .expr => {},
                            };
                        }
                    }
                }
            }
        }
    }
}

/// flow 回调函数指针类型，供测试循环调用单个规则。
const FlowCallback = *const fn (*RuleContext, *anyopaque, *const FlowView) LintError!void;

/// 在测试中对文件的全部顶层项依次调用指定 flow 规则。
fn runFlowRuleAllItems(
    db: *analysis.Database,
    file: common.FileId,
    source: []const u8,
    state: *TestSink,
    rule_id: []const u8,
    callback: FlowCallback,
) LintError!void {
    const lowered = db.lower(file) catch |err| return mapPlatformError(err);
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
    for (0..lowered.lowered_items.len) |idx| {
        const item = common.ItemId.fromIndex(@intCast(idx));
        const view_opt = lint_ctx.flowView(file, item) catch |err| return mapPlatformError(err);
        const view = view_opt orelse continue;
        var rc: RuleContext = .{
            .alloc = state.arena.allocator(),
            .lint_ctx = &lint_ctx,
            .sink = &sink,
            .config = &state.config,
            .rules = &state.registry,
            .rule_id = rule_id,
            .phase = .flow,
            .file = file,
            .version = 0,
            .item = item,
            .source_text = source,
            .state = @ptrCast(&state_marker),
        };
        try callback(&rc, &state_marker, view);
    }
}

test "opencj::unused_variable 检测未使用局部变量并过滤静态判定的读取" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func f(): Int64 {
        \\    var d: Int64 = 1
        \\    var used: Int64 = 2
        \\    let flag: Bool = true
        \\    if (flag && (flag is Bool)) {
        \\        used = used + 1
        \\    }
        \\    used
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/unused_var.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unused_variable_rule_id, onFlowUnusedVariable);
    try std.testing.expectEqual(@as(usize, 1), state.out.items.len);
    try std.testing.expectEqualStrings(unused_variable_rule_id, state.out.items[0].id.?);
    const d_pos: u32 = @intCast(std.mem.indexOf(u8, src, "var d:").? + 4);
    try std.testing.expectEqual(common.TextRange{ .start = d_pos, .end = d_pos + 1 }, state.out.items[0].range);
    try std.testing.expectEqualStrings("unused variable:'d'", state.out.items[0].message);
}

test "opencj::unused_variable 对反引号标识符保留反引号显示并按内容起点定位" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func f(`FYjB`: Int64): Int64 {
        \\    let `UK1YJ`: Int64 = 2
        \\    0
        \\}
        \\
    ;
    const file = try db.addWorkspaceFile("/flow/raw_name.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unused_variable_rule_id, onFlowUnusedVariable);
    try std.testing.expectEqual(@as(usize, 2), state.out.items.len);
    try std.testing.expectEqualStrings("unused variable:'`FYjB`'", state.out.items[0].message);
    const first_start: u32 = @intCast(std.mem.indexOf(u8, src, "`FYjB`").? + 1);
    try std.testing.expectEqual(common.TextRange{ .start = first_start, .end = first_start + 4 }, state.out.items[0].range);
    try std.testing.expectEqualStrings("unused variable:'UK1YJ'", state.out.items[1].message);
    const second_start: u32 = @intCast(std.mem.indexOf(u8, src, "`UK1YJ`").? + 1);
    try std.testing.expectEqual(common.TextRange{ .start = second_start, .end = second_start + 5 }, state.out.items[1].range);
}

test "opencj::unused_variable 不计通配 match、常量守卫与常量 while-let 读取" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func wild(x: Int64): Bool {
        \\    match (x) {
        \\        case _ => true
        \\    }
        \\}
        \\func guardee(): Int64 {
        \\    let boolExpression = true
        \\    match (0) {
        \\        case 0 where boolExpression => 1
        \\        case _ => 2
        \\    }
        \\}
        \\func whileCase(): Unit {
        \\    let a = 5
        \\    while (let 2 | 3 <- a) {}
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/unused_var_fold.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unused_variable_rule_id, onFlowUnusedVariable);
    // x、boolExpression、a 的读取都被编译期判定过滤，三者均报告未使用。
    try std.testing.expectEqual(@as(usize, 3), state.out.items.len);
    try std.testing.expectEqualStrings("unused variable:'x'", state.out.items[0].message);
    try std.testing.expectEqualStrings("unused variable:'boolExpression'", state.out.items[1].message);
    try std.testing.expectEqualStrings("unused variable:'a'", state.out.items[2].message);
}

test "opencj::unused_variable 保留动态 match 常量模式与普通读取" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func f(): Int64 {
        \\    var x: Int64 = 1
        \\    match (x) {
        \\        case 1 => 10
        \\        case _ => 20
        \\    }
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/unused_var_dynamic.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unused_variable_rule_id, onFlowUnusedVariable);
    try std.testing.expectEqual(@as(usize, 0), state.out.items.len);
}

test "opencj::unused_function 检测未使用函数并豁免被引用与泛型函数" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func unusedFunc() {}
        \\func usedFunc() {}
        \\func genericFunc<T>() {}
        \\func caller() {
        \\    usedFunc()
        \\}
        \\main() {
        \\    caller()
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/unused_func.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unused_function_rule_id, onFlowUnusedFunction);
    var found_unused = false;
    for (state.out.items) |diag| {
        try std.testing.expectEqualStrings(unused_function_rule_id, diag.id.?);
        try std.testing.expectEqualStrings("unused function:'unusedFunc'", diag.message);
        const start: u32 = @intCast(std.mem.indexOf(u8, src, "func unusedFunc").?);
        const name_end: u32 = @intCast(@as(usize, start) + "func unusedFunc".len);
        try std.testing.expectEqual(common.TextRange{ .start = start, .end = name_end }, diag.range);
        found_unused = true;
    }
    try std.testing.expect(found_unused);
    for (state.out.items) |diag| {
        try std.testing.expect(!std.mem.eql(u8, diag.message, "unused function:'usedFunc'"));
        try std.testing.expect(!std.mem.eql(u8, diag.message, "unused function:'genericFunc'"));
    }
}

test "opencj::unused_function_main 在库产出形态报告未使用 main" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{ .module = .{ .output_kind = .lib } });
    defer db.deinit();
    const src =
        \\main() {
        \\    return 0
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/unused_main.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unused_function_main_rule_id, onFlowUnusedFunctionMain);
    try std.testing.expectEqual(@as(usize, 1), state.out.items.len);
    const main_start: u32 = @intCast(std.mem.indexOf(u8, src, "main").?);
    try std.testing.expectEqual(common.TextRange{ .start = main_start, .end = main_start + 4 }, state.out.items[0].range);
    try std.testing.expectEqualStrings("unused function:'main'", state.out.items[0].message);

    var exe_db = try analysis.Database.init(gpa, .{});
    defer exe_db.deinit();
    const exe_file = try exe_db.addWorkspaceFile("/flow/unused_main_exe.cj", src, .{});
    var exe_state: TestSink = undefined;
    exe_state.init();
    defer exe_state.deinit();
    try runFlowRuleAllItems(&exe_db, exe_file, src, &exe_state, unused_function_main_rule_id, onFlowUnusedFunctionMain);
    try std.testing.expectEqual(@as(usize, 0), exe_state.out.items.len);
}

test "opencj::unused_expression 检测可丢弃表达式语句并跳过赋值、调用与运算符语句" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func side(): Int64 { 1 }
        \\func f(): Int64 {
        \\    var x: Int64 = 0
        \\    x = 1
        \\    side()
        \\    x + 1
        \\    (1, 2)
        \\    return 0
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/unused_expr.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unused_expression_rule_id, onFlowUnusedExpression);
    try std.testing.expectEqual(@as(usize, 1), state.out.items.len);
    const tuple_start: u32 = @intCast(std.mem.indexOf(u8, src, "(1, 2)").?);
    try std.testing.expectEqual(common.TextRange{ .start = tuple_start, .end = tuple_start + @as(u32, @intCast("(1, 2)".len)) }, state.out.items[0].range);
    try std.testing.expectEqualStrings("unused expression", state.out.items[0].message);
}

test "opencj::unused_expression 报告 Unit 返回函数尾部的可丢弃表达式" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\class C {
        \\    var x: Int64 = 0
        \\    init() {
        \\        x = 1
        \\        this
        \\    }
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/unused_expr_tail.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unused_expression_rule_id, onFlowUnusedExpression);
    try std.testing.expectEqual(@as(usize, 1), state.out.items.len);
    const this_pos: u32 = @intCast(std.mem.lastIndexOf(u8, src, "this").?);
    try std.testing.expectEqual(common.TextRange{ .start = this_pos, .end = this_pos + 4 }, state.out.items[0].range);
    try std.testing.expectEqualStrings("unused expression", state.out.items[0].message);
}

test "opencj::unused_operator_result 报告运算符区间与运算符文本" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func f(): Unit {
        \\    let a: Int64 = 1
        \\    let b: Int64 = 2
        \\    a + b
        \\    a >> b
        \\    let c = a * b
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/unused_op.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unused_operator_result_rule_id, onFlowUnusedOperatorResult);
    try std.testing.expectEqual(@as(usize, 2), state.out.items.len);
    const plus_pos: u32 = @intCast(std.mem.indexOf(u8, src, "a + b").? + 2);
    try std.testing.expectEqual(common.TextRange{ .start = plus_pos, .end = plus_pos + 1 }, state.out.items[0].range);
    try std.testing.expectEqualStrings("unused result of the operator:'+'", state.out.items[0].message);
    const shift_pos: u32 = @intCast(std.mem.indexOf(u8, src, "a >> b").? + 2);
    try std.testing.expectEqual(common.TextRange{ .start = shift_pos, .end = shift_pos + 2 }, state.out.items[1].range);
    try std.testing.expectEqualStrings("unused result of the operator:'>>'", state.out.items[1].message);
}

test "unreachable_block_in_expression 报告 while-let 与常量守卫分支块" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func myBoolFunc(x: Int64): Bool { true }
        \\func f(): Int64 {
        \\    if (myBoolFunc(0)) {
        \\        return 1
        \\    } else {
        \\        return 2
        \\    }
        \\}
        \\func g(): Unit {
        \\    let a = 5
        \\    while (let 2 | 3 <- a) {
        \\        println(1)
        \\    }
        \\}
        \\func h(x: Int64): Int64 {
        \\    match (x) {
        \\        case _ where true => { 1 }
        \\        case 2 => { 2 }
        \\    }
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/unreachable_block.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unreachable_block_in_expression_rule_id, onFlowUnreachableBlockInExpression);
    try std.testing.expectEqual(@as(usize, 2), state.out.items.len);
    const while_brace: u32 = @intCast(std.mem.indexOf(u8, src, "while (let 2 | 3 <- a) {").? + "while (let 2 | 3 <- a) ".len);
    const while_end: u32 = @intCast(std.mem.indexOfPos(u8, src, while_brace, "}").? + 1);
    try std.testing.expectEqual(common.TextRange{ .start = while_brace, .end = while_end }, state.out.items[0].range);
    try std.testing.expectEqualStrings("unreachable block in 'while' expression", state.out.items[0].message);
    const guard_body: u32 = @intCast(std.mem.indexOf(u8, src, "case 2 => { 2 }").? + "case 2 => ".len);
    const guard_end: u32 = @intCast(std.mem.indexOfPos(u8, src, guard_body, "}").? + 1);
    try std.testing.expectEqual(common.TextRange{ .start = guard_body, .end = guard_end }, state.out.items[1].range);
    try std.testing.expectEqualStrings("unreachable pattern", state.out.items[1].message);
}

test "unreachable_expression 报告短路与空合并右操作数不可达" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func side(): Bool { true }
        \\func f(flag: Bool): Bool {
        \\    let a = false && side()
        \\    let b = true || side()
        \\    let c = flag && side()
        \\    return c
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/unreachable_expr.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unreachable_expression_rule_id, onFlowUnreachableExpression);
    try std.testing.expectEqual(@as(usize, 2), state.out.items.len);
    const first_side: u32 = @intCast(std.mem.indexOfPos(u8, src, std.mem.indexOf(u8, src, "false && ").?, "side()").?);
    try std.testing.expectEqual(common.TextRange{ .start = first_side, .end = first_side + @as(u32, @intCast("side()".len)) }, state.out.items[0].range);
    const second_side: u32 = @intCast(std.mem.indexOfPos(u8, src, std.mem.indexOf(u8, src, "true || ").?, "side()").?);
    try std.testing.expectEqual(common.TextRange{ .start = second_side, .end = second_side + @as(u32, @intCast("side()".len)) }, state.out.items[1].range);
    for (state.out.items) |diag| {
        try std.testing.expectEqualStrings(unreachable_expression_rule_id, diag.id.?);
        try std.testing.expectEqualStrings("unreachable expression", diag.message);
        try std.testing.expectEqual(@as(usize, 1), diag.related.len);
        try std.testing.expectEqualStrings("any code following this expression is unreachable", diag.related[0].message);
    }
}

test "unreachable_expression_hint 报告 return 后不可达语句与 continue 后实参" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func f(): Int64 {
        \\    return 0
        \\    var x = 5
        \\    var y = 3
        \\    x + y
        \\}
        \\func makeA(): Int64 { 1 }
        \\func makeB(): Int64 { 2 }
        \\func foo(a: Int64, b: Int64, c: Int64): Int64 { a + b + c }
        \\func g(): Unit {
        \\    for (i in [1]) {
        \\        foo(makeA(), continue, makeB())
        \\    }
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/unreachable_hint.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unreachable_expression_hint_rule_id, onFlowUnreachableExpressionHint);
    try std.testing.expectEqual(@as(usize, 2), state.out.items.len);
    const var_x_pos: u32 = @intCast(std.mem.indexOf(u8, src, "var x = 5").?);
    try std.testing.expectEqual(common.TextRange{ .start = var_x_pos, .end = var_x_pos + @as(u32, @intCast("var x = 5".len)) }, state.out.items[0].range);
    const call_pos: u32 = @intCast(std.mem.indexOf(u8, src, "foo(makeA()").?);
    const make_b_pos: u32 = @intCast(std.mem.indexOfPos(u8, src, call_pos, "makeB()").?);
    try std.testing.expectEqual(common.TextRange{ .start = make_b_pos, .end = make_b_pos + @as(u32, @intCast("makeB()".len)) }, state.out.items[1].range);
    for (state.out.items) |diag| {
        try std.testing.expectEqualStrings("unreachable expression", diag.message);
        try std.testing.expectEqual(@as(usize, 1), diag.related.len);
    }
}

test "unreachable_subexpression 报告包含 continue 实参的外层调用" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func take(x: Int64): Unit {}
        \\func f(): Unit {
        \\    for (i in [1]) {
        \\        take(continue)
        \\    }
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/unreachable_sub.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unreachable_subexpression_rule_id, onFlowUnreachableSubexpression);
    try std.testing.expectEqual(@as(usize, 1), state.out.items.len);
    const call_pos: u32 = @intCast(std.mem.indexOf(u8, src, "take(continue)").?);
    try std.testing.expectEqual(common.TextRange{ .start = call_pos, .end = call_pos + @as(u32, @intCast("take".len)) }, state.out.items[0].range);
    try std.testing.expectEqualStrings("unreachable 'call'", state.out.items[0].message);
    try std.testing.expectEqual(@as(usize, 1), state.out.items[0].related.len);
    try std.testing.expectEqualStrings("any code following this expression is unreachable", state.out.items[0].related[0].message);
}

test "unreachable_function 报告 Nothing 形参名区间" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\class A {}
        \\class B {}
        \\func foo(a: A, x: Nothing, b: B) {}
    ;
    const file = try db.addWorkspaceFile("/flow/unreachable_func.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unreachable_function_rule_id, onFlowUnreachableFunction);
    try std.testing.expectEqual(@as(usize, 1), state.out.items.len);
    const x_pos: u32 = @intCast(std.mem.indexOf(u8, src, "x: Nothing").?);
    try std.testing.expectEqual(common.TextRange{ .start = x_pos, .end = x_pos + 1 }, state.out.items[0].range);
    try std.testing.expectEqualStrings("unreachable function ", state.out.items[0].message);
}

test "unreachable_pattern_chir 报告常量选择器下不可达模式与分支" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\enum Color {
        \\    | Red
        \\    | Blue(Int64)
        \\}
        \\func f(): Int64 {
        \\    match (Color.Blue(0)) {
        \\        case Red => 0
        \\        case Blue(x) => x
        \\        case _ => 2
        \\    }
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/unreachable_pattern.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unreachable_pattern_chir_rule_id, onFlowUnreachablePatternChir);
    try std.testing.expectEqual(@as(usize, 1), state.out.items.len);
    const red_pos: u32 = @intCast(std.mem.indexOf(u8, src, "Red => 0").?);
    try std.testing.expectEqual(common.TextRange{ .start = red_pos, .end = red_pos + 3 }, state.out.items[0].range);
    for (state.out.items) |diag| {
        try std.testing.expectEqualStrings(unreachable_pattern_chir_rule_id, diag.id.?);
        try std.testing.expectEqualStrings("unreachable pattern", diag.message);
    }
}

test "opencj::unused_variable 不计静态 is 操作数与静态类型模式选择器读取" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func f(): Bool {
        \\    let flag: Bool = true
        \\    let x: Int64 = 1
        \\    match (x) {
        \\        case _: Int64 => true
        \\        case _ => false
        \\    }
        \\    flag is Bool
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/unused_var_static.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unused_variable_rule_id, onFlowUnusedVariable);
    try std.testing.expectEqual(@as(usize, 1), state.out.items.len);
    try std.testing.expectEqualStrings("unused variable:'x'", state.out.items[0].message);
}

test "opencj::unused_function 检测未使用局部函数并忽略被消费的 lambda" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func outer(): Unit {
        \\    func inner(): Unit {}
        \\    let f = { x: Int64 => x + 1 }
        \\    f(1)
        \\}
        \\main() {
        \\    outer()
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/unused_local_func.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unused_function_rule_id, onFlowUnusedFunction);
    try std.testing.expectEqual(@as(usize, 1), state.out.items.len);
    try std.testing.expectEqualStrings("unused function:'inner'", state.out.items[0].message);
}

test "opencj::unused_operator_result 覆盖一元运算符 token 区间" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func f(): Unit {
        \\    let flag: Bool = false
        \\    !flag
        \\    let y: Int64 = 1
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/unused_unary.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unused_operator_result_rule_id, onFlowUnusedOperatorResult);
    try std.testing.expectEqual(@as(usize, 1), state.out.items.len);
    const bang_pos: u32 = @intCast(std.mem.indexOf(u8, src, "!flag").?);
    try std.testing.expectEqual(common.TextRange{ .start = bang_pos, .end = bang_pos + 1 }, state.out.items[0].range);
    try std.testing.expectEqualStrings("unused result of the operator:'!'", state.out.items[0].message);
}

test "unreachable_expression 处理 Some 左操作数下的空合并右操作数" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const core_src =
        \\package std.core
        \\public interface Any {}
        \\public open class Object <: Any {}
        \\public enum Option<T> {
        \\    Some(T)
        \\    | None
        \\}
    ;
    _ = try db.addWorkspaceFile("/std/core/core.cj", core_src, .{});
    const src =
        \\package app
        \\import std.core.*
        \\func f(): Int64 { Some(1) ?? 2 }
    ;
    const file = try db.addWorkspaceFile("/flow/coalesce.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unreachable_expression_rule_id, onFlowUnreachableExpression);
    try std.testing.expectEqual(@as(usize, 1), state.out.items.len);
    const two_pos: u32 = @intCast(std.mem.indexOf(u8, src, "?? 2").? + 3);
    try std.testing.expectEqual(common.TextRange{ .start = two_pos, .end = two_pos + 1 }, state.out.items[0].range);
    try std.testing.expectEqualStrings("unreachable expression", state.out.items[0].message);
}

test "unreachable_pattern_chir 报告或模式中与选择器同构造器的不可达子模式" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\enum Color {
        \\    | Red
        \\    | Blue(Int64)
        \\}
        \\func f(): Int64 {
        \\    match (Color.Blue(0)) {
        \\        case Red | Blue(1) => 1
        \\        case _ => 2
        \\    }
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/unreachable_or_pattern.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unreachable_pattern_chir_rule_id, onFlowUnreachablePatternChir);
    try std.testing.expectEqual(@as(usize, 2), state.out.items.len);
    const blue1_pos: u32 = @intCast(std.mem.indexOf(u8, src, "Blue(1)").?);
    try std.testing.expectEqual(common.TextRange{ .start = blue1_pos, .end = blue1_pos + @as(u32, @intCast("Blue(1)".len)) }, state.out.items[0].range);
    const wildcard_pos: u32 = @intCast(std.mem.indexOf(u8, src, "case _ => 2").? + 5);
    try std.testing.expectEqual(common.TextRange{ .start = wildcard_pos, .end = wildcard_pos + 1 }, state.out.items[1].range);
}

test "unreachable_pattern_chir 将常量载荷代入守卫并跳过结构性不可达分支" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\enum A {
        \\    | I1(Int64)
        \\    | I2(Int64, Int64)
        \\    | I3
        \\}
        \\func f(): Int64 {
        \\    match (A.I1(3)) {
        \\        case I1(m) where m >= 0 => 1
        \\        case I1(m) where m < 0 => -1
        \\        case I2(a, b) where a == b => 2
        \\        case _ => 0
        \\    }
        \\}
        \\func g(): Int64 {
        \\    match (A.I1(3)) {
        \\        case I1(m) where m < 0 => -1
        \\        case _ => 0
        \\    }
        \\}
        \\
    ;
    const file = try db.addWorkspaceFile("/flow/unreachable_guard.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unreachable_pattern_chir_rule_id, onFlowUnreachablePatternChir);
    try std.testing.expectEqual(@as(usize, 4), state.out.items.len);
    const f_start: u32 = @intCast(std.mem.indexOf(u8, src, "func f").?);
    const g_start: u32 = @intCast(std.mem.indexOf(u8, src, "func g").?);
    const f_lt: u32 = @intCast(std.mem.indexOfPos(u8, src, f_start, "case I1(m) where m < 0").? + 5);
    try std.testing.expectEqual(f_lt, state.out.items[0].range.start);
    const f_i2: u32 = @intCast(std.mem.indexOfPos(u8, src, f_start, "case I2").? + 5);
    try std.testing.expectEqual(f_i2, state.out.items[1].range.start);
    const f_wild: u32 = @intCast(std.mem.indexOfPos(u8, src, f_start, "case _ => 0").? + 5);
    try std.testing.expectEqual(f_wild, state.out.items[2].range.start);
    const g_wild: u32 = @intCast(std.mem.indexOfPos(u8, src, g_start, "case _ => 0").? + 5);
    try std.testing.expectEqual(g_wild, state.out.items[3].range.start);
}

test "unreachable_pattern_chir 对元组常量选择器不重复报告结构性不可达分支" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func f(): Int64 {
        \\    let x = match ((true, true)) {
        \\        case (true, false) => 0
        \\        case (true, _) => 1
        \\        case (_, _) => 3
        \\        case (_, _) => 3
        \\        case _ => 3
        \\    }
        \\    x
        \\}
        \\
    ;
    const file = try db.addWorkspaceFile("/flow/unreachable_tuple.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unreachable_pattern_chir_rule_id, onFlowUnreachablePatternChir);
    try std.testing.expectEqual(@as(usize, 3), state.out.items.len);
    const first_pos: u32 = @intCast(std.mem.indexOf(u8, src, "(true, false)").?);
    try std.testing.expectEqual(first_pos, state.out.items[0].range.start);
    const second_pos: u32 = @intCast(std.mem.indexOf(u8, src, "(true, _)").?);
    try std.testing.expectEqual(second_pos, state.out.items[1].range.start);
    const third_pos: u32 = @intCast(std.mem.indexOf(u8, src, "(_, _)").?);
    try std.testing.expectEqual(third_pos, state.out.items[2].range.start);
}

test "unreachable_pattern_chir 多字段枚举载荷失败后沿分支链告警后续分支" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\enum E {
        \\    | A(Int64)
        \\    | B(Int32, Float32)
        \\    | C(Rune, Float64, Int16)
        \\    | D(String, UInt8, UInt32, Byte)
        \\}
        \\func f(): Bool {
        \\    match (D("aaa", 2u8, 3u32, b'a')) {
        \\        case C(r'b', 0.3, z) => false
        \\        case C(x, y, z) => false
        \\        case B(x, y) => false
        \\        case D("aaa", 2u8, 3u32, b'a') => true
        \\        case _ => false
        \\    }
        \\}
        \\
    ;
    const file = try db.addWorkspaceFile("/flow/unreachable_multifield.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unreachable_pattern_chir_rule_id, onFlowUnreachablePatternChir);
    try std.testing.expectEqual(@as(usize, 5), state.out.items.len);
    const starts = [_][]const u8{
        "case C(r'b', 0.3, z) =>",
        "case C(x, y, z) =>",
        "case B(x, y) =>",
        "case D(\"aaa\", 2u8, 3u32, b'a') =>",
        "case _ =>",
    };
    for (starts, 0..) |needle, idx| {
        const at: u32 = @intCast(std.mem.indexOf(u8, src, needle).? + "case ".len);
        try std.testing.expectEqual(at, state.out.items[idx].range.start);
        try std.testing.expectEqualStrings(unreachable_pattern_chir_rule_id, state.out.items[idx].id.?);
    }
}

test "unreachable_pattern_chir 嵌套枚举告警沿空体通配分支延续到后续 match" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\enum E<T> {
        \\    | A
        \\    | B(T)
        \\}
        \\func f(): Unit {
        \\    match (B(B(A<Bool>))) {
        \\        case A | B(A) => ()
        \\        case _ => ()
        \\    }
        \\    match (B(B(A<Float64>))) {
        \\        case B(B(A)) => ()
        \\        case _ => ()
        \\    }
        \\}
        \\
    ;
    const file = try db.addWorkspaceFile("/flow/unreachable_nested_enum.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unreachable_pattern_chir_rule_id, onFlowUnreachablePatternChir);
    try std.testing.expectEqual(@as(usize, 4), state.out.items.len);
    const first_match: u32 = @intCast(std.mem.indexOf(u8, src, "match (B(B(A<Bool>)))").?);
    const second_match: u32 = @intCast(std.mem.indexOf(u8, src, "match (B(B(A<Float64>)))").?);
    const alt_pos: u32 = @intCast(std.mem.indexOfPos(u8, src, first_match, "case A | ").? + "case A | ".len);
    try std.testing.expectEqual(alt_pos, state.out.items[0].range.start);
    const first_wild: u32 = @intCast(std.mem.indexOfPos(u8, src, first_match, "case _ =>").? + "case ".len);
    try std.testing.expectEqual(first_wild, state.out.items[1].range.start);
    const nested_pos: u32 = @intCast(std.mem.indexOfPos(u8, src, second_match, "case B(B(A)) =>").? + "case ".len);
    try std.testing.expectEqual(nested_pos, state.out.items[2].range.start);
    const second_wild: u32 = @intCast(std.mem.indexOfPos(u8, src, second_match, "case _ =>").? + "case ".len);
    try std.testing.expectEqual(second_wild, state.out.items[3].range.start);
}

test "unreachable_block_in_expression 支持单元循环、元组与浮点常量条件" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func f(): Int64 {
        \\    var cnt = 0
        \\    var unit = for (i in [1, 2]) {
        \\        cnt += i
        \\    }
        \\    if (() != unit) {
        \\        return 1
        \\    }
        \\    let t = (1, 2, 3)
        \\    if (t == (1, 3, 3)) {
        \\        return 2
        \\    }
        \\    let x: Float32 = 1.0f32
        \\    if (!(x == 1.0f32 && x is Float32)) {
        \\        return 3
        \\    }
        \\    return 0
        \\}
        \\
    ;
    const file = try db.addWorkspaceFile("/flow/unreachable_consts.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unreachable_block_in_expression_rule_id, onFlowUnreachableBlockInExpression);
    try std.testing.expectEqual(@as(usize, 3), state.out.items.len);
    for (state.out.items) |diag| {
        try std.testing.expectEqualStrings("unreachable block in 'if' expression", diag.message);
    }
}

test "unreachable_expression 处理 return 中的空合并与 Option 自动装箱" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const core_src =
        \\package std.core
        \\public interface Any {}
        \\public open class Object <: Any {}
        \\public enum Option<T> {
        \\    Some(T)
        \\    | None
        \\}
    ;
    _ = try db.addWorkspaceFile("/std/core/core.cj", core_src, .{});
    const src =
        \\package app
        \\import std.core.*
        \\func f(): Int64 {
        \\    let r: ?Int64 = 7
        \\    return r ?? 1
        \\}
        \\
    ;
    const file = try db.addWorkspaceFile("/flow/return_coalesce.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unreachable_expression_rule_id, onFlowUnreachableExpression);
    try std.testing.expectEqual(@as(usize, 1), state.out.items.len);
    const rhs_pos: u32 = @intCast(std.mem.indexOf(u8, src, "?? 1").? + 3);
    try std.testing.expectEqual(common.TextRange{ .start = rhs_pos, .end = rhs_pos + 1 }, state.out.items[0].range);
}

test "opencj::unused_variable 对元组常量 is 接口静态判定不计读取" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\interface ToString {}
        \\func f(): Bool {
        \\    var myTupleVar = ("segsd", true, 'S')
        \\    myTupleVar is ToString
        \\}
        \\
    ;
    const file = try db.addWorkspaceFile("/flow/tuple_is.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unused_variable_rule_id, onFlowUnusedVariable);
    try std.testing.expectEqual(@as(usize, 1), state.out.items.len);
    try std.testing.expectEqualStrings("unused variable:'myTupleVar'", state.out.items[0].message);
}

test "Session.allDiagnostics 经桥接汇总 flow 规则并随编辑失效" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    var session = session_mod.Session.init(gpa, &db, .{});
    defer session.deinit();
    session.attach();
    const src =
        \\main() {
        \\    var d: Int64 = 1
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/integration.cj", src, .{});
    const diags = try db.allDiagnostics(gpa, file);
    defer gpa.free(diags);
    var found_variable = false;
    for (diags) |diag| {
        if (std.mem.eql(u8, diag.id orelse continue, unused_variable_rule_id) and
            std.mem.eql(u8, diag.message, "unused variable:'d'")) found_variable = true;
    }
    try std.testing.expect(found_variable);

    const start: u32 = @intCast(std.mem.indexOf(u8, src, "var d: Int64 = 1").?);
    try db.updateFile(file, &.{.{
        .range = .{ .start = start, .end = start + @as(u32, @intCast("var d: Int64 = 1".len)) },
        .new_text = "let _ = 1",
    }});
    const after = try db.allDiagnostics(gpa, file);
    defer gpa.free(after);
    for (after) |diag| {
        if (std.mem.eql(u8, diag.id orelse continue, unused_variable_rule_id)) {
            return error.TestUnexpectedResult;
        }
    }
}

test "opencj::unused_variable 写入与丢弃值尾读取、默认参数、主构造器成员与 Nothing 形参" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\struct S {
        \\    public var v: Int64 = 1
        \\    const S(ca: Int64, let b!: Int64) { let q = 1 }
        \\}
        \\func writeOnly(): Unit {
        \\    var y: Int64 = 1
        \\    y = 2
        \\}
        \\func compoundUse(): Unit {
        \\    var x: Int64 = 1
        \\    x += 1
        \\}
        \\func tailRead(): Unit {
        \\    let z: Int64 = 1
        \\    z
        \\}
        \\func defaultParams(a: Int64, b!: Int64 = 1): Unit {
        \\    0
        \\}
        \\func none(a: Nothing) { let x = 1 }
        \\func partial(a: Nothing, b: Int64) { b; let y = 2 }
        \\func hiddenDecl(): Unit {
        \\    if (false) {
        \\        var dead: Int64 = 1
        \\    }
        \\    var live: Int64 = 2
        \\    live
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/unused_variable_b10.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unused_variable_rule_id, onFlowUnusedVariable);
    var seen_y = false;
    var seen_z = false;
    var seen_ca = false;
    var seen_b_default = false;
    var seen_b_partial = false;
    var seen_live = false;
    var seen_a_default = false;
    for (state.out.items) |diag| {
        try std.testing.expectEqualStrings(unused_variable_rule_id, diag.id.?);
        if (std.mem.eql(u8, diag.message, "unused variable:'y'")) {
            seen_y = true;
        } else if (std.mem.eql(u8, diag.message, "unused variable:'z'")) {
            seen_z = true;
        } else if (std.mem.eql(u8, diag.message, "unused variable:'ca'")) {
            seen_ca = true;
        } else if (std.mem.eql(u8, diag.message, "unused variable:'b'")) {
            const prefix = src[0..diag.range.start];
            if (std.mem.indexOf(u8, prefix, "partial") != null) seen_b_partial = true else seen_b_default = true;
        } else if (std.mem.eql(u8, diag.message, "unused variable:'a'")) {
            const prefix = src[0..diag.range.start];
            if (std.mem.indexOf(u8, prefix, "defaultParams") != null) seen_a_default = true;
        } else if (std.mem.eql(u8, diag.message, "unused variable:'live'")) {
            seen_live = true;
        }
        try std.testing.expect(!std.mem.eql(u8, diag.message, "unused variable:'x'"));
        try std.testing.expect(!std.mem.eql(u8, diag.message, "unused variable:'dead'"));
    }
    try std.testing.expect(seen_y);
    try std.testing.expect(seen_z);
    try std.testing.expect(seen_ca);
    try std.testing.expect(seen_a_default);
    try std.testing.expect(seen_b_default);
    try std.testing.expect(seen_b_partial);
    try std.testing.expect(seen_live);
}

test "opencj::unused_variable 访问器 setter 丢弃值尾读取不计入有效读取" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\class C {
        \\    mut prop p: Int64 {
        \\        get() { 1 }
        \\        set(v) { v }
        \\    }
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/unused_variable_setter.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unused_variable_rule_id, onFlowUnusedVariable);
    try std.testing.expectEqual(@as(usize, 1), state.out.items.len);
    try std.testing.expectEqualStrings("unused variable:'v'", state.out.items[0].message);
}

test "opencj::unused_expression 块尾、逻辑整表达式、构造器与字段访问分类并跳过属性与 is" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\struct S {
        \\    let v: Int64 = 1
        \\    prop p: Int64 {
        \\        get() { 2 }
        \\    }
        \\}
        \\enum E { | F(Int64) }
        \\func f(flag: Bool, s: S): Unit {
        \\    true && false
        \\    false || true
        \\    S()
        \\    E.F(1)
        \\    s.v
        \\    s.p
        \\    s.v is Int64
        \\    try {} finally { 1 }
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/unused_expression_b10.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unused_expression_rule_id, onFlowUnusedExpression);
    try std.testing.expectEqual(@as(usize, 6), state.out.items.len);
    var saw_logical_and = false;
    var saw_logical_or = false;
    var saw_struct_ctor = false;
    var saw_enum_ctor = false;
    var saw_field = false;
    var saw_finally = false;
    for (state.out.items) |diag| {
        try std.testing.expectEqualStrings(unused_expression_rule_id, diag.id.?);
        try std.testing.expectEqualStrings("unused expression", diag.message);
        const text = src[diag.range.start..diag.range.end];
        try std.testing.expect(!std.mem.eql(u8, text, "s.p"));
        try std.testing.expect(!std.mem.startsWith(u8, text, "s.v is"));
        if (std.mem.startsWith(u8, text, "true &&")) saw_logical_and = true;
        if (std.mem.startsWith(u8, text, "false ||")) saw_logical_or = true;
        if (std.mem.startsWith(u8, text, "S()")) saw_struct_ctor = true;
        if (std.mem.startsWith(u8, text, "E.F(")) saw_enum_ctor = true;
        if (std.mem.eql(u8, text, "s.v")) saw_field = true;
        if (std.mem.eql(u8, text, "1")) saw_finally = true;
    }
    try std.testing.expect(saw_logical_and);
    try std.testing.expect(saw_logical_or);
    try std.testing.expect(saw_struct_ctor);
    try std.testing.expect(saw_enum_ctor);
    try std.testing.expect(saw_field);
    try std.testing.expect(saw_finally);
}

test "opencj::unused_operator_result 常量无溢出与溢出策略筛选并跳过逻辑与管道" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func f(x: Int64): Unit {
        \\    1 + 2
        \\    x + 1
        \\    1 / 1
        \\    x / 1
        \\    x < 1
        \\    !true
        \\    -x
        \\    -(1)
        \\    1 |> { v: Int64 => v + 1 }
        \\    true && false
        \\    x
        \\}
        \\@OverflowWrapping
        \\func g(y: Int64): Unit {
        \\    y + 1
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/unused_operator_b10.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unused_operator_result_rule_id, onFlowUnusedOperatorResult);
    var count: usize = 0;
    var saw_add_const = false;
    var saw_div_const = false;
    var saw_lt = false;
    var saw_not = false;
    var saw_neg_paren = false;
    var saw_wrapping_add = false;
    for (state.out.items) |diag| {
        try std.testing.expectEqualStrings(unused_operator_result_rule_id, diag.id.?);
        count += 1;
        if (std.mem.eql(u8, diag.message, "unused result of the operator:'+'")) {
            if (diag.range.start < std.mem.indexOf(u8, src, "x + 1").?) saw_add_const = true;
            if (std.mem.indexOf(u8, src, "y + 1") != null and diag.range.start > std.mem.indexOf(u8, src, "func g").?) saw_wrapping_add = true;
        }
        if (std.mem.eql(u8, diag.message, "unused result of the operator:'/'")) saw_div_const = true;
        if (std.mem.eql(u8, diag.message, "unused result of the operator:'<'")) saw_lt = true;
        if (std.mem.eql(u8, diag.message, "unused result of the operator:'!'")) saw_not = true;
        if (std.mem.eql(u8, diag.message, "unused result of the operator:'-'")) saw_neg_paren = true;
    }
    try std.testing.expectEqual(@as(usize, 6), count);
    try std.testing.expect(saw_add_const);
    try std.testing.expect(saw_div_const);
    try std.testing.expect(saw_lt);
    try std.testing.expect(saw_not);
    try std.testing.expect(saw_neg_paren);
    try std.testing.expect(saw_wrapping_add);
}

test "opencj::unused_function 豁免矩阵覆盖操作符、open 属主、泛型、构造器与 C 函数" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\open class Base {
        \\    public func virt(): Unit {}
        \\    public open func opened(): Unit {}
        \\    public operator func +(rhs: Base): Unit {}
        \\    ~init() {}
        \\}
        \\interface I {
        \\    func iface(): Unit {}
        \\}
        \\interface I2 {
        \\    func impl(): Unit
        \\}
        \\open class Y {
        \\    public func impl(): Unit {}
        \\}
        \\class Z <: Y & I2 {}
        \\open class Parent {
        \\    public open func baseVirt(): Unit {}
        \\}
        \\abstract class Mid <: Parent {
        \\    public func baseVirt(): Unit {}
        \\}
        \\class Closed {
        \\    public open func openClosed(): Unit {}
        \\    public mut open prop openProp: Int64 {
        \\        get() { 8 }
        \\        set(v) {}
        \\    }
        \\}
        \\class C {
        \\    init() {}
        \\}
        \\struct S {
        \\    init() {}
        \\    init(x: Int64) {}
        \\}
        \\func generic<T>(): Unit {}
        \\@C
        \\func cfunc(): Int64 { 1 }
        \\main(): Unit {}
    ;
    const file = try db.addWorkspaceFile("/flow/unused_func_matrix.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unused_function_rule_id, onFlowUnusedFunction);
    var virt = false;
    var plus = false;
    var struct_init = false;
    var cfunc = false;
    for (state.out.items) |diag| {
        try std.testing.expectEqualStrings(unused_function_rule_id, diag.id.?);
        if (std.mem.eql(u8, diag.message, "unused function:'virt'")) virt = true;
        if (std.mem.eql(u8, diag.message, "unused function:'+'")) plus = true;
        if (std.mem.eql(u8, diag.message, "unused function:'init'")) struct_init = true;
        if (std.mem.eql(u8, diag.message, "unused function:'cfunc'")) cfunc = true;
        try std.testing.expect(std.mem.eql(u8, diag.message, "unused function:'virt'") or
            std.mem.eql(u8, diag.message, "unused function:'+'") or
            std.mem.eql(u8, diag.message, "unused function:'init'") or
            std.mem.eql(u8, diag.message, "unused function:'cfunc'"));
    }
    try std.testing.expect(virt);
    try std.testing.expect(plus);
    try std.testing.expect(struct_init);
    try std.testing.expect(cfunc);
    try std.testing.expectEqual(@as(usize, 5), state.out.items.len);
    var init_count: usize = 0;
    for (state.out.items) |diag| {
        if (std.mem.eql(u8, diag.message, "unused function:'init'")) init_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), init_count);
}

test "opencj::unused_function 非 exe 输出跳过外部可见函数并报告私有函数与私有属性访问器" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{ .module = .{ .output_kind = .lib } });
    defer db.deinit();
    const src =
        \\func topInternal(): Unit {}
        \\private func topPrivate(): Unit {}
        \\class A {
        \\    public func pubM(): Unit {}
        \\    private func privM(): Unit {}
        \\    private prop p: Int64 {
        \\        get() { 1 }
        \\    }
        \\}
        \\main(): Unit {}
    ;
    const file = try db.addWorkspaceFile("/flow/unused_func_lib.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unused_function_rule_id, onFlowUnusedFunction);
    try std.testing.expectEqual(@as(usize, 3), state.out.items.len);
    var saw_private = false;
    var saw_priv_method = false;
    var saw_getter = false;
    for (state.out.items) |diag| {
        if (std.mem.eql(u8, diag.message, "unused function:'topPrivate'")) saw_private = true;
        if (std.mem.eql(u8, diag.message, "unused function:'privM'")) saw_priv_method = true;
        if (std.mem.eql(u8, diag.message, "unused function:'get'")) saw_getter = true;
    }
    try std.testing.expect(saw_private);
    try std.testing.expect(saw_priv_method);
    try std.testing.expect(saw_getter);
}

test "opencj::unused_function 属性访问器按读写引用分别判定 getter 与 setter" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\class A {
        \\    mut prop p: Int64 {
        \\        get() { 1 }
        \\        set(v) {}
        \\    }
        \\    mut prop q: Int64 {
        \\        get() { 2 }
        \\        set(v) {}
        \\    }
        \\    mut prop s: Int64 {
        \\        get() { 4 }
        \\        set(v) {}
        \\    }
        \\    prop r: Int64 {
        \\        get() { 3 }
        \\    }
        \\    func use(): Int64 {
        \\        let a = p
        \\        q = 2
        \\        s += 1
        \\        r
        \\        a
        \\    }
        \\}
        \\main(): Int64 {
        \\    A().use()
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/unused_prop_accessor.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unused_function_rule_id, onFlowUnusedFunction);
    try std.testing.expectEqual(@as(usize, 2), state.out.items.len);
    try std.testing.expectEqualStrings("unused function:'set'", state.out.items[0].message);
    const p_set = std.mem.indexOf(u8, src, "set(v) {}").?;
    try std.testing.expectEqual(@as(u32, @intCast(p_set)), state.out.items[0].range.start);
    try std.testing.expectEqualStrings("unused function:'get'", state.out.items[1].message);
    const q_get = std.mem.indexOf(u8, src, "get() { 2 }").?;
    try std.testing.expectEqual(@as(u32, @intCast(q_get)), state.out.items[1].range.start);
}

test "opencj::unused_function 引用统计过滤不可达块、常量 false 守卫与发散调用" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func deadIf(): Int64 { 1 }
        \\func deadGuard(): Int64 { 2 }
        \\func deadReturn(a: Nothing): Int64 { 3 }
        \\func keptBefore(): Int64 { 4 }
        \\func deadAfter(): Int64 { 5 }
        \\func take(a: Int64, x: Nothing, b: Int64): Int64 { 0 }
        \\func deadRec(n: Int64): Int64 {
        \\    if (n <= 0) { return 0 }
        \\    deadRec(n - 1)
        \\}
        \\func caller(flag: Bool): Int64 {
        \\    if (false) {
        \\        deadIf()
        \\    }
        \\    let x = match (flag) {
        \\        case _ where false => deadGuard()
        \\        case _ => 0
        \\    }
        \\    for (_ in [1]) {
        \\        take(keptBefore(), continue, deadAfter())
        \\    }
        \\    deadReturn(return x)
        \\}
        \\func fnVal(): Int64 { 6 }
        \\func invoke(f: () -> Int64, x: Nothing): Int64 { 7 }
        \\func catchCaller(): Int64 {
        \\    try {
        \\        throw Exception("boom")
        \\    } catch (e: Exception) {
        \\        invoke(fnVal, return 0)
        \\    }
        \\    0
        \\}
        \\main(): Int64 {
        \\    caller(true) + catchCaller()
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/unused_func_refs.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unused_function_rule_id, onFlowUnusedFunction);
    var saw_if = false;
    var saw_guard = false;
    var saw_return = false;
    var saw_take = false;
    var saw_after = false;
    var saw_invoke = false;
    for (state.out.items) |diag| {
        if (std.mem.eql(u8, diag.message, "unused function:'deadIf'")) saw_if = true;
        if (std.mem.eql(u8, diag.message, "unused function:'deadGuard'")) saw_guard = true;
        if (std.mem.eql(u8, diag.message, "unused function:'deadReturn'")) saw_return = true;
        if (std.mem.eql(u8, diag.message, "unused function:'take'")) saw_take = true;
        if (std.mem.eql(u8, diag.message, "unused function:'deadAfter'")) saw_after = true;
        if (std.mem.eql(u8, diag.message, "unused function:'invoke'")) saw_invoke = true;
        try std.testing.expect(!std.mem.eql(u8, diag.message, "unused function:'keptBefore'"));
        try std.testing.expect(!std.mem.eql(u8, diag.message, "unused function:'deadRec'"));
        try std.testing.expect(!std.mem.eql(u8, diag.message, "unused function:'fnVal'"));
    }
    try std.testing.expect(saw_if);
    try std.testing.expect(saw_guard);
    try std.testing.expect(saw_return);
    try std.testing.expect(saw_take);
    try std.testing.expect(saw_after);
    try std.testing.expect(saw_invoke);
    try std.testing.expectEqual(@as(usize, 6), state.out.items.len);
}

test "unreachable_block_in_expression 按 let 模式起点锚定并跳过恒匹配 if-let" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func f(r: Int64) {
        \\    if (let (1, 2) <- (r, 4)) {
        \\        r + 1
        \\    } else {
        \\        r + 2
        \\    }
        \\}
        \\func g() {
        \\    if (let 0 <- 0) {
        \\        1
        \\    } else {
        \\        2
        \\    }
        \\}
        \\func h() {
        \\    if (let k <- "123") {
        \\        1
        \\    } else {
        \\        2
        \\    }
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/if_let_block.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unreachable_block_in_expression_rule_id, onFlowUnreachableBlockInExpression);
    try std.testing.expectEqual(@as(usize, 1), state.out.items.len);
    const pattern_start: u32 = @intCast(std.mem.indexOf(u8, src, "(1, 2)").?);
    try std.testing.expectEqual(pattern_start, state.out.items[0].range.start);
    try std.testing.expectEqualStrings("unreachable block in 'if' expression", state.out.items[0].message);
}

test "unreachable_block_in_expression 处理 else-if 嵌套关键字与分支块" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func f() {
        \\    if (true) {
        \\        1
        \\    } else if (false) {
        \\        2
        \\    } else {
        \\        3
        \\    }
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/else_if_block.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unreachable_block_in_expression_rule_id, onFlowUnreachableBlockInExpression);
    try std.testing.expectEqual(@as(usize, 3), state.out.items.len);
    const nested_if = std.mem.indexOf(u8, src, "if (false)").?;
    try std.testing.expectEqual(@as(u32, @intCast(nested_if)), state.out.items[0].range.start);
    const then_brace = std.mem.indexOfPos(u8, src, nested_if, "{").?;
    try std.testing.expectEqual(@as(u32, @intCast(then_brace)), state.out.items[1].range.start);
    const else_brace = std.mem.indexOfPos(u8, src, then_brace, "} else {").? + "} else ".len;
    try std.testing.expectEqual(@as(u32, @intCast(else_brace)), state.out.items[2].range.start);
}

test "unreachable_expression 支持带括号 ??、None 整表达式与复合逻辑赋值" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const core_src =
        \\package std.core
        \\public interface Any {}
        \\public open class Object <: Any {}
        \\public enum Option<T> {
        \\    Some(T)
        \\    | None
        \\}
    ;
    _ = try db.addWorkspaceFile("/std/core/core.cj", core_src, .{});
    const src =
        \\package app
        \\import std.core.*
        \\func f(): Int64 {
        \\    let s1 = Option<String>.Some("hi")
        \\    let s2 = Option<String>.Some("there")
        \\    let a = s1 ?? (s2 ?? "x")
        \\    var b: Bool = true
        \\    var c: Bool = true
        \\    b ||= c
        \\    return Option<Int64>.None ?? 0
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/unreachable_expr_b14.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unreachable_expression_rule_id, onFlowUnreachableExpression);
    try std.testing.expectEqual(@as(usize, 3), state.out.items.len);
    const rhs_start: u32 = @intCast(std.mem.indexOf(u8, src, "(s2 ?? \"x\")").?);
    try std.testing.expectEqual(rhs_start, state.out.items[0].range.start);
    try std.testing.expectEqual(rhs_start + @as(u32, @intCast("(s2 ?? \"x\")".len)), state.out.items[0].range.end);
    const assign_rhs: u32 = @intCast(std.mem.indexOf(u8, src, "b ||= c").? + "b ||= ".len);
    try std.testing.expectEqual(assign_rhs, state.out.items[1].range.start);
    const none_expr: u32 = @intCast(std.mem.indexOf(u8, src, "Option<Int64>.None ?? 0").?);
    try std.testing.expectEqual(none_expr, state.out.items[2].range.start);
    for (state.out.items) |diag| {
        try std.testing.expectEqualStrings("unreachable expression", diag.message);
    }
}

test "unreachable_expression_hint 按表达式求值顺序与绑定起点定位" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func f(): Int64 {
        \\    let arr = [1, 2, throw Exception(), 3]
        \\    return 0
        \\}
        \\func g(): Unit {
        \\    for (i in 0..1) {
        \\        var unit: Unit = continue
        \\    }
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/expr_order_hint.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unreachable_expression_hint_rule_id, onFlowUnreachableExpressionHint);
    try std.testing.expectEqual(@as(usize, 2), state.out.items.len);
    const third_elem: u32 = @intCast(std.mem.indexOf(u8, src, "throw Exception(), 3").? + "throw Exception(), ".len);
    try std.testing.expectEqual(third_elem, state.out.items[0].range.start);
    const binding_start: u32 = @intCast(std.mem.indexOf(u8, src, "var unit: Unit = continue").?);
    try std.testing.expectEqual(binding_start, state.out.items[1].range.start);
}

test "unreachable_subexpression 报告 throw 实参、索引赋值与二元运算种类" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func take(a: Int64): Unit {}
        \\func f(): Unit {
        \\    take(throw Exception())
        \\}
        \\func g(): Unit {
        \\    let arr = [0]
        \\    arr[0] = return
        \\}
        \\func h(): Int64 {
        \\    let x = 1 + return 0
        \\    return x
        \\}
        \\func tc(): Rune {
        \\    Rune(return r'a')
        \\    return r'b'
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/subexpr_b14.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unreachable_subexpression_rule_id, onFlowUnreachableSubexpression);
    try std.testing.expectEqual(@as(usize, 3), state.out.items.len);
    const call_pos: u32 = @intCast(std.mem.indexOf(u8, src, "take(throw Exception())").?);
    try std.testing.expectEqual(call_pos, state.out.items[0].range.start);
    try std.testing.expectEqualStrings("unreachable 'call'", state.out.items[0].message);
    const assign_pos: u32 = @intCast(std.mem.indexOf(u8, src, "arr[0] = return").?);
    try std.testing.expectEqual(assign_pos, state.out.items[1].range.start);
    try std.testing.expectEqualStrings("unreachable 'call'", state.out.items[1].message);
    const binary_pos: u32 = @intCast(std.mem.indexOf(u8, src, "1 + return 0").? + 2);
    try std.testing.expectEqual(binary_pos, state.out.items[2].range.start);
    try std.testing.expectEqualStrings("unreachable 'operator'", state.out.items[2].message);
}

test "break 与 continue 作为调用实参时保持循环后续语句可达并报告未使用变量" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func f(n: Nothing): Unit {}
        \\main() {
        \\    do {
        \\        while (true) {
        \\            f(break)
        \\        }
        \\        var n = break
        \\    } while (true)
        \\    do {
        \\        var i = 0
        \\        while (i < 10) {
        \\            i++
        \\            f(continue)
        \\        }
        \\        var m = continue
        \\    } while (false)
        \\}
        \\
    ;
    const file = try db.addWorkspaceFile("/flow/jump_call_arg.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unreachable_subexpression_rule_id, onFlowUnreachableSubexpression);
    var calls: usize = 0;
    for (state.out.items) |diag| {
        if (std.mem.eql(u8, diag.message, "unreachable 'call'")) calls += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), calls);

    var unused_state: TestSink = undefined;
    unused_state.init();
    defer unused_state.deinit();
    try runFlowRuleAllItems(&db, file, src, &unused_state, unused_variable_rule_id, onFlowUnusedVariable);
    try std.testing.expectEqual(@as(usize, 2), unused_state.out.items.len);
    try std.testing.expectEqualStrings("unused variable:'n'", unused_state.out.items[0].message);
    try std.testing.expectEqualStrings("unused variable:'m'", unused_state.out.items[1].message);
}

test "opencj::unused_variable 处理 try/catch/finally 读取、绑定豁免与无体声明形参" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\interface I {
        \\    func decl(x: Int64): Unit
        \\}
        \\main() {
        \\    var enter = false
        \\    try {
        \\        enter = true
        \\        throw Exception("x")
        \\    } catch (e: Exception) {
        \\    } finally {
        \\        enter = true
        \\    }
        \\    if (enter) {}
        \\    if (let k <- "123") {}
        \\    match (1) {
        \\        case v => ()
        \\    }
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/unused_try_bindings.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unused_variable_rule_id, onFlowUnusedVariable);
    try std.testing.expectEqual(@as(usize, 0), state.out.items.len);
}

test "opencj::unused_variable 对 is 操作数区分不可变与可变局部读取" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\enum E { A }
        \\func f(): Unit {
        \\    let fixed: E = E.A
        \\    fixed is E
        \\    var mutable: E = E.A
        \\    mutable is E
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/unused_is_operand.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unused_variable_rule_id, onFlowUnusedVariable);
    try std.testing.expectEqual(@as(usize, 1), state.out.items.len);
    try std.testing.expectEqualStrings("unused variable:'mutable'", state.out.items[0].message);
}

test "opencj::unused_operator_result 一元取反按操作数类型映射 ! 与 ~" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func f(a: Bool, b: Int64): Unit {
        \\    !a
        \\    !b
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/unused_unary_names.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unused_operator_result_rule_id, onFlowUnusedOperatorResult);
    try std.testing.expectEqual(@as(usize, 2), state.out.items.len);
    try std.testing.expectEqualStrings("unused result of the operator:'!'", state.out.items[0].message);
    try std.testing.expectEqualStrings("unused result of the operator:'~'", state.out.items[1].message);
}

test "unreachable_expression_hint 处理 return 锚点、unsafe 发散与 finally 可达" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func f(): Int64 {
        \\    return 1
        \\    return 2 * 2 + 2
        \\}
        \\func g(): Unit {
        \\    unsafe { return }
        \\    return
        \\}
        \\func h(): Unit {
        \\    try {
        \\        throw Exception("x")
        \\    } finally {
        \\        println("finish")
        \\    }
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/hint_anchor_unsafe.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unreachable_expression_hint_rule_id, onFlowUnreachableExpressionHint);
    try std.testing.expectEqual(@as(usize, 2), state.out.items.len);
    const value_pos: u32 = @intCast(std.mem.indexOf(u8, src, "2 * 2 + 2").?);
    try std.testing.expectEqual(value_pos, state.out.items[0].range.start);
    const return_pos: u32 = @intCast(std.mem.indexOf(u8, src, "return\n}").?);
    try std.testing.expectEqual(return_pos, state.out.items[1].range.start);
}

test "opencj::unused_expression 处理 match/if 分支尾表达式并跳过 unit 尾值" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func f(x: Int64): Unit {
        \\    match (x) {
        \\        case 0 => 1
        \\        case _ => ()
        \\    }
        \\    if (x > 0) {
        \\        Some(1)
        \\    } else {
        \\        Some(2)
        \\    }
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/unused_expr_branches.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unused_expression_rule_id, onFlowUnusedExpression);
    try std.testing.expectEqual(@as(usize, 3), state.out.items.len);
}

test "unreachable_block_in_expression 处理静态字段常量条件且不剪枝跨函数调用" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\struct C {
        \\    public static var a: Int64 = if (true) { 1 } else { 2 }
        \\}
        \\class B {
        \\    public func foo(a: Int64, b: Int64): Int64 { a + b }
        \\}
        \\main(): Int64 {
        \\    var obj = B()
        \\    var res: Int64 = obj.foo(1, 2)
        \\    if (res != 3) {
        \\        return 1
        \\    }
        \\    return 0
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/unreachable_static_field.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unreachable_block_in_expression_rule_id, onFlowUnreachableBlockInExpression);
    try std.testing.expectEqual(@as(usize, 1), state.out.items.len);
    try std.testing.expectEqualStrings("unreachable block in 'if' expression", state.out.items[0].message);
}

test "unreachable_expression 处理复合逻辑赋值并保持 Some 空合并结果未知" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\main() {
        \\    var a = false
        \\    a = a || true
        \\    a &&= true
        \\    a ||= false
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/unreachable_compound_assign.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unreachable_expression_rule_id, onFlowUnreachableExpression);
    try std.testing.expectEqual(@as(usize, 1), state.out.items.len);
    const rhs_pos: u32 = @intCast(std.mem.indexOf(u8, src, "a ||= false").? + "a ||= ".len);
    try std.testing.expectEqual(rhs_pos, state.out.items[0].range.start);

    const core_src =
        \\package std.core
        \\public enum Option<T> {
        \\    Some(T)
        \\    | None
        \\}
    ;
    _ = try db.addWorkspaceFile("/std/core/core.cj", core_src, .{});
    const coalesce_src =
        \\package app
        \\import std.core.*
        \\main(): Int64 {
        \\    var v: Bool = Some(true) ?? false
        \\    if (v) {
        \\        Some(1)
        \\    } else {
        \\        Some(1.0)
        \\    }
        \\    return 0
        \\}
    ;
    const coalesce_file = try db.addWorkspaceFile("/flow/coalesce_unknown.cj", coalesce_src, .{});
    var block_state: TestSink = undefined;
    block_state.init();
    defer block_state.deinit();
    try runFlowRuleAllItems(&db, coalesce_file, coalesce_src, &block_state, unreachable_block_in_expression_rule_id, onFlowUnreachableBlockInExpression);
    try std.testing.expectEqual(@as(usize, 0), block_state.out.items.len);
    var expr_state: TestSink = undefined;
    expr_state.init();
    defer expr_state.deinit();
    try runFlowRuleAllItems(&db, coalesce_file, coalesce_src, &expr_state, unused_expression_rule_id, onFlowUnusedExpression);
    try std.testing.expectEqual(@as(usize, 2), expr_state.out.items.len);
}

test "opencj::unused_operator_result 复合赋值后局部常量传播覆盖后续运算" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\main() {
        \\    var v = 1
        \\    v += 1
        \\    v >> 2
        \\    v + 1
        \\    v ** 2
        \\    v * 3
        \\    -v
        \\    0
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/compound_operator.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unused_operator_result_rule_id, onFlowUnusedOperatorResult);
    try std.testing.expectEqual(@as(usize, 5), state.out.items.len);
    const expected_ops = [_][]const u8{ "'>>'", "'+'", "'**'", "'*'", "'-'" };
    for (state.out.items, expected_ops) |diag, suffix| {
        try std.testing.expect(std.mem.endsWith(u8, diag.message, suffix));
    }
}

test "opencj::unused_variable 跳过数组 for-in 与类构造器初始化并保留单绑定模式选择器" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\struct T {}
        \\class A {}
        \\main() {
        \\    var x: T = T()
        \\    match (x) {
        \\        case T => ()
        \\    }
        \\    let y = A()
        \\    for (i in [1]) {
        \\        println("a")
        \\    }
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/unused_exempt_shape.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unused_variable_rule_id, onFlowUnusedVariable);
    try std.testing.expectEqual(@as(usize, 1), state.out.items.len);
    try std.testing.expectEqualStrings("unused variable:'x'", state.out.items[0].message);
}

test "opencj::unused_expression 覆盖元组下标、不可反驳 let 选择器与发散数组前常量" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func f() {
        \\    (1, 2)[1]
        \\    if (let k <- "123") {
        \\    }
        \\    let a = [1, 2, throw Exception(), 3]
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/unused_expr_shape.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unused_expression_rule_id, onFlowUnusedExpression);
    try std.testing.expectEqual(@as(usize, 4), state.out.items.len);
    for (state.out.items) |diag| {
        try std.testing.expectEqualStrings("unused expression", diag.message);
    }
}

test "unreachable_pattern_chir 处理常量守卫后续分支与元组匹配分支" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func f(): Int64 {
        \\    match (0) {
        \\        case 0 where false => 1
        \\        case 0 where true => 2
        \\        case _ => 3
        \\    }
        \\    let x = match ((true, true)) {
        \\        case (true, false) => 0
        \\        case (true, _) => 1
        \\        case (_, _) => 2
        \\    }
        \\    x
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/pattern_guard_tuple.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unreachable_pattern_chir_rule_id, onFlowUnreachablePatternChir);
    try std.testing.expectEqual(@as(usize, 5), state.out.items.len);
}

test "unreachable_block_in_expression 处理空块与 Option 模式失配" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const core_src =
        \\package std.core
        \\public enum Option<T> {
        \\    Some(T)
        \\    | None
        \\}
    ;
    _ = try db.addWorkspaceFile("/std/core/core.cj", core_src, .{});
    const src =
        \\package app
        \\import std.core.*
        \\func f() {
        \\    var a = 1
        \\    if (a == 2) {} else { a = 3 }
        \\    var x: Option<Int64> = Option<Int64>.None
        \\    if (let Some(v) <- x) {} else {}
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/if_block_shape.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unreachable_block_in_expression_rule_id, onFlowUnreachableBlockInExpression);
    try std.testing.expectEqual(@as(usize, 2), state.out.items.len);
}

test "unreachable_expression 处理可选成员空合并左值为 Some" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const core_src =
        \\package std.core
        \\public enum Option<T> {
        \\    Some(T)
        \\    | None
        \\}
    ;
    _ = try db.addWorkspaceFile("/std/core/core.cj", core_src, .{});
    const src =
        \\package app
        \\import std.core.*
        \\class C {
        \\    var x: Int64
        \\    init(y: Int64) { x = y }
        \\}
        \\main(): Int64 {
        \\    var cq: ?C = C(1)
        \\    cq?.x = 5
        \\    let z = cq?.x ?? 0
        \\    return z
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/optional_coalesce_field.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unreachable_expression_rule_id, onFlowUnreachableExpression);
    try std.testing.expectEqual(@as(usize, 1), state.out.items.len);
    const zero_pos: u32 = @intCast(std.mem.indexOf(u8, src, "?? 0").? + 3);
    try std.testing.expectEqual(zero_pos, state.out.items[0].range.start);
}

test "opencj::unused_variable 区分可变与不可变构造器和 throw 初值" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\class A {}
        \\func f() {
        \\    var a = A()
        \\    let b = A()
        \\    var u: Unit = throw Exception()
        \\    let e = throw Exception()
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/ctor_init_shape.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unused_variable_rule_id, onFlowUnusedVariable);
    try std.testing.expectEqual(@as(usize, 2), state.out.items.len);
    try std.testing.expectEqualStrings("unused variable:'a'", state.out.items[0].message);
    try std.testing.expectEqualStrings("unused variable:'u'", state.out.items[1].message);
}

test "opencj::unused_variable 对带绑定与不可达类型模式的选择器计入有效读取" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\interface I {}
        \\struct A <: I {}
        \\open class B {}
        \\class C <: B {}
        \\func f() {
        \\    let x = (1, (1, A()))
        \\    match (x) {
        \\        case _: (Int64, (Int64, I)) => ()
        \\        case _ => ()
        \\    }
        \\    let y: C = C()
        \\    match (y) {
        \\        case foo: B => foo
        \\        case _ => ()
        \\    }
        \\    let z: Int64 = 1
        \\    match (z) {
        \\        case _: Int64 => ()
        \\        case _ => ()
        \\    }
        \\    let w: UInt32 = 0
        \\    match (w) {
        \\        case a: UInt32 => 0
        \\        case _ => 1
        \\    }
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/type_pattern_selector_shape.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unused_variable_rule_id, onFlowUnusedVariable);
    try std.testing.expectEqual(@as(usize, 2), state.out.items.len);
    try std.testing.expectEqualStrings("unused variable:'z'", state.out.items[0].message);
    try std.testing.expectEqualStrings("unused variable:'w'", state.out.items[1].message);
}

test "unreachable_pattern_chir 跳过 as 表达式与类型模式下的常量匹配" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const core_src =
        \\package std.core
        \\public enum Option<T> {
        \\    Some(T)
        \\    | None
        \\}
    ;
    _ = try db.addWorkspaceFile("/std/core/core.cj", core_src, .{});
    const src =
        \\package app
        \\import std.core.*
        \\func f() {
        \\    let v: Any = Int8(-1)
        \\    match (v as Int8) {
        \\        case Some(x) => ()
        \\        case _ => ()
        \\    }
        \\    match (true) {
        \\        case _: Int64 => ()
        \\        case _ => ()
        \\    }
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/as_selector_shape.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unreachable_pattern_chir_rule_id, onFlowUnreachablePatternChir);
    try std.testing.expectEqual(@as(usize, 0), state.out.items.len);
}

test "opencj::unused_expression 跳过含控制转移的语句表达式" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func f(): Int64 {
        \\    Int64(return 1)
        \\}
        \\main(): Int64 {
        \\    return f()
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/diverging_typeconv.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unused_expression_rule_id, onFlowUnusedExpression);
    try std.testing.expectEqual(@as(usize, 0), state.out.items.len);
}

test "opencj::unused_function 与 lambda 诊断范围覆盖声明前缀与 init 关键字" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\struct S {
        \\    init() { let x = 1 }
        \\}
        \\@Deprecated["old"]
        \\private func annotated(): Unit {}
        \\func caller(): Unit {
        \\    { => 1 }
        \\    let x = 1
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/unused_ranges.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unused_function_rule_id, onFlowUnusedFunction);
    var saw_init = false;
    var saw_annotated = false;
    var saw_lambda = false;
    for (state.out.items) |diag| {
        if (std.mem.eql(u8, diag.message, "unused function:'init'")) {
            try std.testing.expectEqualStrings("init", src[diag.range.start..diag.range.end]);
            saw_init = true;
        } else if (std.mem.eql(u8, diag.message, "unused function:'annotated'")) {
            try std.testing.expectEqualStrings("private func annotated", src[diag.range.start..diag.range.end]);
            saw_annotated = true;
        } else if (std.mem.eql(u8, diag.message, "unused function:'$lambda'")) {
            try std.testing.expectEqualStrings("{", src[diag.range.start..diag.range.end]);
            saw_lambda = true;
        }
    }
    try std.testing.expect(saw_init);
    try std.testing.expect(saw_annotated);
    try std.testing.expect(saw_lambda);
}

test "opencj::unused_function_main 在注解文本包含 main 时仍定位到 main 关键字" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{ .module = .{ .output_kind = .lib } });
    defer db.deinit();
    const src = "@Deprecated[\"main\"]\nmain(): Unit {}\n";
    const file = try db.addWorkspaceFile("/flow/main_range.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unused_function_main_rule_id, onFlowUnusedFunctionMain);
    try std.testing.expectEqual(@as(usize, 1), state.out.items.len);
    try std.testing.expectEqualStrings("unused function:'main'", state.out.items[0].message);
    try std.testing.expectEqualStrings("main", src[state.out.items[0].range.start..state.out.items[0].range.end]);
}

test "opencj::unused_operator_result 忽略注释中的运算符文本并定位真实运算符" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func f(): Unit {
        \\    let a: Int64 = 1
        \\    let b: Int64 = 2
        \\    a /* + */ + b
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/op_comment.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unused_operator_result_rule_id, onFlowUnusedOperatorResult);
    try std.testing.expectEqual(@as(usize, 1), state.out.items.len);
    const real_plus: u32 = @intCast(std.mem.lastIndexOf(u8, src, "+").?);
    try std.testing.expectEqual(common.TextRange{ .start = real_plus, .end = real_plus + 1 }, state.out.items[0].range);
}

test "flow 规则在通用分配器下释放临时切片且常量模式与守卫求值无悬垂" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func f(x: Int64): Int64 {
        \\    let flag = true
        \\    let unused = 1
        \\    match (x) {
        \\        case 1 where flag => 10
        \\        case 2 => 20
        \\        case _ => 30
        \\    }
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/gpa_match.cj", src, .{});
    const config: Config = .{};
    const directives: DirectiveStore = .{};
    const registry = RuleRegistry.init(registry_mod.builtinRules());
    var file_cache = context_mod.FileLintCache.init(gpa);
    defer file_cache.deinit();
    var out: std.ArrayListUnmanaged(common.Diagnostic) = .empty;
    var sink = Sink{
        .alloc = gpa,
        .config = &config,
        .directives = &directives,
        .rules = &registry,
        .out = &out,
        .db = &db,
    };
    defer sink.deinit();
    const lint_ctx: LintContext = .{
        .db = &db,
        .alloc = gpa,
        .config = &config,
        .rules = &registry,
        .directives = &directives,
        .sink = &sink,
        .file_cache = &file_cache,
    };
    const lowered = try db.lower(file);
    var state_marker: u8 = 0;
    for (0..lowered.lowered_items.len) |idx| {
        const item = common.ItemId.fromIndex(@intCast(idx));
        const view = (try lint_ctx.flowView(file, item)) orelse continue;
        var rc: RuleContext = .{
            .alloc = gpa,
            .lint_ctx = &lint_ctx,
            .sink = &sink,
            .config = &config,
            .rules = &registry,
            .rule_id = unused_variable_rule_id,
            .phase = .flow,
            .file = file,
            .version = 0,
            .item = item,
            .source_text = src,
            .state = @ptrCast(&state_marker),
        };
        try onFlowUnusedVariable(&rc, &state_marker, view);
        rc.rule_id = unused_expression_rule_id;
        try onFlowUnusedExpression(&rc, &state_marker, view);
        rc.rule_id = unreachable_pattern_chir_rule_id;
        try onFlowUnreachablePatternChir(&rc, &state_marker, view);
    }
}

test "opencj::unused_variable 报告顶层 let、类型标注 let 与 var 绑定" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\package app
        \\let top_let = 1
        \\let top_typed: Int64 = 2
        \\var top_var = 3
        \\let used = 4
        \\func f(): Int64 {
        \\    used
        \\}
        \\
    ;
    const file = try db.addWorkspaceFile("/flow/top_level_unused.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unused_variable_rule_id, onFlowUnusedVariable);
    try std.testing.expectEqual(@as(usize, 3), state.out.items.len);
    try std.testing.expectEqualStrings("unused variable:'top_let'", state.out.items[0].message);
    try std.testing.expectEqualStrings("unused variable:'top_typed'", state.out.items[1].message);
    try std.testing.expectEqualStrings("unused variable:'top_var'", state.out.items[2].message);
}

test "activeItem 按精确长度释放 inactive 切片（GPA 检测）" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func f(): Unit {
        \\    @When[os == "Windows"]
        \\    @M()
        \\    @When[os == "Windows"]
        \\    @M()
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/active_item_when.cj", src, .{});
    const config: Config = .{};
    const directives: DirectiveStore = .{};
    const registry = RuleRegistry.init(registry_mod.builtinRules());
    var out: std.ArrayListUnmanaged(common.Diagnostic) = .empty;
    var sink = Sink{
        .alloc = gpa,
        .config = &config,
        .directives = &directives,
        .rules = &registry,
        .out = &out,
        .db = &db,
    };
    defer sink.deinit();
    const lint_ctx: LintContext = .{
        .db = &db,
        .alloc = gpa,
        .config = &config,
        .rules = &registry,
        .directives = &directives,
        .sink = &sink,
    };
    var marker: u8 = 0;
    var rc: RuleContext = .{
        .alloc = gpa,
        .lint_ctx = &lint_ctx,
        .sink = &sink,
        .config = &config,
        .rules = &registry,
        .rule_id = unused_variable_rule_id,
        .phase = .flow,
        .file = file,
        .version = 0,
        .item = common.ItemId.fromIndex(0),
        .source_text = src,
        .state = @ptrCast(&marker),
    };
    const active = (try activeItem(&rc, &lint_ctx)) orelse return error.TestUnexpectedResult;
    defer active.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 2), active.inactive.len);
}

test "opencj::unused_operator_result 不折叠包级可变全局赋值后的运算" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\var g: Int64 = 0
        \\func f(): Unit {
        \\    g = 1
        \\    g + 1
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/global_var_flow.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unused_operator_result_rule_id, onFlowUnusedOperatorResult);
    try std.testing.expectEqual(@as(usize, 0), state.out.items.len);
}

test "一元负字面量归为未使用运算符结果，丢弃 VArray 字面量归为未使用表达式" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func f(): Unit {
        \\    -1
        \\    VArray<Int64, $2>(1, 2)
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/unary_literal_varray.cj", src, .{});
    var op_state: TestSink = undefined;
    op_state.init();
    defer op_state.deinit();
    try runFlowRuleAllItems(&db, file, src, &op_state, unused_operator_result_rule_id, onFlowUnusedOperatorResult);
    try std.testing.expectEqual(@as(usize, 1), op_state.out.items.len);
    try std.testing.expectEqualStrings("unused result of the operator:'-'", op_state.out.items[0].message);

    var expr_state: TestSink = undefined;
    expr_state.init();
    defer expr_state.deinit();
    try runFlowRuleAllItems(&db, file, src, &expr_state, unused_expression_rule_id, onFlowUnusedExpression);
    try std.testing.expectEqual(@as(usize, 1), expr_state.out.items.len);
    const varray_pos: u32 = @intCast(std.mem.indexOf(u8, src, "VArray<Int64, $2>(1, 2)").?);
    try std.testing.expectEqual(common.TextRange{ .start = varray_pos, .end = varray_pos + @as(u32, @intCast("VArray<Int64, $2>(1, 2)".len)) }, expr_state.out.items[0].range);
    try std.testing.expectEqualStrings("unused expression", expr_state.out.items[0].message);
}

test "PatternEvalBridge 按值移动后回调仍使用自身局部常量环境" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func f(): Unit {
        \\    let flag = true
        \\    match (1) {
        \\        case 1 where flag => ()
        \\        case _ => ()
        \\    }
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/bridge_move.cj", src, .{});
    const lowered = try db.lower(file);
    const item = common.ItemId.fromIndex(0);
    var arena = std.heap.ArenaAllocator.init(gpa);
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
        .db = &db,
    };
    defer sink.deinit();
    const lint_ctx: LintContext = .{
        .db = &db,
        .alloc = alloc,
        .config = &config,
        .rules = &registry,
        .directives = &directives,
        .sink = &sink,
    };
    const view = (try lint_ctx.flowView(file, item)) orelse return error.TestUnexpectedResult;
    var match_expr: ?*const common.HirExpr = null;
    var guard_expr: ?*const common.HirExpr = null;
    for (lowered.lowered_items[item.index()].exprs) |expr| {
        if (expr.* != .match_expr) continue;
        match_expr = expr;
        for (expr.match_expr.cases) |mc| switch (mc) {
            .pattern => |pc| if (pc.guard) |g| {
                guard_expr = g;
            },
            .expr => {},
        };
    }
    const match_g = match_expr orelse return error.TestUnexpectedResult;
    const guard_g = guard_expr orelse return error.TestUnexpectedResult;
    var bridge = try PatternEvalBridge.init(view, &lint_ctx, file, item, match_g.range().start);
    var moved = bridge;
    bridge.locals = &.{};
    defer moved.deinit();
    const value = try PatternEvalBridge.evalExpr(@ptrCast(&moved), guard_g);
    try std.testing.expect(value != null and value.? == .bool_ and value.?.bool_);
}

test "unreachable_block_in_expression 不将包级可变全局赋值与空数组 for-in 判为不可达" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const global_src =
        \\var g: Bool = false
        \\func f(): Int64 {
        \\    g = true
        \\    if (g) {
        \\        return 1
        \\    } else {
        \\        return 2
        \\    }
        \\}
    ;
    const global_file = try db.addWorkspaceFile("/flow/global_if_unreachable.cj", global_src, .{});
    var global_state: TestSink = undefined;
    global_state.init();
    defer global_state.deinit();
    try runFlowRuleAllItems(&db, global_file, global_src, &global_state, unreachable_block_in_expression_rule_id, onFlowUnreachableBlockInExpression);
    try std.testing.expectEqual(@as(usize, 0), global_state.out.items.len);

    const for_src =
        \\func f(): Unit {
        \\    for (i in []) {
        \\        return
        \\    }
        \\}
    ;
    const for_file = try db.addWorkspaceFile("/flow/empty_array_for_unreachable.cj", for_src, .{});
    var for_state: TestSink = undefined;
    for_state.init();
    defer for_state.deinit();
    try runFlowRuleAllItems(&db, for_file, for_src, &for_state, unreachable_block_in_expression_rule_id, onFlowUnreachableBlockInExpression);
    try std.testing.expectEqual(@as(usize, 0), for_state.out.items.len);
}

test "unreachable_block_in_expression 报告常量守卫为真后的后续 match 分支与模式绑定守卫" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\enum A {
        \\    | I1(Int64)
        \\    | I2
        \\}
        \\func f(): Int64 {
        \\    match (0) {
        \\        case 0 where true => 1
        \\        case _ => 2
        \\    }
        \\}
        \\func g(): Int64 {
        \\    match (A.I1(3)) {
        \\        case I1(m) where m >= 0 => 1
        \\        case I2 => 2
        \\        case _ => 3
        \\    }
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/match_guard_unreachable.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runFlowRuleAllItems(&db, file, src, &state, unreachable_block_in_expression_rule_id, onFlowUnreachableBlockInExpression);
    try std.testing.expectEqual(@as(usize, 3), state.out.items.len);
    for (state.out.items) |diag| {
        try std.testing.expectEqualStrings(unreachable_pattern_chir_rule_id, diag.id.?);
    }
}
