// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 函数项与 lambda 体控制流图构建：基本块、分支边、控制表达式产生的分支节点与发散终止子。

const std = @import("std");
const common = @import("common");
const frontend = @import("frontend");
const analysis = @import("analysis");
const throw_analysis_mod = @import("throw_analysis.zig");

/// 基本块句柄，按图内创建顺序编号。
pub const BlockId = enum(u32) {
    _,

    /// 无效块句柄。
    pub const invalid: BlockId = fromIndex(std.math.maxInt(u32));

    /// 由 0 基下标构造块句柄。
    pub inline fn fromIndex(idx: u32) BlockId {
        return @fromBackingInt(@intCast(idx));
    }

    /// 返回块在 `Cfg.blocks` 中的下标。
    pub inline fn index(self: BlockId) u32 {
        return @backingInt(self);
    }

    /// 判定两个块句柄是否相等。
    pub inline fn eql(a: BlockId, b: BlockId) bool {
        return a == b;
    }
};

/// 图根对应的声明形态。
pub const GraphKind = enum(u8) {
    func,
    main,
    init,
    finalizer,
    primary_ctor,
    accessor,
    lambda,
    other,
};

/// 基本块的来源分类。
pub const BlockSource = enum(u8) {
    entry,
    statement,
    if_then,
    if_else,
    match_case,
    while_body,
    do_while_body,
    for_body,
    try_body,
    catch_clause,
    handle_clause,
    finally_block,
    unreachable_tail,
    subexpression,
};

/// 基本块之间边的关系。
pub const EdgeKind = enum(u8) {
    fallthrough,
    true_branch,
    false_branch,
    case_branch,
    loop_back,
    exception,
    normal,
    /// `break`/`continue` 控制转移边，指向所属循环的退出块或循环头块。
    jump,
};

/// 基本块终止子的分类。
pub const TerminatorKind = enum(u8) {
    fallthrough,
    branch,
    return_,
    throw_,
    jump,
    diverge,
    @"unreachable",
};

/// 基本块终止描述。
pub const Terminator = struct {
    kind: TerminatorKind = .fallthrough,
    expr: ?*const common.HirExpr = null,
    range: common.TextRange = .zero,
    /// 是否因 `return`、`throw`、`jump`、返回 `Nothing` 的调用或结构化发散而不再有后继。
    diverging: bool = false,
};

/// 基本块后继边。
pub const Edge = struct {
    to: BlockId,
    kind: EdgeKind,
};

/// 单个基本块，包含直接归属的语句、终止描述、前后驱边及控制表达式指针。
pub const Block = struct {
    id: BlockId,
    graph: u32,
    range: common.TextRange,
    source: BlockSource,
    stmts: []const common.HirStmt = &.{},
    terminator: Terminator = .{},
    successors: []const Edge = &.{},
    predecessors: []const BlockId = &.{},
    /// 本块末尾控制表达式（如 `if_expr`、`match_expr` 或发散表达式）；普通语句块为 `null`。
    control_expr: ?*const common.HirExpr = null,
    /// 本块来源语句块；仅入口、分支体语句块与 `try` 语句块填充。
    block_expr: ?*const common.BlockExpr = null,
    /// 按 cjc `UnreachableBlockElimination` 口径（结构边与布尔字面量分支）可达。
    dce_reachable: bool = false,
};

/// 分支节点分类。
pub const BranchKind = enum(u8) {
    if_branch,
    while_loop,
    do_while_loop,
    for_in_loop,
    match_case,
    logical_and,
    logical_or,
    coalescing,
    optional_chain,
    try_clause,
};

/// 分支节点描述，连接控制表达式、条件、守卫与可达目标块。
pub const Branch = struct {
    graph: u32,
    /// 分支条件所在的基本块；用于常量域将分支判定与块入口状态关联。
    block: ?BlockId = null,
    kind: BranchKind,
    /// 诊断消息中使用的关键字，例如 `if`、`while`、`for`、`case` 或空串。
    keyword: []const u8,
    expr: *const common.HirExpr,
    condition: ?*const common.HirExpr = null,
    guard: ?*const common.HirExpr = null,
    then_block: ?BlockId = null,
    else_block: ?BlockId = null,
    then_range: ?common.TextRange = null,
    else_range: ?common.TextRange = null,
    body_range: ?common.TextRange = null,
    case_index: ?u32 = null,
};

/// 单张控制流图的入口与块、分支切片范围。
pub const Graph = struct {
    kind: GraphKind,
    root_hir: common.HirId,
    decl_range: common.TextRange,
    body: *const common.BlockExpr,
    entry: BlockId,
    block_start: u32,
    block_count: u32,
    branch_start: u32,
    branch_count: u32,
};

/// 单个顶层声明项内全部函数项与 lambda 的控制流图集合。
pub const Cfg = struct {
    file: common.FileId,
    item: common.ItemId,
    graphs: []const Graph,
    blocks: []const Block,
    branches: []const Branch,

    /// 判断给定字节位置所在的最内层基本块是否按 DCE 口径可达；无基本块时返回 `true`。
    pub fn dceReachableAt(self: *const Cfg, offset: u32) bool {
        var best: ?*const Block = null;
        for (self.blocks) |*block| {
            if (offset < block.range.start or offset > block.range.end) continue;
            if (best) |current| {
                if (block.range.len() < current.range.len()) best = block;
            } else {
                best = block;
            }
        }
        const block = best orelse return true;
        return block.dce_reachable;
    }
};

/// 收集到的可调用体描述；在构建阶段排序后依次生成控制流图。
const BodyDesc = struct {
    kind: GraphKind,
    root_hir: common.HirId,
    decl_range: common.TextRange,
    body: *const common.BlockExpr,
};

/// 构建阶段的可变基本块。
const BlockBuild = struct {
    graph: u32,
    range: common.TextRange,
    source: BlockSource,
    stmts: std.ArrayListUnmanaged(common.HirStmt) = .empty,
    edges: std.ArrayListUnmanaged(Edge) = .empty,
    terminator: Terminator = .{},
    control_expr: ?*const common.HirExpr = null,
    block_expr: ?*const common.BlockExpr = null,
};

/// 构建期上下文。
/// 循环控制转移目标块（`continue` 与 `break` 对应的块）。
const LoopTarget = struct {
    continue_block: BlockId,
    break_block: BlockId,
};

const Builder = struct {
    alloc: std.mem.Allocator,
    db: *analysis.Database,
    file: common.FileId,
    tc: ?*const analysis.ItemTypeckData,
    blocks: std.ArrayListUnmanaged(BlockBuild) = .empty,
    graphs: std.ArrayListUnmanaged(Graph) = .empty,
    branches: std.ArrayListUnmanaged(Branch) = .empty,
    /// 当前正在降低的嵌套循环栈（栈顶为最内层循环）。
    loop_stack: std.ArrayListUnmanaged(LoopTarget) = .empty,
    /// 非活跃 `@When` 声明区间；整体落在其中的语句与控制体不参与 CFG。
    inactive_ranges: []const common.TextRange = &.{},
};

/// 判断区间是否完整落在任一非活跃区间内。
inline fn rangeInsideInactive(ranges: []const common.TextRange, range: common.TextRange) bool {
    for (ranges) |outer| {
        if (outer.start <= range.start and range.end <= outer.end) return true;
    }
    return false;
}

/// 新建基本块并返回其句柄。
fn newBlock(
    b: *Builder,
    graph: u32,
    range: common.TextRange,
    source: BlockSource,
    control_expr: ?*const common.HirExpr,
    block_expr: ?*const common.BlockExpr,
) !BlockId {
    const id = BlockId.fromIndex(@intCast(b.blocks.items.len));
    try b.blocks.append(b.alloc, .{
        .graph = graph,
        .range = range,
        .source = source,
        .control_expr = control_expr,
        .block_expr = block_expr,
    });
    return id;
}

