// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 常量值格、局部常量环境、分支汇合、不动点传播与有界跨函数常量返回解释执行。

const std = @import("std");
const common = @import("common");
const frontend = @import("frontend");
const analysis = @import("analysis");
const cfg_mod = @import("cfg.zig");
const pattern_mod = @import("pattern.zig");
const throw_analysis_mod = @import("throw_analysis.zig");

const ConstValue = analysis.const_value.ConstValue;
const IntValue = analysis.const_value.IntValue;
const PrimKind = analysis.PrimKind;
const OverflowStrategy = analysis.OverflowStrategy;
const TargetConfig = analysis.TargetConfig;
const DefId = analysis.DefId;
const FileId = common.FileId;
const FileResolveData = analysis.FileResolveData;
const ItemTypeckData = analysis.ItemTypeckData;
const TextRange = common.TextRange;
const PlatformError = analysis.PlatformError;
const value_mod = analysis.const_value;
const literal_mod = analysis.literal;

/// `Option` 构造器分类：`Some(载荷)` 与 `None`。
const OptionKind = enum { some, none };

/// 单次常量求值默认步数上限。
pub const default_step_limit: u32 = 10_000;
/// 单次常量求值默认表达式递归深度上限。
pub const default_depth_limit: u16 = 8;
/// 常量域不动点迭代上限。
pub const max_fixpoint_iterations: u32 = 64;

/// 跨函数常量返回查询与嵌套求值共享的预算。
pub const Budget = struct {
    steps: u32 = 0,
    step_limit: u32 = default_step_limit,
    call_depth: u16 = 0,
    call_depth_limit: u16 = default_depth_limit,
    const_depth: u16 = 0,
    const_depth_limit: u16 = default_depth_limit,
    active_defs: [default_depth_limit]DefId = undefined,
    active_len: u8 = 0,

    /// 递增步数并判定是否仍在上限内；越界返回 `false`。
    pub fn tick(self: *Budget) bool {
        self.steps += 1;
        return self.steps <= self.step_limit;
    }

    /// 判断声明是否已在当前求值调用链中，用于阻断直接与间接递归。
    pub fn containsActive(self: *const Budget, def: DefId) bool {
        const len: usize = self.active_len;
        for (self.active_defs[0..len]) |existing| {
            if (DefId.eql(existing, def)) return true;
        }
        return false;
    }

    /// 压入当前正在解释的声明；调用方须先确认深度未超限。
    pub fn pushActive(self: *Budget, def: DefId) void {
        if (self.active_len >= self.active_defs.len) return;
        self.active_defs[self.active_len] = def;
        self.active_len += 1;
    }

    /// 弹出最近压入的声明。
    pub fn popActive(self: *Budget) void {
        if (self.active_len > 0) self.active_len -= 1;
    }
};

/// 常量求值期间提供的局部值查询回调；指针内存由调用方管理。
pub const ConstEnv = struct {
    ptr: *anyopaque,
    /// 查询项内局部常量值；返回 `null` 表示该局部量当前无法确定为常量。
    lookupLocal: *const fn (ptr: *anyopaque, name: []const u8) ?ConstValue,
};

/// 求值流程状态：普通表达式求值中仅 `.normal` 会返回值。
pub const FlowState = enum(u8) {
    normal,
    returned,
    diverged,
    failed,
};

/// 单个表达式求值会话；持有局部值表与共享预算。
pub const EvalSession = struct {
    allocator: std.mem.Allocator,
    db: *analysis.Database,
    file: FileId,
    item: common.ItemId,
    lowered: *const frontend.LoweredFile,
    lowered_item: frontend.LoweredItem,
    rd: ?*const FileResolveData = null,
    tc: ?*const ItemTypeckData = null,
    policy: OverflowStrategy = .default,
    budget: *Budget,
    expr_depth: u16 = 0,
    locals: std.StringHashMapUnmanaged(ConstValue) = .empty,
    env: ?*const ConstEnv = null,
    collect_returns: bool = false,
    returns: std.ArrayListUnmanaged(ConstValue) = .empty,
    flow: FlowState = .normal,

    /// 创建绑定到当前项与共享预算的求值会话。
    pub fn init(
        allocator: std.mem.Allocator,
        db: *analysis.Database,
        file: FileId,
        item: common.ItemId,
        lowered: *const frontend.LoweredFile,
        lowered_item: frontend.LoweredItem,
        budget: *Budget,
    ) EvalSession {
        return .{
            .allocator = allocator,
            .db = db,
            .file = file,
            .item = item,
            .lowered = lowered,
            .lowered_item = lowered_item,
            .budget = budget,
        };
    }

    /// 释放局部值表与返回值列表的哈希桶内存。
    pub fn deinit(self: *EvalSession) void {
        self.locals.deinit(self.allocator);
        self.returns.deinit(self.allocator);
    }

    /// 惰性读取当前文件早绑定产物；读取失败返回 `null`。
    fn ensureRd(self: *EvalSession) ?*const FileResolveData {
        if (self.rd) |rd| return rd;
        const loaded = self.db.resolve(self.file) catch return null;
        self.rd = loaded;
        return loaded;
    }

    /// 惰性读取当前项类型检查产物；读取失败返回 `null`。
    fn ensureTc(self: *EvalSession) ?*const ItemTypeckData {
        if (self.tc) |tc| return tc;
        const loaded = self.db.typeCheckItem(.{ .file = self.file, .item = self.item }) catch return null;
        self.tc = loaded;
        return loaded;
    }
};

/// 判断单段路径表达式是否解析为当前声明项内的局部符号。
fn pathResolvesToLocal(
    rd: ?*const FileResolveData,
    tc: ?*const ItemTypeckData,
    item: common.ItemId,
    expr: *const common.HirExpr,
) bool {
    if (expr.* != .path or expr.path.segments.len != 1) return false;
    const key: common.HirKey = .{ .item = item, .hir = expr.path.id };
    if (rd) |r| {
        if (r.early_bindings.get(key)) |sym| return sym == .local;
    }
    if (tc) |t| {
        if (t.late_bindings.get(expr.path.id)) |sym| return sym == .local;
    }
    return false;
}

/// 判断单段路径表达式在求值会话中是否绑定到当前项局部符号。
fn sessionPathIsLocal(session: *EvalSession, expr: *const common.HirExpr) bool {
    if (expr.* != .path or expr.path.segments.len != 1) return false;
    const rd = session.ensureRd();
    const tc = session.ensureTc();
    return pathResolvesToLocal(rd, tc, session.item, expr);
}

/// 表达式求值回调接口，供固定点传播与外部调用方接入 `LintContext` 查询。
pub const ExprEvaluator = struct {
    ctx: *anyopaque,
    /// 求值单个表达式；返回 `null` 表示当前不是精确常量。
    evalExpr: *const fn (
        ctx: *anyopaque,
        expr: *const common.HirExpr,
        expected_prim: ?PrimKind,
        env: *const ConstEnv,
    ) std.mem.Allocator.Error!?ConstValue,
};

/// 判断区间是否包含给定字节位置。
fn rangeContains(range: TextRange, offset: u32) bool {
    return offset >= range.start and offset <= range.end;
}

