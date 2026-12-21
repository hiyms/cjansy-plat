// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 编译期常量值表示、基础类型位宽与溢出策略求值原语。
//!
//! 供 `const/Eval.zig`、`typeck/ConstDomain.zig` 与 `platform/When.zig` 共同复用。

const std = @import("std");
const ids = @import("../ids.zig");
const pkg_state_mod = @import("../db/PackageState.zig");
const type_interner_mod = @import("../interner/TypeInterner.zig");

const DefId = ids.DefId;
const PrimKind = ids.PrimKind;
const OverflowStrategy = pkg_state_mod.OverflowStrategy;
const TargetConfig = type_interner_mod.TargetConfig;

/// 整数常量值（保留低位补码表示、基础整数类型与当前生效溢出策略）。
pub const IntValue = struct {
    /// 目标类型位宽内的补码位模式（高位已按类型符号或零扩展至 64 位）。
    bits: u64,
    prim: PrimKind,
    /// 由 `@Overflow*` 决定；未注解时为 `default`，按抛出语义处理。
    policy: OverflowStrategy = .default,

    /// 从有符号 128 位整数构造目标位宽内的 `IntValue`（调用前须确认值已在目标范围内）。
    pub fn fromI128(v: i128, prim: PrimKind, policy: OverflowStrategy, target: TargetConfig) IntValue {
        const bw = intBitWidth(prim, target) orelse 64;
        const raw: u64 = @truncate(@as(u128, @bitCast(v)));
        return .{
            .bits = normalizeBits(raw, bw, prim.isUnsignedInt()),
            .prim = prim,
            .policy = policy,
        };
    }

    /// 转换为精确的有符号 128 位数值（用于统一范围与算术运算）。
    pub fn toI128(self: IntValue, target: TargetConfig) i128 {
        const bw = intBitWidth(self.prim, target) orelse 64;
        if (self.prim.isUnsignedInt()) {
            const masked = maskBits(self.bits, bw);
            return @intCast(masked);
        }
        return signExtendToI128(self.bits, bw);
    }
};

/// 浮点常量值（保留 IEEE 754 `f64` 数值与目标浮点类型）。
pub const FloatValue = struct {
    value: f64,
    prim: PrimKind,
};

/// 编译期常量值联合体。
pub const ConstValue = union(enum) {
    unit,
    nothing,
    bool_: bool,
    rune: u21,
    string: []const u8,
    int: IntValue,
    float: FloatValue,
    array: []const ConstValue,
    tuple: []const ConstValue,
    enum_ctor: struct { def: DefId, args: []const ConstValue },
    ctor: struct { def: DefId, args: []const ConstValue },
};

/// 常量算术或转换求值失败原因。
pub const EvalFail = enum(u8) {
    /// 算术溢出（仅在 `default`/`throwing` 策略下产生）。
    overflow,
    /// 除零或取模零。
    div_by_zero,
    /// 移位位数为负数。
    negative_shift,
    /// 移位位数大于等于目标整数位宽。
    shift_overflow,
    /// 整数类型转换超出目标类型范围。
    cast_overflow,
    /// 运算类型不匹配或不支持常量求值。
    unsupported,
};

/// 常量求值原语返回结果。
pub const IntOpResult = union(enum) {
    ok: IntValue,
    fail: EvalFail,
};

/// 整数类型上下界区间（含端点）。
pub const IntBounds = struct {
    min: i128,
    max: i128,
    bits: u7,
    is_unsigned: bool,
};

/// 返回整数基础类型的有效位宽（`IntNative`/`UIntNative` 随目标指针宽度变化）；非整数返回 `null`。
pub fn intBitWidth(prim: PrimKind, target: TargetConfig) ?u7 {
    return switch (prim) {
        .int8, .uint8 => 8,
        .int16, .uint16 => 16,
        .int32, .uint32 => 32,
        .int64, .uint64 => 64,
        .int_native, .uint_native => @intCast(@backingInt(target.pointer_width)),
        else => null,
    };
}