/// 设置基本块终止子。
fn setTerminator(
    b: *Builder,
    block: BlockId,
    kind: TerminatorKind,
    expr: ?*const common.HirExpr,
    range: common.TextRange,
    diverging: bool,
) void {
    const block_build = &b.blocks.items[block.index()];
    block_build.terminator = .{
        .kind = kind,
        .expr = expr,
        .range = range,
        .diverging = diverging,
    };
}

/// 追加一条从 `from` 指向 `to` 的边。
fn addEdge(b: *Builder, from: BlockId, to: BlockId, kind: EdgeKind) !void {
    try b.blocks.items[from.index()].edges.append(b.alloc, .{ .to = to, .kind = kind });
}

/// 查找表达式树中首个 `break`/`continue` 跳转节点；不进入 lambda 体。
fn findFirstJumpExpr(expr: *const common.HirExpr) ?*const common.HirExpr {
    switch (expr.*) {
        .jump => return expr,
        .lambda => return null,
        .block => |*blk| return findFirstJumpInBlock(blk),
        else => {},
    }
    const Ctx = struct {
        found: ?*const common.HirExpr = null,

        /// 在子表达式中查找首个 `break`/`continue` 跳转节点。
        fn visit(raw: *@This(), child: *const common.HirExpr) anyerror!void {
            if (raw.found != null) return;
            raw.found = findFirstJumpExpr(child);
        }
    };
    var ctx: Ctx = .{};
    forEachChildExpr(expr, &ctx, Ctx.visit) catch {};
    return ctx.found;
}

/// 查找语句块内按求值顺序出现的首个 `break`/`continue` 跳转节点。
fn findFirstJumpInBlock(block: *const common.BlockExpr) ?*const common.HirExpr {
    for (block.stmts) |stmt| {
        const found = switch (stmt) {
            .expr => |es| findFirstJumpExpr(es.value),
            .binding => |b| if (b.init) |init| findFirstJumpExpr(init) else null,
            .item => null,
        };
        if (found != null) return found;
    }
    if (block.tail) |tail| return findFirstJumpExpr(tail);
    return null;
}

/// 按 `JumpOp` 返回当前最内层循环对应的控制转移目标块；不在循环内返回 `null`。
fn jumpTargetBlock(b: *const Builder, op: common.JumpOp) ?BlockId {
    if (b.loop_stack.items.len == 0) return null;
    const top = b.loop_stack.items[b.loop_stack.items.len - 1];
    return switch (op) {
        .break_ => top.break_block,
        .continue_ => top.continue_block,
    };
}

/// 若表达式包含 `break`/`continue`，从 `from` 向对应循环目标块追加跳转边。
fn addJumpEdge(b: *Builder, from: BlockId, expr: *const common.HirExpr) !void {
    const jump_expr = findFirstJumpExpr(expr) orelse return;
    const jump = switch (jump_expr.*) {
        .jump => |j| j,
        else => return,
    };
    const target = jumpTargetBlock(b, jump.op) orelse return;
    for (b.blocks.items[from.index()].edges.items) |edge| {
        if (edge.to.index() == target.index() and edge.kind == .jump) return;
    }
    try addEdge(b, from, target, .jump);
}

/// 追加一个分支节点。
fn addBranch(b: *Builder, branch: Branch) !void {
    try b.branches.append(b.alloc, branch);
}

/// 计算控制表达式之后的延续块区间。
fn continuationRange(expr_range: common.TextRange, container_range: common.TextRange) common.TextRange {
    if (expr_range.end >= container_range.end) return .{ .start = container_range.end, .end = container_range.end };
    return .{ .start = expr_range.end, .end = container_range.end };
}

/// 把语句块合并为一个区间。
fn blockRangeOf(block: *const common.BlockExpr) common.TextRange {
    return block.range;
}

/// 判断表达式是否为返回 `Nothing` 类型的调用，此类调用作为发散终止子。
fn isNothingCall(b: *const Builder, expr: *const common.HirExpr) bool {
    return isNothingCallTyped(b.db, b.tc, expr);
}

/// 按类型检查产物判断调用表达式是否返回 `Nothing` 类型。
fn isNothingCallTyped(db: *analysis.Database, tc: ?*const analysis.ItemTypeckData, expr: *const common.HirExpr) bool {
    if (expr.* != .call) return false;
    const tc_ptr = tc orelse return false;
    const ty = tc_ptr.typeOf(expr.id()) orelse return false;
    return switch (db.types.get(ty)) {
        .prim => |prim| prim == .nothing,
        else => false,
    };
}

/// 判断表达式求值是否必然以控制转移结束（不进入 lambda 体，不将短路右侧视为必然求值）。
pub fn exprAlwaysDiverges(db: *analysis.Database, tc: ?*const analysis.ItemTypeckData, expr: *const common.HirExpr) bool {
    switch (expr.*) {
        .return_expr, .throw_expr, .jump => return true,
        .lambda => return false,
        .block => |blk| {
            for (blk.stmts) |stmt| switch (stmt) {
                .expr => |es| if (exprAlwaysDiverges(db, tc, es.value)) return true,
                .binding => |b| if (b.init) |init| if (exprAlwaysDiverges(db, tc, init)) return true,
                .item => {},
            };
            if (blk.tail) |tail| return exprAlwaysDiverges(db, tc, tail);
            return false;
        },
        .if_expr => |ie| {
            if (exprAlwaysDiverges(db, tc, ie.condition)) return true;
            const else_branch = ie.else_branch orelse return false;
            return blockAlwaysDiverges(db, tc, ie.then_branch) and exprAlwaysDiverges(db, tc, else_branch);
        },
        .call => |c| {
            if (isNothingCallTyped(db, tc, expr)) return true;
            if (exprAlwaysDiverges(db, tc, c.callee)) return true;
            for (c.args) |arg| if (exprAlwaysDiverges(db, tc, arg.value)) return true;
            return false;
        },
        .field => |f| return exprAlwaysDiverges(db, tc, f.base),
        .optional => |o| return exprAlwaysDiverges(db, tc, o.operand),
        .index => |idx| {
            if (exprAlwaysDiverges(db, tc, idx.base)) return true;
            for (idx.indices) |*ix| if (exprAlwaysDiverges(db, tc, ix)) return true;
            return false;
        },
        .inc_dec => |id_e| return exprAlwaysDiverges(db, tc, id_e.operand),
        .unary => |u| return exprAlwaysDiverges(db, tc, u.operand),
        .binary => |bin| {
            if (exprAlwaysDiverges(db, tc, bin.lhs)) return true;
            if (bin.op == .logical_and or bin.op == .logical_or or bin.op == .coalescing) return false;
            return exprAlwaysDiverges(db, tc, bin.rhs);
        },
        .assign => |asg| {
            if (asg.op == .assign) {
                // 普通赋值先求值右侧，再求值左侧。
                if (exprAlwaysDiverges(db, tc, asg.rhs)) return true;
                return exprAlwaysDiverges(db, tc, asg.lhs);
            }
            if (exprAlwaysDiverges(db, tc, asg.lhs)) return true;
            return exprAlwaysDiverges(db, tc, asg.rhs);
        },
        .range_expr => |r| {
            if (r.start) |s| if (exprAlwaysDiverges(db, tc, s)) return true;
            if (r.end) |e| if (exprAlwaysDiverges(db, tc, e)) return true;
            if (r.step) |st| if (exprAlwaysDiverges(db, tc, st)) return true;
            return false;
        },
        .is_expr => |ie| return exprAlwaysDiverges(db, tc, ie.operand),
        .as_expr => |ae| return exprAlwaysDiverges(db, tc, ae.operand),
        .type_conv => |tce| return exprAlwaysDiverges(db, tc, tce.value),
        .unsafe => |us| return blockAlwaysDiverges(db, tc, us.body),
        .synchronized => |sy| {
            if (exprAlwaysDiverges(db, tc, sy.mutex)) return true;
            return blockAlwaysDiverges(db, tc, sy.body);
        },
        .varray => |va| {
            for (va.args) |arg| if (exprAlwaysDiverges(db, tc, arg.value)) return true;
            return false;
        },
        .tuple_lit => |t| {
            for (t.elements) |*el| if (exprAlwaysDiverges(db, tc, el)) return true;
            return false;
        },
        .array_lit => |al| {
            for (al.elements) |el| if (exprAlwaysDiverges(db, tc, el.value)) return true;
            return false;
        },
        .let_destructor => |ld| return exprAlwaysDiverges(db, tc, ld.value),
        .spawn => |sp| {
            if (sp.context) |ctx| if (exprAlwaysDiverges(db, tc, ctx)) return true;
            return exprAlwaysDiverges(db, tc, sp.task);
        },
        .perform => |pf| return exprAlwaysDiverges(db, tc, pf.value),
        .resume_expr => |re| {
            if (re.value) |v| if (exprAlwaysDiverges(db, tc, v)) return true;
            if (re.modifier_value) |mv| if (exprAlwaysDiverges(db, tc, mv)) return true;
            return false;
        },
        .if_available => |ia| {
            for (ia.args) |arg| if (exprAlwaysDiverges(db, tc, arg.value)) return true;
            return false;
        },
        else => return false,
    }
}

