// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 表达式副作用、可抛出异常、结果使用与可丢弃警告分类：供未使用表达式与运算符结果规则复用。

const std = @import("std");
const common = @import("common");
const frontend = @import("frontend");
const analysis = @import("analysis");
const cfg_mod = @import("cfg.zig");
const const_domain_mod = @import("const_domain.zig");
const context_mod = @import("../context.zig");
const throw_analysis_mod = @import("throw_analysis.zig");
const ranges_mod = @import("../ranges.zig");

const DefId = analysis.DefId;
const PrimKind = analysis.PrimKind;
const OverflowStrategy = analysis.OverflowStrategy;
const TextRange = common.TextRange;

/// 表达式副作用分类。
pub const SideEffectKind = enum(u8) {
    pure,
    load,
    store,
    call,
    control_flow,
    allocation,
    unknown,
};

/// 丢弃值位置按 cjc `CheckUselessExpr` 产生的警告类别。
pub const DiscardWarning = enum(u8) {
    none,
    unused_expression,
    operator_result,
};

/// 单个表达式的副作用、结果使用与可丢弃事实。
pub const SideEffectFact = struct {
    hir: common.HirId,
    range: TextRange,
    expr: *const common.HirExpr,
    kind: SideEffectKind,
    /// 是否处于独立表达式语句顶层位置。
    statement_level: bool,
    /// 表达式结果是否被上层消费；丢弃值语句与丢弃值块尾表达式为 `false`。
    result_used: bool,
    /// 在当前溢出策略与结构判定下是否可能抛出异常或发散。
    can_throw: bool,
    /// 删除该表达式是否可视为无副作用；仅在副作用分类与异常判定均安全时为真。
    discardable: bool,
    /// 表达式树中是否包含 `/`、`%`、`<<` 或 `>>`，用于修复适用度降级。
    has_div_rem_shift: bool,
    /// 一元或二元运算符 token 的源码区间；无法定位时为 `null`。
    operator_range: ?TextRange = null,
    /// 所属函数图下标；无控制流图时为 `null`。
    graph: ?u32 = null,
    /// 结果丢弃时对应的 cjc 警告类别。
    warning: DiscardWarning = .none,
};

/// 表达式分类的中间汇总；异常可抛出性由 `throw_analysis` 统一判定。
const Info = struct {
    kind: SideEffectKind = .pure,
    has_div_rem_shift: bool = false,
};

/// 合并两个子表达式的副作用分类，按强度取较强者。
fn mergeKind(a: SideEffectKind, b: SideEffectKind) SideEffectKind {
    if (@backingInt(a) >= @backingInt(b)) return a;
    return b;
}

/// 合并一个子表达式分类到当前汇总。
fn mergeInfo(base: *Info, child: Info) void {
    base.kind = mergeKind(base.kind, child.kind);
    base.has_div_rem_shift = base.has_div_rem_shift or child.has_div_rem_shift;
}

/// 递归分类上下文。
const ClassifyCtx = struct {
    alloc: std.mem.Allocator,
    memo: *std.AutoHashMapUnmanaged(common.HirId, Info),
    info: *Info,
};

/// 子表达式分类回调。
fn classifyChildCallback(raw: *ClassifyCtx, child: *const common.HirExpr) anyerror!void {
    const child_info = try classifyMemo(raw.alloc, raw.memo, child);
    mergeInfo(raw.info, child_info);
}

