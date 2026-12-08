// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 普通表达式的常量与区间抽象域（`ConstDomain`）。
//!
//! 在 `ItemChecker` 内部按语句顺序传播局部 `let`/`var` 的常量值与区间，
//! 复用 `const/Value.zig` 的位宽与溢出判定，覆盖：
//! - 一元与二元算术溢出（受所在函数 `@Overflow*` 策略控制）；
//! - 移位负数与位宽越界；
//! - 除零/取模零；
//! - `Array`/`VArray` 字面量下标越界；
//! - 显式整数类型转换溢出。

const std = @import("std");
const common = @import("common");
const ids = @import("../ids.zig");
const diag_ids = @import("../diag/Ids.zig");
const file_state_mod = @import("../db/FileState.zig");
const pkg_state_mod = @import("../db/PackageState.zig");
const type_interner_mod = @import("../interner/TypeInterner.zig");
const literal_mod = @import("literal.zig");
const value_mod = @import("../const/Value.zig");

const PrimKind = ids.PrimKind;
const TypeId = ids.TypeId;
const TypeInterner = type_interner_mod.TypeInterner;
const OverflowStrategy = pkg_state_mod.OverflowStrategy;
const TargetConfig = type_interner_mod.TargetConfig;
const PlatformError = file_state_mod.PlatformError;
const ConstValue = value_mod.ConstValue;
const IntValue = value_mod.IntValue;

/// 表达式的常量域值。
pub const Domain = union(enum) {
    unknown,
    exact: ConstValue,
    int_range: struct {
        lo: i128,
        hi: i128,
        prim: PrimKind,
    },

    /// 分支汇合操作：两个域值取并集（常量相等保留，否则合并为区间或放宽为 `unknown`）。
    pub fn join(a: Domain, b: Domain, target: TargetConfig) Domain {
        if (a == .unknown or b == .unknown) return .unknown;
        if (a == .exact and b == .exact) {
            if (a.exact == .int and b.exact == .int and a.exact.int.prim == b.exact.int.prim) {
                const av = a.exact.int.toI128(target);
                const bv = b.exact.int.toI128(target);
                if (av == bv) return a;
                return .{ .int_range = .{
                    .lo = @min(av, bv),
                    .hi = @max(av, bv),
                    .prim = a.exact.int.prim,
                } };
            }
            if (a.exact == .bool_ and b.exact == .bool_ and a.exact.bool_ == b.exact.bool_) {
                return a;
            }
            return .unknown;
        }
        const ra = asRange(a, target) orelse return .unknown;
        const rb = asRange(b, target) orelse return .unknown;
        if (ra.prim != rb.prim) return .unknown;
        return .{ .int_range = .{
            .lo = @min(ra.lo, rb.lo),
            .hi = @max(ra.hi, rb.hi),
            .prim = ra.prim,
        } };
    }

    /// 提取精确整数值（若为 `exact.int` 或退化单点区间）。
    pub fn exactInt(self: Domain, target: TargetConfig) ?IntValue {
        return switch (self) {
            .exact => |v| if (v == .int) v.int else null,
            .int_range => |r| if (r.lo == r.hi) IntValue.fromI128(r.lo, r.prim, .default, target) else null,
            .unknown => null,
        };
    }

    /// 提取精确整数 `i128` 数值。
    pub fn exactI128(self: Domain, target: TargetConfig) ?i128 {
        return switch (self) {
            .exact => |v| if (v == .int) v.int.toI128(target) else null,
            .int_range => |r| if (r.lo == r.hi) r.lo else null,
            .unknown => null,
        };
    }

    fn asRange(d: Domain, target: TargetConfig) ?struct { lo: i128, hi: i128, prim: PrimKind } {
        return switch (d) {
            .exact => |v| if (v == .int) blk: {
                const n = v.int.toI128(target);
                break :blk .{ .lo = n, .hi = n, .prim = v.int.prim };
            } else null,
            .int_range => |r| .{ .lo = r.lo, .hi = r.hi, .prim = r.prim },
            .unknown => null,
        };
    }
};

/// 局部符号的常量域状态表（按 `LocalSymId.idx` 索引）。
pub const DomainEnv = struct {
    values: std.AutoHashMapUnmanaged(u32, Domain) = .{},
    /// 记录已知固定长度数组（字面量或 `VArray`）的长度（按 `LocalSymId.idx` 索引）。
    array_lens: std.AutoHashMapUnmanaged(u32, u64) = .{},

    /// 释放内部哈希表。
    pub fn deinit(self: *DomainEnv, gpa: std.mem.Allocator) void {
        self.values.deinit(gpa);
        self.array_lens.deinit(gpa);
    }

    /// 清除单个局部变量的常量值（例如被重赋值或进入循环体时放宽为 `unknown`）。
    pub fn invalidate(self: *DomainEnv, local_idx: u32) void {
        _ = self.values.remove(local_idx);
        _ = self.array_lens.remove(local_idx);
    }

    /// 清空全部跟踪的局部常量值（循环边界放宽）。
    pub fn clear(self: *DomainEnv) void {
        self.values.clearRetainingCapacity();
        self.array_lens.clearRetainingCapacity();
    }
};