/// 判断语句块顺序求值是否必然以控制转移结束。
fn blockAlwaysDiverges(db: *analysis.Database, tc: ?*const analysis.ItemTypeckData, block: *const common.BlockExpr) bool {
    for (block.stmts) |stmt| switch (stmt) {
        .expr => |es| if (exprAlwaysDiverges(db, tc, es.value)) return true,
        .binding => |b| if (b.init) |init| if (exprAlwaysDiverges(db, tc, init)) return true,
        .item => {},
    };
    if (block.tail) |tail| return exprAlwaysDiverges(db, tc, tail);
    return false;
}

/// 在表达式树中递归登记短路、空合并与可选链分支节点，并把控制表达式本身的分支信息写入可读记录。
fn scanExprBranches(b: *Builder, graph: u32, expr: *const common.HirExpr, cur: BlockId) !void {
    switch (expr.*) {
        .binary => |bin| {
            const kind: ?BranchKind = switch (bin.op) {
                .logical_and => .logical_and,
                .logical_or => .logical_or,
                .coalescing => .coalescing,
                else => null,
            };
            if (kind) |branch_kind| {
                try addBranch(b, .{
                    .graph = graph,
                    .block = cur,
                    .kind = branch_kind,
                    .keyword = "",
                    .expr = expr,
                    .condition = bin.lhs,
                    .then_range = bin.rhs.range(),
                    .body_range = expr.range(),
                });
            }
        },
        .assign => |asg| {
            const kind: ?BranchKind = switch (asg.op) {
                .logical_and_assign => .logical_and,
                .logical_or_assign => .logical_or,
                else => null,
            };
            if (kind) |branch_kind| {
                try addBranch(b, .{
                    .graph = graph,
                    .block = cur,
                    .kind = branch_kind,
                    .keyword = "",
                    .expr = expr,
                    .condition = asg.lhs,
                    .then_range = asg.rhs.range(),
                    .body_range = expr.range(),
                });
            }
        },
        .optional => |opt| {
            try addBranch(b, .{
                .graph = graph,
                .block = cur,
                .kind = .optional_chain,
                .keyword = "",
                .expr = expr,
                .condition = opt.operand,
                .then_range = expr.range(),
                .body_range = expr.range(),
            });
        },
        .if_expr => |ie| {
            try addBranch(b, .{
                .graph = graph,
                .block = cur,
                .kind = .if_branch,
                .keyword = "if",
                .expr = expr,
                .condition = ie.condition,
                .then_range = ie.then_branch.range,
                .else_range = if (ie.else_branch) |eb| eb.range() else null,
                .body_range = expr.range(),
            });
        },
        .match_expr => |me| {
            for (me.cases, 0..) |mc, i| switch (mc) {
                .pattern => |pc| try addBranch(b, .{
                    .graph = graph,
                    .block = cur,
                    .kind = .match_case,
                    .keyword = "case",
                    .expr = expr,
                    .condition = me.selector,
                    .guard = pc.guard,
                    .then_range = pc.body.range,
                    .body_range = pc.range,
                    .case_index = @intCast(i),
                }),
                .expr => |ec| try addBranch(b, .{
                    .graph = graph,
                    .block = cur,
                    .kind = .match_case,
                    .keyword = "case",
                    .expr = expr,
                    .condition = ec.value,
                    .then_range = ec.body.range,
                    .body_range = ec.range,
                    .case_index = @intCast(i),
                }),
            };
        },
        .while_expr => |we| {
            try addBranch(b, .{
                .graph = graph,
                .block = cur,
                .kind = .while_loop,
                .keyword = "while",
                .expr = expr,
                .condition = we.condition,
                .then_range = we.body.range,
                .body_range = expr.range(),
            });
        },
        .do_while_expr => |dw| {
            try addBranch(b, .{
                .graph = graph,
                .block = cur,
                .kind = .do_while_loop,
                .keyword = "do",
                .expr = expr,
                .condition = dw.condition,
                .then_range = dw.body.range,
                .body_range = expr.range(),
            });
        },
        .for_in_expr => |fi| {
            try addBranch(b, .{
                .graph = graph,
                .block = cur,
                .kind = .for_in_loop,
                .keyword = "for",
                .expr = expr,
                .condition = fi.iterable,
                .guard = fi.guard,
                .then_range = fi.body.range,
                .body_range = expr.range(),
            });
        },
        .try_expr => |te| {
            for (te.clauses) |cl| switch (cl) {
                .catch_ => |cc| try addBranch(b, .{
                    .graph = graph,
                    .block = cur,
                    .kind = .try_clause,
                    .keyword = "try",
                    .expr = expr,
                    .then_range = cc.body.range,
                    .body_range = cc.range,
                }),
                .handle => |hc| try addBranch(b, .{
                    .graph = graph,
                    .block = cur,
                    .kind = .try_clause,
                    .keyword = "handle",
                    .expr = expr,
                    .then_range = hc.body.range,
                    .body_range = hc.range,
                }),
            };
        },
        else => {},
    }
}

