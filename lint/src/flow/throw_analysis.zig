// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 表达式异常可抛出性与函数级溢出策略判定共享逻辑：供 CFG 异常边、副作用分类与常量域复用。

const std = @import("std");
const common = @import("common");
const analysis = @import("analysis");

const DefId = analysis.DefId;
const OverflowStrategy = analysis.OverflowStrategy;
const FileId = common.FileId;

/// 推断指定字节位置所属函数声明的 `@Overflow*` 策略；未注解返回 `.default`。
pub fn inferOverflowPolicy(db: *analysis.Database, file: FileId, offset: u32) OverflowStrategy {
    const pkg = db.packageOfFile(file) catch return .default;
    const ps = db.packageState(pkg) catch return .default;
    const defs = ps.file_defs.get(file) orelse return .default;
    const rd = db.resolve(file) catch return .default;
    var best: ?DefId = null;
    var best_len: u32 = std.math.maxInt(u32);
    for (defs) |def_id| {
        const entry = db.getDef(def_id) catch continue;
        if (entry.annotation.overflow == .default) continue;
        const info = rd.def_source_infos.get(def_id) orelse continue;
        if (!rangeContains(info.decl_range, offset)) continue;
        const len = info.decl_range.len();
        if (len < best_len) {
            best = def_id;
            best_len = len;
        }
    }
    if (best) |def_id| {
        const entry = db.getDef(def_id) catch return .default;
        return entry.annotation.overflow;
    }
    return .default;
}

/// 判断区间是否包含给定字节位置。
fn rangeContains(range: common.TextRange, offset: u32) bool {
    return offset >= range.start and offset <= range.end;
}

/// 判断二元算术运算在指定溢出策略与结构下是否可能抛出。
pub fn binaryCanThrow(op: common.BinaryOp, policy: OverflowStrategy) bool {
    return switch (op) {
        .div, .mod, .lshift, .rshift, .exp => true,
        .add, .sub, .mul => policy == .default or policy == .throwing,
        else => false,
    };
}

/// 判断一元运算在指定溢出策略下是否可能抛出；字面量取负不会溢出。
pub fn unaryCanThrow(u: *const common.UnaryExpr, policy: OverflowStrategy) bool {
    if (u.op != .neg) return false;
    if (u.operand.* == .int_lit or u.operand.* == .float_lit) return false;
    return policy == .default or policy == .throwing;
}

/// 判断自增/自减在指定溢出策略下是否可能因整数溢出抛出。
pub fn incDecCanThrow(policy: OverflowStrategy) bool {
    return policy == .default or policy == .throwing;
}

/// 判断表达式是否包含可能在运行时抛出异常或发散的操作。
/// 与 `side_effect` 的 `can_throw` 共用同一递归判定，并考虑当前溢出策略与 `inc_dec`。
pub fn exprCanThrow(expr: *const common.HirExpr, policy: OverflowStrategy) bool {
    switch (expr.*) {
        .unit_lit, .bool_lit, .rune_lit, .string_lit, .int_lit, .float_lit, .wildcard, .path => return false,
        .throw_expr => return true,
        .call, .index, .type_conv, .as_expr, .range_expr, .try_expr => return true,
        .binary => |bin| return binaryCanThrow(bin.op, policy) or exprCanThrow(bin.lhs, policy) or exprCanThrow(bin.rhs, policy),
        .unary => |u| return unaryCanThrow(&u, policy) or exprCanThrow(u.operand, policy),
        .inc_dec => |d| return incDecCanThrow(policy) or exprCanThrow(d.operand, policy),
        .assign => |asg| return exprCanThrow(asg.lhs, policy) or exprCanThrow(asg.rhs, policy),
        .field => |f| return exprCanThrow(f.base, policy),
        .optional => |o| return exprCanThrow(o.operand, policy),
        .is_expr => |ie| return exprCanThrow(ie.operand, policy),
        .varray => |va| {
            for (va.args) |arg| if (exprCanThrow(arg.value, policy)) return true;
            if (va.trailing_lambda) |tl| if (exprCanThrow(tl, policy)) return true;
            return false;
        },
        .tuple_lit => |tl| {
            for (tl.elements) |*el| if (exprCanThrow(el, policy)) return true;
            return false;
        },
        .array_lit => |al| {
            for (al.elements) |el| if (exprCanThrow(el.value, policy)) return true;
            return false;
        },
        .let_destructor => |ld| return exprCanThrow(ld.value, policy),
        .lambda => return false,
        .block => |*blk| return blockCanThrow(blk, policy),
        .if_expr => |ie| {
            if (exprCanThrow(ie.condition, policy)) return true;
            if (blockCanThrow(ie.then_branch, policy)) return true;
            if (ie.else_branch) |eb| return exprCanThrow(eb, policy);
            return false;
        },
        .match_expr => |me| {
            if (me.selector) |sel| if (exprCanThrow(sel, policy)) return true;
            for (me.cases) |mc| switch (mc) {
                .pattern => |pc| {
                    if (pc.guard) |g| if (exprCanThrow(g, policy)) return true;
                    if (blockCanThrow(pc.body, policy)) return true;
                },
                .expr => |ec| {
                    if (exprCanThrow(ec.value, policy)) return true;
                    if (blockCanThrow(ec.body, policy)) return true;
                },
            };
            return false;
        },
        .while_expr => |we| return exprCanThrow(we.condition, policy) or blockCanThrow(we.body, policy),
        .do_while_expr => |dw| return blockCanThrow(dw.body, policy) or exprCanThrow(dw.condition, policy),
        .for_in_expr => |fi| {
            if (exprCanThrow(fi.iterable, policy)) return true;
            if (fi.guard) |g| if (exprCanThrow(g, policy)) return true;
            return blockCanThrow(fi.body, policy);
        },
        .return_expr => |ret| return if (ret.value) |v| exprCanThrow(v, policy) else false,
        .unsafe => |us| return blockCanThrow(us.body, policy),
        .synchronized => |sy| return exprCanThrow(sy.mutex, policy) or blockCanThrow(sy.body, policy),
        .spawn => |sp| {
            if (sp.context) |c| if (exprCanThrow(c, policy)) return true;
            return exprCanThrow(sp.task, policy);
        },
        .macro_call => |mc| return if (mc.inner) |inner| exprCanThrow(inner, policy) else false,
        .if_available => |ia| {
            for (ia.args) |arg| if (exprCanThrow(arg.value, policy)) return true;
            return false;
        },
        .perform => |pf| return exprCanThrow(pf.value, policy),
        .resume_expr => |re| {
            if (re.value) |v| if (exprCanThrow(v, policy)) return true;
            if (re.modifier_value) |mv| if (exprCanThrow(mv, policy)) return true;
            return false;
        },
        .str_interp => |si| {
            for (si.parts) |part| switch (part) {
                .text => {},
                .interpolation => |ib| if (blockCanThrow(ib.body, policy)) return true,
            };
            return false;
        },
        .quote, .jump => return false,
    }
}

/// 判断语句块是否包含可能在运行时抛出异常或发散的操作。
pub fn blockCanThrow(block: *const common.BlockExpr, policy: OverflowStrategy) bool {
    for (block.stmts) |stmt| switch (stmt) {
        .expr => |es| if (exprCanThrow(es.value, policy)) return true,
        .binding => |b| if (b.init) |init| if (exprCanThrow(init, policy)) return true,
        .item => {},
    };
    if (block.tail) |tail| return exprCanThrow(tail, policy);
    return false;
}