/// 对单个表达式做副作用分类，并缓存结果供子表达式复用。
fn classifyMemo(
    alloc: std.mem.Allocator,
    memo: *std.AutoHashMapUnmanaged(common.HirId, Info),
    expr: *const common.HirExpr,
) std.mem.Allocator.Error!Info {
    if (memo.get(expr.id())) |cached| return cached;

    var info: Info = .{};
    switch (expr.*) {
        .unit_lit, .bool_lit, .rune_lit, .string_lit, .int_lit, .float_lit, .wildcard => {
            info.kind = .pure;
        },
        .path, .field, .optional => info.kind = .load,
        .index => info.kind = .load,
        .call => info.kind = .call,
        .assign, .inc_dec => info.kind = .store,
        .unary => info.kind = .pure,
        .binary => |b| {
            info.kind = if (b.op == .logical_and or b.op == .logical_or or b.op == .coalescing) .load else .pure;
            info.has_div_rem_shift = b.op == .div or b.op == .mod or b.op == .lshift or b.op == .rshift;
        },
        .type_conv, .as_expr => info.kind = .pure,
        .is_expr => info.kind = .pure,
        .range_expr => info.kind = .pure,
        .tuple_lit, .array_lit => info.kind = .pure,
        .lambda, .varray, .quote, .macro_call, .if_available => info.kind = .allocation,
        .block, .if_expr, .match_expr, .while_expr, .do_while_expr, .for_in_expr, .try_expr, .let_destructor => {
            info.kind = .control_flow;
        },
        .return_expr, .throw_expr, .jump => info.kind = .control_flow,
        .spawn, .synchronized, .unsafe, .perform, .resume_expr, .str_interp => info.kind = .unknown,
    }

    var ctx = ClassifyCtx{
        .alloc = alloc,
        .memo = memo,
        .info = &info,
    };
    cfg_mod.forEachChildExpr(expr, &ctx, classifyChildCallback) catch return error.OutOfMemory;

    try memo.put(alloc, expr.id(), info);
    return info;
}

/// 定位一元或二元表达式运算符 token 的源码区间；注释中的同形文本不参与匹配。
fn analyzeOperatorRange(
    expr: *const common.HirExpr,
    tokens: []const common.Token,
    range: TextRange,
) ?TextRange {
    return switch (expr.*) {
        .binary => |b| ranges_mod.operatorTokenRange(
            expr,
            tokens,
            b.lhs.range().end,
            @min(b.rhs.range().start, range.end),
        ),
        .unary => |u| ranges_mod.operatorTokenRange(
            expr,
            tokens,
            range.start,
            @min(u.operand.range().start, range.end),
        ),
        else => null,
    };
}

/// 查找包含表达式起点的最内层图下标；未找到返回 `null`。
fn graphAtOffset(cfg: ?*const cfg_mod.Cfg, offset: u32) ?u32 {
    const c = cfg orelse return null;
    var best: ?u32 = null;
    var best_len: u32 = std.math.maxInt(u32);
    for (c.graphs, 0..) |graph, idx| {
        if (offset < graph.body.range.start or offset > graph.body.range.end) continue;
        const len = graph.body.range.len();
        if (len < best_len) {
            best = @intCast(idx);
            best_len = len;
        }
    }
    return best;
}

/// 判断类型节点解析结果是否为 `Unit` 或 `Nothing`。
fn typeNodeIsUnitOrNothing(
    db: *analysis.Database,
    rd: *const analysis.FileResolveData,
    tc: *const analysis.ItemTypeckData,
    item: common.ItemId,
    ty_node: ?*const common.HirType,
) bool {
    const node = ty_node orelse return false;
    const ty = rd.resolved_types.get(.{ .item = item, .hir = node.id() }) orelse
        (tc.typeOf(node.id()) orelse return false);
    return switch (db.types.get(ty)) {
        .prim => |prim| prim == .unit or prim == .nothing,
        else => false,
    };
}

/// 判断显式返回类型是否使函数体尾表达式的值被丢弃。
fn explicitReturnDiscardsTail(
    db: *analysis.Database,
    rd: *const analysis.FileResolveData,
    tc: *const analysis.ItemTypeckData,
    item: common.ItemId,
    ret_type: ?*const common.HirType,
) bool {
    return ret_type != null and typeNodeIsUnitOrNothing(db, rd, tc, item, ret_type);
}