/// 遍历表达式直接子表达式并调用回调；不进入语句块内容与 lambda 体。
pub fn forEachChildExpr(expr: *const common.HirExpr, ctx: anytype, comptime callback: fn (@TypeOf(ctx), *const common.HirExpr) anyerror!void) anyerror!void {
    switch (expr.*) {
        .field => |f| try callback(ctx, f.base),
        .optional => |o| try callback(ctx, o.operand),
        .call => |c| {
            try callback(ctx, c.callee);
            for (c.args) |arg| try callback(ctx, arg.value);
            if (c.trailing_lambda) |tl| try callback(ctx, tl);
        },
        .index => |idx| {
            try callback(ctx, idx.base);
            for (idx.indices) |*ix| try callback(ctx, ix);
        },
        .inc_dec => |id_e| try callback(ctx, id_e.operand),
        .unary => |u| try callback(ctx, u.operand),
        .binary => |bin| {
            try callback(ctx, bin.lhs);
            try callback(ctx, bin.rhs);
        },
        .assign => |asg| {
            try callback(ctx, asg.lhs);
            try callback(ctx, asg.rhs);
        },
        .range_expr => |r| {
            if (r.start) |s| try callback(ctx, s);
            if (r.end) |e| try callback(ctx, e);
            if (r.step) |st| try callback(ctx, st);
        },
        .is_expr => |ie| try callback(ctx, ie.operand),
        .as_expr => |ae| try callback(ctx, ae.operand),
        .type_conv => |tc| try callback(ctx, tc.value),
        .varray => |va| {
            for (va.args) |arg| try callback(ctx, arg.value);
            if (va.trailing_lambda) |tl| try callback(ctx, tl);
        },
        .tuple_lit => |tl| {
            for (tl.elements) |*el| try callback(ctx, el);
        },
        .array_lit => |al| {
            for (al.elements) |el| try callback(ctx, el.value);
        },
        .let_destructor => |ld| try callback(ctx, ld.value),
        .if_expr => |ie| {
            try callback(ctx, ie.condition);
            if (ie.else_branch) |eb| try callback(ctx, eb);
        },
        .match_expr => |me| {
            if (me.selector) |sel| try callback(ctx, sel);
            for (me.cases) |mc| switch (mc) {
                .pattern => |pc| if (pc.guard) |g| try callback(ctx, g),
                .expr => |ec| try callback(ctx, ec.value),
            };
        },
        .while_expr => |we| try callback(ctx, we.condition),
        .do_while_expr => |dw| try callback(ctx, dw.condition),
        .for_in_expr => |fi| {
            try callback(ctx, fi.iterable);
            if (fi.guard) |g| try callback(ctx, g);
        },
        .try_expr => |te| {
            for (te.resources) |r| if (r.init) |ie| try callback(ctx, ie);
        },
        .throw_expr => |th| try callback(ctx, th.value),
        .return_expr => |ret| if (ret.value) |v| try callback(ctx, v),
        .spawn => |sp| {
            if (sp.context) |c| try callback(ctx, c);
            try callback(ctx, sp.task);
        },
        .synchronized => |sy| try callback(ctx, sy.mutex),
        .quote => |q| for (q.parts) |part| switch (part) {
            .token => {},
            .interpolation => |ip| try callback(ctx, ip),
        },
        .macro_call => |mc| if (mc.inner) |inner| try callback(ctx, inner),
        .if_available => |ia| for (ia.args) |arg| try callback(ctx, arg.value),
        .perform => |pf| try callback(ctx, pf.value),
        .resume_expr => |re| {
            if (re.value) |v| try callback(ctx, v);
            if (re.modifier_value) |mv| try callback(ctx, mv);
        },
        .str_interp => |si| for (si.parts) |part| switch (part) {
            .text => {},
            .interpolation => |ib| {
                for (ib.body.stmts) |stmt| switch (stmt) {
                    .expr => |es| try callback(ctx, es.value),
                    .binding => |b| if (b.init) |init| try callback(ctx, init),
                    .item => {},
                };
                if (ib.body.tail) |tail| try callback(ctx, tail);
            },
        },
        else => {},
    }
}

/// 带图号递归扫描表达式的回调上下文。
const ScanContext = struct {
    b: *Builder,
    graph: u32,
    block: BlockId,
};

/// 带图号的子表达式扫描回调。
fn scanWithGraph(ctx: *ScanContext, child: *const common.HirExpr) anyerror!void {
    try scanExprBranchesRecursive(ctx.b, ctx.graph, child, ctx.block);
}

/// 在表达式树中递归登记分支节点。
fn scanExprBranchesRecursive(b: *Builder, graph: u32, expr: *const common.HirExpr, cur: BlockId) std.mem.Allocator.Error!void {
    try scanExprBranches(b, graph, expr, cur);
    var ctx = ScanContext{ .b = b, .graph = graph, .block = cur };
    forEachChildExpr(expr, &ctx, scanWithGraph) catch return error.OutOfMemory;
}

/// 构建块内表达式语句的控制流并返回可能的延续块；发散或返回时返回 `null`。
fn processExprStmt(
    b: *Builder,
    graph: u32,
    stmt: common.HirStmt,
    cur: BlockId,
    container_range: common.TextRange,
) std.mem.Allocator.Error!?BlockId {
    const es = stmt.expr;
    switch (es.value.*) {
        .if_expr => return try emitIf(b, graph, es.value, cur, container_range),
        .match_expr => return try emitMatch(b, graph, es.value, cur, container_range),
        .while_expr => return try emitWhile(b, graph, es.value, cur, container_range),
        .do_while_expr => return try emitDoWhile(b, graph, es.value, cur, container_range),
        .for_in_expr => return try emitForIn(b, graph, es.value, cur, container_range),
        .try_expr => return try emitTry(b, graph, es.value, cur, container_range),
        .block => {
            const blk = &es.value.block;
            try b.blocks.items[cur.index()].stmts.append(b.alloc, stmt);
            const body_block = try newBlock(b, graph, blk.range, .statement, es.value, blk);
            try addEdge(b, cur, body_block, .fallthrough);
            const end = try lowerBlock(b, graph, blk, body_block, .statement);
            const cont = try newBlock(b, graph, continuationRange(es.value.range(), container_range), .statement, null, null);
            if (end) |e| try addEdge(b, e, cont, .fallthrough);
            return cont;
        },
        .return_expr, .throw_expr, .jump => {
            try b.blocks.items[cur.index()].stmts.append(b.alloc, stmt);
            try addJumpEdge(b, cur, es.value);
            switch (es.value.*) {
                .return_expr => |ret| if (ret.value) |ret_val| try scanExprBranchesRecursive(b, graph, ret_val, cur),
                .throw_expr => |th| try scanExprBranchesRecursive(b, graph, th.value, cur),
                else => {},
            }
            const kind: TerminatorKind = switch (es.value.*) {
                .return_expr => .return_,
                .throw_expr => .throw_,
                else => .jump,
            };
            setTerminator(b, cur, kind, es.value, es.value.range(), true);
            b.blocks.items[cur.index()].control_expr = es.value;
            return null;
        },
        else => {
            try b.blocks.items[cur.index()].stmts.append(b.alloc, stmt);
            try scanExprBranchesRecursive(b, graph, es.value, cur);
            if (isNothingCall(b, es.value) or exprAlwaysDiverges(b.db, b.tc, es.value)) {
                try addJumpEdge(b, cur, es.value);
                const kind: TerminatorKind = if (findFirstJumpExpr(es.value) != null) .jump else .diverge;
                setTerminator(b, cur, kind, es.value, es.value.range(), true);
                b.blocks.items[cur.index()].control_expr = es.value;
                return null;
            }
            return cur;
        },
    }
}

/// 处理单条语句并返回当前控制流所在的延续块；语句发散时返回 `null`。
fn processStmt(
    b: *Builder,
    graph: u32,
    stmt: common.HirStmt,
    cur: BlockId,
    container_range: common.TextRange,
) std.mem.Allocator.Error!?BlockId {
    switch (stmt) {
        .binding => |binding| {
            try b.blocks.items[cur.index()].stmts.append(b.alloc, stmt);
            if (binding.init) |init| {
                try scanExprBranchesRecursive(b, graph, init, cur);
                if (exprAlwaysDiverges(b.db, b.tc, init)) {
                    try addJumpEdge(b, cur, init);
                    const kind: TerminatorKind = if (findFirstJumpExpr(init) != null) .jump else .diverge;
                    setTerminator(b, cur, kind, init, init.range(), true);
                    b.blocks.items[cur.index()].control_expr = init;
                    return null;
                }
            }
            return cur;
        },
        .item => return cur,
        .expr => return try processExprStmt(b, graph, stmt, cur, container_range),
    }
}