/// 返回整数基础类型的精确上下界与位宽信息；非整数返回 `null`。
pub fn intBounds(prim: PrimKind, target: TargetConfig) ?IntBounds {
    const bw = intBitWidth(prim, target) orelse return null;
    if (prim.isUnsignedInt()) {
        const max_u: u128 = (@as(u128, 1) << bw) - 1;
        return .{
            .min = 0,
            .max = @intCast(max_u),
            .bits = bw,
            .is_unsigned = true,
        };
    }
    const half: i128 = @as(i128, 1) << (bw - 1);
    return .{
        .min = -half,
        .max = half - 1,
        .bits = bw,
        .is_unsigned = false,
    };
}

/// 保留低 `bw` 位。
pub fn maskBits(bits: u64, bw: u7) u64 {
    if (bw >= 64) return bits;
    return bits & ((@as(u64, 1) << @intCast(bw)) - 1);
}

/// 将 `bits` 按位宽 `bw` 与有无符号规范化到 `u64`。
pub fn normalizeBits(bits: u64, bw: u7, is_unsigned: bool) u64 {
    const masked = maskBits(bits, bw);
    if (is_unsigned or bw >= 64) return masked;
    const sign_bit = @as(u64, 1) << @intCast(bw - 1);
    if ((masked & sign_bit) != 0) {
        return masked | (~((@as(u64, 1) << @intCast(bw)) - 1));
    }
    return masked;
}

/// 将低 `bw` 位补码有符号扩展到 `i128`。
pub fn signExtendToI128(bits: u64, bw: u7) i128 {
    if (bw >= 64) {
        return @as(i64, @bitCast(bits));
    }
    const masked: u64 = maskBits(bits, bw);
    const sign_bit: u64 = @as(u64, 1) << @intCast(bw - 1);
    if ((masked & sign_bit) != 0) {
        const ext = masked | (~((@as(u64, 1) << @intCast(bw)) - 1));
        return @as(i64, @bitCast(ext));
    }
    return @intCast(masked);
}

/// 按溢出策略将精确 `i128` 结果收敛到目标整数类型。
pub fn applyIntOverflow(
    raw: i128,
    prim: PrimKind,
    policy: OverflowStrategy,
    target: TargetConfig,
    is_cast: bool,
) IntOpResult {
    const b = intBounds(prim, target) orelse return .{ .fail = .unsupported };
    if (raw >= b.min and raw <= b.max) {
        return .{ .ok = IntValue.fromI128(raw, prim, policy, target) };
    }
    return switch (policy) {
        .default, .throwing => .{ .fail = if (is_cast) .cast_overflow else .overflow },
        .wrapping => .{ .ok = IntValue.fromI128(raw, prim, policy, target) },
        .saturating => blk: {
            const clamped = if (raw < b.min) b.min else b.max;
            break :blk .{ .ok = IntValue.fromI128(clamped, prim, policy, target) };
        },
    };
}

/// 整数一元取负 `-x`。
pub fn evalIntNeg(val: IntValue, policy: OverflowStrategy, target: TargetConfig) IntOpResult {
    if (val.prim.isUnsignedInt()) return .{ .fail = .unsupported };
    const x = val.toI128(target);
    return applyIntOverflow(-x, val.prim, policy, target, false);
}

/// 整数一元按位取反 `!x`。
pub fn evalIntBitNot(val: IntValue, policy: OverflowStrategy, target: TargetConfig) IntOpResult {
    const bw = intBitWidth(val.prim, target) orelse return .{ .fail = .unsupported };
    const inverted = normalizeBits(~val.bits, bw, val.prim.isUnsignedInt());
    return .{ .ok = .{ .bits = inverted, .prim = val.prim, .policy = policy } };
}