/// 递归计算表达式的值是否被消费。
const ValueUseWalker = struct {
    alloc: std.mem.Allocator,
    db: *analysis.Database,
    item: common.ItemId,
    rd: *const analysis.FileResolveData,
    tc: *const analysis.ItemTypeckData,
    used: *std.AutoHashMapUnmanaged(common.HirId, bool),
    inactive_ranges: []const TextRange = &.{},

    /// 判断区间是否完整落在非活跃 `@When` 子树内。
    fn isInactive(self: *const ValueUseWalker, range: TextRange) bool {
        for (self.inactive_ranges) |outer| {
            if (outer.start <= range.start and range.end <= outer.end) return true;
        }
        return false;
    }

    /// 记录表达式结果使用状态并递归处理其子表达式。
    fn markExpr(self: *ValueUseWalker, expr: *const common.HirExpr, value_used: bool) std.mem.Allocator.Error!void {
        try self.used.put(self.alloc, expr.id(), value_used);
        switch (expr.*) {
            .block => |*blk| try self.markBlock(blk, value_used),
            .if_expr => |*ie| {
                try self.markExpr(ie.condition, true);
                try self.markBlock(ie.then_branch, value_used);
                if (ie.else_branch) |eb| try self.markExpr(eb, value_used);
            },
            .match_expr => |*me| {
                if (me.selector) |sel| try self.markExpr(sel, true);
                for (me.cases) |mc| switch (mc) {
                    .pattern => |pc| {
                        if (pc.guard) |g| try self.markExpr(g, true);
                        try self.markBlock(pc.body, value_used);
                    },
                    .expr => |ec| {
                        try self.markExpr(ec.value, true);
                        try self.markBlock(ec.body, value_used);
                    },
                };
            },
            .while_expr => |*we| {
                try self.markExpr(we.condition, true);
                try self.markBlock(we.body, false);
            },
            .do_while_expr => |*dw| {
                try self.markBlock(dw.body, false);
                try self.markExpr(dw.condition, true);
            },
            .for_in_expr => |*fi| {
                try self.markExpr(fi.iterable, true);
                if (fi.guard) |g| try self.markExpr(g, true);
                try self.markBlock(fi.body, false);
            },
            .try_expr => |*te| {
                for (te.resources) |res| if (res.init) |init| try self.markExpr(init, true);
                try self.markBlock(te.body, value_used);
                for (te.clauses) |cl| switch (cl) {
                    .catch_ => |cc| try self.markBlock(cc.body, value_used),
                    .handle => |hc| try self.markBlock(hc.body, value_used),
                };
                if (te.finally) |fin| try self.markBlock(fin, false);
            },
            .call => |c| {
                try self.markExpr(c.callee, true);
                for (c.args) |arg| try self.markExpr(arg.value, true);
                if (c.trailing_lambda) |tl| try self.markExpr(tl, true);
            },
            .field => |f| try self.markExpr(f.base, true),
            .optional => |o| try self.markExpr(o.operand, true),
            .index => |idx| {
                try self.markExpr(idx.base, true);
                for (idx.indices) |*ix| try self.markExpr(ix, true);
            },
            .inc_dec => |id_e| try self.markExpr(id_e.operand, true),
            .unary => |u| try self.markExpr(u.operand, true),
            .binary => |b| {
                try self.markExpr(b.lhs, true);
                try self.markExpr(b.rhs, true);
            },
            .assign => |asg| {
                try self.markExpr(asg.lhs, true);
                const rhs_used = asg.lhs.* != .wildcard;
                try self.markExpr(asg.rhs, rhs_used);
            },
            .range_expr => |r| {
                if (r.start) |s| try self.markExpr(s, true);
                if (r.end) |e| try self.markExpr(e, true);
                if (r.step) |st| try self.markExpr(st, true);
            },
            .is_expr => |ie| try self.markExpr(ie.operand, true),
            .as_expr => |ae| try self.markExpr(ae.operand, true),
            .type_conv => |tce| try self.markExpr(tce.value, true),
            .varray => |va| {
                for (va.args) |arg| try self.markExpr(arg.value, true);
                if (va.trailing_lambda) |tl| try self.markExpr(tl, true);
            },
            .tuple_lit => |t| {
                for (t.elements) |*el| try self.markExpr(el, true);
            },
            .array_lit => |al| {
                for (al.elements) |el| try self.markExpr(el.value, true);
            },
            .let_destructor => |ld| try self.markExpr(ld.value, true),
            .lambda => |*lam| {
                try self.markParams(lam.params);
                try self.markBlock(lam.body, lambdaReturnsNonUnit(self.db, self.tc, lam));
            },
            .return_expr => |ret| if (ret.value) |v| try self.markExpr(v, true),
            .throw_expr => |th| try self.markExpr(th.value, true),
            .spawn => |sp| {
                if (sp.context) |ctx| try self.markExpr(ctx, true);
                try self.markExpr(sp.task, true);
            },
            .synchronized => |sy| {
                try self.markExpr(sy.mutex, true);
                try self.markBlock(sy.body, value_used);
            },
            .unsafe => |us| try self.markBlock(us.body, value_used),
            .str_interp => |si| {
                for (si.parts) |part| switch (part) {
                    .text => {},
                    .interpolation => |ib| try self.markBlock(ib.body, true),
                };
            },
            .quote => |q| for (q.parts) |part| switch (part) {
                .token => {},
                .interpolation => |ip| try self.markExpr(ip, true),
            },
            .macro_call => |mc| if (mc.inner) |inner| try self.markExpr(inner, true),
            .if_available => |ia| for (ia.args) |arg| try self.markExpr(arg.value, true),
            .perform => |pf| try self.markExpr(pf.value, true),
            .resume_expr => |re| {
                if (re.value) |v| try self.markExpr(v, true);
                if (re.modifier_value) |mv| try self.markExpr(mv, true);
            },
            .jump, .int_lit, .float_lit, .rune_lit, .string_lit, .bool_lit, .unit_lit, .wildcard, .path => {},
        }
    }

    /// 按块结果是否被消费递归标记块内语句与尾表达式。
    fn markBlock(self: *ValueUseWalker, block: *const common.BlockExpr, value_used: bool) std.mem.Allocator.Error!void {
        for (block.stmts) |stmt| {
            if (self.isInactive(stmt.range())) continue;
            switch (stmt) {
                .binding => |b| if (b.init) |init| try self.markExpr(init, true),
                .expr => |es| try self.markExpr(es.value, false),
                .item => |it| try self.markItem(it),
            }
        }
        if (block.tail) |tail| {
            if (!self.isInactive(tail.range())) try self.markExpr(tail, value_used);
        }
    }

    /// 标记形参默认值表达式为被消费。
    fn markParams(self: *ValueUseWalker, params: []const common.Param) std.mem.Allocator.Error!void {
        for (params) |param| {
            if (self.isInactive(param.range())) continue;
            switch (param) {
                .param => |hp| if (hp.default_value) |dv| try self.markExpr(dv, true),
                .macro_call => |mc| if (mc.param) |inner| try self.markParams(&.{inner.*}),
            }
        }
    }

    /// 递归标记声明项内函数、构造器、访问器与成员初始化的表达式使用状态。
    fn markItem(self: *ValueUseWalker, item: common.HirItem) std.mem.Allocator.Error!void {
        if (self.isInactive(item.range())) return;
        switch (item) {
            .func => |f| {
                try self.markParams(f.params);
                if (f.body) |body| {
                    const tail_used = !explicitReturnDiscardsTail(self.db, self.rd, self.tc, self.item, f.ret_type);
                    try self.markBlock(body, tail_used);
                }
            },
            .main => |m| {
                try self.markParams(m.params);
                const tail_used = !explicitReturnDiscardsTail(self.db, self.rd, self.tc, self.item, m.ret_type);
                try self.markBlock(m.body, tail_used);
            },
            .init => |in| {
                try self.markParams(in.params);
                try self.markBlock(in.body, false);
            },
            .finalizer => |fin| try self.markBlock(fin.body, false),
            .primary_ctor => |pc| {
                try self.markParams(pc.params);
                try self.markBlock(pc.body, false);
            },
            .prop => |p| {
                for (p.accessors) |acc| {
                    try self.markParams(acc.params);
                    const tail_used = !std.mem.eql(u8, acc.name.text, "set");
                    try self.markBlock(acc.body, tail_used);
                }
            },
            .macro_ => |m| {
                try self.markParams(m.params);
                try self.markExpr(m.body, true);
            },
            .binding => |b| if (b.init) |init| try self.markExpr(init, true),
            .class => |cls| for (cls.members) |member| try self.markItem(member),
            .struct_ => |st| for (st.members) |member| try self.markItem(member),
            .enum_ => |en| for (en.members) |member| try self.markItem(member),
            .interface => |itf| for (itf.members) |member| try self.markItem(member),
            .extend_ => |ext| for (ext.members) |member| try self.markItem(member),
            .macro_expand => |me| if (me.wrapped) |w| try self.markItem(w.*),
            else => {},
        }
    }
};