/// 降低一个语句块到已有起始块，返回可达的末尾块；所有路径均已发散时返回 `null`。
fn lowerBlock(
    b: *Builder,
    graph: u32,
    block: *const common.BlockExpr,
    start_block: BlockId,
    source: BlockSource,
) std.mem.Allocator.Error!?BlockId {
    {
        const block_build = &b.blocks.items[start_block.index()];
        if (block_build.block_expr == null) block_build.block_expr = block;
        if (block_build.source == .entry or block_build.source == .statement) block_build.source = source;
        if (block_build.range.start > block_build.range.end or block_build.range.end == 0) block_build.range = block.range;
    }

    var cur: ?BlockId = start_block;
    var reachable_tail = true;
    var unreachable_block: ?BlockId = null;

    for (block.stmts) |stmt| {
        if (rangeInsideInactive(b.inactive_ranges, stmt.range())) continue;
        if (cur == null) {
            if (unreachable_block == null) {
                const stmt_range = stmt.range();
                const range: common.TextRange = .{ .start = stmt_range.start, .end = block.range.end };
                unreachable_block = try newBlock(b, graph, range, .unreachable_tail, null, null);
            }
            cur = unreachable_block;
            reachable_tail = false;
        }
        const next = try processStmt(b, graph, stmt, cur.?, block.range);
        if (next == null) {
            cur = null;
            unreachable_block = null;
            reachable_tail = false;
        } else {
            cur = next;
        }
    }

    if (block.tail) |tail| {
        if (cur == null) {
            if (unreachable_block == null) {
                unreachable_block = try newBlock(b, graph, .{ .start = tail.range().start, .end = block.range.end }, .unreachable_tail, tail, null);
            }
            cur = unreachable_block;
            reachable_tail = false;
        }
        const tail_cur = cur.?;
        switch (tail.*) {
            .if_expr => cur = try emitIf(b, graph, tail, tail_cur, block.range),
            .match_expr => cur = try emitMatch(b, graph, tail, tail_cur, block.range),
            .while_expr => cur = try emitWhile(b, graph, tail, tail_cur, block.range),
            .do_while_expr => cur = try emitDoWhile(b, graph, tail, tail_cur, block.range),
            .for_in_expr => cur = try emitForIn(b, graph, tail, tail_cur, block.range),
            .try_expr => cur = try emitTry(b, graph, tail, tail_cur, block.range),
            .return_expr, .throw_expr, .jump => {
                const kind: TerminatorKind = switch (tail.*) {
                    .return_expr => .return_,
                    .throw_expr => .throw_,
                    else => .jump,
                };
                try addJumpEdge(b, tail_cur, tail);
                switch (tail.*) {
                    .return_expr => |ret| if (ret.value) |ret_val| try scanExprBranchesRecursive(b, graph, ret_val, tail_cur),
                    .throw_expr => |th| try scanExprBranchesRecursive(b, graph, th.value, tail_cur),
                    else => {},
                }
                setTerminator(b, tail_cur, kind, tail, tail.range(), true);
                b.blocks.items[tail_cur.index()].control_expr = tail;
                cur = null;
                reachable_tail = false;
            },
            else => {
                b.blocks.items[tail_cur.index()].control_expr = tail;
                try scanExprBranchesRecursive(b, graph, tail, tail_cur);
                if (isNothingCall(b, tail) or exprAlwaysDiverges(b.db, b.tc, tail)) {
                    try addJumpEdge(b, tail_cur, tail);
                    const kind: TerminatorKind = if (findFirstJumpExpr(tail) != null) .jump else .diverge;
                    setTerminator(b, tail_cur, kind, tail, tail.range(), true);
                    cur = null;
                    reachable_tail = false;
                }
            },
        }
    }

    if (!reachable_tail) return null;
    return cur;
}

/// 在新建块中降低一个非语句块表达式（例如 `else if` 或嵌套控制表达式）。
const ExprBlock = struct {
    entry: BlockId,
    end: ?BlockId,
};

/// 新建基本块并降低控制表达式或普通表达式，返回入口与可达末尾。
fn lowerExprInNewBlock(
    b: *Builder,
    graph: u32,
    expr: *const common.HirExpr,
    source: BlockSource,
) std.mem.Allocator.Error!ExprBlock {
    const entry = try newBlock(b, graph, expr.range(), source, expr, null);
    switch (expr.*) {
        .block => {
            const blk = &expr.block;
            const end = try lowerBlock(b, graph, blk, entry, source);
            return .{ .entry = entry, .end = end };
        },
        .if_expr => return .{ .entry = entry, .end = try emitIf(b, graph, expr, entry, expr.range()) },
        .match_expr => return .{ .entry = entry, .end = try emitMatch(b, graph, expr, entry, expr.range()) },
        .while_expr => return .{ .entry = entry, .end = try emitWhile(b, graph, expr, entry, expr.range()) },
        .do_while_expr => return .{ .entry = entry, .end = try emitDoWhile(b, graph, expr, entry, expr.range()) },
        .for_in_expr => return .{ .entry = entry, .end = try emitForIn(b, graph, expr, entry, expr.range()) },
        .try_expr => return .{ .entry = entry, .end = try emitTry(b, graph, expr, entry, expr.range()) },
        .return_expr, .throw_expr, .jump => {
            const kind: TerminatorKind = switch (expr.*) {
                .return_expr => .return_,
                .throw_expr => .throw_,
                else => .jump,
            };
            try addJumpEdge(b, entry, expr);
            switch (expr.*) {
                .return_expr => |ret| if (ret.value) |ret_val| try scanExprBranchesRecursive(b, graph, ret_val, entry),
                .throw_expr => |th| try scanExprBranchesRecursive(b, graph, th.value, entry),
                else => {},
            }
            setTerminator(b, entry, kind, expr, expr.range(), true);
            return .{ .entry = entry, .end = null };
        },
        else => {
            try scanExprBranchesRecursive(b, graph, expr, entry);
            if (isNothingCall(b, expr) or exprAlwaysDiverges(b.db, b.tc, expr)) {
                try addJumpEdge(b, entry, expr);
                const kind: TerminatorKind = if (findFirstJumpExpr(expr) != null) .jump else .diverge;
                setTerminator(b, entry, kind, expr, expr.range(), true);
                return .{ .entry = entry, .end = null };
            }
            return .{ .entry = entry, .end = entry };
        },
    }
}

/// 构建 `if` 分支块、`else` 分支块与后续合并块。
fn emitIf(
    b: *Builder,
    graph: u32,
    expr: *const common.HirExpr,
    cur: BlockId,
    container_range: common.TextRange,
) std.mem.Allocator.Error!?BlockId {
    const ie = expr.if_expr;
    setTerminator(b, cur, .branch, ie.condition, ie.condition.range(), false);
    b.blocks.items[cur.index()].control_expr = expr;
    try scanExprBranchesRecursive(b, graph, ie.condition, cur);

    const then_block = try newBlock(b, graph, blockRangeOf(ie.then_branch), .if_then, expr, ie.then_branch);
    try addEdge(b, cur, then_block, .true_branch);
    const then_end = try lowerBlock(b, graph, ie.then_branch, then_block, .if_then);

    var else_block: ?BlockId = null;
    var else_end: ?BlockId = null;
    var else_range: ?common.TextRange = null;
    if (ie.else_branch) |eb| {
        else_range = eb.range();
        if (eb.* == .block) {
            const blk = &eb.block;
            const eb_id = try newBlock(b, graph, blk.range, .if_else, eb, blk);
            else_block = eb_id;
            try addEdge(b, cur, eb_id, .false_branch);
            else_end = try lowerBlock(b, graph, blk, eb_id, .if_else);
        } else {
            const lowered = try lowerExprInNewBlock(b, graph, eb, .if_else);
            else_block = lowered.entry;
            else_end = lowered.end;
            try addEdge(b, cur, lowered.entry, .false_branch);
        }
    }

    const cont = try newBlock(b, graph, continuationRange(expr.range(), container_range), .statement, null, null);
    if (then_end) |e| try addEdge(b, e, cont, .fallthrough);
    if (else_end) |e| try addEdge(b, e, cont, .fallthrough);
    if (else_block == null) try addEdge(b, cur, cont, .false_branch);

    try addBranch(b, .{
        .graph = graph,
        .block = cur,
        .kind = .if_branch,
        .keyword = "if",
        .expr = expr,
        .condition = ie.condition,
        .then_block = then_block,
        .else_block = else_block orelse cont,
        .then_range = ie.then_branch.range,
        .else_range = else_range,
        .body_range = expr.range(),
    });
    return cont;
}