/// 将无符号精确结果 `raw` 按目标整数类型范围与溢出策略收敛。
fn applyUnsignedOverflow(
    raw: u128,
    prim: PrimKind,
    policy: OverflowStrategy,
    target: TargetConfig,
) IntOpResult {
    const bounds = intBounds(prim, target) orelse return .{ .fail = .unsupported };
    const max_u: u128 = @intCast(bounds.max);
    if (raw <= max_u) {
        return .{ .ok = IntValue.fromI128(@intCast(raw), prim, policy, target) };
    }
    return switch (policy) {
        .default, .throwing => .{ .fail = .overflow },
        .wrapping => blk: {
            const bw = intBitWidth(prim, target) orelse break :blk .{ .fail = .unsupported };
            break :blk .{ .ok = .{
                .bits = normalizeBits(@truncate(raw), bw, true),
                .prim = prim,
                .policy = policy,
            } };
        },
        .saturating => .{ .ok = IntValue.fromI128(bounds.max, prim, policy, target) },
    };
}

/// 整数二元算术/位运算种类。
pub const IntBinaryOp = enum { add, sub, mul, div, mod, bit_and, bit_or, bit_xor };

/// 整数二元算术与位运算（`+`、`-`、`*`、`/`、`%`、`&`、`|`、`^`）。
pub fn evalIntBinary(
    op: IntBinaryOp,
    lhs: IntValue,
    rhs: IntValue,
    policy: OverflowStrategy,
    target: TargetConfig,
) IntOpResult {
    const prim = lhs.prim;
    const bw = intBitWidth(prim, target) orelse return .{ .fail = .unsupported };
    const a = lhs.toI128(target);
    const b = rhs.toI128(target);
    const is_unsigned = prim.isUnsignedInt();
    const a_u: u128 = @intCast(maskBits(lhs.bits, bw));
    const b_u: u128 = @intCast(maskBits(rhs.bits, bw));
    return switch (op) {
        .add => blk: {
            if (is_unsigned) break :blk applyUnsignedOverflow(a_u + b_u, prim, policy, target);
            break :blk applyIntOverflow(a + b, prim, policy, target, false);
        },
        .sub => blk: {
            if (is_unsigned) break :blk applyIntOverflow(@as(i128, @intCast(a_u)) - @as(i128, @intCast(b_u)), prim, policy, target, false);
            break :blk applyIntOverflow(a - b, prim, policy, target, false);
        },
        .mul => blk: {
            if (is_unsigned) break :blk applyUnsignedOverflow(a_u * b_u, prim, policy, target);
            break :blk applyIntOverflow(a * b, prim, policy, target, false);
        },
        .div => blk: {
            if (b == 0) break :blk .{ .fail = .div_by_zero };
            break :blk applyIntOverflow(@divTrunc(a, b), prim, policy, target, false);
        },
        .mod => blk: {
            if (b == 0) break :blk .{ .fail = .div_by_zero };
            // 仓颉中 `INT_MIN % -1` 在有符号整数上不溢出，结果为 0。
            const bounds = intBounds(prim, target) orelse break :blk .{ .fail = .unsupported };
            if (!bounds.is_unsigned and a == bounds.min and b == -1) {
                break :blk .{ .ok = IntValue.fromI128(0, prim, policy, target) };
            }
            break :blk applyIntOverflow(@rem(a, b), prim, policy, target, false);
        },
        .bit_and => .{ .ok = .{
            .bits = normalizeBits(lhs.bits & rhs.bits, bw, prim.isUnsignedInt()),
            .prim = prim,
            .policy = policy,
        } },
        .bit_or => .{ .ok = .{
            .bits = normalizeBits(lhs.bits | rhs.bits, bw, prim.isUnsignedInt()),
            .prim = prim,
            .policy = policy,
        } },
        .bit_xor => .{ .ok = .{
            .bits = normalizeBits(lhs.bits ^ rhs.bits, bw, prim.isUnsignedInt()),
            .prim = prim,
            .policy = policy,
        } },
    };
}