/// 判断 lambda 体尾表达式是否作为返回值使用；`Unit`/`Nothing` 返回类型丢弃尾值。
fn lambdaReturnsNonUnit(
    db: *analysis.Database,
    tc: *const analysis.ItemTypeckData,
    lambda: *const common.LambdaExpr,
) bool {
    const ty = tc.typeOf(lambda.id) orelse return true;
    return switch (db.types.get(ty)) {
        .func => |f| switch (db.types.get(f.ret)) {
            .prim => |prim| prim != .unit and prim != .nothing,
            else => true,
        },
        else => true,
    };
}

/// 判断一元/二元表达式是否已由自定义运算符重载处理（cjc 将其降级为调用，不算未使用运算符结果）。
fn hasOperatorOverload(tc: *const analysis.ItemTypeckData, range: TextRange) bool {
    for (tc.late_occurrences) |occ| {
        if (occ.kind != .call) continue;
        if (occ.range.start == range.start and occ.range.end == range.end) return true;
    }
    return false;
}

/// 按目标声明条目种类判定可作为未使用表达式的值访问。
fn targetDefWarning(db: *analysis.Database, def: DefId) DiscardWarning {
    const entry = db.getDef(def) catch return .none;
    return switch (entry.kind) {
        .field, .variable, .constant, .enum_variant => .unused_expression,
        else => .none,
    };
}