/// 构建 `match` 各分支块与后续合并块。
fn emitMatch(
    b: *Builder,
    graph: u32,
    expr: *const common.HirExpr,
    cur: BlockId,
    container_range: common.TextRange,
) std.mem.Allocator.Error!?BlockId {
    const me = expr.match_expr;
    const cond_expr = me.selector orelse expr;
    setTerminator(b, cur, .branch, cond_expr, cond_expr.range(), false);
    b.blocks.items[cur.index()].control_expr = expr;
    if (me.selector) |sel| try scanExprBranchesRecursive(b, graph, sel, cur);

    const cont = try newBlock(b, graph, continuationRange(expr.range(), container_range), .statement, null, null);
    for (me.cases, 0..) |mc, i| {
        const body = switch (mc) {
            .pattern => |pc| pc.body,
            .expr => |ec| ec.body,
        };
        const case_block = try newBlock(b, graph, blockRangeOf(body), .match_case, expr, body);
        try addEdge(b, cur, case_block, .case_branch);
        const case_end = try lowerBlock(b, graph, body, case_block, .match_case);
        if (case_end) |e| try addEdge(b, e, cont, .fallthrough);
        switch (mc) {
            .pattern => |pc| try addBranch(b, .{
                .graph = graph,
                .block = cur,
                .kind = .match_case,
                .keyword = "case",
                .expr = expr,
                .condition = me.selector,
                .guard = pc.guard,
                .then_block = case_block,
                .then_range = body.range,
                .body_range = pc.range,
                .case_index = @intCast(i),
            }),
            .expr => |ec| try addBranch(b, .{
                .graph = graph,
                .block = cur,
                .kind = .match_case,
                .keyword = "case",
                .expr = expr,
                .condition = ec.value,
                .then_block = case_block,
                .then_range = body.range,
                .body_range = ec.range,
                .case_index = @intCast(i),
            }),
        }
    }
    try addEdge(b, cur, cont, .fallthrough);
    return cont;
}

/// 构建 `while` 循环头块、循环体块与退出块。
fn emitWhile(
    b: *Builder,
    graph: u32,
    expr: *const common.HirExpr,
    cur: BlockId,
    container_range: common.TextRange,
) std.mem.Allocator.Error!?BlockId {
    const we = expr.while_expr;
    setTerminator(b, cur, .branch, we.condition, we.condition.range(), false);
    b.blocks.items[cur.index()].control_expr = expr;
    try scanExprBranchesRecursive(b, graph, we.condition, cur);

    const body_block = try newBlock(b, graph, blockRangeOf(we.body), .while_body, expr, we.body);
    const after = try newBlock(b, graph, continuationRange(expr.range(), container_range), .statement, null, null);
    try addEdge(b, cur, body_block, .true_branch);
    try addEdge(b, cur, after, .false_branch);
    try b.loop_stack.append(b.alloc, .{ .continue_block = cur, .break_block = after });
    defer _ = b.loop_stack.pop();
    const body_end = try lowerBlock(b, graph, we.body, body_block, .while_body);
    if (body_end) |e| try addEdge(b, e, cur, .loop_back);

    try addBranch(b, .{
        .graph = graph,
        .block = cur,
        .kind = .while_loop,
        .keyword = "while",
        .expr = expr,
        .condition = we.condition,
        .then_block = body_block,
        .else_block = after,
        .then_range = we.body.range,
        .else_range = b.blocks.items[after.index()].range,
        .body_range = expr.range(),
    });
    return after;
}

/// 构建 `do { ... } while` 循环体块、条件块与退出块。
fn emitDoWhile(
    b: *Builder,
    graph: u32,
    expr: *const common.HirExpr,
    cur: BlockId,
    container_range: common.TextRange,
) std.mem.Allocator.Error!?BlockId {
    const dw = expr.do_while_expr;
    const body_block = try newBlock(b, graph, blockRangeOf(dw.body), .do_while_body, expr, dw.body);
    const cond_block = try newBlock(b, graph, dw.condition.range(), .statement, expr, null);
    const after = try newBlock(b, graph, continuationRange(expr.range(), container_range), .statement, null, null);
    try addEdge(b, cur, body_block, .fallthrough);
    try b.loop_stack.append(b.alloc, .{ .continue_block = cond_block, .break_block = after });
    defer _ = b.loop_stack.pop();
    const body_end = try lowerBlock(b, graph, dw.body, body_block, .do_while_body);
    if (body_end) |e| try addEdge(b, e, cond_block, .fallthrough);
    setTerminator(b, cond_block, .branch, dw.condition, dw.condition.range(), false);
    b.blocks.items[cond_block.index()].control_expr = expr;
    try scanExprBranchesRecursive(b, graph, dw.condition, cond_block);
    try addEdge(b, cond_block, body_block, .loop_back);
    try addEdge(b, cond_block, after, .false_branch);

    try addBranch(b, .{
        .graph = graph,
        .block = cond_block,
        .kind = .do_while_loop,
        .keyword = "do",
        .expr = expr,
        .condition = dw.condition,
        .then_block = body_block,
        .else_block = after,
        .then_range = dw.body.range,
        .else_range = dw.condition.range(),
        .body_range = expr.range(),
    });
    return after;
}

/// 构建 `for (pattern in iterable)` 循环头块、循环体块与退出块。
fn emitForIn(
    b: *Builder,
    graph: u32,
    expr: *const common.HirExpr,
    cur: BlockId,
    container_range: common.TextRange,
) std.mem.Allocator.Error!?BlockId {
    const fi = expr.for_in_expr;
    setTerminator(b, cur, .branch, fi.iterable, fi.iterable.range(), false);
    b.blocks.items[cur.index()].control_expr = expr;
    try scanExprBranchesRecursive(b, graph, fi.iterable, cur);

    const body_block = try newBlock(b, graph, blockRangeOf(fi.body), .for_body, expr, fi.body);
    const after = try newBlock(b, graph, continuationRange(expr.range(), container_range), .statement, null, null);
    try addEdge(b, cur, body_block, .true_branch);
    try addEdge(b, cur, after, .false_branch);
    try b.loop_stack.append(b.alloc, .{ .continue_block = cur, .break_block = after });
    defer _ = b.loop_stack.pop();
    const body_end = try lowerBlock(b, graph, fi.body, body_block, .for_body);
    if (body_end) |e| try addEdge(b, e, cur, .loop_back);

    try addBranch(b, .{
        .graph = graph,
        .block = cur,
        .kind = .for_in_loop,
        .keyword = "for",
        .expr = expr,
        .condition = fi.iterable,
        .guard = fi.guard,
        .then_block = body_block,
        .else_block = after,
        .then_range = fi.body.range,
        .body_range = expr.range(),
    });
    return after;
}

/// 构建 `try` 体块、`catch`/`handle` 子句块、`finally` 块与后续块。
fn emitTry(
    b: *Builder,
    graph: u32,
    expr: *const common.HirExpr,
    cur: BlockId,
    container_range: common.TextRange,
) std.mem.Allocator.Error!?BlockId {
    const te = expr.try_expr;
    const body_block = try newBlock(b, graph, blockRangeOf(te.body), .try_body, expr, te.body);
    const after = try newBlock(b, graph, continuationRange(expr.range(), container_range), .statement, null, null);
    try addEdge(b, cur, body_block, .normal);
    const body_end = try lowerBlock(b, graph, te.body, body_block, .try_body);
    const body_policy = throw_analysis_mod.inferOverflowPolicy(b.db, b.file, te.range.start);
    const body_can_throw = throw_analysis_mod.blockCanThrow(te.body, body_policy);

    var finally_block: ?BlockId = null;
    var finally_end: ?BlockId = null;
    if (te.finally) |fin| {
        const fid = try newBlock(b, graph, fin.range, .finally_block, expr, fin);
        finally_block = fid;
        finally_end = try lowerBlock(b, graph, fin, fid, .finally_block);
    }

    var normal_after = body_end != null;
    for (te.clauses) |cl| switch (cl) {
        .catch_ => |cc| {
            const cid = try newBlock(b, graph, blockRangeOf(cc.body), .catch_clause, expr, cc.body);
            if (body_can_throw) try addEdge(b, body_block, cid, .exception);
            const cend = try lowerBlock(b, graph, cc.body, cid, .catch_clause);
            if (cend != null) normal_after = true;
            if (finally_block) |fb| {
                if (cend) |e| try addEdge(b, e, fb, .fallthrough);
            } else if (cend) |e| try addEdge(b, e, after, .fallthrough);
            try addBranch(b, .{
                .graph = graph,
                .block = body_block,
                .kind = .try_clause,
                .keyword = "try",
                .expr = expr,
                .then_block = cid,
                .then_range = cc.body.range,
                .body_range = cc.range,
            });
        },
        .handle => |hc| {
            const hid = try newBlock(b, graph, blockRangeOf(hc.body), .handle_clause, expr, hc.body);
            if (body_can_throw) try addEdge(b, body_block, hid, .exception);
            const hend = try lowerBlock(b, graph, hc.body, hid, .handle_clause);
            if (hend != null) normal_after = true;
            if (finally_block) |fb| {
                if (hend) |e| try addEdge(b, e, fb, .fallthrough);
            } else if (hend) |e| try addEdge(b, e, after, .fallthrough);
            try addBranch(b, .{
                .graph = graph,
                .block = body_block,
                .kind = .try_clause,
                .keyword = "handle",
                .expr = expr,
                .then_block = hid,
                .then_range = hc.body.range,
                .body_range = hc.range,
            });
        },
    };

    if (finally_block) |fb| {
        if (body_end) |e| try addEdge(b, e, fb, .fallthrough);
        if (body_can_throw or body_end == null) try addEdge(b, body_block, fb, .exception);
        if (normal_after) {
            if (finally_end) |fe| try addEdge(b, fe, after, .fallthrough);
        }
    } else if (body_end) |e| {
        try addEdge(b, e, after, .fallthrough);
    }
    return after;
}