/// 尝试将当前表达式在 `DomainEnv` 下求值为 `Domain`（不触发额外类型检查，不报错）。
pub fn evalDomain(
    checker: anytype,
    expr: *const common.HirExpr,
    expr_ty: TypeId,
) Domain {
    const db = checker.db;
    const target = db.config.target;
    const policy = checker.currentOverflowStrategy();
    const ty_prim: ?PrimKind = switch (db.types.get(expr_ty)) {
        .prim => |pk| pk,
        .ideal_int => .int64,
        else => null,
    };

    switch (expr.*) {
        .bool_lit => |b| return .{ .exact = .{ .bool_ = b.value } },
        .int_lit => |il| {
            const prim = primFromIntLit(il, ty_prim) orelse return .unknown;
            const mag = literal_mod.parseIntegerMagnitude(il.text) orelse return .unknown;
            const raw: i128 = @intCast(mag);
            const res = value_mod.applyIntOverflow(raw, prim, policy, target, false);
            return switch (res) {
                .ok => |iv| .{ .exact = .{ .int = iv } },
                .fail => .unknown,
            };
        },
        .unary => |u| {
            if (u.op == .neg and u.operand.* == .int_lit) {
                const il = u.operand.int_lit;
                const prim = primFromIntLit(il, ty_prim) orelse return .unknown;
                const mag = literal_mod.parseIntegerMagnitude(il.text) orelse return .unknown;
                const raw: i128 = -@as(i128, @intCast(mag));
                const res = value_mod.applyIntOverflow(raw, prim, policy, target, false);
                return switch (res) {
                    .ok => |iv| .{ .exact = .{ .int = iv } },
                    .fail => .unknown,
                };
            }
            const op_ty = checker.nodeTypeOf(u.operand.id()) orelse expr_ty;
            const op_d = evalDomain(checker, u.operand, op_ty);
            const iv = op_d.exactInt(target) orelse return .unknown;
            return switch (u.op) {
                .neg => switch (value_mod.evalIntNeg(iv, policy, target)) {
                    .ok => |v| .{ .exact = .{ .int = v } },
                    .fail => .unknown,
                },
                .not => switch (value_mod.evalIntBitNot(iv, policy, target)) {
                    .ok => |v| .{ .exact = .{ .int = v } },
                    .fail => .unknown,
                },
            };
        },
        .path => |p| {
            const key: common.HirKey = .{ .item = checker.global_item.item, .hir = p.id };
            const bind = checker.resolve_data.early_bindings.get(key) orelse return .unknown;
            if (bind == .local) {
                return checker.const_domain.values.get(bind.local.idx) orelse .unknown;
            }
            return .unknown;
        },
        .binary => |b| {
            const l_ty = checker.nodeTypeOf(b.lhs.id()) orelse expr_ty;
            const r_ty = checker.nodeTypeOf(b.rhs.id()) orelse expr_ty;
            const ld = evalDomain(checker, b.lhs, l_ty);
            const rd = evalDomain(checker, b.rhs, r_ty);
            const li = ld.exactInt(target) orelse return .unknown;
            const ri = rd.exactInt(target) orelse return .unknown;
            // 若左右任一侧是 ideal_int，统一转换到运算结果类型。
            const op_prim: PrimKind = if (ty_prim) |tp| (if (tp.isInteger()) tp else li.prim) else li.prim;
            const lhs_v = IntValue.fromI128(li.toI128(target), op_prim, policy, target);
            const rhs_v = IntValue.fromI128(ri.toI128(target), op_prim, policy, target);
            const res: value_mod.IntOpResult = switch (b.op) {
                .add => value_mod.evalIntBinary(.add, lhs_v, rhs_v, policy, target),
                .sub => value_mod.evalIntBinary(.sub, lhs_v, rhs_v, policy, target),
                .mul => value_mod.evalIntBinary(.mul, lhs_v, rhs_v, policy, target),
                .div => value_mod.evalIntBinary(.div, lhs_v, rhs_v, policy, target),
                .mod => value_mod.evalIntBinary(.mod, lhs_v, rhs_v, policy, target),
                .bit_and => value_mod.evalIntBinary(.bit_and, lhs_v, rhs_v, policy, target),
                .bit_or => value_mod.evalIntBinary(.bit_or, lhs_v, rhs_v, policy, target),
                .bit_xor => value_mod.evalIntBinary(.bit_xor, lhs_v, rhs_v, policy, target),
                .lshift => value_mod.evalIntShift(true, lhs_v, ri.toI128(target), policy, target),
                .rshift => value_mod.evalIntShift(false, lhs_v, ri.toI128(target), policy, target),
                .exp => value_mod.evalIntPow(li.toI128(target), ri.toI128(target), policy, target),
                else => return .unknown,
            };
            return switch (res) {
                .ok => |v| .{ .exact = .{ .int = v } },
                .fail => .unknown,
            };
        },
        .type_conv => |tc| {
            const target_prim = ty_prim orelse return .unknown;
            if (!target_prim.isInteger()) return .unknown;
            const val_ty = checker.nodeTypeOf(tc.value.id()) orelse TypeInterner.int64_ty;
            const vd = evalDomain(checker, tc.value, val_ty);
            const iv = vd.exactInt(target) orelse return .unknown;
            return switch (value_mod.evalIntCast(iv, target_prim, policy, target)) {
                .ok => |v| .{ .exact = .{ .int = v } },
                .fail => .unknown,
            };
        },
        else => return .unknown,
    }
}