/// 判定调用目标是否为值类型构造（结构体/枚举）或类型值调用。
fn callTargetWarning(db: *analysis.Database, target: analysis.SymbolRef) DiscardWarning {
    if (target != .def) return .none;
    const entry = db.getDef(target.def) catch return .none;
    switch (entry.kind) {
        .constructor, .primary_ctor => {
            const owner = entry.owner orelse return .none;
            const owner_entry = db.getDef(owner) catch return .none;
            return switch (owner_entry.kind) {
                .struct_, .enum_ => .unused_expression,
                else => .none,
            };
        },
        .enum_variant => return .unused_expression,
        .struct_ => return .unused_expression,
        .class_, .enum_ => return .none,
        .type_alias => {
            const header = db.typeAliasHeaderOf(target.def) catch return .none;
            return switch (db.types.get(header.target)) {
                .nominal => |nom| blk: {
                    const target_entry = db.getDef(nom.def) catch break :blk .none;
                    break :blk switch (target_entry.kind) {
                        .struct_, .enum_ => .unused_expression,
                        else => .none,
                    };
                },
                else => .none,
            };
        },
        else => return .none,
    }
}

/// 判定路径表达式在结果丢弃时是否产生 `unused expression`。
fn pathWarning(
    db: *analysis.Database,
    item: common.ItemId,
    rd: *const analysis.FileResolveData,
    tc: *const analysis.ItemTypeckData,
    p: *const common.PathExpr,
) DiscardWarning {
    if (p.segments.len == 0) return .none;
    const seg0 = p.segments[0];
    const key: common.HirKey = .{ .item = item, .hir = p.id };
    if (p.segments.len == 1) {
        if (!seg0.name.is_raw and std.mem.eql(u8, seg0.name.text, "this")) {
            if (rd.early_bindings.get(key)) |sym| {
                if (sym == .def) {
                    if (db.getDef(sym.def)) |entry| {
                        if (entry.kind == .struct_ or entry.kind == .class_) return .unused_expression;
                    } else |_| {}
                }
            }
            return .none;
        }
        if (rd.early_bindings.get(key)) |sym| switch (sym) {
            .local => {
                const loc = rd.getLocal(sym.local.idx) orelse return .none;
                if (loc.kind == .variable and loc.is_mut) return .unused_expression;
                return .none;
            },
            .def => return targetDefWarning(db, sym.def),
            else => return .none,
        };
        return .none;
    }
    if (tc.late_bindings.get(p.id)) |sym| return targetDefWarning(db, sym.def);
    return .none;
}

/// 判定字段访问表达式在结果丢弃时是否产生 `unused expression`（属性 getter 调用不告警）。
fn fieldWarning(
    db: *analysis.Database,
    tc: *const analysis.ItemTypeckData,
    f: *const common.FieldExpr,
) DiscardWarning {
    if (f.base.* == .optional) return .none;
    const sym = tc.late_bindings.get(f.id) orelse return .none;
    if (sym != .def) return .none;
    const entry = db.getDef(sym.def) catch return .none;
    return switch (entry.kind) {
        .field, .variable, .constant, .enum_variant => .unused_expression,
        else => .none,
    };
}

/// 判定下标访问表达式在结果丢弃时是否产生 `unused expression`；仅元组下标降级为字段访问时告警。
fn indexWarning(
    db: *analysis.Database,
    tc: *const analysis.ItemTypeckData,
    ix: *const common.IndexExpr,
) DiscardWarning {
    const base_ty = tc.typeOf(ix.base.id()) orelse return .none;
    return if (db.types.get(base_ty) == .tuple) .unused_expression else .none;
}