/// 收集顶层声明项内全部函数项、方法、构造器、访问器与 lambda 的可调用体描述。
fn collectBodies(
    alloc: std.mem.Allocator,
    lowered_item: frontend.LoweredItem,
    inactive_ranges: []const common.TextRange,
) ![]BodyDesc {
    var list: std.ArrayListUnmanaged(BodyDesc) = .empty;
    errdefer list.deinit(alloc);
    for (lowered_item.nodes) |node| {
        if (rangeInsideInactive(inactive_ranges, node.range())) continue;
        switch (node) {
            .item => |item_ptr| switch (item_ptr.*) {
                .func => |f| if (f.body) |body| try list.append(alloc, .{
                    .kind = .func,
                    .root_hir = f.id,
                    .decl_range = f.range,
                    .body = body,
                }),
                .main => |m| try list.append(alloc, .{
                    .kind = .main,
                    .root_hir = m.id,
                    .decl_range = m.range,
                    .body = m.body,
                }),
                .init => |in| try list.append(alloc, .{
                    .kind = .init,
                    .root_hir = in.id,
                    .decl_range = in.range,
                    .body = in.body,
                }),
                .finalizer => |fin| try list.append(alloc, .{
                    .kind = .finalizer,
                    .root_hir = fin.id,
                    .decl_range = fin.range,
                    .body = fin.body,
                }),
                .primary_ctor => |pc| try list.append(alloc, .{
                    .kind = .primary_ctor,
                    .root_hir = pc.id,
                    .decl_range = pc.range,
                    .body = pc.body,
                }),
                else => {},
            },
            .stmt => |stmt_ptr| if (stmt_ptr.* == .item) switch (stmt_ptr.item) {
                .func => |f| if (f.body) |body| try list.append(alloc, .{
                    .kind = .func,
                    .root_hir = f.id,
                    .decl_range = f.range,
                    .body = body,
                }),
                else => {},
            },
            .prop_accessor => |acc| try list.append(alloc, .{
                .kind = .accessor,
                .root_hir = acc.id,
                .decl_range = acc.range,
                .body = acc.body,
            }),
            .expr => |expr_ptr| if (expr_ptr.* == .lambda) try list.append(alloc, .{
                .kind = .lambda,
                .root_hir = expr_ptr.id(),
                .decl_range = expr_ptr.range(),
                .body = expr_ptr.lambda.body,
            }),
            else => {},
        }
    }

    std.mem.sort(BodyDesc, list.items, {}, bodyDescLessThan);

    return list.toOwnedSlice(alloc);
}

/// 返回构建阶段的图切片视图。
fn graphsSlice(b: *Builder) []const Graph {
    return b.graphs.items;
}

/// 按 cjc `UnreachableBlockElimination` 口径计算块可达性：沿结构边遍历，
/// 对条件为布尔字面量的分支只跟随对应目标边。
fn computeDceReachability(
    alloc: std.mem.Allocator,
    graphs: []const Graph,
    blocks: []Block,
) std.mem.Allocator.Error!void {
    for (blocks) |*block| block.dce_reachable = false;
    var stack: std.ArrayListUnmanaged(u32) = .empty;
    defer stack.deinit(alloc);
    for (graphs) |graph| {
        stack.clearRetainingCapacity();
        const entry = graph.entry.index();
        if (entry >= blocks.len) continue;
        blocks[entry].dce_reachable = true;
        try stack.append(alloc, entry);
        while (stack.items.len > 0) {
            const current = stack.pop().?;
            const block = blocks[current];
            const literal_bool: ?bool = if (block.terminator.kind == .branch)
                if (block.terminator.expr) |cond| switch (cond.*) {
                    .bool_lit => |b| b.value,
                    else => null,
                } else null
            else
                null;
            for (block.successors) |edge| {
                if (literal_bool) |value| {
                    switch (edge.kind) {
                        .true_branch, .loop_back => if (!value) continue,
                        .false_branch => if (value) continue,
                        else => {},
                    }
                }
                const target = edge.to.index();
                if (target >= blocks.len or blocks[target].dce_reachable) continue;
                blocks[target].dce_reachable = true;
                try stack.append(alloc, target);
            }
        }
    }
}

/// 按声明起点与项内 HIR 序号稳定排序可调用体描述，保证图编号可复现。
fn bodyDescLessThan(_: void, a: BodyDesc, b: BodyDesc) bool {
    if (a.decl_range.start != b.decl_range.start) return a.decl_range.start < b.decl_range.start;
    return a.root_hir.index() < b.root_hir.index();
}

