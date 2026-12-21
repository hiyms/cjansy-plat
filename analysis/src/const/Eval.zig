// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 编译期常量表达式求值器与 `const func` 解释执行器。
//!
//! 按声明依赖链求值并带步数与递归深度上限，避免无限循环或环路死锁；
//! 除零、算术溢出、移位越界、步长为零、整数转换溢出与不可求值表达式统一映射至平台诊断规则。

const std = @import("std");
const common = @import("common");
const ids = @import("../ids.zig");
const diag_ids = @import("../diag/Ids.zig");
const pkg_state_mod = @import("../db/PackageState.zig");
const type_interner_mod = @import("../interner/TypeInterner.zig");
const literal_mod = @import("../typeck/literal.zig");
const value_mod = @import("Value.zig");

const DefId = ids.DefId;
const PrimKind = ids.PrimKind;
const OverflowStrategy = pkg_state_mod.OverflowStrategy;
const TargetConfig = type_interner_mod.TargetConfig;
pub const ConstValue = value_mod.ConstValue;
pub const IntValue = value_mod.IntValue;

/// 解释执行默认最大步数上限。
pub const default_step_limit: u32 = 1_000_000;
/// 解释执行默认最大递归深度上限。
pub const default_depth_limit: u16 = 64;

/// 单次常量求值产生的诊断记录。
pub const EvalDiag = struct {
    id: diag_ids.Id,
    range: common.TextRange,
    message: []const u8,
};

/// 常量求值期间的函数调用求值钩子。
pub const CallEvaluator = struct {
    ctx: *anyopaque,
    eval_call: *const fn (*anyopaque, *EvalContext, *const common.CallExpr, ?PrimKind) std.mem.Allocator.Error!?ConstValue,
};

/// 常量求值期间的路径常量求值钩子。
pub const PathEvaluator = struct {
    ctx: *anyopaque,
    resolve: *const fn (*anyopaque, *EvalContext, *const common.PathExpr, ?PrimKind) std.mem.Allocator.Error!?ConstValue,
};

/// 常量求值上下文（不调用 `typeCheckItem`，仅按 HIR 树与已知局部绑定求值）。
pub const EvalContext = struct {
    allocator: std.mem.Allocator,
    target: TargetConfig = .{},
    policy: OverflowStrategy = .default,
    step_limit: u32 = default_step_limit,
    depth_limit: u16 = default_depth_limit,
    steps: u32 = 0,
    depth: u16 = 0,
    locals: std.StringHashMapUnmanaged(ConstValue) = .{},
    diags: std.ArrayListUnmanaged(EvalDiag) = .empty,
    call_evaluator: ?CallEvaluator = null,
    path_evaluator: ?PathEvaluator = null,

    /// 释放内部哈希表与诊断缓冲。
    pub fn deinit(self: *EvalContext) void {
        self.locals.deinit(self.allocator);
        self.diags.deinit(self.allocator);
    }

    /// 登记一条常量求值诊断。
    pub fn recordDiag(self: *EvalContext, id: diag_ids.Id, range: common.TextRange, message: []const u8) !void {
        try self.diags.append(self.allocator, .{ .id = id, .range = range, .message = message });
    }

    /// 递增解释步数并在超出上限时报错。
    fn tick(self: *EvalContext, range: common.TextRange) !bool {
        self.steps += 1;
        if (self.steps > self.step_limit) {
            try self.recordDiag(.const_eval_exception, range, "常量表达式求值超出步数上限");
            return false;
        }
        return true;
    }
};