/// 判定调用表达式在结果丢弃时是否产生 `unused expression`。
fn callWarning(
    db: *analysis.Database,
    rd: *const analysis.FileResolveData,
    tc: *const analysis.ItemTypeckData,
    item: common.ItemId,
    c: *const common.CallExpr,
) DiscardWarning {
    if (c.callee.* == .path) {
        const p = &c.callee.path;
        if (p.segments.len > 0 and !p.segments[0].name.is_raw and
            (std.mem.eql(u8, p.segments[0].name.text, "this") or std.mem.eql(u8, p.segments[0].name.text, "super")))
        {
            return .none;
        }
    }
    if (tc.late_bindings.get(c.id)) |sym| return callTargetWarning(db, sym);
    return pathCallSugarWarning(db, item, rd, c);
}

/// 对未经晚绑定登记的简单类型/枚举构造路径补充调用目标判定。
fn pathCallSugarWarning(
    db: *analysis.Database,
    item: common.ItemId,
    rd: *const analysis.FileResolveData,
    c: *const common.CallExpr,
) DiscardWarning {
    if (c.callee.* != .path) return .none;
    const p = &c.callee.path;
    if (p.segments.len != 1) return .none;
    const key: common.HirKey = .{ .item = item, .hir = p.id };
    const sym = rd.early_bindings.get(key) orelse return .none;
    if (sym != .def) return .none;
    const entry = db.getDef(sym.def) catch return .none;
    return switch (entry.kind) {
        .struct_, .enum_variant => .unused_expression,
        else => .none,
    };
}

/// 判定一元/二元表达式在结果丢弃时对应的警告类别。
fn operatorWarning(
    tc: *const analysis.ItemTypeckData,
    expr: *const common.HirExpr,
    _: []const u8,
) DiscardWarning {
    const range = expr.range();
    if (hasOperatorOverload(tc, range)) return .none;
    switch (expr.*) {
        .unary => return .operator_result,
        .binary => |b| {
            return switch (b.op) {
                .logical_and, .logical_or => .unused_expression,
                .coalescing, .pipeline, .composition => .none,
                else => .operator_result,
            };
        },
        else => return .none,
    }
}

/// 按 cjc `CheckUselessExpr` 语义对表达式结果被丢弃时的警告分类。
fn classifyWarning(
    db: *analysis.Database,
    item: common.ItemId,
    rd: *const analysis.FileResolveData,
    tc: *const analysis.ItemTypeckData,
    expr: *const common.HirExpr,
    source: []const u8,
) DiscardWarning {
    return switch (expr.*) {
        .int_lit, .float_lit, .rune_lit, .string_lit, .bool_lit, .unit_lit, .tuple_lit, .range_expr, .varray => .unused_expression,
        .path => |*p| pathWarning(db, item, rd, tc, p),
        .field => |*f| fieldWarning(db, tc, f),
        .call => |*c| callWarning(db, rd, tc, item, c),
        .unary, .binary => operatorWarning(tc, expr, source),
        .type_conv => .unused_expression,
        .index => |*ix| indexWarning(db, tc, ix),
        .is_expr, .as_expr, .array_lit, .optional, .str_interp => .none,
        else => .none,
    };
}