/// 构建函数项与 lambda 的控制流图；返回指针与切片分配于 `alloc`。
///
/// 指针内存约定：返回的 `*Cfg` 及其全部切片由 `alloc` 分配，调用者随所属内存池统一释放。
pub fn build(
    alloc: std.mem.Allocator,
    db: *analysis.Database,
    file: common.FileId,
    item: common.ItemId,
    lowered_item: frontend.LoweredItem,
    tc: ?*const analysis.ItemTypeckData,
) analysis.PlatformError!*Cfg {
    var inactive: std.ArrayListUnmanaged(common.TextRange) = .empty;
    defer inactive.deinit(alloc);
    const when_ctx: analysis.platform.Context = .{
        .db = db,
        .file = file,
        .arena = alloc,
    };
    try analysis.platform.collectInactiveRanges(when_ctx, alloc, lowered_item, &inactive);
    var builder: Builder = .{
        .alloc = alloc,
        .db = db,
        .file = file,
        .tc = tc,
        .inactive_ranges = inactive.items,
    };
    defer {
        builder.blocks.deinit(alloc);
        builder.graphs.deinit(alloc);
        builder.branches.deinit(alloc);
        builder.loop_stack.deinit(alloc);
    }
    errdefer {
        for (builder.blocks.items) |*bb| {
            bb.stmts.deinit(alloc);
            bb.edges.deinit(alloc);
        }
    }

    const bodies = try collectBodies(alloc, lowered_item, inactive.items);
    defer if (bodies.len > 0) alloc.free(bodies);
    for (bodies, 0..) |desc, graph_index| {
        const start_block = BlockId.fromIndex(@intCast(builder.blocks.items.len));
        const start_index: u32 = @intCast(graph_index);
        try builder.graphs.append(alloc, .{
            .kind = desc.kind,
            .root_hir = desc.root_hir,
            .decl_range = desc.decl_range,
            .body = desc.body,
            .entry = start_block,
            .block_start = start_block.index(),
            .block_count = 0,
            .branch_start = @intCast(builder.branches.items.len),
            .branch_count = 0,
        });
        const entry = try newBlock(&builder, start_index, desc.body.range, .entry, null, desc.body);
        builder.graphs.items[start_index].entry = entry;
        _ = try lowerBlock(&builder, start_index, desc.body, entry, .entry);
        builder.graphs.items[start_index].block_count = @intCast(builder.blocks.items.len - builder.graphs.items[start_index].block_start);
        builder.graphs.items[start_index].branch_count = @intCast(builder.branches.items.len - builder.graphs.items[start_index].branch_start);
    }

    const blocks = try alloc.alloc(Block, builder.blocks.items.len);
    var built: usize = 0;
    errdefer {
        for (blocks[0..built]) |blk| {
            if (blk.stmts.len > 0) alloc.free(blk.stmts);
            if (blk.successors.len > 0) alloc.free(blk.successors);
            if (blk.predecessors.len > 0) alloc.free(blk.predecessors);
        }
        if (blocks.len > 0) alloc.free(blocks);
    }
    for (builder.blocks.items, 0..) |*bb, idx| {
        const stmts = if (bb.stmts.items.len == 0) &.{} else try bb.stmts.toOwnedSlice(alloc);
        errdefer if (stmts.len > 0) alloc.free(stmts);
        const successors = if (bb.edges.items.len == 0) &.{} else try bb.edges.toOwnedSlice(alloc);
        blocks[idx] = .{
            .id = BlockId.fromIndex(@intCast(idx)),
            .graph = bb.graph,
            .range = bb.range,
            .source = bb.source,
            .stmts = stmts,
            .terminator = bb.terminator,
            .successors = successors,
            .predecessors = &.{},
            .control_expr = bb.control_expr,
            .block_expr = bb.block_expr,
        };
        built = idx + 1;
    }

    const in_degree = try alloc.alloc(u32, blocks.len);
    defer if (in_degree.len > 0) alloc.free(in_degree);
    @memset(in_degree, 0);
    for (blocks) |blk| {
        for (blk.successors) |edge| {
            const target = edge.to.index();
            if (target < in_degree.len) in_degree[target] += 1;
        }
    }
    for (blocks, 0..) |*blk, idx| {
        if (in_degree[idx] == 0) continue;
        const preds = try alloc.alloc(BlockId, in_degree[idx]);
        var write: usize = 0;
        for (blocks) |from| {
            for (from.successors) |edge| {
                if (edge.to.index() != idx) continue;
                preds[write] = from.id;
                write += 1;
            }
        }
        blk.predecessors = preds;
    }

    try computeDceReachability(alloc, graphsSlice(&builder), blocks);

    const graphs = try builder.graphs.toOwnedSlice(alloc);
    errdefer if (graphs.len > 0) alloc.free(graphs);
    const branches = if (builder.branches.items.len == 0) &.{} else try builder.branches.toOwnedSlice(alloc);
    errdefer if (branches.len > 0) alloc.free(branches);
    const cfg = try alloc.create(Cfg);
    cfg.* = .{
        .file = file,
        .item = item,
        .graphs = graphs,
        .blocks = blocks,
        .branches = branches,
    };
    return cfg;
}

/// 释放测试中由 cfg.build 分配的完整 Cfg 结构。
fn deinitTestCfg(alloc: std.mem.Allocator, cfg: *const Cfg) void {
    for (cfg.blocks) |blk| {
        if (blk.stmts.len > 0) alloc.free(blk.stmts);
        if (blk.successors.len > 0) alloc.free(blk.successors);
        if (blk.predecessors.len > 0) alloc.free(blk.predecessors);
    }
    if (cfg.blocks.len > 0) alloc.free(cfg.blocks);
    if (cfg.graphs.len > 0) alloc.free(cfg.graphs);
    if (cfg.branches.len > 0) alloc.free(cfg.branches);
    alloc.destroy(cfg);
}

/// 在失败分配器下构建 CFG 并释放结果，用于校验分配失败路径不泄漏。
fn cfgBuildAllocFailure(alloc: std.mem.Allocator) !void {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func f(flag: Bool): Int64 {
        \\    let x = 1
        \\    if (flag) {
        \\        return x
        \\    } else {
        \\        return 2
        \\    }
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/cfg_alloc.cj", src, .{});
    const item = common.ItemId.fromIndex(0);
    const lowered = try db.lower(file);
    const tc = try db.typeCheckItem(.{ .file = file, .item = item });
    const cfg = try build(alloc, &db, file, item, lowered.lowered_items[0], tc);
    defer deinitTestCfg(alloc, cfg);
    try std.testing.expect(cfg.graphs.len == 1);
}

test "cfg.build 在任意分配失败点不泄漏" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, cfgBuildAllocFailure, .{});
}

/// 判断 CFG 中是否存在带异常边的 `try` 体块。
fn cfgHasTryBodyExceptionEdge(cfg: *const Cfg) bool {
    for (cfg.blocks) |blk| {
        if (blk.source != .try_body) continue;
        for (blk.successors) |edge| {
            if (edge.kind == .exception) return true;
        }
    }
    return false;
}

test "cfg.build 异常边遵循统一可抛出判定（溢出策略与自增）" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\@OverflowWrapping
        \\func wrapped(x: Int64): Unit {
        \\    try {
        \\        x + 1
        \\    } finally {
        \\        ()
        \\    }
        \\}
        \\func defaulted(x: Int64): Unit {
        \\    try {
        \\        x + 1
        \\    } finally {
        \\        ()
        \\    }
        \\}
        \\func incremented(x: Int64): Unit {
        \\    try {
        \\        x++
        \\    } finally {
        \\        ()
        \\    }
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/cfg_throw_policy.cj", src, .{});
    const lowered = try db.lower(file);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();
    const cfg_wrapped = try build(alloc, &db, file, common.ItemId.fromIndex(0), lowered.lowered_items[0], null);
    const cfg_defaulted = try build(alloc, &db, file, common.ItemId.fromIndex(1), lowered.lowered_items[1], null);
    const cfg_incremented = try build(alloc, &db, file, common.ItemId.fromIndex(2), lowered.lowered_items[2], null);
    try std.testing.expect(!cfgHasTryBodyExceptionEdge(cfg_wrapped));
    try std.testing.expect(cfgHasTryBodyExceptionEdge(cfg_defaulted));
    try std.testing.expect(cfgHasTryBodyExceptionEdge(cfg_incremented));
}

test "cfg.build 构建分支块、发射终止子与 lambda 图" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func f(flag: Bool): Int64 {
        \\    if (flag) {
        \\        return 1
        \\    } else {
        \\        return 2
        \\    }
        \\    return 3
        \\}
        \\func g(): Int64 {
        \\    let lam = { x: Int64 => x + 1 }
        \\    lam(1)
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/cfg.cj", src, .{});
    const lowered = try db.lower(file);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    const cfg_f = try build(alloc, &db, file, common.ItemId.fromIndex(0), lowered.lowered_items[0], null);
    try std.testing.expectEqual(@as(usize, 1), cfg_f.graphs.len);
    var found_if = false;
    for (cfg_f.branches) |branch| {
        if (branch.kind != .if_branch) continue;
        found_if = true;
        try std.testing.expect(branch.then_block != null);
        try std.testing.expect(branch.else_block != null);
        const then_block = cfg_f.blocks[branch.then_block.?.index()];
        try std.testing.expect(then_block.terminator.diverging);
        try std.testing.expectEqual(TerminatorKind.return_, then_block.terminator.kind);
    }
    try std.testing.expect(found_if);
    var found_dead_return = false;
    for (cfg_f.blocks) |block| {
        if (block.source == .statement and block.predecessors.len == 0 and block.terminator.kind == .return_) {
            found_dead_return = true;
        }
    }
    try std.testing.expect(found_dead_return);

    const cfg_g = try build(alloc, &db, file, common.ItemId.fromIndex(1), lowered.lowered_items[1], null);
    try std.testing.expectEqual(@as(usize, 2), cfg_g.graphs.len);
    var found_lambda = false;
    for (cfg_g.graphs) |graph| {
        if (graph.kind == .lambda) found_lambda = true;
    }
    try std.testing.expect(found_lambda);
}