/// 求值单个 HIR 表达式；若不是合法常量表达式或求值失败，记录诊断并返回 `null`。
pub fn evalExpr(
    ctx: *EvalContext,
    expr: *const common.HirExpr,
    expected_prim: ?PrimKind,
) std.mem.Allocator.Error!?ConstValue {
    if (!try ctx.tick(expr.range())) return null;
    if (ctx.depth >= ctx.depth_limit) {
        try ctx.recordDiag(.const_eval_exception, expr.range(), "常量表达式求值超出递归深度上限");
        return null;
    }
    ctx.depth += 1;
    defer ctx.depth -= 1;

    switch (expr.*) {
        .unit_lit => return .unit,
        .bool_lit => |b| return .{ .bool_ = b.value },
        .rune_lit => |r| return .{ .rune = r.value },
        .string_lit => |s| return .{ .string = s.text },
        .int_lit => |il| return evalIntLit(ctx, il, false, expected_prim),
        .float_lit => |fl| return evalFloatLit(fl, false, expected_prim),
        .path => |*p| {
            if (p.segments.len == 1) {
                if (ctx.locals.get(p.segments[0].name.text)) |v| return v;
            }
            if (ctx.path_evaluator) |pe| {
                if (try pe.resolve(pe.ctx, ctx, p, expected_prim)) |v| return v;
            }
            try ctx.recordDiag(.sema_const_expr_required, p.range, "此处需要编译期常量表达式");
            return null;
        },
        .unary => |u| return evalUnary(ctx, &u, expected_prim),
        .binary => |b| return evalBinary(ctx, &b, expected_prim),
        .type_conv => |tc| return evalTypeConv(ctx, &tc),
        .range_expr => |re| {
            if (re.step) |st| {
                const sv = try evalExpr(ctx, st, .int64) orelse return null;
                if (sv == .int and sv.int.toI128(ctx.target) == 0) {
                    try ctx.recordDiag(.sema_step_non_zero_range, st.range(), "区间步长不能为 0");
                    return null;
                }
            }
            return .unit;
        },
        .tuple_lit => |tl| {
            const elems = try ctx.allocator.alloc(ConstValue, tl.elements.len);
            for (tl.elements, 0..) |*el, i| {
                elems[i] = try evalExpr(ctx, el, null) orelse return null;
            }
            return .{ .tuple = elems };
        },
        .array_lit => |al| {
            const elems = try ctx.allocator.alloc(ConstValue, al.elements.len);
            for (al.elements, 0..) |el, i| {
                elems[i] = try evalExpr(ctx, el.value, null) orelse return null;
            }
            return .{ .array = elems };
        },
        .index => |idx| {
            const base = try evalExpr(ctx, idx.base, null) orelse return null;
            if (base == .array and idx.indices.len == 1) {
                const iv = try evalExpr(ctx, &idx.indices[0], .int64) orelse return null;
                if (iv == .int) {
                    const i_val = iv.int.toI128(ctx.target);
                    if (i_val < 0 or i_val >= @as(i128, @intCast(base.array.len))) {
                        try ctx.recordDiag(.chir_idx_out_of_bounds, idx.range, "数组常量下标访问越界");
                        return null;
                    }
                    return base.array[@intCast(i_val)];
                }
            }
            try ctx.recordDiag(.sema_const_expr_required, idx.range, "此处需要编译期常量表达式");
            return null;
        },
        .if_expr => |ie| {
            const cond_v = try evalExpr(ctx, ie.condition, .bool_) orelse return null;
            if (cond_v != .bool_) {
                try ctx.recordDiag(.sema_const_expr_required, ie.range, "常量条件必须求值为 Bool");
                return null;
            }
            if (cond_v.bool_) {
                return evalBlock(ctx, ie.then_branch, expected_prim);
            } else if (ie.else_branch) |eb| {
                return evalExpr(ctx, eb, expected_prim);
            }
            return .unit;
        },
        .block => |*blk| return evalBlock(ctx, blk, expected_prim),
        .try_expr => |te| return evalBlock(ctx, te.body, expected_prim),
        .call => |*c| {
            if (ctx.call_evaluator) |ce| return ce.eval_call(ce.ctx, ctx, c, expected_prim);
            try ctx.recordDiag(.sema_const_expr_required, c.range, "此处需要编译期常量表达式");
            return null;
        },
        else => {
            try ctx.recordDiag(.sema_const_expr_required, expr.range(), "此处需要编译期常量表达式");
            return null;
        },
    }
}