/// 分析一个顶层声明项内全部表达式的副作用、结果使用与可丢弃警告事实。
///
/// 指针内存约定：返回切片由 `alloc` 分配，调用者随所属内存池统一释放。
pub fn analyze(
    alloc: std.mem.Allocator,
    db: *analysis.Database,
    file: common.FileId,
    item: common.ItemId,
    lowered_item: frontend.LoweredItem,
    rd: *const analysis.FileResolveData,
    tc: *const analysis.ItemTypeckData,
    cfg: ?*const cfg_mod.Cfg,
    source_text: []const u8,
) analysis.PlatformError![]const SideEffectFact {
    const tokens = try context_mod.tokensOf(db, file);
    var stmt_set: std.AutoHashMapUnmanaged(usize, void) = .empty;
    defer stmt_set.deinit(alloc);
    for (lowered_item.nodes) |node| switch (node) {
        .stmt => |stmt_ptr| if (stmt_ptr.* == .expr) {
            const key = @intFromPtr(stmt_ptr.expr.value);
            try stmt_set.put(alloc, key, {});
        },
        else => {},
    };

    var inactive: std.ArrayListUnmanaged(TextRange) = .empty;
    defer inactive.deinit(alloc);
    const when_ctx: analysis.platform.Context = .{
        .db = db,
        .file = file,
        .arena = alloc,
    };
    try analysis.platform.collectInactiveRanges(when_ctx, alloc, lowered_item, &inactive);

    var used_map: std.AutoHashMapUnmanaged(common.HirId, bool) = .empty;
    defer used_map.deinit(alloc);
    var walker = ValueUseWalker{
        .alloc = alloc,
        .db = db,
        .item = item,
        .rd = rd,
        .tc = tc,
        .used = &used_map,
        .inactive_ranges = inactive.items,
    };
    try walker.markItem(lowered_item.item.*);

    var memo: std.AutoHashMapUnmanaged(common.HirId, Info) = .empty;
    defer memo.deinit(alloc);

    var facts: std.ArrayListUnmanaged(SideEffectFact) = .empty;
    errdefer facts.deinit(alloc);
    for (lowered_item.exprs) |expr| {
        const range = expr.range();
        var in_inactive = false;
        for (inactive.items) |outer| {
            if (outer.start <= range.start and range.end <= outer.end) {
                in_inactive = true;
                break;
            }
        }
        if (in_inactive) continue;
        const policy = const_domain_mod.inferOverflowPolicy(db, file, range.start);
        const info = try classifyMemo(alloc, &memo, expr);
        const is_stmt = stmt_set.contains(@intFromPtr(expr));
        const can_throw = throw_analysis_mod.exprCanThrow(expr, policy);
        const discardable = (info.kind == .pure or info.kind == .load) and !can_throw;
        const result_used = used_map.get(expr.id()) orelse !is_stmt;
        const fact: SideEffectFact = .{
            .hir = expr.id(),
            .range = range,
            .expr = expr,
            .kind = info.kind,
            .statement_level = is_stmt,
            .result_used = result_used,
            .can_throw = can_throw,
            .discardable = discardable,
            .has_div_rem_shift = info.has_div_rem_shift,
            .operator_range = analyzeOperatorRange(expr, tokens, range),
            .graph = graphAtOffset(cfg, range.start),
            .warning = if (result_used) .none else classifyWarning(db, item, rd, tc, expr, source_text),
        };
        try facts.append(alloc, fact);
    }
    return facts.toOwnedSlice(alloc);
}

/// 在失败分配器下运行副作用分析并释放结果，用于校验分配失败路径不泄漏。
fn analyzeAllocFailure(alloc: std.mem.Allocator) !void {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func f(x: Int64): Int64 {
        \\    let y = x + 1
        \\    y / 2
        \\    x
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/side_alloc.cj", src, .{});
    const item = common.ItemId.fromIndex(0);
    const lowered = try db.lower(file);
    const rd = try db.resolve(file);
    const tc = try db.typeCheckItem(.{ .file = file, .item = item });
    const facts = try analyze(alloc, &db, file, item, lowered.lowered_items[0], rd, tc, null, src);
    defer if (facts.len > 0) alloc.free(facts);
    try std.testing.expect(facts.len > 0);
}

test "side_effect.analyze 在任意分配失败点不泄漏" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, analyzeAllocFailure, .{});
}

test "side_effect.analyze 在源码文本缺失时不越界访问运算符后字节" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src = "func f(): Int64 {\n    -1\n    0\n}\n";
    const file = try db.addWorkspaceFile("/flow/short_source.cj", src, .{});
    const item = common.ItemId.fromIndex(0);
    const lowered = try db.lower(file);
    const rd = try db.resolve(file);
    const tc = try db.typeCheckItem(.{ .file = file, .item = item });
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const facts = try analyze(arena.allocator(), &db, file, item, lowered.lowered_items[0], rd, tc, null, "");
    try std.testing.expect(facts.len > 0);
}