/// 在一元算术表达式检查完成后校验编译期可判定的取负溢出（如 `-Int8.Min`）。
pub fn checkUnaryOverflow(
    checker: anytype,
    u: *const common.UnaryExpr,
    op_ty: TypeId,
) PlatformError!void {
    if (u.op != .neg) return;
    // 负字面量自身已由 `checkUnaryExpr` 的字面量分支做范围检查，这里跳过避免重复报错。
    if (u.operand.* == .int_lit or u.operand.* == .float_lit) return;
    const db = checker.db;
    const d = db.types.get(op_ty);
    if (d != .prim or !d.prim.isSignedInt()) return;
    const target = db.config.target;
    const policy = checker.currentOverflowStrategy();
    const op_d = evalDomain(checker, u.operand, op_ty);
    const iv = op_d.exactInt(target) orelse return;
    const res = value_mod.evalIntNeg(iv, policy, target);
    if (res == .fail) {
        try emitFailDiag(checker, res.fail, u.range);
    }
}

/// 在二元算术/移位/求幂表达式检查完成后校验编译期可判定的溢出、除零与移位越界。
pub fn checkBinaryOverflow(
    checker: anytype,
    b: *const common.BinaryExpr,
    lhs_ty: TypeId,
    rhs_ty: TypeId,
    res_ty: TypeId,
) PlatformError!void {
    const db = checker.db;
    const target = db.config.target;
    const policy = checker.currentOverflowStrategy();
    const res_prim: ?PrimKind = switch (db.types.get(res_ty)) {
        .prim => |pk| if (pk.isInteger()) pk else null,
        .ideal_int => .int64,
        else => null,
    };

    const ld = evalDomain(checker, b.lhs, lhs_ty);
    const rd = evalDomain(checker, b.rhs, rhs_ty);

    // 移位检查：即使左侧未知，只要右侧移位量已知即可判定负数或超出位宽。
    if (b.op == .lshift or b.op == .rshift) {
        const l_prim = res_prim orelse return;
        const shift_v = rd.exactI128(target) orelse return;
        const bw = value_mod.intBitWidth(l_prim, target) orelse return;
        if (shift_v < 0) {
            try checker.emitDiagWithId(.sema_negative_shift_count, b.rhs.range(), "移位位数不能为负数");
        } else if (shift_v >= @as(i128, bw)) {
            try checker.emitDiagWithId(.chir_shift_length_overflow, b.range, "移位长度超出目标类型位宽范围");
        }
        return;
    }

    // 除零/取模零检查：只要右侧常量为 0 即可判定。
    if (b.op == .div or b.op == .mod) {
        if (rd.exactI128(target)) |rv| {
            if (rv == 0) {
                try checker.emitDiagWithId(.const_eval_exception, b.range, "整数除法或取模运算除数不能为 0");
                return;
            }
        }
    }

    const op_prim = res_prim orelse return;
    const li = ld.exactInt(target) orelse return;
    const ri = rd.exactInt(target) orelse return;
    const lhs_v = IntValue.fromI128(li.toI128(target), op_prim, policy, target);
    const rhs_v = IntValue.fromI128(ri.toI128(target), op_prim, policy, target);

    const res: value_mod.IntOpResult = switch (b.op) {
        .add => value_mod.evalIntBinary(.add, lhs_v, rhs_v, policy, target),
        .sub => value_mod.evalIntBinary(.sub, lhs_v, rhs_v, policy, target),
        .mul => value_mod.evalIntBinary(.mul, lhs_v, rhs_v, policy, target),
        .div => value_mod.evalIntBinary(.div, lhs_v, rhs_v, policy, target),
        .mod => value_mod.evalIntBinary(.mod, lhs_v, rhs_v, policy, target),
        .exp => value_mod.evalIntPow(li.toI128(target), ri.toI128(target), policy, target),
        else => return,
    };
    if (res == .fail) {
        try emitFailDiag(checker, res.fail, b.range);
    }
}