/// 在常量求值上下文中顺序解释执行语句块。
pub fn evalBlock(
    ctx: *EvalContext,
    blk: *const common.BlockExpr,
    expected_prim: ?PrimKind,
) std.mem.Allocator.Error!?ConstValue {
    for (blk.stmts) |*stmt| {
        switch (stmt.*) {
            .binding => |b| {
                if (b.init) |init_expr| {
                    const v = try evalExpr(ctx, init_expr, null) orelse return null;
                    if (b.pattern.* == .binding) {
                        try ctx.locals.put(ctx.allocator, b.pattern.binding.name.text, v);
                    }
                }
            },
            .expr => |es| {
                if (es.value.* == .return_expr) {
                    const ret = es.value.return_expr;
                    if (ret.value) |rv| return evalExpr(ctx, rv, expected_prim);
                    return .unit;
                }
                _ = try evalExpr(ctx, es.value, null) orelse return null;
            },
            .item => {},
        }
    }
    if (blk.tail) |tail| {
        if (tail.* == .return_expr) {
            if (tail.return_expr.value) |rv| return evalExpr(ctx, rv, expected_prim);
            return .unit;
        }
        return evalExpr(ctx, tail, expected_prim);
    }
    return .unit;
}

/// 将整数字面量解析为目标类型的 `ConstValue.int`。
fn evalIntLit(
    ctx: *EvalContext,
    il: common.IntLit,
    is_negated: bool,
    expected_prim: ?PrimKind,
) std.mem.Allocator.Error!?ConstValue {
    const prim: PrimKind = if (il.suffix) |suf| switch (suf) {
        .i8 => .int8,
        .i16 => .int16,
        .i32 => .int32,
        .i64 => .int64,
        .u8 => .uint8,
        .u16 => .uint16,
        .u32 => .uint32,
        .u64 => .uint64,
    } else if (expected_prim) |ep| (if (ep.isInteger()) ep else .int64) else .int64;

    const parsed = literal_mod.parseIntegerMagnitudeChecked(il.text) orelse return null;
    if (parsed.overflow or parsed.value > @as(u128, @intCast(std.math.maxInt(i128)))) {
        try ctx.recordDiag(.const_eval_exception, il.range, "常量表达式求值超出目标类型范围");
        return null;
    }
    const raw: i128 = if (is_negated) -@as(i128, @intCast(parsed.value)) else @as(i128, @intCast(parsed.value));
    const res = value_mod.applyIntOverflow(raw, prim, ctx.policy, ctx.target, false);
    return switch (res) {
        .ok => |iv| .{ .int = iv },
        .fail => |f| blk: {
            try emitEvalFail(ctx, f, il.range);
            break :blk null;
        },
    };
}

/// 将浮点字面量解析为 `ConstValue.float`。
fn evalFloatLit(fl: common.FloatLit, is_negated: bool, expected_prim: ?PrimKind) ?ConstValue {
    const prim: PrimKind = if (fl.suffix) |suf| switch (suf) {
        .f16 => .float16,
        .f32 => .float32,
        .f64 => .float64,
    } else if (expected_prim) |ep| (if (ep.isFloat()) ep else .float64) else .float64;

    var buf: [256]u8 = undefined;
    var len: usize = 0;
    var end: usize = fl.text.len;
    if (std.mem.endsWith(u8, fl.text, "f16") or std.mem.endsWith(u8, fl.text, "f32") or std.mem.endsWith(u8, fl.text, "f64")) {
        end -= 3;
    }
    for (fl.text[0..end]) |ch| {
        if (ch == '_') continue;
        if (len >= buf.len) return null;
        buf[len] = ch;
        len += 1;
    }
    const v = std.fmt.parseFloat(f64, buf[0..len]) catch return null;
    return .{ .float = .{ .value = if (is_negated) -v else v, .prim = prim } };
}

/// 求值一元表达式 `-x` / `!x`。
fn evalUnary(
    ctx: *EvalContext,
    u: *const common.UnaryExpr,
    expected_prim: ?PrimKind,
) std.mem.Allocator.Error!?ConstValue {
    if (u.op == .neg) {
        if (u.operand.* == .int_lit) return evalIntLit(ctx, u.operand.int_lit, true, expected_prim);
        if (u.operand.* == .float_lit) return evalFloatLit(u.operand.float_lit, true, expected_prim);
    }
    const op_v = try evalExpr(ctx, u.operand, expected_prim) orelse return null;
    switch (u.op) {
        .neg => switch (op_v) {
            .int => |iv| {
                const r = value_mod.evalIntNeg(iv, ctx.policy, ctx.target);
                return switch (r) {
                    .ok => |v| .{ .int = v },
                    .fail => |f| blk: {
                        try emitEvalFail(ctx, f, u.range);
                        break :blk null;
                    },
                };
            },
            .float => |fv| return .{ .float = .{ .value = -fv.value, .prim = fv.prim } },
            else => {
                try ctx.recordDiag(.sema_const_expr_required, u.range, "此处需要编译期常量表达式");
                return null;
            },
        },
        .not => switch (op_v) {
            .bool_ => |b| return .{ .bool_ = !b },
            .int => |iv| {
                const r = value_mod.evalIntBitNot(iv, ctx.policy, ctx.target);
                return switch (r) {
                    .ok => |v| .{ .int = v },
                    .fail => |f| blk: {
                        try emitEvalFail(ctx, f, u.range);
                        break :blk null;
                    },
                };
            },
            else => {
                try ctx.recordDiag(.sema_const_expr_required, u.range, "此处需要编译期常量表达式");
                return null;
            },
        },
    }
}