/// 整数移位运算 `lhs << rhs` / `lhs >> rhs`。
/// 移位位数为负或大于等于目标位宽时按语义报错。
pub fn evalIntShift(
    is_left: bool,
    lhs: IntValue,
    rhs_val: i128,
    policy: OverflowStrategy,
    target: TargetConfig,
) IntOpResult {
    const bw = intBitWidth(lhs.prim, target) orelse return .{ .fail = .unsupported };
    if (rhs_val < 0) return .{ .fail = .negative_shift };
    if (rhs_val >= @as(i128, bw)) return .{ .fail = .shift_overflow };
    const shift: u6 = @intCast(rhs_val);
    const res_bits: u64 = if (is_left)
        normalizeBits(lhs.bits << shift, bw, lhs.prim.isUnsignedInt())
    else if (lhs.prim.isUnsignedInt())
        normalizeBits(maskBits(lhs.bits, bw) >> shift, bw, true)
    else blk: {
        const signed_v: i64 = @intCast(lhs.toI128(target));
        break :blk normalizeBits(@bitCast(signed_v >> shift), bw, false);
    };
    return .{ .ok = .{ .bits = res_bits, .prim = lhs.prim, .policy = policy } };
}

/// 整数求幂运算 `base ** exp`（`Int64 ** UInt64 -> Int64`）。
pub fn evalIntPow(
    base: i128,
    exp: i128,
    policy: OverflowStrategy,
    target: TargetConfig,
) IntOpResult {
    if (exp < 0) return .{ .fail = .unsupported };
    const bounds = intBounds(.int64, target) orelse return .{ .fail = .unsupported };
    if (exp == 0) return .{ .ok = IntValue.fromI128(1, .int64, policy, target) };
    if (base == 0) return .{ .ok = IntValue.fromI128(0, .int64, policy, target) };
    if (base == 1) return .{ .ok = IntValue.fromI128(1, .int64, policy, target) };
    if (base == -1) {
        const v: i128 = if (@rem(exp, 2) == 0) 1 else -1;
        return .{ .ok = IntValue.fromI128(v, .int64, policy, target) };
    }

    var acc: i128 = 1;
    var cur: i128 = base;
    var e: u128 = @intCast(exp);
    var overflowed = false;
    while (e > 0) : (e >>= 1) {
        if ((e & 1) != 0) {
            const m = @mulWithOverflow(acc, cur);
            if (m[1] != 0 or m[0] < bounds.min or m[0] > bounds.max) {
                overflowed = true;
                if (policy == .default or policy == .throwing) return .{ .fail = .overflow };
                acc = @as(i64, @truncate(m[0]));
            } else {
                acc = m[0];
            }
        }
        if (e > 1) {
            const sq = @mulWithOverflow(cur, cur);
            if (sq[1] != 0 or sq[0] < bounds.min or sq[0] > bounds.max) {
                overflowed = true;
                if (policy == .default or policy == .throwing) return .{ .fail = .overflow };
                cur = @as(i64, @truncate(sq[0]));
            } else {
                cur = sq[0];
            }
        }
    }
    if (overflowed and policy == .saturating) {
        const neg_result = base < 0 and (@rem(exp, 2) != 0);
        return .{ .ok = IntValue.fromI128(if (neg_result) bounds.min else bounds.max, .int64, policy, target) };
    }
    return .{ .ok = IntValue.fromI128(acc, .int64, policy, target) };
}

/// 整数类型转换 `Target(src)`，按溢出策略判定是否越界。
pub fn evalIntCast(
    src: IntValue,
    target_prim: PrimKind,
    policy: OverflowStrategy,
    target: TargetConfig,
) IntOpResult {
    if (!target_prim.isInteger()) return .{ .fail = .unsupported };
    const v = src.toI128(target);
    return applyIntOverflow(v, target_prim, policy, target, true);
}