test "side_effect.analyze 分类表达式副作用、异常与运算符区间" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\@OverflowWrapping
        \\func f(x: Int64): Int64 {
        \\    1 + 2
        \\    x / 2
        \\    x = 3
        \\    foo()
        \\    x
        \\}
        \\func foo(): Int64 { 1 }
    ;
    const file = try db.addWorkspaceFile("/flow/side.cj", src, .{});
    const item = common.ItemId.fromIndex(0);
    const lowered = try db.lower(file);
    const rd = try db.resolve(file);
    const tc = try db.typeCheckItem(.{ .file = file, .item = item });
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();
    const facts = try analyze(alloc, &db, file, item, lowered.lowered_items[0], rd, tc, null, src);

    const add_start: u32 = @intCast(std.mem.indexOf(u8, src, "1 + 2").?);
    var add_fact: ?SideEffectFact = null;
    var div_fact: ?SideEffectFact = null;
    var assign_fact: ?SideEffectFact = null;
    var call_fact: ?SideEffectFact = null;
    for (facts) |fact| {
        if (fact.expr.* == .binary and fact.expr.binary.op == .add and fact.range.start == add_start) add_fact = fact;
        if (fact.expr.* == .binary and fact.expr.binary.op == .div and fact.operator_range != null) div_fact = fact;
        if (fact.expr.* == .assign) assign_fact = fact;
        if (fact.expr.* == .call and fact.statement_level) call_fact = fact;
    }
    const add = add_fact orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(SideEffectKind.pure, add.kind);
    try std.testing.expect(add.statement_level);
    try std.testing.expect(!add.can_throw);
    try std.testing.expect(add.discardable);
    try std.testing.expect(add.operator_range != null);
    if (add.operator_range) |op_range| {
        try std.testing.expectEqualStrings("+", src[op_range.start..op_range.end]);
    }
    const div = div_fact orelse return error.TestUnexpectedResult;
    try std.testing.expect(div.has_div_rem_shift);
    try std.testing.expect(div.can_throw);
    try std.testing.expect(!div.discardable);
    const assign = assign_fact orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(SideEffectKind.store, assign.kind);
    try std.testing.expect(!assign.discardable);
    const call = call_fact orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(SideEffectKind.call, call.kind);
    try std.testing.expect(call.can_throw);
    try std.testing.expect(!call.discardable);
}

test "side_effect.analyze 一元负字面量归为运算符结果、VArray 字面量归为未使用表达式并统一异常策略" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\@OverflowWrapping
        \\func wrapped(x: Int64): Unit {
        \\    x + 1
        \\    x++
        \\    -1
        \\    VArray<Int64, $2>(1, 2)
        \\}
        \\func defaulted(x: Int64): Unit {
        \\    x + 1
        \\    x++
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/side_warning_policy.cj", src, .{});
    const lowered = try db.lower(file);
    const rd = try db.resolve(file);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();
    const defaulted_pos: u32 = @intCast(std.mem.indexOf(u8, src, "func defaulted").?);

    var wrapped_add: ?bool = null;
    var defaulted_add: ?bool = null;
    var wrapped_inc: ?bool = null;
    var defaulted_inc: ?bool = null;
    var neg_warning: ?DiscardWarning = null;
    var varray_warning: ?DiscardWarning = null;
    for ([_]common.ItemId{ common.ItemId.fromIndex(0), common.ItemId.fromIndex(1) }) |item| {
        const tc = try db.typeCheckItem(.{ .file = file, .item = item });
        const facts = try analyze(alloc, &db, file, item, lowered.lowered_items[item.index()], rd, tc, null, src);
        for (facts) |fact| {
            switch (fact.expr.*) {
                .binary => |b| if (b.op == .add) {
                    if (fact.range.start < defaulted_pos) wrapped_add = fact.can_throw else defaulted_add = fact.can_throw;
                },
                .inc_dec => {
                    if (fact.range.start < defaulted_pos) wrapped_inc = fact.can_throw else defaulted_inc = fact.can_throw;
                },
                .unary => |u| if (u.op == .neg and u.operand.* == .int_lit) {
                    neg_warning = fact.warning;
                },
                .varray => varray_warning = fact.warning,
                else => {},
            }
        }
    }
    try std.testing.expectEqual(@as(?bool, false), wrapped_add);
    try std.testing.expectEqual(@as(?bool, true), defaulted_add);
    try std.testing.expectEqual(@as(?bool, false), wrapped_inc);
    try std.testing.expectEqual(@as(?bool, true), defaulted_inc);
    try std.testing.expectEqual(@as(?DiscardWarning, .operator_result), neg_warning);
    try std.testing.expectEqual(@as(?DiscardWarning, .unused_expression), varray_warning);
}