/// 在显式整数类型转换 `Int8(x)` 检查完成后校验编译期可判定的转换溢出。
pub fn checkTypeConvOverflow(
    checker: anytype,
    tc: *const common.TypeConvExpr,
    val_ty: TypeId,
    target_ty: TypeId,
) PlatformError!void {
    const db = checker.db;
    const td = db.types.get(target_ty);
    if (td != .prim or !td.prim.isInteger()) return;
    const target = db.config.target;
    const policy = checker.currentOverflowStrategy();
    const vd = evalDomain(checker, tc.value, val_ty);
    const iv = vd.exactInt(target) orelse return;
    const res = value_mod.evalIntCast(iv, td.prim, policy, target);
    if (res == .fail) {
        try emitFailDiag(checker, res.fail, tc.range);
    }
}

/// 在 `VArray` 或已知固定长度数组的下标访问上校验编译期可判定的越界下标。
pub fn checkIndexBounds(
    checker: anytype,
    base_expr: *const common.HirExpr,
    base_ty: TypeId,
    idx_expr: *const common.HirExpr,
    idx_ty: TypeId,
    range: common.TextRange,
) PlatformError!void {
    const db = checker.db;
    const target = db.config.target;
    const known_len: ?u64 = blk: {
        if (db.types.get(base_ty) == .varray) {
            break :blk db.types.get(base_ty).varray.len;
        }
        if (base_expr.* == .array_lit) {
            break :blk base_expr.array_lit.elements.len;
        }
        if (base_expr.* == .path) {
            const key: common.HirKey = .{ .item = checker.global_item.item, .hir = base_expr.path.id };
            if (checker.resolve_data.early_bindings.get(key)) |bind| {
                if (bind == .local) break :blk checker.const_domain.array_lens.get(bind.local.idx);
            }
        }
        break :blk null;
    };
    const len = known_len orelse return;
    const idx_d = evalDomain(checker, idx_expr, idx_ty);
    const iv = idx_d.exactI128(target) orelse return;
    if (iv < 0 or iv >= @as(i128, @intCast(len))) {
        try checker.emitDiagWithId(.chir_idx_out_of_bounds, range, "数组常量下标访问越界");
    }
}

/// 将 `value_mod.EvalFail` 映射到 `ItemChecker` 诊断。
fn emitFailDiag(checker: anytype, fail: value_mod.EvalFail, range: common.TextRange) PlatformError!void {
    switch (fail) {
        .overflow => try checker.emitDiagWithId(.chir_arithmetic_operator_overflow, range, "算术运算发生溢出"),
        .div_by_zero => try checker.emitDiagWithId(.const_eval_exception, range, "整数除法或取模运算除数不能为 0"),
        .negative_shift => try checker.emitDiagWithId(.sema_negative_shift_count, range, "移位位数不能为负数"),
        .shift_overflow => try checker.emitDiagWithId(.chir_shift_length_overflow, range, "移位长度超出目标类型位宽范围"),
        .cast_overflow => try checker.emitDiagWithId(.chir_typecast_overflow, range, "整数类型转换发生溢出"),
        .unsupported => {},
    }
}

/// 从整数字面量后缀或推导类型提取目标整数 `PrimKind`。
fn primFromIntLit(il: common.IntLit, fallback: ?PrimKind) ?PrimKind {
    if (il.suffix) |suf| {
        return switch (suf) {
            .i8 => .int8,
            .i16 => .int16,
            .i32 => .int32,
            .i64 => .int64,
            .u8 => .uint8,
            .u16 => .uint16,
            .u32 => .uint32,
            .u64 => .uint64,
        };
    }
    if (fallback) |fb| {
        if (fb.isInteger()) return fb;
    }
    return .int64;
}

test "Domain.join 合并常量与区间" {
    const t64: TargetConfig = .{ .pointer_width = .bits64 };
    const d1: Domain = .{ .exact = .{ .int = IntValue.fromI128(1, .int64, .default, t64) } };
    const d2: Domain = .{ .exact = .{ .int = IntValue.fromI128(5, .int64, .default, t64) } };
    const joined = Domain.join(d1, d2, t64);
    try std.testing.expect(joined == .int_range);
    try std.testing.expectEqual(@as(i128, 1), joined.int_range.lo);
    try std.testing.expectEqual(@as(i128, 5), joined.int_range.hi);
}