/// 映射整数后缀到基础整数类型。
fn primFromIntSuffix(suffix: common.IntSuffix) PrimKind {
    return switch (suffix) {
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

/// 映射浮点后缀到基础浮点类型。
fn primFromFloatSuffix(suffix: common.FloatSuffix) PrimKind {
    return switch (suffix) {
        .f16 => .float16,
        .f32 => .float32,
        .f64 => .float64,
    };
}

/// 求值整数字面量为精确常量；溢出或超出 128 位范围时返回 `null`。
fn evalIntLit(
    session: *EvalSession,
    il: common.IntLit,
    is_negated: bool,
    expected_prim: ?PrimKind,
) ?ConstValue {
    const prim: PrimKind = if (il.suffix) |suffix|
        primFromIntSuffix(suffix)
    else if (expected_prim) |ep|
        (if (ep.isInteger()) ep else .int64)
    else
        .int64;
    const parsed = literal_mod.parseIntegerMagnitudeChecked(il.text) orelse return null;
    if (parsed.overflow or parsed.value > @as(u128, @intCast(std.math.maxInt(i128)))) return null;
    const raw: i128 = if (is_negated) -@as(i128, @intCast(parsed.value)) else @as(i128, @intCast(parsed.value));
    const res = value_mod.applyIntOverflow(raw, prim, session.policy, session.db.config.target, false);
    return switch (res) {
        .ok => |iv| .{ .int = iv },
        .fail => null,
    };
}

/// 求值浮点字面量为精确常量；解析失败返回 `null`。
fn evalFloatLit(fl: common.FloatLit, is_negated: bool, expected_prim: ?PrimKind) ?ConstValue {
    const prim: PrimKind = if (fl.suffix) |suffix|
        primFromFloatSuffix(suffix)
    else if (expected_prim) |ep|
        (if (ep.isFloat()) ep else .float64)
    else
        .float64;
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

/// 解析路径表达式首段绑定的定义；支持单段与两段包/枚举成员路径。
fn resolvePathDef(session: *EvalSession, path: *const common.PathExpr) ?DefId {
    if (path.segments.len == 0) return null;
    const rd = session.ensureRd() orelse return null;
    const key: common.HirKey = .{ .item = session.item, .hir = path.id };
    if (rd.early_bindings.get(key)) |sym| {
        switch (sym) {
            .def => |d| return resolvePathFromDef(session, d, path),
            .pkg => |pkg| return resolvePathFromPkg(session, pkg, path),
            else => {},
        }
    }
    if (session.ensureTc()) |tc| {
        if (tc.late_bindings.get(path.id)) |sym| {
            if (sym == .def) return sym.def;
        }
    }
    return null;
}

/// 在首段定义上解析后续枚举成员路径；仅支持两段 `Enum.Ctor`。
fn resolvePathFromDef(session: *EvalSession, first: DefId, path: *const common.PathExpr) ?DefId {
    if (path.segments.len == 1) return first;
    if (path.segments.len != 2) return null;
    const entry = session.db.getDef(first) catch return null;
    if (entry.kind != .enum_) return null;
    const member_name = path.segments[1].name.text;
    for (entry.members) |member| {
        const me = session.db.getDef(member) catch continue;
        if (me.kind != .enum_variant) continue;
        if (std.mem.eql(u8, session.db.strings.get(me.name), member_name)) return member;
    }
    return null;
}

/// 在包别名路径上解析 `pkg.symbol` 顶层导出定义。
fn resolvePathFromPkg(session: *EvalSession, pkg: analysis.PackageId, path: *const common.PathExpr) ?DefId {
    if (path.segments.len != 2) return null;
    const ps = session.db.packageState(pkg) catch return null;
    const name_id = session.db.strings.intern(path.segments[1].name.text) catch return null;
    const exports = ps.lookupTop(name_id);
    if (exports.len != 1) return null;
    return exports[0].def;
}

/// 从函数调用表达式解析被调声明；同时查询晚绑定与路径早绑定。
fn resolveCallDef(session: *EvalSession, call: *const common.CallExpr) ?DefId {
    if (session.ensureTc()) |tc| {
        if (tc.late_bindings.get(call.id)) |sym| {
            if (sym == .def) return sym.def;
        }
        if (tc.late_bindings.get(call.callee.id())) |sym| {
            if (sym == .def) return sym.def;
        }
    }
    const rd = session.ensureRd() orelse return null;
    const key: common.HirKey = .{ .item = session.item, .hir = call.callee.id() };
    if (rd.early_bindings.get(key)) |sym| {
        if (sym == .def) {
            if (call.callee.* == .path) {
                if (resolvePathFromDef(session, sym.def, &call.callee.path)) |resolved_def| return resolved_def;
            }
            return sym.def;
        }
    }
    if (call.callee.* == .path) return resolvePathDef(session, &call.callee.path);
    if (call.callee.* == .field) {
        const field = call.callee.field;
        if (session.ensureTc()) |tc| {
            if (tc.late_bindings.get(field.id)) |sym| {
                if (sym == .def) return sym.def;
            }
        }
        if (field.base.* == .path) return resolvePathDef(session, &field.base.path);
    }
    return null;
}

/// 读取 `std.core.Option` 枚举声明标识；已知表缺失时按名称在标准库包中回退查找。
fn optionEnumDef(db: *analysis.Database) ?DefId {
    if (db.types.known.option_enum) |d| return d;
    if (db.types.known.option_some) |some_def| {
        if (db.getDef(some_def)) |entry| {
            if (entry.owner) |owner| return owner;
        } else |_| {}
    }
    if (db.types.known.option_none) |none_def| {
        if (db.getDef(none_def)) |entry| {
            if (entry.owner) |owner| return owner;
        } else |_| {}
    }
    return null;
}

/// 按 `Some`/`None` 名称在 Option 枚举成员中查找构造器声明标识。
fn optionVariantDef(db: *analysis.Database, kind: OptionKind) ?DefId {
    const known = db.types.known;
    if (kind == .some) {
        if (known.option_some) |d| return d;
    } else {
        if (known.option_none) |d| return d;
    }
    const enum_def = optionEnumDef(db) orelse return null;
    const entry = db.getDef(enum_def) catch return null;
    const wanted = if (kind == .some) "Some" else "None";
    for (entry.members) |member| {
        const member_entry = db.getDef(member) catch continue;
        if (member_entry.kind != .enum_variant) continue;
        if (std.mem.eql(u8, db.strings.get(member_entry.name), wanted)) return member;
    }
    return null;
}

/// 读取值对应的 Option 构造器种类；非 Option 值返回 `null`。
fn optionKindOfValue(db: *analysis.Database, value: ConstValue) ?OptionKind {
    const def = switch (value) {
        .enum_ctor => |v| v.def,
        .ctor => |v| v.def,
        else => return null,
    };
    if (optionVariantDef(db, .some)) |some_def| {
        if (DefId.eql(some_def, def)) return .some;
    }
    if (optionVariantDef(db, .none)) |none_def| {
        if (DefId.eql(none_def, def)) return .none;
    }
    return null;
}

/// 读取表达式校验值对应的 `Option` 构造器种类：`0` 为 Some、`1` 为 None、`null` 为无法判定。
fn optionKind(session: *EvalSession, value: ConstValue) ?OptionKind {
    return optionKindOfValue(session.db, value);
}

/// 读取 `Option` 构造器的载荷；非单载荷返回 `null`。
fn enumSinglePayload(value: ConstValue) ?ConstValue {
    switch (value) {
        .enum_ctor => |v| return if (v.args.len == 1) v.args[0] else null,
        .ctor => |v| return if (v.args.len == 1) v.args[0] else null,
        else => return null,
    }
}

/// 求值路径表达式：先查局部常量环境，再查不可变包级常量与零参枚举构造器。
fn evalPathExpr(session: *EvalSession, path: *const common.PathExpr) std.mem.Allocator.Error!?ConstValue {
    if (path.segments.len == 0) return null;
    if (path.segments.len == 1) {
        const name = path.segments[0].name.text;
        if (session.locals.get(name)) |v| return v;
        if (session.env) |env| {
            if (env.lookupLocal(env.ptr, name)) |v| return v;
        }
    }
    const def = resolvePathDef(session, path) orelse return null;
    const entry = session.db.getDef(def) catch return null;
    if (entry.kind == .enum_variant) {
        const sig = session.db.callableHeaderSig(.{ .def = def }) catch null;
        const arity: usize = if (sig) |s| s.params.len else 0;
        if (arity == 0) return .{ .enum_ctor = .{ .def = def, .args = &.{} } };
        return null;
    }
    if (entry.flags.is_mut) return null;
    if (entry.kind != .constant and entry.kind != .variable) return null;
    return evalPackageConst(session, def);
}

/// 求值不可变包级变量或常量声明的初始化表达式。
fn evalPackageConst(session: *EvalSession, def: DefId) std.mem.Allocator.Error!?ConstValue {
    if (session.budget.const_depth >= session.budget.const_depth_limit) return null;
    const entry = session.db.getDef(def) catch return null;
    const origin = entry.origin orelse return null;
    if (origin != .binding_var) return null;
    const bv = origin.binding_var;
    const lowered = session.db.lower(bv.file) catch return null;
    if (bv.item.index() >= lowered.lowered_items.len) return null;
    const top = analysis.resolve_package.unwrapMacroItem(lowered.lowered_items[bv.item.index()].item);
    const binding_item = if (bv.member_idx) |midx|
        analysis.resolve_package.getContainerMember(top, midx) orelse return null
    else
        top;
    if (binding_item.* != .binding) return null;
    const binding = binding_item.binding;
    const init = binding.init orelse return null;

    session.budget.const_depth += 1;
    defer session.budget.const_depth -= 1;

    var child = EvalSession.init(
        session.allocator,
        session.db,
        bv.file,
        bv.item,
        lowered,
        lowered.lowered_items[bv.item.index()],
        session.budget,
    );
    child.policy = if (entry.annotation.overflow != .default) entry.annotation.overflow else session.policy;
    defer child.deinit();
    const value = try evalExpr(&child, init, null) orelse return null;
    var cursor: u32 = 0;
    return selectPatternOrdinalValue(binding.pattern, bv.pat_ordinal, value, &cursor);
}

/// 求值字符串插值：仅当所有插值表达式均为可字符串化的精确常量时返回拼接结果。
fn evalStrInterp(session: *EvalSession, si: *const common.StrInterp) std.mem.Allocator.Error!?ConstValue {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    defer buf.deinit(session.allocator);
    for (si.parts) |part| switch (part) {
        .text => |text| try buf.appendSlice(session.allocator, text.text),
        .interpolation => |interp| {
            const value = try evalBlockExpr(session, interp.body, null) orelse return null;
            if (session.flow != .normal) return null;
            switch (value) {
                .string => |text| try buf.appendSlice(session.allocator, text),
                .int => |iv| {
                    const text = try std.fmt.allocPrint(session.allocator, "{d}", .{iv.toI128(session.db.config.target)});
                    defer session.allocator.free(text);
                    try buf.appendSlice(session.allocator, text);
                },
                .bool_ => |b| try buf.appendSlice(session.allocator, if (b) "true" else "false"),
                else => return null,
            }
        },
    };
    return .{ .string = try session.allocator.dupe(u8, buf.items) };
}

/// 求值一元表达式。
fn evalUnary(session: *EvalSession, u: *const common.UnaryExpr, expected_prim: ?PrimKind) std.mem.Allocator.Error!?ConstValue {
    if (u.op == .neg) {
        if (u.operand.* == .int_lit) return evalIntLit(session, u.operand.int_lit, true, expected_prim);
        if (u.operand.* == .float_lit) return evalFloatLit(u.operand.float_lit, true, expected_prim);
    }
    const op_v = try evalExpr(session, u.operand, expected_prim) orelse return null;
    if (session.flow != .normal) return null;
    switch (u.op) {
        .neg => switch (op_v) {
            .int => |iv| {
                const res = value_mod.evalIntNeg(iv, session.policy, session.db.config.target);
                return switch (res) {
                    .ok => |v| .{ .int = v },
                    .fail => null,
                };
            },
            .float => |fv| return .{ .float = .{ .value = -fv.value, .prim = fv.prim } },
            else => return null,
        },
        .not => switch (op_v) {
            .bool_ => |b| return .{ .bool_ = !b },
            .int => |iv| {
                const res = value_mod.evalIntBitNot(iv, session.policy, session.db.config.target);
                return switch (res) {
                    .ok => |v| .{ .int = v },
                    .fail => null,
                };
            },
            else => return null,
        },
    }
}

/// 把二元运算符映射到 `Value.zig` 的整数二元运算种类。
fn intBinaryOpOf(op: common.BinaryOp) ?value_mod.IntBinaryOp {
    return switch (op) {
        .add => .add,
        .sub => .sub,
        .mul => .mul,
        .div => .div,
        .mod => .mod,
        .bit_and => .bit_and,
        .bit_or => .bit_or,
        .bit_xor => .bit_xor,
        else => null,
    };
}

/// 把赋值运算符换算为同名二元运算符；纯赋值或无法映射时返回 `null`。
pub fn assignOpBinaryOp(op: common.AssignOp) ?common.BinaryOp {
    return switch (op) {
        .add_assign => .add,
        .sub_assign => .sub,
        .mul_assign => .mul,
        .exp_assign => .exp,
        .div_assign => .div,
        .mod_assign => .mod,
        .logical_and_assign => .logical_and,
        .logical_or_assign => .logical_or,
        .bit_and_assign => .bit_and,
        .bit_or_assign => .bit_or,
        .bit_xor_assign => .bit_xor,
        .lshift_assign => .lshift,
        .rshift_assign => .rshift,
        else => null,
    };
}

/// 在给定溢出策略下对两个精确值应用二元运算；无法精确求值或触发异常时返回 `null`。
pub fn evalBinaryConstPair(
    db: *analysis.Database,
    policy: OverflowStrategy,
    op: common.BinaryOp,
    lv: ConstValue,
    rv: ConstValue,
) ?ConstValue {
    const target = db.config.target;
    // cjc CHIR 将 String 比较降级为操作符调用，常量分析不折叠字符串比较结果。
    if (lv == .string or rv == .string) return null;
    if (op == .eq or op == .ne) {
        const comparable = switch (lv) {
            .unit, .bool_, .rune, .int, .float, .array, .tuple => true,
            else => false,
        };
        if (comparable and std.meta.activeTag(lv) == std.meta.activeTag(rv)) {
            const equal = pattern_mod.constValueEqual(db, lv, rv);
            return .{ .bool_ = if (op == .eq) equal else !equal };
        }
    }
    if (lv == .int and rv == .int) {
        const li = lv.int;
        const ri = rv.int;
        if (intBinaryOpOf(op)) |int_op| {
            return switch (value_mod.evalIntBinary(int_op, li, ri, policy, target)) {
                .ok => |v| .{ .int = v },
                .fail => null,
            };
        }
        switch (op) {
            .lshift, .rshift => {
                const res = value_mod.evalIntShift(op == .lshift, li, ri.toI128(target), policy, target);
                return switch (res) {
                    .ok => |v| .{ .int = v },
                    .fail => null,
                };
            },
            .exp => {
                const res = value_mod.evalIntPow(li.toI128(target), ri.toI128(target), policy, target);
                return switch (res) {
                    .ok => |v| .{ .int = v },
                    .fail => null,
                };
            },
            .eq, .ne, .lt, .le, .gt, .ge => {
                const ord = value_mod.compareInt(li.toI128(target), ri.toI128(target));
                return .{ .bool_ = switch (op) {
                    .eq => ord == .eq,
                    .ne => ord != .eq,
                    .lt => ord == .lt,
                    .le => ord != .gt,
                    .gt => ord == .gt,
                    .ge => ord != .lt,
                    else => unreachable,
                } };
            },
            else => return null,
        }
    }
    if (lv == .bool_ and rv == .bool_) {
        return switch (op) {
            .eq => .{ .bool_ = lv.bool_ == rv.bool_ },
            .ne => .{ .bool_ = lv.bool_ != rv.bool_ },
            else => null,
        };
    }
    if (lv == .float and rv == .float) {
        const a = lv.float.value;
        const b = rv.float.value;
        const resp_prim = lv.float.prim;
        return switch (op) {
            .add => .{ .float = .{ .value = a + b, .prim = resp_prim } },
            .sub => .{ .float = .{ .value = a - b, .prim = resp_prim } },
            .mul => .{ .float = .{ .value = a * b, .prim = resp_prim } },
            .div => if (b == 0.0) null else .{ .float = .{ .value = a / b, .prim = resp_prim } },
            .eq => .{ .bool_ = a == b },
            .ne => .{ .bool_ = a != b },
            .lt => .{ .bool_ = a < b },
            .le => .{ .bool_ = a <= b },
            .gt => .{ .bool_ = a > b },
            .ge => .{ .bool_ = a >= b },
            else => null,
        };
    }
    if (lv == .unit and rv == .unit) {
        return switch (op) {
            .eq => .{ .bool_ = true },
            .ne => .{ .bool_ = false },
            else => null,
        };
    }
    return null;
}

/// 对两个精确值应用二元运算；无法精确求值或触发异常时返回 `null`。
fn applyBinaryValues(
    session: *EvalSession,
    op: common.BinaryOp,
    lv: ConstValue,
    rv: ConstValue,
) ?ConstValue {
    return evalBinaryConstPair(session.db, session.policy, op, lv, rv);
}

/// 求值二元表达式，按短路、空合并与普通运算分派。
fn evalBinary(
    session: *EvalSession,
    b: *const common.BinaryExpr,
    expected_prim: ?PrimKind,
) std.mem.Allocator.Error!?ConstValue {
    if (b.op == .logical_and or b.op == .logical_or) {
        const lv = try evalExpr(session, b.lhs, .bool_) orelse return null;
        if (session.flow != .normal or lv != .bool_) return null;
        if (b.op == .logical_and and !lv.bool_) return .{ .bool_ = false };
        if (b.op == .logical_or and lv.bool_) return .{ .bool_ = true };
        return evalExpr(session, b.rhs, .bool_);
    }
    if (b.op == .coalescing) {
        const lv = try evalExpr(session, b.lhs, null) orelse return null;
        if (session.flow != .normal) return null;
        switch (optionKind(session, lv) orelse return null) {
            .none => return evalExpr(session, b.rhs, expected_prim),
            // cjc CHIR 常量分析不传播 Some 载荷，空合并结果保持未知。
            .some => return null,
        }
    }
    const lv = try evalExpr(session, b.lhs, expected_prim) orelse return null;
    if (session.flow != .normal) return null;
    const rhs_hint: ?PrimKind = switch (lv) {
        .int => |iv| if (b.op == .lshift or b.op == .rshift or b.op == .exp) .int64 else iv.prim,
        .float => |fv| fv.prim,
        else => expected_prim,
    };
    const rv = try evalExpr(session, b.rhs, rhs_hint) orelse return null;
    if (session.flow != .normal) return null;
    return applyBinaryValues(session, b.op, lv, rv);
}

/// 求值显式基础数值类型转换 `Int8(x)` / `Float32(x)`。
fn evalTypeConv(session: *EvalSession, tc: *const common.TypeConvExpr) std.mem.Allocator.Error!?ConstValue {
    const target_prim: PrimKind = switch (tc.ty.*) {
        .path => |pt| blk: {
            if (pt.segments.len == 0) return null;
            const last = pt.segments[pt.segments.len - 1].name;
            if (last.is_raw) return null;
            break :blk PrimKind.fromKeyword(last.text) orelse return null;
        },
        else => return null,
    };
    const val = try evalExpr(session, tc.value, null) orelse return null;
    if (session.flow != .normal) return null;
    const target = session.db.config.target;
    if (target_prim.isInteger()) {
        const res = switch (val) {
            .int => |iv| value_mod.evalIntCast(iv, target_prim, session.policy, target),
            .float => |fv| value_mod.evalFloatToIntCast(fv.value, target_prim, session.policy, target),
            .rune => |r| value_mod.applyIntOverflow(@intCast(r), target_prim, session.policy, target, true),
            else => return null,
        };
        return switch (res) {
            .ok => |v| .{ .int = v },
            .fail => null,
        };
    }
    if (target_prim.isFloat()) {
        const f: f64 = switch (val) {
            .int => |iv| @floatFromInt(iv.toI128(target)),
            .float => |fv| fv.value,
            else => return null,
        };
        return .{ .float = .{ .value = f, .prim = target_prim } };
    }
    return null;
}

/// 构造 `Option.None` 精确常量值；未绑定 Option 定义时返回 `null`。
fn makeOptionNone(session: *EvalSession) ?ConstValue {
    const def = optionVariantDef(session.db, .none) orelse return null;
    return .{ .enum_ctor = .{ .def = def, .args = &.{} } };
}

/// 构造 `Option.Some(value)` 精确常量值；未绑定 Option 定义时返回 `null`。
fn makeOptionSome(session: *EvalSession, value: ConstValue) std.mem.Allocator.Error!?ConstValue {
    const def = optionVariantDef(session.db, .some) orelse return null;
    const args = try session.allocator.alloc(ConstValue, 1);
    args[0] = value;
    return .{ .enum_ctor = .{ .def = def, .args = args } };
}

/// 判断类型是否为 `std.core.Option<T>`。
fn isOptionTypeId(db: *analysis.Database, ty: ?analysis.TypeId) bool {
    const t = ty orelse return false;
    const data = db.types.get(t);
    if (data != .nominal) return false;
    const option_def = optionEnumDef(db) orelse return false;
    return DefId.eql(data.nominal.def, option_def);
}

/// 判断表达式静态类型是否为 Option，用于可选链结果包裹与绑定自动装箱。
fn expressionTypeIsOption(session: *EvalSession, hir: common.HirId) bool {
    const tc = session.ensureTc() orelse return false;
    const ty = tc.typeOf(hir) orelse return false;
    return isOptionTypeId(session.db, ty);
}

/// 读取绑定声明的显式类型标注解析结果；未标注或无法解析返回 `null`。
fn bindingAnnotationType(
    db: *analysis.Database,
    rd: ?*const FileResolveData,
    tc: ?*const ItemTypeckData,
    item: common.ItemId,
    binding: common.Binding,
) ?analysis.TypeId {
    const ty_node = binding.ty orelse return null;
    if (rd) |resolved| {
        if (resolved.resolved_types.get(.{ .item = item, .hir = ty_node.id() })) |ty| return ty;
    }
    if (tc) |checked| return checked.typeOf(ty_node.id());
    _ = db;
    return null;
}

/// 将非 Option 常量值按声明类型自动装箱为 `Option.Some(value)`。
pub fn coerceOptionBoxValue(
    db: *analysis.Database,
    alloc: std.mem.Allocator,
    ty: ?analysis.TypeId,
    value: ConstValue,
) std.mem.Allocator.Error!ConstValue {
    if (!isOptionTypeId(db, ty)) return value;
    if (optionKindOfValue(db, value) != null) return value;
    const some_def = optionVariantDef(db, .some) orelse return value;
    const args = try alloc.alloc(ConstValue, 1);
    args[0] = value;
    return .{ .enum_ctor = .{ .def = some_def, .args = args } };
}

/// 按绑定声明标注类型转换初始化值（数值基础类型归一化，必要时包装 Option.Some）。
pub fn coerceBindingValue(
    db: *analysis.Database,
    alloc: std.mem.Allocator,
    rd: ?*const FileResolveData,
    tc: ?*const ItemTypeckData,
    item: common.ItemId,
    binding: common.Binding,
    value: ConstValue,
) std.mem.Allocator.Error!ConstValue {
    const ty = bindingAnnotationType(db, rd, tc, item, binding);
    const boxed = try coerceOptionBoxValue(db, alloc, ty, value);
    const annotated = ty orelse return boxed;
    const data = db.types.get(annotated);
    if (data != .prim) return boxed;
    const prim = data.prim;
    switch (boxed) {
        .int => |iv| {
            if (prim == iv.prim or !prim.isInteger()) return boxed;
            return switch (value_mod.evalIntCast(iv, prim, iv.policy, db.config.target)) {
                .ok => |casted| .{ .int = casted },
                .fail => boxed,
            };
        },
        .float => |fv| {
            if (!prim.isFloat()) return boxed;
            return .{ .float = .{ .value = fv.value, .prim = prim } };
        },
        else => return boxed,
    }
}

/// 求值可选链后缀 `?`：仅当操作数为 `Some(v)` 时返回内层值。
fn evalOptional(session: *EvalSession, o: *const common.OptionalExpr) std.mem.Allocator.Error!?ConstValue {
    const operand = try evalExpr(session, o.operand, null) orelse return null;
    if (session.flow != .normal) return null;
    return switch (optionKind(session, operand) orelse return null) {
        .some => enumSinglePayload(operand) orelse return null,
        .none => null,
    };
}

/// 判断常量值是否满足目标类型的运行时类型测试；无法判定返回 `null`。
fn constValueMatchesType(
    session: *EvalSession,
    value: ConstValue,
    target_ty: analysis.TypeId,
) analysis.PlatformError!?bool {
    const data = session.db.types.get(target_ty);
    switch (data) {
        .prim => |prim| {
            const value_prim: ?PrimKind = switch (value) {
                .unit => .unit,
                .nothing => .nothing,
                .bool_ => .bool_,
                .rune => .rune,
                .int => |iv| iv.prim,
                .float => |fv| fv.prim,
                else => null,
            };
            const vp = value_prim orelse return null;
            return vp == prim;
        },
        .nominal => |nom| {
            const def = switch (value) {
                .enum_ctor => |v| v.def,
                .ctor => |v| v.def,
                else => return null,
            };
            const entry = session.db.getDef(def) catch return null;
            const owner = entry.owner orelse def;
            if (DefId.eql(owner, nom.def)) return true;
            const target_entry = session.db.getDef(nom.def) catch return null;
            return switch (target_entry.kind) {
                .class_, .interface_ => blk: {
                    const nominal_ty = try session.db.types.intern(.{ .nominal = .{ .def = owner, .args = analysis.TypeListId.empty } });
                    break :blk try analysis.subtype.isSubtype(session.db, session.file, nominal_ty, target_ty, pattern_mod.pattern_subtype_opts);
                },
                else => false,
            };
        },
        else => return null,
    }
}

/// 求值 `x as T` 类型转换：按常量运行时类型判定得到 `Option.Some(x)` 或 `Option.None`。
fn evalAsExpr(session: *EvalSession, ae: *const common.AsExpr) std.mem.Allocator.Error!?ConstValue {
    const value = try evalExpr(session, ae.operand, null) orelse return null;
    if (session.flow != .normal) return null;
    const rd = session.ensureRd();
    const tc = session.ensureTc();
    const target_ty = (if (rd) |r| r.resolved_types.get(.{ .item = session.item, .hir = ae.ty.id() }) else null) orelse
        (if (tc) |t| t.typeOf(ae.ty.id()) else null) orelse return null;
    if (isOptionTypeId(session.db, target_ty) and optionKindOfValue(session.db, value) != null) return value;
    const matched = constValueMatchesType(session, value, target_ty) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    const ok = matched orelse return null;
    if (!ok) return makeOptionNone(session);
    return makeOptionSome(session, value);
}

/// 求值 `is` 类型判定；优先按常量精确类型，无法得到精确值时回退到类型模式静态确定规则。
fn evalIsExpr(session: *EvalSession, ie: *const common.IsExpr) std.mem.Allocator.Error!?ConstValue {
    const rd = session.ensureRd() orelse return null;
    const tc = session.ensureTc() orelse return null;
    const target_ty = rd.resolved_types.get(.{ .item = session.item, .hir = ie.ty.id() }) orelse
        (tc.typeOf(ie.ty.id()) orelse return null);
    const operand_ty = tc.typeOf(ie.operand.id()) orelse
        rd.resolved_types.get(.{ .item = session.item, .hir = ie.operand.id() });
    const value_opt = try evalExpr(session, ie.operand, null);
    if (session.flow != .normal) return null;
    if (value_opt) |value| {
        switch (session.db.types.get(target_ty)) {
            .prim => |target_prim| {
                const value_prim: ?PrimKind = switch (value) {
                    .unit => .unit,
                    .nothing => .nothing,
                    .bool_ => .bool_,
                    .rune => .rune,
                    .int => |iv| iv.prim,
                    .float => |fv| fv.prim,
                    else => null,
                };
                if (value_prim) |vp| return .{ .bool_ = vp == target_prim };
            },
            .nominal => |nominal| {
                const value_def: ?DefId = switch (value) {
                    .enum_ctor => |v| v.def,
                    .ctor => |v| v.def,
                    else => null,
                };
                if (value_def) |vd| {
                    if (session.db.getDef(vd)) |value_entry| {
                        const owner = value_entry.owner orelse vd;
                        if (analysis.DefId.eql(owner, nominal.def)) return .{ .bool_ = true };
                    } else |_| {}
                }
            },
            else => {},
        }
    }
    const op_ty = operand_ty orelse return null;
    const opts = pattern_mod.pattern_subtype_opts;
    if (analysis.subtype.isSubtype(session.db, session.file, op_ty, target_ty, opts) catch return null) {
        return .{ .bool_ = true };
    }
    const need_runtime = pattern_mod.isNeedRuntimeCheck(session.db, session.file, op_ty, target_ty) catch return null;
    if (!need_runtime) return .{ .bool_ = false };
    return null;
}

/// 可选链基表达式求值结果：短路为 `None`、精确值或无法判定。
const ChainEval = union(enum) {
    unknown,
    short_none,
    value: ConstValue,
};

/// 求值可选链基表达式；`?` 遇 `None` 短路，遇 `Some` 解包；嵌套字段/下标链继续传播短路。
fn evalChainBase(session: *EvalSession, expr: *const common.HirExpr) std.mem.Allocator.Error!ChainEval {
    switch (expr.*) {
        .optional => |o| {
            const operand = try evalExpr(session, o.operand, null) orelse return .unknown;
            if (session.flow != .normal) return .unknown;
            return switch (optionKind(session, operand) orelse return .unknown) {
                .none => .short_none,
                .some => .{ .value = enumSinglePayload(operand) orelse return .unknown },
            };
        },
        .field => |*f| return evalFieldChain(session, f),
        .index => |*ix| return evalIndexChain(session, ix),
        else => {
            const value = try evalExpr(session, expr, null) orelse return .unknown;
            if (session.flow != .normal) return .unknown;
            return .{ .value = value };
        },
    }
}

/// 解析成员字段声明；优先类型检查晚绑定，其次解析早绑定。
fn resolveFieldDef(session: *EvalSession, hir_id: common.HirId) ?DefId {
    if (session.ensureTc()) |tc| {
        if (tc.late_bindings.get(hir_id)) |sym| {
            if (sym == .def) return sym.def;
        }
    }
    if (session.ensureRd()) |rd| {
        if (rd.early_bindings.get(.{ .item = session.item, .hir = hir_id })) |sym| {
            if (sym == .def) return sym.def;
        }
    }
    return null;
}

/// 递归按绑定模式序号选取值；支持直接绑定与元组解构。
fn selectPatternOrdinalValue(
    pattern: *const common.HirPattern,
    ordinal: u32,
    value: ConstValue,
    cursor: *u32,
) ?ConstValue {
    switch (pattern.*) {
        .wildcard => return null,
        .binding => {
            const idx = cursor.*;
            cursor.* += 1;
            return if (idx == ordinal) value else null;
        },
        .typed => |tp| {
            if (tp.name == null) return null;
            const idx = cursor.*;
            cursor.* += 1;
            return if (idx == ordinal) value else null;
        },
        .tuple => |tp| {
            const elems = switch (value) {
                .tuple => |items| items,
                else => return null,
            };
            if (elems.len != tp.elements.len) return null;
            for (tp.elements, elems) |*el, elem| {
                if (selectPatternOrdinalValue(el, ordinal, elem, cursor)) |found| return found;
            }
            return null;
        },
        .enum_ => |ep| {
            const args = switch (value) {
                .enum_ctor => |v| v.args,
                .ctor => |v| v.args,
                else => return null,
            };
            if (args.len != ep.args.len) return null;
            for (ep.args, args) |*arg, elem| {
                if (selectPatternOrdinalValue(arg, ordinal, elem, cursor)) |found| return found;
            }
            return null;
        },
        else => return null,
    }
}

/// 在成员字段声明所在项中求值初始化表达式。
fn evalMemberBindingInit(
    session: *EvalSession,
    file: common.FileId,
    item: common.ItemId,
    member_idx: ?u32,
    pat_ordinal: u32,
    policy: OverflowStrategy,
) std.mem.Allocator.Error!?ConstValue {
    if (session.budget.const_depth >= session.budget.const_depth_limit) return null;
    const lowered = session.db.lower(file) catch return null;
    if (item.index() >= lowered.lowered_items.len) return null;
    const top = analysis.resolve_package.unwrapMacroItem(lowered.lowered_items[item.index()].item);
    const member_item: *const common.HirItem = if (member_idx) |midx|
        analysis.resolve_package.getContainerMember(top, midx) orelse return null
    else
        top;
    if (member_item.* != .binding) return null;
    const binding = member_item.binding;
    const init = binding.init orelse return null;
    session.budget.const_depth += 1;
    defer session.budget.const_depth -= 1;
    var child = EvalSession.init(
        session.allocator,
        session.db,
        file,
        item,
        lowered,
        lowered.lowered_items[item.index()],
        session.budget,
    );
    child.policy = if (policy != .default) policy else session.policy;
    child.env = session.env;
    defer child.deinit();
    const value = try evalExpr(&child, init, null) orelse return null;
    if (child.flow != .normal) return null;
    if (member_idx == null) return value;
    var cursor: u32 = 0;
    return selectPatternOrdinalValue(binding.pattern, pat_ordinal, value, &cursor);
}

/// 判断名义类型是否声明了带函数体的用户构造器/初始化器。
fn ownerHasUserInit(db: *analysis.Database, owner_def: DefId) bool {
    const owner = db.getDef(owner_def) catch return true;
    for (owner.members) |member| {
        const me = db.getDef(member) catch continue;
        if ((me.kind == .constructor or me.kind == .primary_ctor) and me.flags.has_body) return true;
    }
    return false;
}

/// 从构造常量上按字段声明计算字段值；字段初始化表达式可求值时返回精确值。
fn evalFieldFromBaseValue(
    session: *EvalSession,
    base_value: ConstValue,
    field_hir_id: common.HirId,
) std.mem.Allocator.Error!?ConstValue {
    const field_def = resolveFieldDef(session, field_hir_id) orelse return null;
    const field_entry = session.db.getDef(field_def) catch return null;
    if (field_entry.kind != .field and field_entry.kind != .variable) return null;
    const base_def: DefId = switch (base_value) {
        .ctor => |v| v.def,
        .enum_ctor => |v| v.def,
        else => return null,
    };
    const base_entry = session.db.getDef(base_def) catch return null;
    const owner = base_entry.owner orelse if (base_entry.kind == .class_ or base_entry.kind == .struct_) base_def else return null;
    if (field_entry.owner) |field_owner| {
        if (!analysis.DefId.eql(field_owner, owner)) return null;
    }
    const origin = field_entry.origin orelse return null;
    switch (origin) {
        .primary_ctor_field => |pcf| {
            const args = switch (base_value) {
                .ctor => |v| v.args,
                else => return null,
            };
            if (pcf.param_idx >= args.len) return null;
            return args[pcf.param_idx];
        },
        .member => |m| {
            if (ownerHasUserInit(session.db, owner)) return null;
            return evalMemberBindingInit(
                session,
                m.file,
                m.item,
                m.member_idx,
                0,
                field_entry.annotation.overflow,
            );
        },
        .binding_var => |bv| {
            if (bv.member_idx == null or ownerHasUserInit(session.db, owner)) return null;
            return evalMemberBindingInit(
                session,
                bv.file,
                bv.item,
                bv.member_idx,
                bv.pat_ordinal,
                field_entry.annotation.overflow,
            );
        },
        else => return null,
    }
}

/// 求值字段访问链；支持普通字段与 `?.` 可选链短路传播。
fn evalFieldChain(session: *EvalSession, f: *const common.FieldExpr) std.mem.Allocator.Error!ChainEval {
    const base_res = try evalChainBase(session, f.base);
    const base_value = switch (base_res) {
        .unknown => return .unknown,
        .short_none => return .short_none,
        .value => |v| v,
    };
    const field_value = try evalFieldFromBaseValue(session, base_value, f.id) orelse return .unknown;
    return .{ .value = field_value };
}

/// 求值下标访问链；支持普通下标与 `?[i]` 可选链短路传播。
fn evalIndexChain(session: *EvalSession, idx: *const common.IndexExpr) std.mem.Allocator.Error!ChainEval {
    const base_res = try evalChainBase(session, idx.base);
    const base = switch (base_res) {
        .unknown => return .unknown,
        .short_none => return .short_none,
        .value => |v| v,
    };
    if (idx.indices.len != 1) return .unknown;
    const iv = try evalExpr(session, &idx.indices[0], .int64) orelse return .unknown;
    if (session.flow != .normal or iv != .int) return .unknown;
    const i_val = iv.int.toI128(session.db.config.target);
    const ui = std.math.cast(usize, i_val) orelse return .unknown;
    const elem = switch (base) {
        .array => |arr| if (ui < arr.len) arr[ui] else return .unknown,
        .tuple => |tup| if (ui < tup.len) tup[ui] else return .unknown,
        else => return .unknown,
    };
    return .{ .value = elem };
}

/// 顶层字段访问结果按表达式静态类型包裹 `Some`；`None` 短路返回 `Option.None`。
fn evalField(session: *EvalSession, f: *const common.FieldExpr) std.mem.Allocator.Error!?ConstValue {
    const res = try evalFieldChain(session, f);
    switch (res) {
        .unknown => return null,
        .short_none => return makeOptionNone(session),
        .value => |v| {
            if (expressionTypeIsOption(session, f.id) and optionKindOfValue(session.db, v) == null) {
                if (try makeOptionSome(session, v)) |wrapped| return wrapped;
            }
            return v;
        },
    }
}

/// 顶层下标访问结果按表达式静态类型包裹 `Some`；`None` 短路返回 `Option.None`。
fn evalIndex(session: *EvalSession, idx: *const common.IndexExpr) std.mem.Allocator.Error!?ConstValue {
    const res = try evalIndexChain(session, idx);
    switch (res) {
        .unknown => return null,
        .short_none => return makeOptionNone(session),
        .value => |v| {
            if (expressionTypeIsOption(session, idx.id) and optionKindOfValue(session.db, v) == null) {
                if (try makeOptionSome(session, v)) |wrapped| return wrapped;
            }
            return v;
        },
    }
}

/// 求值 `return` / `throw` / `jump` 等控制转移表达式。
fn evalControlTransfer(session: *EvalSession, expr: *const common.HirExpr) std.mem.Allocator.Error!?ConstValue {
    switch (expr.*) {
        .return_expr => |ret| {
            const value = if (ret.value) |v| (try evalExpr(session, v, null) orelse return null) else ConstValue.unit;
            if (session.flow != .normal) return null;
            if (session.collect_returns) {
                try session.returns.append(session.allocator, value);
                session.flow = .returned;
                return null;
            }
            return value;
        },
        .throw_expr => |th| {
            _ = try evalExpr(session, th.value, null);
            session.flow = .diverged;
            return null;
        },
        .jump => {
            session.flow = .diverged;
            return null;
        },
        else => return null,
    }
}

/// 求值赋值表达式：更新当前会话的局部常量环境。
fn evalAssign(session: *EvalSession, asg: *const common.AssignExpr) std.mem.Allocator.Error!?ConstValue {
    const rhs = try evalExpr(session, asg.rhs, null);
    if (session.flow != .normal) return null;
    if (asg.lhs.* != .path or asg.lhs.path.segments.len != 1) return .unit;
    // 仅局部符号进入常量环境；包级可变全局赋值必须保持未知（cjc 仅传播只读全局）。
    if (!sessionPathIsLocal(session, asg.lhs)) return .unit;
    const name = asg.lhs.path.segments[0].name.text;
    if (asg.op != .assign) {
        const old = session.locals.get(name);
        const bin_op = assignOpBinaryOp(asg.op) orelse {
            _ = session.locals.remove(name);
            return .unit;
        };
        if (old != null and rhs != null) {
            if (applyBinaryValues(session, bin_op, old.?, rhs.?)) |updated| {
                try session.locals.put(session.allocator, name, updated);
                return .unit;
            }
        }
        _ = session.locals.remove(name);
        return .unit;
    }
    if (rhs) |value| {
        try session.locals.put(session.allocator, name, value);
    } else {
        _ = session.locals.remove(name);
    }
    return .unit;
}

/// 求值自增自减表达式并更新局部常量环境。
fn evalIncDec(session: *EvalSession, id_e: *const common.IncDecExpr) std.mem.Allocator.Error!?ConstValue {
    if (id_e.operand.* != .path or id_e.operand.path.segments.len != 1) return .unit;
    if (!sessionPathIsLocal(session, id_e.operand)) return .unit;
    const name = id_e.operand.path.segments[0].name.text;
    const old = session.locals.get(name) orelse {
        _ = session.locals.remove(name);
        return .unit;
    };
    const old_prim: PrimKind = switch (old) {
        .int => |iv| iv.prim,
        else => .int64,
    };
    const one: ConstValue = .{ .int = IntValue.fromI128(1, old_prim, session.policy, session.db.config.target) };
    if (applyBinaryValues(session, if (id_e.op == .incr) .add else .sub, old, one)) |updated| {
        try session.locals.put(session.allocator, name, updated);
    } else {
        _ = session.locals.remove(name);
    }
    return .unit;
}

/// 对部分已知表达式做模式匹配：元组按元素递归，枚举模式保持未知，其余回退完整常量求值。
fn matchPatternAgainstExpr(
    session: *EvalSession,
    pctx: *const pattern_mod.PatternContext,
    pattern: *const common.HirPattern,
    expr: *const common.HirExpr,
) std.mem.Allocator.Error!pattern_mod.MatchResult {
    switch (pattern.*) {
        .wildcard => return .matches,
        .binding => {
            const value = try evalExpr(session, expr, null) orelse return .matches;
            if (session.flow != .normal) return .unknown;
            return pattern_mod.matchPattern(pctx, pattern, value);
        },
        .tuple => |tp| {
            if (expr.* == .tuple_lit) {
                const tl = expr.tuple_lit;
                if (tl.elements.len != tp.elements.len) return .not_matches;
                var saw_unknown = false;
                for (tp.elements, 0..) |*pat, i| {
                    const sub = try matchPatternAgainstExpr(session, pctx, pat, &tl.elements[i]);
                    if (sub == .not_matches) return .not_matches;
                    if (sub == .unknown) saw_unknown = true;
                }
                return if (saw_unknown) .unknown else .matches;
            }
        },
        else => {},
    }
    const value = try evalExpr(session, expr, null) orelse return .unknown;
    if (session.flow != .normal) return .unknown;
    return pattern_mod.matchPattern(pctx, pattern, value);
}

/// 求值 `let_destructor` 条件：返回模式是否匹配的精确布尔值。
///
/// 元组/常量模式可在值只部分已知时按结构判定，绑定模式恒匹配，枚举模式保守返回未知。
fn evalLetDestructor(session: *EvalSession, ld: *const common.LetDestructor) std.mem.Allocator.Error!?ConstValue {
    if (session.flow != .normal) return null;
    const rd = session.ensureRd();
    const tc = session.ensureTc();
    var eval_ctx = PatternConstBridge{ .session = session };
    const pctx: pattern_mod.PatternContext = .{
        .db = session.db,
        .file = session.file,
        .item = session.item,
        .rd = rd,
        .tc = tc,
        .evaluator = .{ .ctx = &eval_ctx, .eval = patternEvalCallback },
    };
    var saw_unknown = false;
    for (ld.patterns) |*pat| {
        const result = try matchPatternAgainstExpr(session, &pctx, pat, ld.value);
        if (result == .matches) {
            const value = try evalExpr(session, ld.value, null);
            if (value) |v| try bindPatternValues(session, pat, v);
            return .{ .bool_ = true };
        }
        if (result == .unknown) saw_unknown = true;
    }
    return if (saw_unknown) null else .{ .bool_ = false };
}

/// 模式常量求值桥接上下文。
const PatternConstBridge = struct {
    session: *EvalSession,
};

/// 模式常量表达式求值回调。
fn patternEvalCallback(raw: *anyopaque, expr: *const common.HirExpr) std.mem.Allocator.Error!?ConstValue {
    const bridge: *PatternConstBridge = @ptrCast(@alignCast(raw));
    return evalExpr(bridge.session, expr, null);
}

/// 在选择器值未知时按静态类型判定模式是否可确定匹配。
fn matchPatternAgainstType(
    session: *EvalSession,
    pattern: *const common.HirPattern,
    selector_ty: analysis.TypeId,
) std.mem.Allocator.Error!pattern_mod.MatchResult {
    switch (pattern.*) {
        .wildcard, .binding => return .matches,
        .typed => |tp| {
            const rd = session.ensureRd();
            const tc = session.ensureTc();
            const pat_ty = (if (rd) |r| r.resolved_types.get(.{ .item = session.item, .hir = tp.ty.id() }) else null) orelse
                (if (tc) |t| t.typeOf(tp.ty.id()) else null) orelse return .unknown;
            const opts: analysis.SubtypeOptions = .{ .implicit_boxed = true, .allow_option_box = false };
            if (analysis.subtype.isSubtype(session.db, session.file, selector_ty, pat_ty, opts) catch return .unknown) return .matches;
            const determinable = pattern_mod.typeTestDeterminable(session.db, session.file, selector_ty, pat_ty) catch return .unknown;
            return if (determinable) .not_matches else .unknown;
        },
        .tuple => |tp| {
            const data = session.db.types.get(selector_ty);
            if (data != .tuple) return .unknown;
            const elems = session.db.types.getList(data.tuple);
            if (elems.len != tp.elements.len) return .not_matches;
            var result: pattern_mod.MatchResult = .matches;
            for (tp.elements, elems) |*sub, elem_ty| {
                const mr = try matchPatternAgainstType(session, sub, elem_ty);
                if (mr == .not_matches) return .not_matches;
                if (mr == .unknown) result = .unknown;
            }
            return result;
        },
        else => return .unknown,
    }
}

/// 求值 `match` 表达式：先匹配选择器与守卫，再执行命中的分支体。
fn evalMatchExpr(
    session: *EvalSession,
    me: *const common.MatchExpr,
    expected_prim: ?PrimKind,
) std.mem.Allocator.Error!?ConstValue {
    if (me.selector) |sel| {
        const selector_opt = try evalExpr(session, sel, null);
        if (session.flow != .normal) return null;
        const rd = session.ensureRd();
        const tc = session.ensureTc();
        var eval_ctx = PatternConstBridge{ .session = session };
        const pctx: pattern_mod.PatternContext = .{
            .db = session.db,
            .file = session.file,
            .item = session.item,
            .rd = rd,
            .tc = tc,
            .evaluator = .{ .ctx = &eval_ctx, .eval = patternEvalCallback },
        };
        if (selector_opt == null) {
            const selector_ty = if (tc) |t| t.typeOf(sel.id()) else null;
            const sel_ty = selector_ty orelse return null;
            for (me.cases) |mc| switch (mc) {
                .pattern => |pc| {
                    if (pc.guard != null) return null;
                    if (pc.patterns.len == 0) continue;
                    var matched = false;
                    var unknown = false;
                    for (pc.patterns) |*pat| {
                        switch (try matchPatternAgainstType(session, pat, sel_ty)) {
                            .matches => matched = true,
                            .not_matches => {},
                            .unknown => unknown = true,
                        }
                    }
                    if (matched) return evalBlockExpr(session, pc.body, expected_prim);
                    if (unknown) return null;
                },
                .expr => return null,
            };
            return null;
        }
        const selector = selector_opt.?;
        for (me.cases) |mc| switch (mc) {
            .pattern => |pc| {
                const mr = try pattern_mod.matchPatterns(&pctx, pc.patterns, selector);
                if (mr == .not_matches) continue;
                if (mr == .unknown) return null;
                if (pc.guard) |guard| {
                    const gv = try evalExpr(session, guard, .bool_) orelse return null;
                    if (session.flow != .normal or gv != .bool_) return null;
                    if (!gv.bool_) continue;
                }
                for (pc.patterns) |*pat| {
                    if (try pattern_mod.matchPattern(&pctx, pat, selector) == .matches) {
                        try bindPatternValues(session, pat, selector);
                        break;
                    }
                }
                return evalBlockExpr(session, pc.body, expected_prim);
            },
            .expr => return null,
        };
        return null;
    }
    for (me.cases) |mc| switch (mc) {
        .expr => |ec| {
            const cond = try evalExpr(session, ec.value, .bool_) orelse return null;
            if (session.flow != .normal or cond != .bool_) return null;
            if (cond.bool_) return evalBlockExpr(session, ec.body, expected_prim);
        },
        .pattern => return null,
    };
    return null;
}

/// 在会话中执行语句块并返回其尾表达式值或返回表达式值。
fn evalBlockExpr(
    session: *EvalSession,
    block: *const common.BlockExpr,
    expected_prim: ?PrimKind,
) std.mem.Allocator.Error!?ConstValue {
    for (block.stmts) |*stmt| {
        if (session.flow != .normal) return null;
        switch (stmt.*) {
            .binding => |b| {
                if (b.init) |init| {
                    const v = try evalExpr(session, init, null) orelse return null;
                    if (session.flow != .normal) return null;
                    const coerced = try coerceBindingValue(
                        session.db,
                        session.allocator,
                        session.ensureRd(),
                        session.ensureTc(),
                        session.item,
                        b,
                        v,
                    );
                    try bindPatternValues(session, b.pattern, coerced);
                }
            },
            .expr => |es| {
                if (es.value.* == .return_expr) {
                    const rv = try evalControlTransfer(session, es.value) orelse return null;
                    if (session.collect_returns and session.flow == .returned) return null;
                    return rv;
                }
                const v = try evalExpr(session, es.value, null) orelse return null;
                if (session.flow != .normal) return null;
                _ = v;
            },
            .item => {},
        }
    }
    if (block.tail) |tail| {
        if (session.flow != .normal) return null;
        return evalExpr(session, tail, expected_prim);
    }
    return .unit;
}

/// 把精确值绑定到简单绑定模式或元组模式对应的局部名。
fn bindPatternValues(session: *EvalSession, pattern: *const common.HirPattern, value: ConstValue) std.mem.Allocator.Error!void {
    switch (pattern.*) {
        .wildcard => {},
        .binding => |bp| {
            try session.locals.put(session.allocator, bp.name.text, value);
        },
        .tuple => |tp| {
            switch (value) {
                .tuple => |elems| {
                    if (elems.len != tp.elements.len) return;
                    for (tp.elements, elems) |*pat, elem| try bindPatternValues(session, pat, elem);
                },
                else => {},
            }
        },
        .typed => |tp| {
            if (tp.name) |name| try session.locals.put(session.allocator, name.text, value);
        },
        .enum_ => |ep| {
            const args = switch (value) {
                .enum_ctor => |v| v.args,
                .ctor => |v| v.args,
                else => return,
            };
            if (args.len != ep.args.len) return;
            for (ep.args, args) |*pat, arg| try bindPatternValues(session, pat, arg);
        },
        else => {},
    }
}

/// 分支隔离求值结果：返回路径或普通表达式值。
const BranchOutcome = struct {
    kind: enum { normal, returned, failed },
    value: ?ConstValue = null,
};

/// 复制当前会话的局部环境用于分支隔离求值。
fn cloneBranchSession(parent: *EvalSession) std.mem.Allocator.Error!EvalSession {
    var child = EvalSession.init(
        parent.allocator,
        parent.db,
        parent.file,
        parent.item,
        parent.lowered,
        parent.lowered_item,
        parent.budget,
    );
    child.rd = parent.rd;
    child.tc = parent.tc;
    child.policy = parent.policy;
    child.env = parent.env;
    child.collect_returns = true;
    errdefer child.deinit();
    var it = parent.locals.iterator();
    while (it.next()) |kv| {
        try child.locals.put(parent.allocator, kv.key_ptr.*, kv.value_ptr.*);
    }
    return child;
}

/// 汇总隔离分支会话的返回路径与普通结果。
fn branchOutcome(child: *EvalSession, normal_value: ?ConstValue) BranchOutcome {
    if (child.flow == .failed or child.flow == .diverged) return .{ .kind = .failed };
    if (child.flow == .returned) {
        if (child.returns.items.len == 0) return .{ .kind = .failed };
        const first = child.returns.items[0];
        for (child.returns.items[1..]) |v| {
            if (!pattern_mod.constValueEqual(child.db, first, v)) return .{ .kind = .failed };
        }
        return .{ .kind = .returned, .value = first };
    }
    const value = normal_value orelse return .{ .kind = .failed };
    return .{ .kind = .normal, .value = value };
}

/// 在条件无法判定时隔离求值两个分支，仅当两个分支得到同一精确结果时返回该值。
fn evalIfUnknownCondition(
    session: *EvalSession,
    ie: *const common.IfExpr,
    expected_prim: ?PrimKind,
) std.mem.Allocator.Error!?ConstValue {
    var then_session = try cloneBranchSession(session);
    defer then_session.deinit();
    const then_value = try evalBlockExpr(&then_session, ie.then_branch, expected_prim);
    const then_outcome = branchOutcome(&then_session, then_value);

    var else_session = try cloneBranchSession(session);
    defer else_session.deinit();
    var else_value: ?ConstValue = null;
    if (ie.else_branch) |eb| {
        if (eb.* == .block) {
            else_value = try evalBlockExpr(&else_session, &eb.block, expected_prim);
        } else {
            else_value = try evalExpr(&else_session, eb, expected_prim);
        }
    } else {
        else_value = .unit;
    }
    const else_outcome = branchOutcome(&else_session, else_value);

    if (then_outcome.kind == .failed or else_outcome.kind == .failed) return null;
    if (then_outcome.kind == .returned and else_outcome.kind == .returned) {
        const tv = then_outcome.value orelse return null;
        const ev = else_outcome.value orelse return null;
        if (!pattern_mod.constValueEqual(session.db, tv, ev)) return null;
        if (session.collect_returns) {
            try session.returns.append(session.allocator, tv);
            session.flow = .returned;
            return null;
        }
        return tv;
    }
    if (then_outcome.kind == .normal and else_outcome.kind == .normal) {
        const tv = then_outcome.value orelse return null;
        const ev = else_outcome.value orelse return null;
        if (!pattern_mod.constValueEqual(session.db, tv, ev)) return null;
        return tv;
    }
    return null;
}

/// 判断表达式树中是否包含需要 lint 侧扩展求值语义的节点。
fn containsExtendedForm(expr: *const common.HirExpr) bool {
    switch (expr.*) {
        .if_expr, .match_expr, .block, .try_expr, .is_expr, .as_expr, .optional, .let_destructor, .field, .assign, .inc_dec, .return_expr, .throw_expr, .jump, .lambda, .varray, .str_interp, .spawn, .synchronized, .unsafe, .quote, .macro_call, .if_available, .perform, .resume_expr => return true,
        .tuple_lit, .array_lit, .while_expr, .do_while_expr, .for_in_expr => return true,
        .index, .binary, .unary => return true,
        else => {},
    }
    const ChildCtx = struct {
        found: bool = false,

        /// 递归检索子表达式是否含扩展求值节点。
        fn visit(raw: *@This(), child: *const common.HirExpr) anyerror!void {
            if (!raw.found and containsExtendedForm(child)) raw.found = true;
        }
    };
    var ctx: ChildCtx = .{};
    cfg_mod.forEachChildExpr(expr, &ctx, ChildCtx.visit) catch {};
    return ctx.found;
}

/// 使用 `analysis.const_eval` 求值基础表达式并转发路径与调用回调。
const AnalysisEvalBridge = struct {
    session: *EvalSession,
};

/// 转发 `analysis.const_eval` 的调用求值钩子。
fn analysisEvalCallHook(
    raw: *anyopaque,
    _: *const analysis.const_eval.EvalContext,
    call: *const common.CallExpr,
    expected_prim: ?PrimKind,
) std.mem.Allocator.Error!?ConstValue {
    const bridge: *AnalysisEvalBridge = @ptrCast(@alignCast(raw));
    return evalCallExpr(bridge.session, call, expected_prim);
}

/// 转发 `analysis.const_eval` 的路径求值钩子。
fn analysisEvalPathHook(
    raw: *anyopaque,
    _: *const analysis.const_eval.EvalContext,
    path: *const common.PathExpr,
    _: ?PrimKind,
) std.mem.Allocator.Error!?ConstValue {
    const bridge: *AnalysisEvalBridge = @ptrCast(@alignCast(raw));
    return evalPathExpr(bridge.session, path);
}

/// 对不含扩展形式的基础表达式调用 `analysis.const_eval.evalExpr` 并同步步数预算。
fn evalViaAnalysis(
    session: *EvalSession,
    expr: *const common.HirExpr,
    expected_prim: ?PrimKind,
) std.mem.Allocator.Error!?ConstValue {
    if (session.budget.steps >= session.budget.step_limit) return null;
    var bridge: AnalysisEvalBridge = .{ .session = session };
    var ectx: analysis.const_eval.EvalContext = .{
        .allocator = session.allocator,
        .target = session.db.config.target,
        .policy = session.policy,
        .step_limit = session.budget.step_limit - session.budget.steps,
        .depth_limit = default_depth_limit,
        .call_evaluator = .{ .ctx = &bridge, .eval_call = analysisEvalCallHook },
        .path_evaluator = .{ .ctx = &bridge, .resolve = analysisEvalPathHook },
    };
    defer ectx.deinit();
    const value = try analysis.const_eval.evalExpr(&ectx, expr, expected_prim);
    session.budget.steps +|= ectx.steps;
    if (session.budget.steps > session.budget.step_limit) return null;
    return value;
}

/// 求值单个 HIR 表达式；返回 `null` 表示当前无法判定精确常量。
pub fn evalExpr(
    session: *EvalSession,
    expr: *const common.HirExpr,
    expected_prim: ?PrimKind,
) std.mem.Allocator.Error!?ConstValue {
    if (!session.budget.tick()) return null;
    if (session.expr_depth >= default_depth_limit) return null;
    session.expr_depth += 1;
    defer session.expr_depth -= 1;
    if (session.flow != .normal) return null;
    if (!containsExtendedForm(expr)) return evalViaAnalysis(session, expr, expected_prim);

    switch (expr.*) {
        .unit_lit => return .unit,
        .bool_lit => |b| return .{ .bool_ = b.value },
        .rune_lit => |r| return .{ .rune = r.value },
        .string_lit => |s| return .{ .string = s.text },
        .str_interp => |*si| return evalStrInterp(session, si),
        .int_lit => |il| return evalIntLit(session, il, false, expected_prim),
        .float_lit => |fl| return evalFloatLit(fl, false, expected_prim),
        .path => |*p| return evalPathExpr(session, p),
        .unary => |u| return evalUnary(session, &u, expected_prim),
        .binary => |b| return evalBinary(session, &b, expected_prim),
        .type_conv => |tc| return evalTypeConv(session, &tc),
        .range_expr => |re| {
            if (re.step) |st| {
                const sv = try evalExpr(session, st, .int64) orelse return null;
                if (session.flow != .normal or sv != .int) return null;
                if (sv.int.toI128(session.db.config.target) == 0) return null;
            }
            return .unit;
        },
        .tuple_lit => |tl| {
            const elems = try session.allocator.alloc(ConstValue, tl.elements.len);
            errdefer if (elems.len > 0) session.allocator.free(elems);
            for (tl.elements, 0..) |*el, i| {
                const v = try evalExpr(session, el, null) orelse {
                    if (elems.len > 0) session.allocator.free(elems);
                    return null;
                };
                if (session.flow != .normal) {
                    if (elems.len > 0) session.allocator.free(elems);
                    return null;
                }
                elems[i] = v;
            }
            return .{ .tuple = elems };
        },
        .array_lit => |al| {
            const elems = try session.allocator.alloc(ConstValue, al.elements.len);
            errdefer if (elems.len > 0) session.allocator.free(elems);
            for (al.elements, 0..) |el, i| {
                const v = try evalExpr(session, el.value, null) orelse {
                    if (elems.len > 0) session.allocator.free(elems);
                    return null;
                };
                if (session.flow != .normal) {
                    if (elems.len > 0) session.allocator.free(elems);
                    return null;
                }
                elems[i] = v;
            }
            return .{ .array = elems };
        },
        .index => |idx| return evalIndex(session, &idx),
        .field => |f| return evalField(session, &f),
        .optional => |o| return evalOptional(session, &o),
        .is_expr => |ie| return evalIsExpr(session, &ie),
        .as_expr => |*ae| return evalAsExpr(session, ae),
        .let_destructor => |ld| return evalLetDestructor(session, &ld),
        .call => |*c| return evalCallExpr(session, c, expected_prim),
        .if_expr => |ie| {
            const cond_v = try evalExpr(session, ie.condition, .bool_);
            if (session.flow != .normal) return null;
            if (cond_v) |cv| {
                if (cv != .bool_) return null;
                if (cv.bool_) return evalBlockExpr(session, ie.then_branch, expected_prim);
                if (ie.else_branch) |eb| return evalExpr(session, eb, expected_prim);
                return .unit;
            }
            return evalIfUnknownCondition(session, &ie, expected_prim);
        },
        .match_expr => |me| return evalMatchExpr(session, &me, expected_prim),
        .block => |*blk| return evalBlockExpr(session, blk, expected_prim),
        .while_expr, .do_while_expr, .for_in_expr => return .unit,
        .try_expr => |te| {
            const value = try evalBlockExpr(session, te.body, expected_prim);
            if (session.flow == .diverged) return null;
            if (session.flow != .normal) return null;
            if (te.finally) |fin| {
                _ = try evalBlockExpr(session, fin, null);
                if (session.flow != .normal) return null;
            }
            return value;
        },
        .assign => |*asg| return evalAssign(session, asg),
        .inc_dec => |id_e| return evalIncDec(session, &id_e),
        .unsafe => |us| return evalBlockExpr(session, us.body, expected_prim),
        .synchronized => |sy| {
            _ = try evalExpr(session, sy.mutex, null);
            if (session.flow != .normal) return null;
            return evalBlockExpr(session, sy.body, expected_prim);
        },
        .return_expr, .throw_expr, .jump => return evalControlTransfer(session, expr),
        else => return null,
    }
}

/// 求值函数调用表达式；构造器返回枚举/结构常量，普通函数与方法调用按 cjc 常量分析直接返回 `null`；
/// 跨函数常量返回由 `callConstReturn` 独立入口（供 `LintContext.callConstReturn` 公共接口）提供。
fn evalCallExpr(
    session: *EvalSession,
    call: *const common.CallExpr,
    expected_prim: ?PrimKind,
) std.mem.Allocator.Error!?ConstValue {
    _ = expected_prim;
    if (call.trailing_lambda != null) return null;
    const def = resolveCallDef(session, call) orelse return null;
    const entry = session.db.getDef(def) catch return null;
    const sig = session.db.callableHeaderSig(.{ .def = def }) catch null;
    const arg_vals = try session.allocator.alloc(ConstValue, call.args.len);
    errdefer session.allocator.free(arg_vals);
    for (call.args, 0..) |arg, i| {
        var arg_expected: ?PrimKind = null;
        if (sig) |s| {
            if (i < s.params.len) {
                switch (session.db.types.get(s.params[i].ty)) {
                    .prim => |pk| arg_expected = pk,
                    else => {},
                }
            }
        }
        const v_opt = try evalExpr(session, arg.value, arg_expected);
        if (session.flow != .normal) {
            session.allocator.free(arg_vals);
            return null;
        }
        arg_vals[i] = v_opt orelse blk: {
            // 枚举构造器标签可独立于未知载荷确定（对应 cjc 仅记录构造器索引）。
            if (entry.kind == .enum_variant) break :blk .nothing;
            session.allocator.free(arg_vals);
            return null;
        };
    }
    switch (entry.kind) {
        .enum_variant => return .{ .enum_ctor = .{ .def = def, .args = arg_vals } },
        .constructor, .primary_ctor => return .{ .ctor = .{ .def = def, .args = arg_vals } },
        .class_, .struct_ => {
            if (call.args.len != 0) {
                session.allocator.free(arg_vals);
                return null;
            }
            return .{ .ctor = .{ .def = def, .args = arg_vals } };
        },
        // cjc CHIR 常量分析不对用户函数与方法调用做跨函数常量折叠。
        .func_, .method => {
            session.allocator.free(arg_vals);
            return null;
        },
        else => {
            session.allocator.free(arg_vals);
            return null;
        },
    }
}

/// 符合有界常量返回查询资格的被调声明解析结果。
const ResolvedCallable = struct {
    file: FileId,
    item: common.ItemId,
    lowered: *const frontend.LoweredFile,
    lowered_item: frontend.LoweredItem,
    func: *const common.FuncItem,
    body: *const common.BlockExpr,
    rd: *const FileResolveData,
    tc: *const ItemTypeckData,
    policy: OverflowStrategy,
};

/// 判断声明项内区间是否被 `body_range` 包含。
fn occurrenceInBody(body_range: TextRange, occ_range: TextRange) bool {
    return occ_range.start >= body_range.start and occ_range.end <= body_range.end;
}

/// 检查被调函数体内是否存在对可变包级变量的写入。
fn bodyWritesMutableGlobal(
    db: *analysis.Database,
    file: FileId,
    rd: *const FileResolveData,
    tc: *const ItemTypeckData,
    item: common.ItemId,
    lowered_item: frontend.LoweredItem,
    body_range: TextRange,
) PlatformError!bool {
    var tmp_state = std.heap.ArenaAllocator.init(db.gpa);
    defer tmp_state.deinit();
    const alloc = tmp_state.allocator();
    var inactive: std.ArrayListUnmanaged(TextRange) = .empty;
    const when_ctx: analysis.platform.Context = .{
        .db = db,
        .file = file,
        .arena = alloc,
    };
    try analysis.platform.collectInactiveRanges(when_ctx, alloc, lowered_item, &inactive);
    for (rd.early_occurrences) |occ| {
        if (!occurrenceInBody(body_range, occ.range) or rangeInAnyRange(occ.range, inactive.items)) continue;
        if (occ.kind != .write and occ.kind != .read_write) continue;
        if (occ.target != .def) continue;
        const target_entry = try db.getDef(occ.target.def);
        if (target_entry.flags.is_mut) return true;
    }
    for (tc.late_occurrences) |occ| {
        if (!occurrenceInBody(body_range, occ.range) or rangeInAnyRange(occ.range, inactive.items)) continue;
        if (occ.kind != .write and occ.kind != .read_write) continue;
        if (occ.target != .def) continue;
        const target_entry = try db.getDef(occ.target.def);
        if (target_entry.flags.is_mut) return true;
    }
    for (lowered_item.exprs) |expr| {
        const range = expr.range();
        if (!occurrenceInBody(body_range, range) or rangeInAnyRange(range, inactive.items)) continue;
        switch (expr.*) {
            .assign => |asg| {
                if (try lvalueWritesMutableDef(db, rd, tc, item, asg.lhs)) return true;
            },
            .inc_dec => |id_e| {
                if (try lvalueWritesMutableDef(db, rd, tc, item, id_e.operand)) return true;
            },
            else => {},
        }
    }
    return false;
}

/// 判断区间是否完整落在任一非活跃 `@When` 区间内。
fn rangeInAnyRange(range: TextRange, ranges: []const TextRange) bool {
    for (ranges) |outer| {
        if (outer.start <= range.start and range.end <= outer.end) return true;
    }
    return false;
}

/// 递归检查赋值目标是否解析到可变声明。
fn lvalueWritesMutableDef(
    db: *analysis.Database,
    rd: *const FileResolveData,
    tc: *const ItemTypeckData,
    item: common.ItemId,
    expr: *const common.HirExpr,
) PlatformError!bool {
    switch (expr.*) {
        .path => |path| {
            const key: common.HirKey = .{ .item = item, .hir = path.id };
            var sym = rd.early_bindings.get(key);
            if (sym == null) sym = tc.late_bindings.get(path.id);
            const resolved = sym orelse return false;
            if (resolved != .def) return false;
            const entry = try db.getDef(resolved.def);
            return entry.flags.is_mut;
        },
        .field => |f| {
            if (tc.late_bindings.get(f.id)) |sym| {
                if (sym == .def) {
                    const entry = try db.getDef(sym.def);
                    if (entry.flags.is_mut) return true;
                }
            }
            return try lvalueWritesMutableDef(db, rd, tc, item, f.base);
        },
        .index => |idx| return try lvalueWritesMutableDef(db, rd, tc, item, idx.base),
        .tuple_lit => |tl| {
            for (tl.elements) |*el| {
                if (try lvalueWritesMutableDef(db, rd, tc, item, el)) return true;
            }
            return false;
        },
        else => return false,
    }
}

/// 检查声明是否满足有界跨函数常量返回查询资格并定位其函数体。
fn resolveConstCallable(
    db: *analysis.Database,
    def: DefId,
    arg_count: usize,
) PlatformError!?ResolvedCallable {
    const entry = try db.getDef(def);
    if (entry.kind != .func_ and entry.kind != .method) return null;
    if (entry.flags.is_entry_main or entry.flags.is_foreign or entry.flags.is_c or
        entry.flags.is_open or entry.flags.is_override or entry.flags.is_redef or entry.flags.is_abstract)
    {
        return null;
    }
    if (entry.annotation.is_intrinsic or entry.annotation.is_fast_native) return null;
    if (entry.type_param_names.len != 0) return null;
    if (entry.owner) |owner_def| {
        const owner = try db.getDef(owner_def);
        if (owner.type_param_names.len != 0) return null;
    }
    const origin = entry.origin orelse return null;
    var file: FileId = undefined;
    var item_id: common.ItemId = undefined;
    var f_ptr: *const common.FuncItem = undefined;
    switch (origin) {
        .top_item => |ti| {
            file = ti.file;
            item_id = ti.item;
            const lf = try db.lower(file);
            if (item_id.index() >= lf.lowered_items.len) return null;
            const top = analysis.resolve_package.unwrapMacroItem(lf.lowered_items[item_id.index()].item);
            if (top.* == .main) return null;
            if (top.* != .func) return null;
            f_ptr = &top.func;
        },
        .member => |mi| {
            file = mi.file;
            item_id = mi.item;
            const lf = try db.lower(file);
            if (item_id.index() >= lf.lowered_items.len) return null;
            const top = analysis.resolve_package.unwrapMacroItem(lf.lowered_items[item_id.index()].item);
            const member = analysis.resolve_package.getContainerMember(top, mi.member_idx) orelse return null;
            const member_item = analysis.resolve_package.unwrapMacroItem(member);
            if (member_item.* != .func) return null;
            f_ptr = &member_item.func;
        },
        else => return null,
    }
    const f = f_ptr;
    if (f.type_params.len != 0) return null;
    if (f.where_clause != null) return null;
    const body = f.body orelse return null;
    const src_file = db.source.get(file) orelse return null;
    if (src_file.kind != .workspace) return null;
    const ps = try db.packageState(def.pkg);
    if (ps.is_preloaded or ps.is_bootstrap) return null;
    const sig = db.callableHeaderSig(.{ .def = def }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (sig.params.len != arg_count) return null;
    for (sig.params) |param| if (param.has_default) return null;
    for (f.params) |param| switch (param) {
        .param => |hp| if (hp.default_value != null) return null,
        .macro_call => {},
    };

    const lowered = try db.lower(file);
    const rd = try db.resolve(file);
    const tc = try db.typeCheckItem(.{ .file = file, .item = item_id });
    if (try bodyWritesMutableGlobal(db, file, rd, tc, item_id, lowered.lowered_items[item_id.index()], body.range)) return null;

    return .{
        .file = file,
        .item = item_id,
        .lowered = lowered,
        .lowered_item = lowered.lowered_items[item_id.index()],
        .func = f,
        .body = body,
        .rd = rd,
        .tc = tc,
        .policy = entry.annotation.overflow,
    };
}

/// 求值函数返回类型对应的基础数值类型提示；无法判定返回 `null`。
fn returnPrimHint(db: *analysis.Database, def: DefId) ?PrimKind {
    const ret_ty = db.returnTypeOf(def) catch return null;
    return switch (db.types.get(ret_ty)) {
        .prim => |pk| pk,
        .ideal_int => .int64,
        else => null,
    };
}

/// 在指定预算内解释执行已通过资格检查的函数体并合并全部返回路径。
fn executeResolved(
    db: *analysis.Database,
    alloc: std.mem.Allocator,
    def: DefId,
    resolved: ResolvedCallable,
    args: []const ConstValue,
    env: ?*const ConstEnv,
    budget: *Budget,
) std.mem.Allocator.Error!?ConstValue {
    var session = EvalSession.init(
        alloc,
        db,
        resolved.file,
        resolved.item,
        resolved.lowered,
        resolved.lowered_item,
        budget,
    );
    defer session.deinit();
    session.rd = resolved.rd;
    session.tc = resolved.tc;
    session.policy = resolved.policy;
    session.env = env;
    session.collect_returns = true;

    var arg_index: usize = 0;
    for (resolved.func.params) |param_node| {
        switch (param_node) {
            .param => |hp| {
                if (arg_index >= args.len) break;
                if (hp.name) |name| {
                    try session.locals.put(alloc, name.text, args[arg_index]);
                }
                arg_index += 1;
            },
            .macro_call => {},
        }
    }
    if (arg_index != args.len) return null;

    const expected_prim = returnPrimHint(db, def);
    const body_value = try evalBlockExpr(&session, resolved.body, expected_prim);
    if (session.flow == .failed or session.flow == .diverged) return null;
    if (session.flow == .normal) {
        const v = body_value orelse return null;
        try session.returns.append(alloc, v);
    }
    if (session.returns.items.len == 0) return null;
    const first = session.returns.items[0];
    for (session.returns.items[1..]) |v| {
        if (!pattern_mod.constValueEqual(db, first, v)) return null;
    }
    return first;
}

/// 有界解释执行被调用函数体，全部返回路径得到同一精确值时返回该值。
///
/// 该入口由 `LintContext.callConstReturn` 公共接口调用；普通表达式求值中的函数/方法调用
/// 仍按 cjc 常量分析直接返回 `null`，跨函数常量查询仅经本入口显式触发。
///
/// 指针内存约定：`args` 仅作只读借用；返回值内的数组载荷由调用方传入的 arena 分配；
/// 返回 `null` 表示不满足资格、存在不同返回值、发散路径或任一步无法确定常量。
pub fn callConstReturn(
    db: *analysis.Database,
    alloc: std.mem.Allocator,
    def: DefId,
    args: []const ConstValue,
    env: *const ConstEnv,
) (PlatformError || std.mem.Allocator.Error)!?ConstValue {
    var budget: Budget = .{};
    const resolved = (try resolveConstCallable(db, def, args.len)) orelse return null;
    budget.call_depth = 1;
    budget.pushActive(def);
    defer budget.popActive();
    return executeResolved(db, alloc, def, resolved, args, env, &budget);
}

/// 判断给定表达式在指定文件项中是否为精确常量；供上下文求值入口使用。
pub fn evalExprConst(
    alloc: std.mem.Allocator,
    db: *analysis.Database,
    file: FileId,
    item: common.ItemId,
    expr: *const common.HirExpr,
    expected_prim: ?PrimKind,
    env: ?*const ConstEnv,
) std.mem.Allocator.Error!?ConstValue {
    const lowered = db.lower(file) catch return null;
    if (item.index() >= lowered.lowered_items.len) return null;
    const lowered_item = lowered.lowered_items[item.index()];
    var budget: Budget = .{};
    var session = EvalSession.init(alloc, db, file, item, lowered, lowered_item, &budget);
    defer session.deinit();
    session.env = env;
    session.policy = inferOverflowPolicy(db, file, expr.range().start);
    return evalExpr(&session, expr, expected_prim);
}

/// 推断指定字节位置所属函数声明的 `@Overflow*` 策略；未注解返回 `.default`。
///
/// 实现在共享异常判定模块，供 CFG、副作用分析与常量域统一使用。
pub fn inferOverflowPolicy(db: *analysis.Database, file: FileId, offset: u32) OverflowStrategy {
    return throw_analysis_mod.inferOverflowPolicy(db, file, offset);
}

/// 常量域分支判定结果。
pub const BranchDecision = struct {
    /// 分支在 `Cfg.branches` 中的下标。
    branch: u32,
    /// 条件是否得到可精确判定的结果。
    known: bool = false,
    condition_value: ?ConstValue = null,
    /// 条件布尔值；对短路、空合并与匹配分支表示对应右侧或分支是否可执行。
    bool_result: ?bool = null,
    /// `then` 侧目标是否可达；短路/空合并/可选链分支表示右侧表达式是否可达。
    then_reachable: bool = true,
    /// `else` 侧目标是否可达。
    else_reachable: bool = true,
};

/// 基本块入口状态：可达性、局部常量环境与代表常量。
pub const BlockState = struct {
    block: cfg_mod.BlockId,
    graph: u32,
    reachable: bool = false,
    entry_value: ?ConstValue = null,
    locals: []const LocalConst = &.{},
};

/// 单个局部符号在当前块入口的精确常量值。
pub const LocalConst = struct {
    name: []const u8,
    value: ConstValue,
};

/// 常量域不动点结果，分配于文件级 lint 内存池。
pub const ConstDomainState = struct {
    file: FileId,
    item: common.ItemId,
    blocks: []const BlockState,
    branch_decisions: []const BranchDecision,
    iterations: u32,
    stabilized: bool,

    /// 按块句柄读取状态；越界返回 `null`。
    pub fn blockState(self: *const ConstDomainState, block: cfg_mod.BlockId) ?*const BlockState {
        const idx = block.index();
        return if (idx < self.blocks.len) &self.blocks[idx] else null;
    }

    /// 判断基本块在当前常量域下是否可达。
    pub fn isBlockReachable(self: *const ConstDomainState, block: cfg_mod.BlockId) bool {
        const s = self.blockState(block) orelse return false;
        return s.reachable;
    }

    /// 按分支下标读取判定结果；越界返回 `null`。
    pub fn branchDecision(self: *const ConstDomainState, branch_index: u32) ?*const BranchDecision {
        return if (branch_index < self.branch_decisions.len) &self.branch_decisions[branch_index] else null;
    }

    /// 读取基本块入口的局部常量环境；越界返回空切片。
    pub fn localsOf(self: *const ConstDomainState, block: cfg_mod.BlockId) []const LocalConst {
        const s = self.blockState(block) orelse return &.{};
        return s.locals;
    }

    /// 按名称查询基本块入口局部常量；未确定返回 `null`。
    pub fn localValue(self: *const ConstDomainState, block: cfg_mod.BlockId, name: []const u8) ?ConstValue {
        for (self.localsOf(block)) |item| {
            if (std.mem.eql(u8, item.name, name)) return item.value;
        }
        return null;
    }
};

/// 固定点传播期间的可变块状态。
const TempBlock = struct {
    reachable: bool = false,
    locals: std.StringHashMapUnmanaged(ConstValue) = .empty,
};

/// 常量域分析上下文。
const Analyzer = struct {
    alloc: std.mem.Allocator,
    db: *analysis.Database,
    file: FileId,
    item: common.ItemId,
    cfg: *const cfg_mod.Cfg,
    rd: *const FileResolveData,
    tc: *const ItemTypeckData,
    evaluator: ExprEvaluator,
};

/// 固定点单次求值的局部环境上下文。
const BlockEvalCtx = struct {
    analyzer: *const Analyzer,
    locals: *const std.StringHashMapUnmanaged(ConstValue),
};

/// `ConstEnv.lookupLocal` 对局部常量表的查询回调。
fn lookupLocalCallback(ptr: *anyopaque, name: []const u8) ?ConstValue {
    const ctx: *BlockEvalCtx = @ptrCast(@alignCast(ptr));
    return ctx.locals.get(name);
}

/// 在指定局部环境上求值表达式。
fn evalWithLocals(
    analyzer: *const Analyzer,
    locals: *const std.StringHashMapUnmanaged(ConstValue),
    expr: *const common.HirExpr,
    expected_prim: ?PrimKind,
) std.mem.Allocator.Error!?ConstValue {
    var ctx = BlockEvalCtx{ .analyzer = analyzer, .locals = locals };
    const env: ConstEnv = .{
        .ptr = &ctx,
        .lookupLocal = lookupLocalCallback,
    };
    return analyzer.evaluator.evalExpr(analyzer.evaluator.ctx, expr, expected_prim, &env);
}

/// 复制局部常量表到工作内存池。
fn cloneLocals(
    alloc: std.mem.Allocator,
    src: *const std.StringHashMapUnmanaged(ConstValue),
) std.mem.Allocator.Error!std.StringHashMapUnmanaged(ConstValue) {
    var out: std.StringHashMapUnmanaged(ConstValue) = .empty;
    var it = src.iterator();
    while (it.next()) |kv| {
        try out.put(alloc, kv.key_ptr.*, kv.value_ptr.*);
    }
    return out;
}

/// 查找覆盖给定字节位置的最内层基本块；未找到返回 `null`。
fn findBlockAt(cfg: *const cfg_mod.Cfg, offset: u32) ?*const cfg_mod.Block {
    var best: ?*const cfg_mod.Block = null;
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

/// 收集绑定模式引入的全部变量名并按模式顺序追加到 `out`。
fn collectPatternNames(
    alloc: std.mem.Allocator,
    pattern: *const common.HirPattern,
    out: *std.ArrayListUnmanaged([]const u8),
) std.mem.Allocator.Error!void {
    switch (pattern.*) {
        .binding => |bp| try out.append(alloc, bp.name.text),
        .typed => |tp| if (tp.name) |name| try out.append(alloc, name.text),
        .tuple => |tp| for (tp.elements) |*el| try collectPatternNames(alloc, el, out),
        .enum_ => |ep| for (ep.args) |*arg| try collectPatternNames(alloc, arg, out),
        else => {},
    }
}

/// 把解构绑定模式按常量载荷拆分为逐变量局部常量并写入常量表。
fn bindPatternConstants(
    map_alloc: std.mem.Allocator,
    locals: *std.StringHashMapUnmanaged(ConstValue),
    pattern: *const common.HirPattern,
    value: ConstValue,
) std.mem.Allocator.Error!void {
    switch (pattern.*) {
        .wildcard => {},
        .binding => |bp| try locals.put(map_alloc, bp.name.text, value),
        .typed => |tp| if (tp.name) |name| try locals.put(map_alloc, name.text, value),
        .tuple => |tp| switch (value) {
            .tuple => |elems| if (elems.len == tp.elements.len) {
                for (tp.elements, elems) |*el, elem| try bindPatternConstants(map_alloc, locals, el, elem);
            },
            else => {},
        },
        .enum_ => |ep| {
            const args = switch (value) {
                .enum_ctor => |v| v.args,
                .ctor => |v| v.args,
                else => return,
            };
            if (args.len != ep.args.len) return;
            for (ep.args, args) |*arg, elem| try bindPatternConstants(map_alloc, locals, arg, elem);
        },
        else => {},
    }
}

/// 递归扫描表达式中的赋值与自增目标，把这些局部常量放宽为未知。
fn invalidateAssignedLocals(
    analyzer: *const Analyzer,
    locals: *std.StringHashMapUnmanaged(ConstValue),
    expr: *const common.HirExpr,
) void {
    switch (expr.*) {
        .assign => |asg| {
            invalidateLValue(analyzer, locals, asg.lhs);
            invalidateAssignedInExpr(analyzer, locals, asg.rhs);
        },
        .inc_dec => |id_e| {
            invalidateLValue(analyzer, locals, id_e.operand);
            invalidateAssignedInExpr(analyzer, locals, id_e.operand);
        },
        else => {
            var child_ctx = AssignScanCtx{ .analyzer = analyzer, .locals = locals };
            cfg_mod.forEachChildExpr(expr, &child_ctx, assignScanCallback) catch {};
        },
    }
}

/// 赋值目标递归扫描上下文。
const AssignScanCtx = struct {
    analyzer: *const Analyzer,
    locals: *std.StringHashMapUnmanaged(ConstValue),
};

/// 子表达式赋值目标扫描回调。
fn assignScanCallback(raw: *AssignScanCtx, child: *const common.HirExpr) anyerror!void {
    invalidateAssignedLocals(raw.analyzer, raw.locals, child);
}

/// 递归扫描语句块中的赋值与自增目标，把循环体内可能被修改的局部常量放宽为未知。
fn invalidateAssignedInBlock(
    analyzer: *const Analyzer,
    locals: *std.StringHashMapUnmanaged(ConstValue),
    block: *const common.BlockExpr,
) void {
    for (block.stmts) |stmt| switch (stmt) {
        .expr => |es| invalidateAssignedInExpr(analyzer, locals, es.value),
        .binding => |b| if (b.init) |init| invalidateAssignedInExpr(analyzer, locals, init),
        .item => {},
    };
    if (block.tail) |tail| invalidateAssignedInExpr(analyzer, locals, tail);
}

/// 递归扫描表达式中的赋值目标；穿透语句块与控制表达式，不进入 lambda 体。
fn invalidateAssignedInExpr(
    analyzer: *const Analyzer,
    locals: *std.StringHashMapUnmanaged(ConstValue),
    expr: *const common.HirExpr,
) void {
    switch (expr.*) {
        .lambda => {},
        .block => |*blk| invalidateAssignedInBlock(analyzer, locals, blk),
        .if_expr => |*ie| {
            invalidateAssignedInExpr(analyzer, locals, ie.condition);
            invalidateAssignedInBlock(analyzer, locals, ie.then_branch);
            if (ie.else_branch) |eb| invalidateAssignedInExpr(analyzer, locals, eb);
        },
        .match_expr => |*me| {
            if (me.selector) |selector| invalidateAssignedInExpr(analyzer, locals, selector);
            for (me.cases) |mc| switch (mc) {
                .pattern => |pc| {
                    if (pc.guard) |guard| invalidateAssignedInExpr(analyzer, locals, guard);
                    invalidateAssignedInBlock(analyzer, locals, pc.body);
                },
                .expr => |ec| {
                    invalidateAssignedInExpr(analyzer, locals, ec.value);
                    invalidateAssignedInBlock(analyzer, locals, ec.body);
                },
            };
        },
        .while_expr => |*we| {
            invalidateAssignedInExpr(analyzer, locals, we.condition);
            invalidateAssignedInBlock(analyzer, locals, we.body);
        },
        .do_while_expr => |*dw| {
            invalidateAssignedInBlock(analyzer, locals, dw.body);
            invalidateAssignedInExpr(analyzer, locals, dw.condition);
        },
        .for_in_expr => |*fi| {
            invalidateAssignedInExpr(analyzer, locals, fi.iterable);
            if (fi.guard) |guard| invalidateAssignedInExpr(analyzer, locals, guard);
            invalidateAssignedInBlock(analyzer, locals, fi.body);
        },
        .try_expr => |*te| {
            for (te.resources) |res| if (res.init) |init| invalidateAssignedInExpr(analyzer, locals, init);
            invalidateAssignedInBlock(analyzer, locals, te.body);
            for (te.clauses) |cl| switch (cl) {
                .catch_ => |cc| invalidateAssignedInBlock(analyzer, locals, cc.body),
                .handle => |hc| invalidateAssignedInBlock(analyzer, locals, hc.body),
            };
            if (te.finally) |fin| invalidateAssignedInBlock(analyzer, locals, fin);
        },
        .unsafe => |*us| invalidateAssignedInBlock(analyzer, locals, us.body),
        .synchronized => |*sy| {
            invalidateAssignedInExpr(analyzer, locals, sy.mutex);
            invalidateAssignedInBlock(analyzer, locals, sy.body);
        },
        .str_interp => |si| for (si.parts) |part| switch (part) {
            .text => {},
            .interpolation => |ib| invalidateAssignedInBlock(analyzer, locals, ib.body),
        },
        else => invalidateAssignedLocals(analyzer, locals, expr),
    }
}

/// 将单个赋值左值对应的局部常量移除。
fn invalidateLValue(
    analyzer: *const Analyzer,
    locals: *std.StringHashMapUnmanaged(ConstValue),
    expr: *const common.HirExpr,
) void {
    if (expr.* != .path) {
        switch (expr.*) {
            .index => |idx| invalidateLValue(analyzer, locals, idx.base),
            .field => |f| if (f.base.* != .optional) invalidateLValue(analyzer, locals, f.base),
            .optional => |o| invalidateLValue(analyzer, locals, o.operand),
            .tuple_lit => |tl| for (tl.elements) |*el| invalidateLValue(analyzer, locals, el),
            else => invalidateAssignedLocals(analyzer, locals, expr),
        }
        return;
    }
    const key: common.HirKey = .{ .item = analyzer.item, .hir = expr.id() };
    const sym = analyzer.rd.early_bindings.get(key) orelse return;
    if (sym != .local) return;
    const local = analyzer.rd.getLocal(sym.local.idx) orelse return;
    _ = locals.remove(analyzer.db.strings.get(local.name));
}

/// 执行单条语句对局部常量表的转移更新。
fn transferStmt(
    analyzer: *const Analyzer,
    map_alloc: std.mem.Allocator,
    locals: *std.StringHashMapUnmanaged(ConstValue),
    stmt: common.HirStmt,
) std.mem.Allocator.Error!void {
    switch (stmt) {
        .binding => |binding| {
            var names: std.ArrayListUnmanaged([]const u8) = .empty;
            defer names.deinit(map_alloc);
            try collectPatternNames(map_alloc, binding.pattern, &names);
            const init = binding.init orelse {
                for (names.items) |name| _ = locals.remove(name);
                return;
            };
            invalidateAssignedInExpr(analyzer, locals, init);
            const v = try evalWithLocals(analyzer, locals, init, null);
            for (names.items) |name| _ = locals.remove(name);
            if (v) |value| {
                if (init.* == .path and isPayloadlessEnumValue(analyzer.db, value)) return;
                switch (binding.pattern.*) {
                    .binding, .typed => {
                        if (names.items.len != 1) return;
                        const coerced = try coerceBindingValue(
                            analyzer.db,
                            analyzer.alloc,
                            analyzer.rd,
                            analyzer.tc,
                            analyzer.item,
                            binding,
                            value,
                        );
                        try locals.put(map_alloc, names.items[0], coerced);
                    },
                    .tuple, .enum_ => try bindPatternConstants(map_alloc, locals, binding.pattern, value),
                    else => {},
                }
            }
        },
        .expr => |es| {
            if (es.value.* != .assign) {
                invalidateAssignedInExpr(analyzer, locals, es.value);
                return;
            }
            const asg = es.value.assign;
            if (asg.lhs.* != .path or asg.lhs.path.segments.len != 1) {
                invalidateAssignedLocals(analyzer, locals, es.value);
                return;
            }
            const name = asg.lhs.path.segments[0].name.text;
            const target_is_local = pathResolvesToLocal(analyzer.rd, analyzer.tc, analyzer.item, asg.lhs);
            const old_lhs_value: ?ConstValue = if (target_is_local) locals.get(name) else null;
            const hint: ?PrimKind = blk: {
                if (asg.op == .logical_and_assign or asg.op == .logical_or_assign) break :blk .bool_;
                const old = old_lhs_value orelse break :blk null;
                break :blk switch (old) {
                    .int => |iv| if (asg.op == .lshift_assign or asg.op == .rshift_assign or asg.op == .exp_assign) .int64 else iv.prim,
                    .float => |fv| fv.prim,
                    else => null,
                };
            };
            const rhs_value = try evalWithLocals(analyzer, locals, asg.rhs, hint);
            invalidateAssignedLocals(analyzer, locals, es.value);
            if (!target_is_local) return;
            if (asg.op == .assign) {
                if (rhs_value) |value| {
                    try locals.put(map_alloc, name, value);
                }
            } else if (asg.op == .logical_and_assign or asg.op == .logical_or_assign) {
                if (old_lhs_value != null and old_lhs_value.? == .bool_ and rhs_value != null and rhs_value.? == .bool_) {
                    const result = if (asg.op == .logical_and_assign)
                        old_lhs_value.?.bool_ and rhs_value.?.bool_
                    else
                        old_lhs_value.?.bool_ or rhs_value.?.bool_;
                    try locals.put(map_alloc, name, .{ .bool_ = result });
                }
            } else if (assignOpBinaryOp(asg.op)) |bin_op| {
                if (old_lhs_value != null and rhs_value != null) {
                    const policy = inferOverflowPolicy(analyzer.db, analyzer.file, es.value.range().start);
                    if (evalBinaryConstPair(analyzer.db, policy, bin_op, old_lhs_value.?, rhs_value.?)) |updated| {
                        try locals.put(map_alloc, name, updated);
                    }
                }
            }
        },
        .item => {},
    }
}

/// 判断枚举常量值是否属于无载荷枚举（cjc 常量分析不传播此类局部绑定，保持选择器未知）。
pub fn isPayloadlessEnumValue(db: *analysis.Database, value: ConstValue) bool {
    const def = switch (value) {
        .enum_ctor => |v| v.def,
        else => return false,
    };
    const entry = db.getDef(def) catch return false;
    const owner = entry.owner orelse return false;
    const owner_entry = db.getDef(owner) catch return false;
    if (owner_entry.kind != .enum_) return false;
    for (owner_entry.members) |member| {
        const me = db.getDef(member) catch continue;
        if (me.kind != .enum_variant) continue;
        const sig = db.callableHeaderSig(.{ .def = member }) catch continue;
        if (sig.params.len != 0) return false;
    }
    return true;
}

/// 获取枚举值或构造值对应的声明标识。
fn constructorDefOf(value: ConstValue) ?DefId {
    return switch (value) {
        .enum_ctor => |v| v.def,
        .ctor => |v| v.def,
        else => null,
    };
}

/// 判定 `for_in` 的 Range 区间是否非空；仅 Range 常量参与剪枝，数组/元组等迭代对象保持未知返回 `null`。
fn evalIterableNonEmpty(
    analyzer: *const Analyzer,
    locals: *const std.StringHashMapUnmanaged(ConstValue),
    iterable: *const common.HirExpr,
) std.mem.Allocator.Error!?bool {
    switch (iterable.*) {
        .range_expr => |re| {
            const target = analyzer.db.config.target;
            const start_v = if (re.start) |s| try evalWithLocals(analyzer, locals, s, .int64) else null;
            if (re.start != null and start_v == null) return null;
            const end_v = if (re.end) |e| try evalWithLocals(analyzer, locals, e, .int64) else null;
            if (re.end != null and end_v == null) return null;
            if (start_v != null and start_v.? != .int) return null;
            if (end_v != null and end_v.? != .int) return null;
            var step: i128 = 1;
            if (re.step) |st| {
                const sv = try evalWithLocals(analyzer, locals, st, .int64) orelse return null;
                if (sv != .int) return null;
                step = sv.int.toI128(target);
                if (step == 0) return null;
            }
            const s_val = if (start_v) |v| v.int.toI128(target) else 0;
            const e_val = if (end_v) |v| v.int.toI128(target) else 0;
            if (re.start == null or re.end == null) return null;
            if (step > 0) return if (re.inclusive) s_val <= e_val else s_val < e_val;
            return if (re.inclusive) s_val >= e_val else s_val > e_val;
        },
        else => return null,
    }
}

/// 读取 Option 变体对应的分支判定常量值；仅用于分支判定，不携带载荷信息。
fn branchOptionValue(db: *analysis.Database, kind: OptionKind) ?ConstValue {
    return switch (kind) {
        .some => blk: {
            const def = optionVariantDef(db, .some) orelse break :blk null;
            break :blk .{ .enum_ctor = .{ .def = def, .args = &.{} } };
        },
        .none => blk: {
            const def = optionVariantDef(db, .none) orelse break :blk null;
            break :blk .{ .enum_ctor = .{ .def = def, .args = &.{} } };
        },
    };
}

/// 在字段载荷未知时仍判定可选链/空合并左值的 Option 变体。
fn branchConditionOptionKind(
    analyzer: *const Analyzer,
    locals: *const std.StringHashMapUnmanaged(ConstValue),
    expr: *const common.HirExpr,
) std.mem.Allocator.Error!?OptionKind {
    switch (expr.*) {
        .optional => |o| {
            const v = try evalWithLocals(analyzer, locals, o.operand, null) orelse return null;
            return optionKindFor(analyzer.db, v);
        },
        .field => |f| {
            if (f.base.* == .optional) {
                const base_kind = try branchConditionOptionKind(analyzer, locals, f.base) orelse return null;
                if (base_kind == .none) return .none;
                return .some;
            }
            const v = try evalWithLocals(analyzer, locals, expr, null) orelse return null;
            return optionKindFor(analyzer.db, v);
        },
        else => {
            const v = try evalWithLocals(analyzer, locals, expr, null) orelse return null;
            return optionKindFor(analyzer.db, v);
        },
    }
}

/// 求值分支条件并更新判定结果；无法判定时保持两侧可达。
fn evaluateBranch(
    work_alloc: std.mem.Allocator,
    analyzer: *const Analyzer,
    branch_index: u32,
    br: *const cfg_mod.Branch,
    locals: *const std.StringHashMapUnmanaged(ConstValue),
    decision: *BranchDecision,
) std.mem.Allocator.Error!void {
    decision.* = .{ .branch = branch_index };
    switch (br.kind) {
        .if_branch, .while_loop, .do_while_loop => {
            const cond = br.condition orelse return;
            var loop_locals: ?std.StringHashMapUnmanaged(ConstValue) = null;
            defer if (loop_locals) |*map| map.deinit(work_alloc);
            const cond_locals: *const std.StringHashMapUnmanaged(ConstValue) = blk: {
                if (br.kind == .if_branch) break :blk locals;
                var map = try cloneLocals(work_alloc, locals);
                switch (br.expr.*) {
                    .while_expr => |we| invalidateAssignedInBlock(analyzer, &map, we.body),
                    .do_while_expr => |dw| invalidateAssignedInBlock(analyzer, &map, dw.body),
                    else => {},
                }
                loop_locals = map;
                break :blk &loop_locals.?;
            };
            const value = try evalWithLocals(analyzer, cond_locals, cond, .bool_);
            if (value) |v| {
                if (v == .bool_) {
                    decision.known = true;
                    decision.condition_value = v;
                    decision.bool_result = v.bool_;
                    decision.then_reachable = v.bool_;
                    decision.else_reachable = !v.bool_;
                }
            }
        },
        .for_in_loop => {
            const iterable = br.condition orelse return;
            const non_empty = try evalIterableNonEmpty(analyzer, locals, iterable);
            if (non_empty) |ne| {
                decision.known = true;
                decision.bool_result = ne;
                decision.then_reachable = ne;
                // 非空集合只能证明循环体可达；循环可正常迭代结束后离开。
                decision.else_reachable = true;
            }
        },
        .match_case => {
            const me = switch (br.expr.*) {
                .match_expr => |v| &v,
                else => return,
            };
            const case_idx = br.case_index orelse return;
            if (case_idx >= me.cases.len) return;
            const mc = me.cases[case_idx];
            if (me.selector) |selector| {
                const selector_value = try evalWithLocals(analyzer, locals, selector, null) orelse return;
                var eval_ctx = AnalyzerPatternBridge{ .analyzer = analyzer, .locals = locals };
                const pctx: pattern_mod.PatternContext = .{
                    .db = analyzer.db,
                    .file = analyzer.file,
                    .item = analyzer.item,
                    .rd = analyzer.rd,
                    .tc = analyzer.tc,
                    .evaluator = .{ .ctx = &eval_ctx, .eval = analyzerPatternEvalCallback },
                };
                switch (mc) {
                    .pattern => |pc| {
                        const mr = try pattern_mod.matchPatterns(&pctx, pc.patterns, selector_value);
                        if (mr == .unknown) return;
                        var taken = mr == .matches;
                        if (taken and pc.guard != null) {
                            const gv = try evalWithLocals(analyzer, locals, pc.guard.?, .bool_) orelse return;
                            if (gv != .bool_) return;
                            taken = gv.bool_;
                        }
                        decision.known = true;
                        decision.condition_value = selector_value;
                        decision.bool_result = taken;
                        decision.then_reachable = taken;
                        decision.else_reachable = !taken;
                    },
                    .expr => return,
                }
            } else {
                switch (mc) {
                    .expr => |ec| {
                        const cv = try evalWithLocals(analyzer, locals, ec.value, .bool_) orelse return;
                        if (cv != .bool_) return;
                        decision.known = true;
                        decision.bool_result = cv.bool_;
                        decision.then_reachable = cv.bool_;
                        decision.else_reachable = !cv.bool_;
                    },
                    .pattern => return,
                }
            }
        },
        .logical_and, .logical_or => {
            const cond = br.condition orelse return;
            const value = try evalWithLocals(analyzer, locals, cond, .bool_);
            if (value) |v| {
                if (v != .bool_) return;
                decision.known = true;
                decision.condition_value = v;
                decision.bool_result = v.bool_;
                const rhs_reachable = if (br.kind == .logical_and) v.bool_ else !v.bool_;
                decision.then_reachable = rhs_reachable;
                decision.else_reachable = true;
            }
        },
        .coalescing => {
            const cond = br.condition orelse return;
            const value = try evalWithLocals(analyzer, locals, cond, null);
            const kind = if (value) |v| optionKindFor(analyzer.db, v) else try branchConditionOptionKind(analyzer, locals, cond);
            const resolved_kind = kind orelse return;
            const rhs_reachable = resolved_kind == .none;
            decision.known = true;
            decision.condition_value = value orelse branchOptionValue(analyzer.db, resolved_kind);
            decision.bool_result = rhs_reachable;
            decision.then_reachable = rhs_reachable;
            decision.else_reachable = true;
        },
        .optional_chain => {
            const cond = br.condition orelse return;
            const value = try evalWithLocals(analyzer, locals, cond, null);
            const kind = if (value) |v| optionKindFor(analyzer.db, v) else try branchConditionOptionKind(analyzer, locals, cond);
            const resolved_kind = kind orelse return;
            const rest_reachable = resolved_kind == .some;
            decision.known = true;
            decision.condition_value = value orelse branchOptionValue(analyzer.db, resolved_kind);
            decision.bool_result = rest_reachable;
            decision.then_reachable = rest_reachable;
            decision.else_reachable = true;
        },
        .try_clause => {},
    }
}

/// 分支下标按表达式起点排序；同起点保持原始顺序以保留 match 分支链。
fn branchIndexLessThan(cfg: *const cfg_mod.Cfg, a: u32, b: u32) bool {
    const ra = cfg.branches[a].expr.range();
    const rb = cfg.branches[b].expr.range();
    if (ra.start != rb.start) return ra.start < rb.start;
    return a < b;
}

/// 按 match 链规则求值单个分支并更新链状态。
fn evaluateBranchWithChain(
    work_alloc: std.mem.Allocator,
    analyzer: *const Analyzer,
    branch_index: u32,
    locals: *const std.StringHashMapUnmanaged(ConstValue),
    decisions: []BranchDecision,
    prev_match_expr: *?*const common.HirExpr,
    prev_match_taken: *bool,
) std.mem.Allocator.Error!void {
    const br = &analyzer.cfg.branches[branch_index];
    if (br.kind == .match_case) {
        if (prev_match_expr.* != null and prev_match_expr.*.? == br.expr and prev_match_taken.*) {
            decisions[branch_index] = .{
                .branch = branch_index,
                .known = true,
                .bool_result = false,
                .then_reachable = false,
                .else_reachable = true,
            };
            return;
        }
        try evaluateBranch(work_alloc, analyzer, branch_index, br, locals, &decisions[branch_index]);
        prev_match_expr.* = br.expr;
        prev_match_taken.* = decisions[branch_index].known and decisions[branch_index].then_reachable;
        return;
    }
    try evaluateBranch(work_alloc, analyzer, branch_index, br, locals, &decisions[branch_index]);
}

/// 读取 Option 构造器种类（固定点分析器版本，不依赖求值会话）。
fn optionKindFor(db: *analysis.Database, value: ConstValue) ?OptionKind {
    return optionKindOfValue(db, value);
}

/// 固定点模式常量求值桥接上下文。
const AnalyzerPatternBridge = struct {
    analyzer: *const Analyzer,
    locals: *const std.StringHashMapUnmanaged(ConstValue),
};

/// 固定点模式常量表达式求值回调。
fn analyzerPatternEvalCallback(raw: *anyopaque, expr: *const common.HirExpr) std.mem.Allocator.Error!?ConstValue {
    const bridge: *AnalyzerPatternBridge = @ptrCast(@alignCast(raw));
    return evalWithLocals(bridge.analyzer, bridge.locals, expr, null);
}

/// 判断从基本块到目标块的后继边是否被分支判定裁剪。
fn edgeAllowed(
    analyzer: *const Analyzer,
    from: *const cfg_mod.Block,
    edge: cfg_mod.Edge,
    decisions: []const BranchDecision,
) bool {
    if (edge.kind != .true_branch and edge.kind != .false_branch and edge.kind != .case_branch) return true;
    for (analyzer.cfg.branches, 0..) |br, idx| {
        if (br.block == null or br.block.? != from.id) continue;
        if (idx >= decisions.len) continue;
        const decision = decisions[idx];
        if (!decision.known) continue;
        switch (edge.kind) {
            .true_branch => {
                if (br.kind != .if_branch and br.kind != .while_loop and br.kind != .do_while_loop and br.kind != .for_in_loop) continue;
                if (br.then_block != null and br.then_block.? == edge.to) return decision.then_reachable;
            },
            .false_branch => {
                if (br.kind != .if_branch and br.kind != .while_loop and br.kind != .do_while_loop and br.kind != .for_in_loop) continue;
                if (br.else_block != null and br.else_block.? == edge.to) return decision.else_reachable;
            },
            .case_branch => {
                if (br.kind != .match_case) continue;
                if (br.then_block != null and br.then_block.? == edge.to) return decision.then_reachable;
            },
            else => {},
        }
    }
    return true;
}

/// 将出口局部常量环境合并到目标块入口状态；返回状态是否变化。
fn mergeState(
    alloc: std.mem.Allocator,
    db: *analysis.Database,
    target: *TempBlock,
    exit_locals: *const std.StringHashMapUnmanaged(ConstValue),
) std.mem.Allocator.Error!bool {
    if (!target.reachable) {
        target.reachable = true;
        target.locals = try cloneLocals(alloc, exit_locals);
        return true;
    }
    var removals: std.ArrayListUnmanaged([]const u8) = .empty;
    defer removals.deinit(alloc);
    var changed = false;
    var it = target.locals.iterator();
    while (it.next()) |kv| {
        const key = kv.key_ptr.*;
        if (exit_locals.get(key)) |other| {
            if (pattern_mod.constValueEqual(db, kv.value_ptr.*, other)) continue;
            try removals.append(alloc, key);
        } else {
            try removals.append(alloc, key);
        }
    }
    for (removals.items) |key| {
        if (target.locals.remove(key)) changed = true;
    }
    return changed;
}

/// 在常量域上执行工作表式不动点传播并返回按块、分支与局部常量展开的结果。
pub fn analyze(
    alloc: std.mem.Allocator,
    db: *analysis.Database,
    file: FileId,
    item: common.ItemId,
    cfg: *const cfg_mod.Cfg,
    rd: *const FileResolveData,
    tc: *const ItemTypeckData,
    evaluator: ExprEvaluator,
) std.mem.Allocator.Error!*ConstDomainState {
    const analyzer: Analyzer = .{
        .alloc = alloc,
        .db = db,
        .file = file,
        .item = item,
        .cfg = cfg,
        .rd = rd,
        .tc = tc,
        .evaluator = evaluator,
    };
    const state = try alloc.create(ConstDomainState);
    if (cfg.blocks.len == 0) {
        const initial_decisions = try alloc.alloc(BranchDecision, cfg.branches.len);
        for (initial_decisions, 0..) |*d, i| d.* = .{ .branch = @intCast(i) };
        state.* = .{
            .file = file,
            .item = item,
            .blocks = &.{},
            .branch_decisions = initial_decisions,
            .iterations = 0,
            .stabilized = true,
        };
        return state;
    }

    var work_arena = std.heap.ArenaAllocator.init(db.gpa);
    defer work_arena.deinit();
    const work_alloc = work_arena.allocator();

    const states = try work_alloc.alloc(TempBlock, cfg.blocks.len);
    for (states) |*s| s.* = .{};
    const decisions = try work_alloc.alloc(BranchDecision, cfg.branches.len);
    for (decisions, 0..) |*d, i| d.* = .{ .branch = @intCast(i) };

    for (cfg.graphs) |graph| {
        const idx = graph.entry.index();
        if (idx < states.len) states[idx].reachable = true;
    }

    var iterations: u32 = 0;
    var stabilized = false;
    while (iterations < max_fixpoint_iterations) : (iterations += 1) {
        var changed = false;
        for (cfg.blocks) |*block| {
            const block_idx = block.id.index();
            if (!states[block_idx].reachable) continue;
            var exit_locals = try cloneLocals(work_alloc, &states[block_idx].locals);
            var block_branches: std.ArrayListUnmanaged(u32) = .empty;
            defer block_branches.deinit(work_alloc);
            for (cfg.branches, 0..) |*br, branch_idx| {
                if (br.block == null or br.block.? != block.id) continue;
                try block_branches.append(work_alloc, @intCast(branch_idx));
            }
            std.mem.sort(u32, block_branches.items, cfg, branchIndexLessThan);
            var next_branch: usize = 0;
            var prev_match_expr: ?*const common.HirExpr = null;
            var prev_match_taken = false;
            for (block.stmts) |stmt| {
                const stmt_range = stmt.range();
                while (next_branch < block_branches.items.len) {
                    const branch_index = block_branches.items[next_branch];
                    if (cfg.branches[branch_index].expr.range().start >= stmt_range.end) break;
                    try evaluateBranchWithChain(
                        work_alloc,
                        &analyzer,
                        branch_index,
                        &exit_locals,
                        decisions,
                        &prev_match_expr,
                        &prev_match_taken,
                    );
                    next_branch += 1;
                }
                try transferStmt(&analyzer, work_alloc, &exit_locals, stmt);
            }
            while (next_branch < block_branches.items.len) {
                const branch_index = block_branches.items[next_branch];
                try evaluateBranchWithChain(
                    work_alloc,
                    &analyzer,
                    branch_index,
                    &exit_locals,
                    decisions,
                    &prev_match_expr,
                    &prev_match_taken,
                );
                next_branch += 1;
            }
            if (block.terminator.diverging) {
                // 跳转控制转移即使终止当前路径，仍需沿显式跳转边传播循环退出或继续目标的可达性。
                for (block.successors) |edge| {
                    if (edge.kind != .jump) continue;
                    const target_idx = edge.to.index();
                    if (target_idx >= states.len) continue;
                    if (try mergeState(work_alloc, db, &states[target_idx], &exit_locals)) changed = true;
                }
                continue;
            }
            for (block.successors) |edge| {
                if (!edgeAllowed(&analyzer, block, edge, decisions)) continue;
                const target_idx = edge.to.index();
                if (target_idx >= states.len) continue;
                if (try mergeState(work_alloc, db, &states[target_idx], &exit_locals)) changed = true;
            }
        }
        if (!changed) {
            stabilized = true;
            break;
        }
    }
    if (!stabilized) {
        // 达到迭代上限：把全部局部量放宽为未知并执行一轮不裁剪的分支传播，保证单调终止。
        for (states) |*s| {
            s.reachable = false;
            s.locals = .empty;
        }
        for (decisions) |*d| d.* = .{ .branch = d.branch };
        for (cfg.graphs) |graph| {
            const idx = graph.entry.index();
            if (idx < states.len) states[idx].reachable = true;
        }
        for (cfg.blocks) |*block| {
            const block_idx = block.id.index();
            if (!states[block_idx].reachable) continue;
            if (block.terminator.diverging) {
                for (block.successors) |edge| {
                    if (edge.kind != .jump) continue;
                    const target_idx = edge.to.index();
                    if (target_idx < states.len) states[target_idx].reachable = true;
                }
                continue;
            }
            for (block.successors) |edge| {
                const target_idx = edge.to.index();
                if (target_idx < states.len) states[target_idx].reachable = true;
            }
        }
        iterations = max_fixpoint_iterations;
    }

    const blocks_out = try alloc.alloc(BlockState, cfg.blocks.len);
    for (cfg.blocks, 0..) |block, idx| {
        const temp = states[idx];
        var locals_list: std.ArrayListUnmanaged(LocalConst) = .empty;
        var it = temp.locals.iterator();
        while (it.next()) |kv| {
            try locals_list.append(alloc, .{ .name = kv.key_ptr.*, .value = kv.value_ptr.* });
        }
        std.mem.sort(LocalConst, locals_list.items, {}, localConstLessThan);
        blocks_out[idx] = .{
            .block = block.id,
            .graph = block.graph,
            .reachable = temp.reachable,
            .entry_value = null,
            .locals = try locals_list.toOwnedSlice(alloc),
        };
    }
    const decisions_out = try alloc.alloc(BranchDecision, cfg.branches.len);
    for (decisions, 0..) |d, i| decisions_out[i] = d;

    state.* = .{
        .file = file,
        .item = item,
        .blocks = blocks_out,
        .branch_decisions = decisions_out,
        .iterations = iterations,
        .stabilized = stabilized,
    };
    return state;
}

/// 计算给定字节位置生效的局部常量环境：以所在基本块入口状态为基础，依次应用块内前序语句转移。
///
/// 指针内存约定：返回切片由 `alloc` 分配；长度为 0 时无需释放，非空时调用方须在使用后释放。
pub fn localsAtOffset(
    alloc: std.mem.Allocator,
    db: *analysis.Database,
    file: FileId,
    item: common.ItemId,
    cfg: *const cfg_mod.Cfg,
    domain: *const ConstDomainState,
    rd: *const FileResolveData,
    tc: *const ItemTypeckData,
    evaluator: ExprEvaluator,
    offset: u32,
) std.mem.Allocator.Error![]const LocalConst {
    const block = findBlockAt(cfg, offset) orelse return alloc.alloc(LocalConst, 0);
    const analyzer: Analyzer = .{
        .alloc = alloc,
        .db = db,
        .file = file,
        .item = item,
        .cfg = cfg,
        .rd = rd,
        .tc = tc,
        .evaluator = evaluator,
    };
    var work_arena = std.heap.ArenaAllocator.init(db.gpa);
    defer work_arena.deinit();
    const work_alloc = work_arena.allocator();
    var locals: std.StringHashMapUnmanaged(ConstValue) = .empty;
    for (domain.localsOf(block.id)) |entry| {
        try locals.put(work_alloc, entry.name, entry.value);
    }
    for (block.stmts) |stmt| {
        if (stmt.range().end > offset) break;
        try transferStmt(&analyzer, work_alloc, &locals, stmt);
    }
    var list: std.ArrayListUnmanaged(LocalConst) = .empty;
    errdefer list.deinit(alloc);
    var it = locals.iterator();
    while (it.next()) |kv| {
        try list.append(alloc, .{ .name = kv.key_ptr.*, .value = kv.value_ptr.* });
    }
    std.mem.sort(LocalConst, list.items, {}, localConstLessThan);
    return list.toOwnedSlice(alloc);
}

/// 按局部常量名升序排序的辅助比较函数。
fn localConstLessThan(_: void, a: LocalConst, b: LocalConst) bool {
    return std.mem.lessThan(u8, a.name, b.name);
}

/// 固定点测试桥接上下文：把求值与跨函数回调接到本模块入口。
const TestDomainBridge = struct {
    alloc: std.mem.Allocator,
    db: *analysis.Database,
    file: common.FileId,
    item: common.ItemId,
};

/// 固定点测试表达式求值回调。
fn testDomainEvalCallback(
    raw: *anyopaque,
    expr: *const common.HirExpr,
    expected_prim: ?PrimKind,
    env: *const ConstEnv,
) std.mem.Allocator.Error!?ConstValue {
    const bridge: *TestDomainBridge = @ptrCast(@alignCast(raw));
    return evalExprConst(bridge.alloc, bridge.db, bridge.file, bridge.item, expr, expected_prim, env);
}

/// 在失败分配器下求值分支表达式，用于校验分支子会话与临时容器在分配失败时不泄漏。
fn evalIfAllocFailure(alloc: std.mem.Allocator) !void {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func f(x: Bool): Int64 {
        \\    if (x) { 1 } else { 2 }
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/if_alloc.cj", src, .{});
    const lowered = try db.lower(file);
    const item = common.ItemId.fromIndex(0);
    var if_expr: ?*const common.HirExpr = null;
    for (lowered.lowered_items[item.index()].exprs) |expr| {
        if (expr.* == .if_expr) if_expr = expr;
    }
    const expr = if_expr orelse return error.TestUnexpectedResult;
    const value = try evalExprConst(alloc, &db, file, item, expr, null, null);
    try std.testing.expectEqual(@as(?ConstValue, null), value);
}

test "const_domain 分支求值在任意分配失败点不泄漏" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, evalIfAllocFailure, .{});
}

test "evalIndexChain 对超出 usize 上限的常量下标返回 unknown 而不 panic" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func f(): UInt64 {
        \\    let arr = [1u64, 2u64]
        \\    arr[18446744073709551615u64]
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/huge_index.cj", src, .{});
    const lowered = try db.lower(file);
    const item = common.ItemId.fromIndex(0);
    const start: u32 = @intCast(std.mem.indexOf(u8, src, "arr[").?);
    var index_expr: ?*const common.HirExpr = null;
    for (lowered.lowered_items[item.index()].exprs) |expr| {
        if (expr.* == .index and expr.range().start == start) index_expr = expr;
    }
    const expr = index_expr orelse return error.TestUnexpectedResult;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    try std.testing.expectEqual(@as(?ConstValue, null), try evalExprConst(arena.allocator(), &db, file, item, expr, null, null));
}

test "const_domain.analyze 不动点传播常量条件与常量选择器分支" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func f(): Int64 {
        \\    let x = 1 + 2
        \\    if (true) {
        \\        return x
        \\    } else {
        \\        return 0
        \\    }
        \\}
        \\func m(): Int64 {
        \\    match (1) {
        \\        case 1 => 10
        \\        case _ => 20
        \\    }
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/domain.cj", src, .{});
    const lowered = try db.lower(file);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();

    const item_f = common.ItemId.fromIndex(0);
    const rd_f = try db.resolve(file);
    const tc_f = try db.typeCheckItem(.{ .file = file, .item = item_f });
    const cfg_f = try cfg_mod.build(alloc, &db, file, item_f, lowered.lowered_items[0], tc_f);
    var bridge_f = TestDomainBridge{ .alloc = alloc, .db = &db, .file = file, .item = item_f };
    const evaluator_f: ExprEvaluator = .{
        .ctx = &bridge_f,
        .evalExpr = testDomainEvalCallback,
    };
    const domain_f = try analyze(alloc, &db, file, item_f, cfg_f, rd_f, tc_f, evaluator_f);
    try std.testing.expect(domain_f.stabilized);
    try std.testing.expect(domain_f.iterations <= max_fixpoint_iterations);
    var found_if = false;
    for (cfg_f.branches, 0..) |branch, idx| {
        if (branch.kind != .if_branch) continue;
        found_if = true;
        const decision = domain_f.branchDecision(@intCast(idx)).?;
        try std.testing.expect(decision.known);
        try std.testing.expect(decision.bool_result.?);
        try std.testing.expect(decision.then_reachable);
        try std.testing.expect(!decision.else_reachable);
        if (branch.else_block) |else_id| {
            try std.testing.expect(!domain_f.isBlockReachable(else_id));
        }
    }
    try std.testing.expect(found_if);

    const item_m = common.ItemId.fromIndex(1);
    const rd_m = try db.resolve(file);
    const tc_m = try db.typeCheckItem(.{ .file = file, .item = item_m });
    const cfg_m = try cfg_mod.build(alloc, &db, file, item_m, lowered.lowered_items[1], tc_m);
    var bridge_m = TestDomainBridge{ .alloc = alloc, .db = &db, .file = file, .item = item_m };
    const evaluator_m: ExprEvaluator = .{
        .ctx = &bridge_m,
        .evalExpr = testDomainEvalCallback,
    };
    const domain_m = try analyze(alloc, &db, file, item_m, cfg_m, rd_m, tc_m, evaluator_m);
    var case_count: usize = 0;
    var second_unreachable = false;
    for (cfg_m.branches, 0..) |branch, idx| {
        if (branch.kind != .match_case) continue;
        case_count += 1;
        const decision = domain_m.branchDecision(@intCast(idx)).?;
        if (branch.case_index == 1) {
            try std.testing.expect(decision.known);
            try std.testing.expect(!decision.then_reachable);
            second_unreachable = true;
        }
        if (branch.then_block) |case_block| {
            if (branch.case_index == 1) try std.testing.expect(!domain_m.isBlockReachable(case_block));
        }
    }
    try std.testing.expectEqual(@as(usize, 2), case_count);
    try std.testing.expect(second_unreachable);
}

/// 在失败分配器下求值含未知元素的元组与数组字面量，用于校验提前返回不泄漏元素切片。
fn evalContainerAllocFailure(alloc: std.mem.Allocator) !void {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func f(): Unit {
        \\    let y = 1
        \\    let t = (1, y)
        \\    let a = [1, y]
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/container_alloc.cj", src, .{});
    const lowered = try db.lower(file);
    const item = common.ItemId.fromIndex(0);
    var eval_count: usize = 0;
    for (lowered.lowered_items[item.index()].exprs) |expr| {
        if (expr.* != .tuple_lit and expr.* != .array_lit) continue;
        eval_count += 1;
        const value = try evalExprConst(alloc, &db, file, item, expr, null, null);
        try std.testing.expectEqual(@as(?ConstValue, null), value);
    }
    try std.testing.expectEqual(@as(usize, 2), eval_count);
}

test "const_domain 元组与数组字面量求值失败不泄漏" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, evalContainerAllocFailure, .{});
}

test "const_domain.analyze 不传播包级可变全局赋值" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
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
    const file = try db.addWorkspaceFile("/flow/global_var.cj", src, .{});
    const lowered = try db.lower(file);
    var func_item: ?common.ItemId = null;
    for (lowered.lowered_items, 0..) |li, idx| {
        const top = analysis.resolve_package.unwrapMacroItem(li.item);
        if (top.* == .func) {
            func_item = common.ItemId.fromIndex(@intCast(idx));
            break;
        }
    }
    const item = func_item orelse return error.TestUnexpectedResult;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();
    const rd = try db.resolve(file);
    const tc = try db.typeCheckItem(.{ .file = file, .item = item });
    const cfg = try cfg_mod.build(alloc, &db, file, item, lowered.lowered_items[item.index()], tc);
    var bridge = TestDomainBridge{ .alloc = alloc, .db = &db, .file = file, .item = item };
    const evaluator: ExprEvaluator = .{ .ctx = &bridge, .evalExpr = testDomainEvalCallback };
    const domain = try analyze(alloc, &db, file, item, cfg, rd, tc, evaluator);
    var found_if = false;
    for (cfg.branches, 0..) |branch, idx| {
        if (branch.kind != .if_branch) continue;
        found_if = true;
        const decision = domain.branchDecision(@intCast(idx)).?;
        try std.testing.expect(!decision.known);
        try std.testing.expect(decision.then_reachable);
        try std.testing.expect(decision.else_reachable);
    }
    try std.testing.expect(found_if);
}

test "const_domain.analyze 对数组字面量迭代保持未知" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func f(): Unit {
        \\    for (i in []) {
        \\        return
        \\    }
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/for_empty_array.cj", src, .{});
    const lowered = try db.lower(file);
    const item = common.ItemId.fromIndex(0);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();
    const rd = try db.resolve(file);
    const tc = try db.typeCheckItem(.{ .file = file, .item = item });
    const cfg = try cfg_mod.build(alloc, &db, file, item, lowered.lowered_items[0], tc);
    var bridge = TestDomainBridge{ .alloc = alloc, .db = &db, .file = file, .item = item };
    const evaluator: ExprEvaluator = .{ .ctx = &bridge, .evalExpr = testDomainEvalCallback };
    const domain = try analyze(alloc, &db, file, item, cfg, rd, tc, evaluator);
    var found_loop = false;
    for (cfg.branches, 0..) |branch, idx| {
        if (branch.kind != .for_in_loop) continue;
        found_loop = true;
        const decision = domain.branchDecision(@intCast(idx)).?;
        try std.testing.expect(!decision.known);
        try std.testing.expect(decision.then_reachable);
        try std.testing.expect(decision.else_reachable);
    }
    try std.testing.expect(found_loop);
}

test "const_domain.analyze 传播嵌套元组与枚举模式绑定" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\enum Pair {
        \\    | Pair(Int64, Int64)
        \\    | Empty
        \\}
        \\func tuple_binding(): Int64 {
        \\    let (a, (b, c)) = (1 + 1, (2 + 1, 3))
        \\    if (a + b + c == 8) {
        \\        return 1
        \\    } else {
        \\        return 2
        \\    }
        \\}
        \\func enum_binding(): Int64 {
        \\    let Pair(x, y) = Pair(4 + 1, 6)
        \\    if (x == 5 && y == 6) {
        \\        return 1
        \\    } else {
        \\        return 2
        \\    }
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/pattern_binding.cj", src, .{});
    const lowered = try db.lower(file);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();
    for (lowered.lowered_items, 0..) |li, idx| {
        const top = analysis.resolve_package.unwrapMacroItem(li.item);
        if (top.* != .func) continue;
        const item = common.ItemId.fromIndex(@intCast(idx));
        const rd = try db.resolve(file);
        const tc = try db.typeCheckItem(.{ .file = file, .item = item });
        const cfg = try cfg_mod.build(alloc, &db, file, item, li, tc);
        var bridge = TestDomainBridge{ .alloc = alloc, .db = &db, .file = file, .item = item };
        const evaluator: ExprEvaluator = .{ .ctx = &bridge, .evalExpr = testDomainEvalCallback };
        const domain = try analyze(alloc, &db, file, item, cfg, rd, tc, evaluator);
        var found_if = false;
        for (cfg.branches, 0..) |branch, branch_idx| {
            if (branch.kind != .if_branch) continue;
            found_if = true;
            const decision = domain.branchDecision(@intCast(branch_idx)).?;
            try std.testing.expect(decision.known);
            try std.testing.expect(decision.bool_result.?);
            try std.testing.expect(decision.then_reachable);
            try std.testing.expect(!decision.else_reachable);
        }
        try std.testing.expect(found_if);
    }
}

test "const_domain.analyze 在副作用赋值后失效局部常量" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func f(): Bool {
        \\    var x = 1
        \\    let z = (x = 2)
        \\    if (x == 1) {
        \\        return true
        \\    } else {
        \\        return false
        \\    }
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/side_effect_invalidate.cj", src, .{});
    const lowered = try db.lower(file);
    const item = common.ItemId.fromIndex(0);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();
    const rd = try db.resolve(file);
    const tc = try db.typeCheckItem(.{ .file = file, .item = item });
    const cfg = try cfg_mod.build(alloc, &db, file, item, lowered.lowered_items[0], tc);
    var bridge = TestDomainBridge{ .alloc = alloc, .db = &db, .file = file, .item = item };
    const evaluator: ExprEvaluator = .{ .ctx = &bridge, .evalExpr = testDomainEvalCallback };
    const domain = try analyze(alloc, &db, file, item, cfg, rd, tc, evaluator);
    var found_if = false;
    for (cfg.branches, 0..) |branch, branch_idx| {
        if (branch.kind != .if_branch) continue;
        found_if = true;
        const decision = domain.branchDecision(@intCast(branch_idx)).?;
        try std.testing.expect(!decision.known);
        try std.testing.expect(decision.then_reachable);
        try std.testing.expect(decision.else_reachable);
    }
    try std.testing.expect(found_if);
}