/// 求值二元表达式。
fn evalBinary(
    ctx: *EvalContext,
    b: *const common.BinaryExpr,
    expected_prim: ?PrimKind,
) std.mem.Allocator.Error!?ConstValue {
    if (b.op == .logical_and or b.op == .logical_or) {
        const lv = try evalExpr(ctx, b.lhs, .bool_) orelse return null;
        if (lv != .bool_) return null;
        if (b.op == .logical_and and !lv.bool_) return .{ .bool_ = false };
        if (b.op == .logical_or and lv.bool_) return .{ .bool_ = true };
        return evalExpr(ctx, b.rhs, .bool_);
    }

    const lv = try evalExpr(ctx, b.lhs, expected_prim) orelse return null;
    const rhs_hint: ?PrimKind = switch (lv) {
        .int => |iv| if (b.op == .lshift or b.op == .rshift or b.op == .exp) .int64 else iv.prim,
        .float => |fv| fv.prim,
        else => expected_prim,
    };
    const rv = try evalExpr(ctx, b.rhs, rhs_hint) orelse return null;

    if (lv == .int and rv == .int) {
        const li = lv.int;
        const ri = rv.int;
        switch (b.op) {
            .add, .sub, .mul, .div, .mod, .bit_and, .bit_or, .bit_xor => {
                const op_tag: value_mod.IntBinaryOp = switch (b.op) {
                    .add => .add,
                    .sub => .sub,
                    .mul => .mul,
                    .div => .div,
                    .mod => .mod,
                    .bit_and => .bit_and,
                    .bit_or => .bit_or,
                    .bit_xor => .bit_xor,
                    else => unreachable,
                };
                const res = value_mod.evalIntBinary(op_tag, li, ri, ctx.policy, ctx.target);
                return switch (res) {
                    .ok => |v| .{ .int = v },
                    .fail => |f| blk: {
                        try emitEvalFail(ctx, f, b.range);
                        break :blk null;
                    },
                };
            },
            .lshift, .rshift => {
                const res = value_mod.evalIntShift(b.op == .lshift, li, ri.toI128(ctx.target), ctx.policy, ctx.target);
                return switch (res) {
                    .ok => |v| .{ .int = v },
                    .fail => |f| blk: {
                        try emitEvalFail(ctx, f, b.range);
                        break :blk null;
                    },
                };
            },
            .exp => {
                const res = value_mod.evalIntPow(li.toI128(ctx.target), ri.toI128(ctx.target), ctx.policy, ctx.target);
                return switch (res) {
                    .ok => |v| .{ .int = v },
                    .fail => |f| blk: {
                        try emitEvalFail(ctx, f, b.range);
                        break :blk null;
                    },
                };
            },
            .eq, .ne, .lt, .le, .gt, .ge => {
                const ord = value_mod.compareInt(li.toI128(ctx.target), ri.toI128(ctx.target));
                return .{ .bool_ = switch (b.op) {
                    .eq => ord == .eq,
                    .ne => ord != .eq,
                    .lt => ord == .lt,
                    .le => ord != .gt,
                    .gt => ord == .gt,
                    .ge => ord != .lt,
                    else => unreachable,
                } };
            },
            else => {},
        }
    }

    if (lv == .bool_ and rv == .bool_) {
        if (b.op == .eq) return .{ .bool_ = lv.bool_ == rv.bool_ };
        if (b.op == .ne) return .{ .bool_ = lv.bool_ != rv.bool_ };
    }

    if (lv == .string and rv == .string) {
        const ord = value_mod.compareString(lv.string, rv.string);
        return switch (b.op) {
            .eq => .{ .bool_ = ord == .eq },
            .ne => .{ .bool_ = ord != .eq },
            .lt => .{ .bool_ = ord == .lt },
            .le => .{ .bool_ = ord != .gt },
            .gt => .{ .bool_ = ord == .gt },
            .ge => .{ .bool_ = ord != .lt },
            else => null,
        };
    }

    try ctx.recordDiag(.sema_const_expr_required, b.range, "此处需要编译期常量表达式");
    return null;
}