/// 浮点到整数的类型转换 `IntTarget(flt)`，按溢出策略判定越界。
pub fn evalFloatToIntCast(
    flt: f64,
    target_prim: PrimKind,
    policy: OverflowStrategy,
    target: TargetConfig,
) IntOpResult {
    const bounds = intBounds(target_prim, target) orelse return .{ .fail = .unsupported };
    if (std.math.isNan(flt) or std.math.isInf(flt)) {
        return switch (policy) {
            .default, .throwing => .{ .fail = .cast_overflow },
            .wrapping => .{ .ok = IntValue.fromI128(0, target_prim, policy, target) },
            .saturating => .{ .ok = IntValue.fromI128(if (std.math.isNan(flt)) 0 else if (flt < 0) bounds.min else bounds.max, target_prim, policy, target) },
        };
    }
    const min_f: f64 = @floatFromInt(bounds.min);
    const max_f: f64 = @floatFromInt(bounds.max);
    if (flt < min_f or flt > max_f) {
        return switch (policy) {
            .default, .throwing => .{ .fail = .cast_overflow },
            .wrapping => .{ .ok = IntValue.fromI128(0, target_prim, policy, target) },
            .saturating => .{ .ok = IntValue.fromI128(if (flt < min_f) bounds.min else bounds.max, target_prim, policy, target) },
        };
    }
    const truncated: i128 = @intFromFloat(@trunc(flt));
    return applyIntOverflow(truncated, target_prim, policy, target, true);
}

/// 比较两个数值常量（供 `Eval.zig` 与 `platform/When.zig` 共用）。
pub fn compareInt(a: i128, b: i128) std.math.Order {
    return std.math.order(a, b);
}

/// 比较两个字符串常量的字典序（供 `Eval.zig` 与 `platform/When.zig` 共用）。
pub fn compareString(a: []const u8, b: []const u8) std.math.Order {
    return std.mem.order(u8, a, b);
}

test "IntValue 位宽、符号扩展与溢出策略" {
    const t64: TargetConfig = .{ .pointer_width = .bits64 };
    const a = IntValue.fromI128(120, .int8, .default, t64);
    const b = IntValue.fromI128(20, .int8, .default, t64);
    try std.testing.expectEqual(IntOpResult{ .fail = .overflow }, evalIntBinary(.add, a, b, .default, t64));

    const wrap = evalIntBinary(.add, a, b, .wrapping, t64);
    try std.testing.expectEqual(@as(i128, -116), wrap.ok.toI128(t64));

    const sat = evalIntBinary(.add, a, b, .saturating, t64);
    try std.testing.expectEqual(@as(i128, 127), sat.ok.toI128(t64));

    const u64_max = IntValue.fromI128(@intCast(std.math.maxInt(u64)), .uint64, .default, t64);
    try std.testing.expectEqual(IntOpResult{ .fail = .overflow }, evalIntBinary(.mul, u64_max, u64_max, .default, t64));
    const mul_wrap = evalIntBinary(.mul, u64_max, u64_max, .wrapping, t64);
    try std.testing.expectEqual(@as(i128, 1), mul_wrap.ok.toI128(t64));
    const mul_sat = evalIntBinary(.mul, u64_max, u64_max, .saturating, t64);
    try std.testing.expectEqual(@as(i128, @intCast(std.math.maxInt(u64))), mul_sat.ok.toI128(t64));

    const i64_min = IntValue.fromI128(std.math.minInt(i64), .int64, .default, t64);
    const i64_neg1 = IntValue.fromI128(-1, .int64, .default, t64);
    try std.testing.expectEqual(IntOpResult{ .fail = .overflow }, evalIntBinary(.mul, i64_min, i64_neg1, .default, t64));
    const imul_wrap = evalIntBinary(.mul, i64_min, i64_neg1, .wrapping, t64);
    try std.testing.expectEqual(@as(i128, std.math.minInt(i64)), imul_wrap.ok.toI128(t64));
    const imul_sat = evalIntBinary(.mul, i64_min, i64_neg1, .saturating, t64);
    try std.testing.expectEqual(@as(i128, std.math.maxInt(i64)), imul_sat.ok.toI128(t64));

    try std.testing.expectEqual(IntOpResult{ .fail = .negative_shift }, evalIntShift(true, a, -1, .default, t64));
    try std.testing.expectEqual(IntOpResult{ .fail = .shift_overflow }, evalIntShift(true, a, 8, .default, t64));
    try std.testing.expectEqual(IntOpResult{ .fail = .cast_overflow }, evalIntCast(IntValue.fromI128(300, .int64, .default, t64), .uint8, .default, t64));
}