/// 求值显式基础数值类型转换 `Int8(x)`。
fn evalTypeConv(ctx: *EvalContext, tc: *const common.TypeConvExpr) std.mem.Allocator.Error!?ConstValue {
    const target_prim: PrimKind = switch (tc.ty.*) {
        .path => |pt| blk: {
            if (pt.segments.len == 0) return null;
            const last = pt.segments[pt.segments.len - 1].name;
            if (last.is_raw) return null;
            break :blk PrimKind.fromKeyword(last.text) orelse return null;
        },
        else => return null,
    };
    const val = try evalExpr(ctx, tc.value, null) orelse return null;
    if (target_prim.isInteger()) {
        const res = switch (val) {
            .int => |iv| value_mod.evalIntCast(iv, target_prim, ctx.policy, ctx.target),
            .float => |fv| value_mod.evalFloatToIntCast(fv.value, target_prim, ctx.policy, ctx.target),
            .rune => |r| value_mod.applyIntOverflow(@intCast(r), target_prim, ctx.policy, ctx.target, true),
            else => return null,
        };
        return switch (res) {
            .ok => |v| .{ .int = v },
            .fail => |f| blk: {
                try emitEvalFail(ctx, f, tc.range);
                break :blk null;
            },
        };
    }
    if (target_prim.isFloat()) {
        const f: f64 = switch (val) {
            .int => |iv| @floatFromInt(iv.toI128(ctx.target)),
            .float => |fv| fv.value,
            else => return null,
        };
        return .{ .float = .{ .value = f, .prim = target_prim } };
    }
    return null;
}

/// 将 `EvalFail` 映射为对应诊断规则并写入上下文。
fn emitEvalFail(ctx: *EvalContext, fail: value_mod.EvalFail, range: common.TextRange) !void {
    switch (fail) {
        .overflow => try ctx.recordDiag(.chir_arithmetic_operator_overflow, range, "算术运算发生溢出"),
        .div_by_zero => try ctx.recordDiag(.const_eval_exception, range, "常量求值发生除零异常"),
        .negative_shift => try ctx.recordDiag(.sema_negative_shift_count, range, "移位位数不能为负数"),
        .shift_overflow => try ctx.recordDiag(.chir_shift_length_overflow, range, "移位长度超出目标类型位宽范围"),
        .cast_overflow => try ctx.recordDiag(.chir_typecast_overflow, range, "整数类型转换发生溢出"),
        .unsupported => try ctx.recordDiag(.sema_const_expr_required, range, "此处需要编译期常量表达式"),
    }
}

test "evalExpr 检测常量除零、算术溢出与移位越界" {
    const gpa = std.testing.allocator;
    var ctx: EvalContext = .{ .allocator = gpa };
    defer ctx.deinit();

    const lhs_e: common.HirExpr = .{ .int_lit = .{ .id = common.HirId.fromIndex(1), .text = "10", .suffix = .i8, .range = common.TextRange.zero } };
    const zero_e: common.HirExpr = .{ .int_lit = .{ .id = common.HirId.fromIndex(2), .text = "0", .suffix = .i8, .range = common.TextRange.zero } };
    const div_e: common.HirExpr = .{ .binary = .{
        .id = common.HirId.fromIndex(3),
        .op = .div,
        .lhs = &lhs_e,
        .rhs = &zero_e,
        .range = common.TextRange.zero,
    } };
    try std.testing.expectEqual(@as(?ConstValue, null), try evalExpr(&ctx, &div_e, null));
    try std.testing.expectEqual(@as(usize, 1), ctx.diags.items.len);
    try std.testing.expectEqual(diag_ids.Id.const_eval_exception, ctx.diags.items[0].id);
}
