// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 分级重载决议（`scope_level` 分批、位置/命名/默认/变长参数与尾随闭包匹配、
//! 泛型部分实例化、最具体排序、无限定枚举构造器过滤与运算符重载）。

const std = @import("std");
const common = @import("common");
const ids = @import("../ids.zig");
const db_mod = @import("../db/Database.zig");
const file_state_mod = @import("../db/FileState.zig");
const pkg_state_mod = @import("../db/PackageState.zig");
const scope_mod = @import("../resolve/scope.zig");
const access_mod = @import("../resolve/access.zig");
const builtin_catalog_mod = @import("../builtin/Catalog.zig");
const type_interner_mod = @import("../interner/TypeInterner.zig");
const subtype_mod = @import("subtype.zig");
const solver_mod = @import("solver.zig");
const literal_mod = @import("literal.zig");
const checker_mod = @import("checker.zig");
const lambda_mod = @import("lambda.zig");

const AccessContext = ids.AccessContext;
const CallableHeaderSig = pkg_state_mod.CallableHeaderSig;
const CallableRef = ids.CallableRef;
const DefId = ids.DefId;
const EarlyCandidate = scope_mod.EarlyCandidate;
const InternedId = ids.InternedId;
const LocalSolver = solver_mod.LocalSolver;
const SolverTyId = solver_mod.SolverTyId;
const PlatformError = file_state_mod.PlatformError;
const SubstPack = solver_mod.SubstPack;
const SymbolRef = ids.SymbolRef;
const TypeId = ids.TypeId;
const TypeInterner = type_interner_mod.TypeInterner;
const TypeListId = ids.TypeListId;

/// 重载决议输入描述（统一覆盖包级函数、局部函数、方法、构造器、带参枚举构造器与运算符重载）。
/// 调用返回类型期望的三种形态。
pub const ExpectedRet = union(enum) {
    /// 没有返回类型期望。
    none,
    /// 参与推导并做返回类型子类型过滤。
    filter: TypeId,
    /// 仅参与推导，不执行返回类型子类型过滤。
    hint: TypeId,

    /// 返回期望类型标识；`.none` 返回 `null`。
    pub fn typeId(self: ExpectedRet) ?TypeId {
        return switch (self) {
            .none => null,
            .filter, .hint => |ty| ty,
        };
    }
};

pub const CallResolveRequest = struct {
    file: common.FileId,
    access_ctx: AccessContext,
    call_range: common.TextRange,
    candidates: []const EarlyCandidate,
    args: []const common.HirCallArg,
    trailing_lambda: ?*const common.HirExpr = null,
    explicit_type_args: []const TypeId = &.{},
    /// 返回类型期望：`none` 无期望，`filter` 参与泛型推导并执行返回类型子类型过滤，
    /// `hint` 仅参与泛型类型实参推导（管道右操作数调用的推导期望）。
    expected_ret: ExpectedRet = .none,
    /// 成员调用或扩展调用时的接收者类型。
    receiver_ty: ?TypeId = null,
    /// 可选预计算实参类型切片（用于二元运算符重载等已提前求值实参的场景，避免重复综合与重复诊断）。
    precomputed_arg_tys: ?[]const TypeId = null,
};

/// 重载决议结果（所有切片均借用自 `checker` 临时内存池，在当前声明项检查结束前有效，调用者不得释放）。
pub const CallResolveOutcome = union(enum) {
    resolved: struct {
        target: SymbolRef,
        type_args: TypeListId,
        ret_ty: TypeId,
        /// `arg_to_param[i]` 记录第 `i` 个调用参数匹配的目标形参下标（变长打包参数统一映射到最后一个 `Array<T>` 形参）。
        arg_to_param: []const u32,
        is_variadic_desugar: bool,
    },
    no_match: struct {
        inaccessible_candidates: []const DefId,
        /// 接收者、显式类型实参或任一实参已含错误类型（用于避免产生重复的级联噪音诊断）。
        has_err_arg: bool = false,
        /// 存在形参完全匹配、仅返回类型不满足外层期望类型的候选。
        matched_ignoring_expected_ret: bool = false,
        /// 显式类型实参个数与候选泛型形参个数不匹配。
        wrong_type_arg_count: bool = false,
        /// 泛型类型实参不满足候选的 `where` 约束上界。
        where_constraint_failed: bool = false,
    },
    /// 最高 `scope_level` 下存在多个同等具体候选（或存在多个合法枚举构造器）导致二义性。
    ambiguous: []const SymbolRef,
};

/// 单候选匹配失败时记录的诊断辅助原因。
const MatchFailureStats = struct {
    matched_ignoring_expected_ret: bool = false,
    wrong_type_arg_count: bool = false,
    where_constraint_failed: bool = false,
};

const MatchedCandidate = struct {
    cand: EarlyCandidate,
    sig: *const CallableHeaderSig,
    inst_param_tys: []const TypeId,
    /// 按实参顺序的声明形参模板：`sig.params` 的声明类型经接收者类型实参替换后的结果，
    /// 但**不**用本次调用求解出的函数类型实参替换（最具体比较要求按声明形参而非实例化形参比较）。
    param_tpls: []const TypeId,
    /// 每个函数类型形参在本次调用前是否已由接收者或期望返回类型确定（最具体比较时不为其建变量）。
    bound_targs: []const ?TypeId,
    type_args: TypeListId,
    ret_ty: TypeId,
    arg_to_param: []const u32,
    is_variadic_desugar: bool,
    /// 延迟解析的重载成员方法值实参（组合枚举得到的具体函数类型列表），供重检阶段复用。
    resolved_arg_tys: ?[]const TypeId = null,
};

/// 执行分级重载决议：
/// 1. 阶段一仅读取 `CallableHeaderSig` 执行可见性过滤与位置/命名/默认参数匹配；
/// 2. 按 `scope_level` 降序分批检查：高优先级作用域一旦命中合法候选即停止考察更外层；
/// 3. 对形参匹配通过且存在 `req.expected_ret` 期望的候选：`.filter` 与 `.hint` 都参与泛型类型实参求解
///    与返回类型推导，但只有 `.filter` 对推导出的返回类型执行子类型过滤；`.hint` 不做返回类型过滤
///    （仅作为管道右操作数调用的推导期望），`.none` 不参与期望相关推导与过滤；
/// 4. 普通调用无匹配时回退尝试仓颉变长参数 `Array<T>` 打包；
/// 5. 多合法候选按最具体排序规则选出唯一胜出者，若含枚举构造器或同等具体则报二义性。
/// 返回结果中的切片借用自 `checker.scratch` 临时内存池，调用者不得单独释放。
pub fn resolveCallOverload(
    checker: *checker_mod.ItemChecker,
    req: CallResolveRequest,
) PlatformError!CallResolveOutcome {
    const db = checker.db;
    const scratch = checker.scratch.allocator();

    // 1. 可见性过滤与同符号去重（同符号保留最高 scope_level）
    var visible: std.ArrayListUnmanaged(EarlyCandidate) = .empty;
    var inaccessible: std.ArrayListUnmanaged(DefId) = .empty;
    for (req.candidates) |c| {
        var dup_idx: ?usize = null;
        for (visible.items, 0..) |existing, ei| {
            if (SymbolRef.eql(existing.ref, c.ref) and
                existing.member_type_args == c.member_type_args and
                existing.member_type_params.len == c.member_type_params.len)
            {
                dup_idx = ei;
                break;
            }
        }
        if (dup_idx) |di| {
            if (c.scope_level > visible.items[di].scope_level) {
                visible.items[di] = c;
            }
            continue;
        }
        switch (c.ref) {
            .def => |d| {
                if (try access_mod.checkAccess(db, d, req.access_ctx)) {
                    try visible.append(scratch, c);
                } else {
                    try inaccessible.append(scratch, d);
                }
            },
            .local => try visible.append(scratch, c),
            else => {},
        }
    }

    if (visible.items.len == 0) {
        return .{ .no_match = .{ .inaccessible_candidates = try inaccessible.toOwnedSlice(scratch) } };
    }

    // 2. 按 scope_level 降序排列
    std.mem.sort(EarlyCandidate, visible.items, {}, struct {
        /// 按作用域优先级 `scope_level` 降序排列重载候选。
        fn cmp(_: void, a: EarlyCandidate, b: EarlyCandidate) bool {
            return a.scope_level > b.scope_level;
        }
    }.cmp);

    // 构造完整实参列表（未标注形参的 Lambda、空数组字面量与需上下文窄化的数组字面量延迟到形参匹配或重检阶段）
    const total_args = req.args.len + @as(usize, if (req.trailing_lambda != null) 1 else 0);
    const arg_tys = try scratch.alloc(TypeId, total_args);
    // 各实参的基类型（`inout` 包装前），供胜出后校验 `inout` 操作数使用。
    const arg_base_tys = try scratch.alloc(TypeId, total_args);
    // 初始综合时抑制诊断的上下文相关实参下标；调用无匹配时再以诊断启用状态重检。
    var deferred_args: std.ArrayListUnmanaged(usize) = .empty;
    // 重载成员方法值实参（如 `composition2(a.foo, a.foo)`）：记录各重载函数类型，匹配阶段枚举组合。
    const DeferredMember = struct { idx: usize, types: []const TypeId };
    var deferred_members: std.ArrayListUnmanaged(DeferredMember) = .empty;
    if (req.precomputed_arg_tys) |pre| {
        for (0..total_args) |i| {
            arg_tys[i] = if (i < pre.len) pre[i] else TypeInterner.err_ty;
            arg_base_tys[i] = arg_tys[i];
        }
    } else {
        for (req.args, 0..) |arg, i| {
            var member_types: std.ArrayListUnmanaged(TypeId) = .empty;
            defer member_types.deinit(db.gpa);
            if (try checker.collectMemberOverloadValueTypes(arg.value, &member_types)) {
                try deferred_members.append(scratch, .{ .idx = i, .types = try scratch.dupe(TypeId, member_types.items) });
                arg_tys[i] = TypeInterner.quest_ty;
                arg_base_tys[i] = TypeInterner.quest_ty;
                continue;
            }
            const base_ty = if (arg.value.* == .array_lit and arg.value.array_lit.elements.len == 0) blk_empty: {
                if (db.types.known.array_struct) |arr_def| {
                    const qargs = try db.types.internList(&.{TypeInterner.quest_ty});
                    break :blk_empty try db.types.intern(.{ .nominal = .{ .def = arr_def, .args = qargs } });
                }
                break :blk_empty TypeInterner.quest_ty;
            } else if ((arg.value.* == .lambda and lambdaHasUnannotatedParam(arg.value.lambda)) or
                (arg.value.* == .path and checker.isOverloadGroupPath(&arg.value.path)))
                TypeInterner.quest_ty
            else if (isContextualArgExpr(checker, arg.value)) blk: {
                // Lambda、数组/元组字面量、if/match 分支表达式与需要外层类型的泛型构造调用
                // 仅在候选匹配期间使用无上下文类型，真实诊断由按形参重检或调用失败后的重综合给出。
                try deferred_args.append(scratch, i);
                break :blk try probeSuppressedType(checker, arg.value);
            } else try checker.synthExpr(arg.value, .expr_arg);
            arg_base_tys[i] = base_ty;
            arg_tys[i] = if (arg.is_inout) try inoutArgType(db, base_ty) else base_ty;
        }
        if (req.trailing_lambda) |tl| {
            arg_tys[req.args.len] = if (tl.* == .lambda and lambdaHasUnannotatedParam(tl.lambda))
                TypeInterner.quest_ty
            else if (isContextualArgExpr(checker, tl)) blk: {
                try deferred_args.append(scratch, req.args.len);
                break :blk try probeSuppressedType(checker, tl);
            } else try checker.synthExpr(tl, .expr_arg);
            arg_base_tys[req.args.len] = arg_tys[req.args.len];
        }
    }

    var has_err_arg = false;
    if (req.receiver_ty) |rty| {
        if (db.types.hasErr(rty)) has_err_arg = true;
    }
    for (req.explicit_type_args) |eta| {
        if (db.types.hasErr(eta)) has_err_arg = true;
    }
    for (arg_tys) |aty| {
        if (db.types.hasErr(aty)) has_err_arg = true;
    }

    var fail_stats: MatchFailureStats = .{};

    // 3. 普通调用匹配 -> 无匹配时回退变长参数打包匹配
    for ([_]bool{ false, true }) |variadic_mode| {
        var legals: std.ArrayListUnmanaged(MatchedCandidate) = .empty;
        var matched_level: ?i32 = null;

        for (visible.items) |raw_cand| {
            if (matched_level) |lvl| {
                if (raw_cand.scope_level < lvl) break;
            }
            var cand = raw_cand;
            // 无接收者的枚举构造器：从期望返回类型或接收者类型补全枚举声明的类型形参映射，
            // 使 `Some(Array())` 的 `T` 能替换进 `Some` 的 payload 形参。
            if (cand.member_type_params.len == 0) {
                if (cand.ref == .def) {
                    if (db.getDef(cand.ref.def) catch null) |de| {
                        if (de.kind == .enum_variant and de.owner != null) {
                            if (db.nominalHeaderOf(de.owner.?) catch null) |nh| {
                                var args: TypeListId = .empty;
                                if (req.expected_ret.typeId()) |er| {
                                    const raw = er;
                                    if (db.types.get(raw) == .nominal and DefId.eql(db.types.get(raw).nominal.def, de.owner.?)) {
                                        args = db.types.get(raw).nominal.args;
                                    } else if (db.types.unwrapOptionOnce(raw)) |un| {
                                        if (db.types.get(un) == .nominal and DefId.eql(db.types.get(un).nominal.def, de.owner.?)) {
                                            args = db.types.get(un).nominal.args;
                                        }
                                    }
                                }
                                if (args != TypeListId.empty) {
                                    cand.member_type_params = nh.type_params;
                                    cand.member_type_args = args;
                                }
                            }
                        }
                    }
                }
            }
            const cref: CallableRef = switch (cand.ref) {
                .def => |d| .{ .def = d },
                .local => |l| .{ .local = l },
                else => continue,
            };
            const sig = db.callableHeaderSig(cref) catch continue;
            if (deferred_members.items.len == 0) {
                if (try matchSingleCandidate(checker, scratch, req, cand, sig, arg_tys, variadic_mode, &fail_stats)) |m| {
                    try legals.append(scratch, m);
                    if (matched_level == null) matched_level = cand.scope_level;
                }
            } else {
                var total_combos: usize = 1;
                var overflow = false;
                for (deferred_members.items) |dm| {
                    const mul = std.math.mul(usize, total_combos, dm.types.len) catch {
                        overflow = true;
                        break;
                    };
                    total_combos = mul;
                }
                if (overflow) continue;
                var combo_idx: usize = 0;
                while (combo_idx < total_combos) : (combo_idx += 1) {
                    var combo_tys = try scratch.dupe(TypeId, arg_tys);
                    var rem = combo_idx;
                    for (deferred_members.items) |dm| {
                        const pick = rem % dm.types.len;
                        rem /= dm.types.len;
                        combo_tys[dm.idx] = dm.types[pick];
                    }
                    if (try matchSingleCandidate(checker, scratch, req, cand, sig, combo_tys, variadic_mode, &fail_stats)) |m0| {
                        var m = m0;
                        var combo_ok = true;
                        for (deferred_members.items) |dm| {
                            if (dm.idx >= m.inst_param_tys.len) continue;
                            if (!try subtype_mod.isSubtype(db, req.file, combo_tys[dm.idx], m.inst_param_tys[dm.idx], .{})) {
                                combo_ok = false;
                                break;
                            }
                        }
                        if (!combo_ok) continue;
                        m.resolved_arg_tys = combo_tys;
                        try legals.append(scratch, m);
                        if (matched_level == null) matched_level = cand.scope_level;
                    }
                }
            }
        }

        if (legals.items.len == 0) continue;
        if (legals.items.len == 1) {
            const best = legals.items[0];
            const final_ret = try finalizeCandidateReturn(checker, best);
            try recheckCallArguments(checker, req, best, best.resolved_arg_tys orelse arg_tys, arg_base_tys);
            return .{ .resolved = .{
                .target = best.cand.ref,
                .type_args = best.type_args,
                .ret_ty = final_ret,
                .arg_to_param = best.arg_to_param,
                .is_variadic_desugar = best.is_variadic_desugar,
            } };
        }

        // 含枚举构造器不走最具体排序，直接报二义性
        for (legals.items) |m| {
            if (m.sig.is_enum_ctor) {
                const refs = try scratch.alloc(SymbolRef, legals.items.len);
                for (legals.items, 0..) |item, i| refs[i] = item.cand.ref;
                try resynthDeferredArgs(checker, req, deferred_args.items);
                return .{ .ambiguous = refs };
            }
        }

        // 最具体候选淘汰排序（尾随闭包候选已在匹配期按函数类型形参筛选）
        const best_opt = try selectMostSpecific(checker, req, legals.items);
        if (best_opt) |best| {
            const final_ret = try finalizeCandidateReturn(checker, best);
            try recheckCallArguments(checker, req, best, best.resolved_arg_tys orelse arg_tys, arg_base_tys);
            return .{ .resolved = .{
                .target = best.cand.ref,
                .type_args = best.type_args,
                .ret_ty = final_ret,
                .arg_to_param = best.arg_to_param,
                .is_variadic_desugar = best.is_variadic_desugar,
            } };
        }

        const refs = try scratch.alloc(SymbolRef, legals.items.len);
        for (legals.items, 0..) |item, i| refs[i] = item.cand.ref;
        try resynthDeferredArgs(checker, req, deferred_args.items);
        return .{ .ambiguous = refs };
    }

    // 已存在可访问候选时，不能再用其他 private 候选把整个调用归因为不可访问；
    // `inaccessible_candidates` 只在可见候选集为空（上方提前返回）时使用。
    try resynthDeferredArgs(checker, req, deferred_args.items);
    return .{ .no_match = .{
        .inaccessible_candidates = &.{},
        .has_err_arg = has_err_arg,
        .matched_ignoring_expected_ret = fail_stats.matched_ignoring_expected_ret,
        .wrong_type_arg_count = fail_stats.wrong_type_arg_count,
        .where_constraint_failed = fail_stats.where_constraint_failed,
    } };
}

/// 在诊断抑制状态下按期望类型重检实参表达式，返回重检得到的具体类型（供候选试探使用，不产生诊断）。
fn probeArgType(checker: *checker_mod.ItemChecker, expr: *const common.HirExpr, expected: TypeId) PlatformError!TypeId {
    const prev = checker.suppressing_diags;
    checker.suppressing_diags = true;
    defer checker.suppressing_diags = prev;
    return checker.checkExpr(expr, expected);
}

/// 在诊断抑制状态下综合实参表达式类型：上下文相关实参（数组字面量）的初始类型仅用于候选匹配，
/// 其真实诊断由按形参类型重检或调用失败后的重综合给出。
fn probeSuppressedType(checker: *checker_mod.ItemChecker, expr: *const common.HirExpr) PlatformError!TypeId {
    const prev = checker.suppressing_diags;
    checker.suppressing_diags = true;
    defer checker.suppressing_diags = prev;
    return checker.synthExpr(expr, .expr_arg);
}

/// 调用决议失败时以诊断启用状态重综合初始被抑制的上下文相关实参，避免丢失实参自身的诊断。
fn resynthDeferredArgs(checker: *checker_mod.ItemChecker, req: CallResolveRequest, deferred: []const usize) PlatformError!void {
    for (deferred) |i| {
        const expr: ?*const common.HirExpr = if (i < req.args.len) req.args[i].value else req.trailing_lambda;
        const e = expr orelse continue;
        _ = try checker.synthExpr(e, .expr_arg);
    }
}

/// 判定元组字面量按原综合类型与探测目标是否真正兼容，避免探测直接回填目标类型掩盖元素不匹配。
fn tupleLitProbeCompatible(
    checker: *checker_mod.ItemChecker,
    req: CallResolveRequest,
    tl: common.TupleLit,
    orig_ty: TypeId,
    probed_ty: TypeId,
) PlatformError!bool {
    const db = checker.db;
    const probed_data = db.types.get(probed_ty);
    if (probed_data != .tuple) return false;
    const p_elems = db.types.getList(probed_data.tuple);
    if (p_elems.len != tl.elements.len) return false;
    const orig_elems: []const TypeId = if (db.types.get(orig_ty) == .tuple)
        db.types.getList(db.types.get(orig_ty).tuple)
    else
        &.{};
    for (tl.elements, p_elems, 0..) |*el, p_ty, i| {
        const orig_elem = if (i < orig_elems.len) orig_elems[i] else TypeInterner.quest_ty;
        if (orig_elem == TypeInterner.quest_ty or orig_elem == TypeInterner.err_ty) continue;
        if (try subtype_mod.isSubtype(db, req.file, orig_elem, p_ty, .{})) continue;
        if (try arrayLitElemNarrowable(checker, req, el, p_ty)) continue;
        return false;
    }
    return true;
}

/// 按候选的形参类型重检上下文相关实参（无标注形参的 Lambda、空数组字面量与综合失败的实参），
/// 返回可能被改进的实参类型切片（无改进时直接返回入参；分配于 `scratch`，调用者不得释放）。
fn refineContextualArgTys(
    checker: *checker_mod.ItemChecker,
    scratch: std.mem.Allocator,
    req: CallResolveRequest,
    arg_tys: []const TypeId,
    probe_params: []const TypeId,
) PlatformError![]const TypeId {
    const db = checker.db;
    var refined: ?[]TypeId = null;
    for (0..arg_tys.len) |i| {
        const param_ty = probe_params[i];
        if (param_ty == TypeInterner.quest_ty or param_ty == TypeInterner.err_ty) continue;
        const expr: ?*const common.HirExpr = if (i < req.args.len) req.args[i].value else req.trailing_lambda;
        const needs_probe = arg_tys[i] == TypeInterner.quest_ty or arg_tys[i] == TypeInterner.err_ty or
            (expr != null and (isContextualArgExpr(checker, expr.?) or
                (expr.?.* == .call and isUnresolvedGenericNominal(checker.db, arg_tys[i]))));
        const tuple_probe = blk: {
            const e = expr orelse break :blk false;
            if (e.* != .tuple_lit) break :blk false;
            const pu = checker.db.types.unboxOption(param_ty);
            if (checker.db.types.get(pu) != .nominal) break :blk false;
            const pn = checker.db.types.get(pu).nominal;
            const pa = checker.db.types.getList(pn.args);
            if (pa.len != 1 or checker.db.types.get(pa[0]) != .tuple) break :blk false;
            break :blk checker.db.types.getList(checker.db.types.get(pa[0]).tuple).len == e.tuple_lit.elements.len;
        };
        if (!needs_probe and !tuple_probe) continue;
        const e = expr orelse continue;
        // 已预计算的实参（二元运算符右侧等）仍对上下文相关表达式按形参重探，
        // 否则 `Option<Decl> == Some(x)` 的右侧枚举构造器调用无法按运算符形参补全类型实参。
        if (req.precomputed_arg_tys != null and !isContextualArgExpr(checker, e)) continue;
        const probed = try probeArgType(checker, e, param_ty);
        if (probed == TypeInterner.err_ty or probed == TypeInterner.quest_ty) continue;
        const merged = try mergeTupleArgProbe(db, arg_tys[i], probed);
        // 探测结果含占位符而探测前类型不含时保留探测前类型：按只部分解出的形参模板（如 `Iterable<quest>`）
        // 重检会把原本完整的 `Array<Int64>` / `(Int64) -> Array<Int64>` 退化为 `Array<quest>`，
        // 使类型实参无法从完整类型反推。
        if (isPlaceholderTy(db, merged) and (arg_tys[i] == TypeInterner.quest_ty or isPlaceholderTy(db, arg_tys[i]))) {
            continue;
        }
        if (isPlaceholderTy(db, merged) and !isPlaceholderTy(db, arg_tys[i])) {
            continue;
        }
        // 数组字面量按探测前类型复核：`[this]`（Rune）也会“匹配” `Array<UInt8>`，须以元素窄化能力确认。
        if (e.* == .tuple_lit and !try tupleLitProbeCompatible(checker, req, e.tuple_lit, arg_tys[i], merged)) continue;
        if (e.* == .array_lit) {
            const arr_def = db.types.known.array_struct orelse continue;
            const merged_data = db.types.get(merged);
            if (merged_data != .nominal or !DefId.eql(merged_data.nominal.def, arr_def)) continue;
            const merged_args = db.types.getList(merged_data.nominal.args);
            if (merged_args.len != 1) continue;
            if (!try arrayLitMatchesElem(checker, req, e.array_lit, arg_tys[i], merged_args[0])) continue;
        }
        if (refined == null) refined = try scratch.dupe(TypeId, arg_tys);
        refined.?[i] = merged;
    }
    return refined orelse arg_tys;
}

/// 合并元组实参的重检结果与重检前类型：逐元素优先采用重检结果，但重检元素为未解占位符而原元素已确定时保留原元素。
/// 泛型求解前按只部分解出的形参模板（元素为 `quest`）重检元组字面量会把已综合出的具体元素类型替换成占位符，
/// 使类型实参无法由元组元素反推，因此按元素保留信息更完整的一侧。
/// 返回的类型由 `Database` 类型池驻留，调用者不得释放。
fn mergeTupleArgProbe(db: *db_mod.Database, prev: TypeId, probed: TypeId) PlatformError!TypeId {
    const prev_data = db.types.get(prev);
    const probed_data = db.types.get(probed);
    if (prev_data != .tuple or probed_data != .tuple) return probed;
    const prev_elems = db.types.getList(prev_data.tuple);
    const probed_elems = db.types.getList(probed_data.tuple);
    if (prev_elems.len != probed_elems.len) return probed;
    const merged = try db.gpa.alloc(TypeId, prev_elems.len);
    defer db.gpa.free(merged);
    var changed = false;
    for (prev_elems, probed_elems, 0..) |prev_elem, probed_elem, i| {
        merged[i] = if (isPlaceholderTy(db, probed_elem) and !isPlaceholderTy(db, prev_elem))
            prev_elem
        else
            try mergeTupleArgProbe(db, prev_elem, probed_elem);
        if (merged[i] != probed_elem) changed = true;
    }
    if (!changed) return probed;
    return db.types.intern(.{ .tuple = try db.types.internList(merged) });
}

/// 判定类型是否含未解占位符 `quest` 或错误类型 `err`（递归检查复合类型内部）。
fn isPlaceholderTy(db: *db_mod.Database, ty: TypeId) bool {
    return db.types.hasQuest(ty) or db.types.hasErr(ty);
}

/// 计算 `inout` 实参在调用处的类型：引用传值表达式的类型为 `CPointer<T>`（`VArray<T, $N>` 按 `CPointer<T>` 传递）。
/// 返回值由 `Database` 类型池驻留，调用者不得释放。
pub fn inoutArgType(db: *db_mod.Database, base_ty: TypeId) PlatformError!TypeId {
    if (base_ty == TypeInterner.err_ty or base_ty == TypeInterner.quest_ty) return base_ty;
    if (db.types.get(base_ty) == .varray) {
        return base_ty;
    }
    return db.types.intern(.{ .cpointer = base_ty });
}

/// 在接收者类型实参映射中查找类型形参 `tp` 已确定的实参；未映射时返回 `null`。
fn receiverBoundArg(tps: []const ids.TypeParamRef, targs: []const TypeId, tp: ids.TypeParamRef) ?TypeId {
    for (tps, 0..) |rtp, i| {
        if (!ids.TypeParamRef.eql(rtp, tp)) continue;
        return if (i < targs.len) targs[i] else null;
    }
    return null;
}

/// 判定调用目标是否为 C FFI 变长声明（`foreign func` 或以 `@C` 标注的声明）。
fn isCVariadicCallee(db: *db_mod.Database, ref: SymbolRef) bool {
    const d = switch (ref) {
        .def => |def_id| def_id,
        else => return false,
    };
    const de = db.getDef(d) catch return false;
    return de.flags.is_foreign or de.flags.is_c;
}

/// 判定 Lambda 表达式是否存在省略类型标注的形参。
fn lambdaHasUnannotatedParam(lam: common.LambdaExpr) bool {
    const package_mod = @import("../resolve/package.zig");
    for (lam.params) |param| {
        if (package_mod.unwrapHirParam(param)) |hp| {
            if (hp.ty == null) return true;
        }
    }
    return false;
}

/// 判定形参类型是否可以直接接受尾随闭包：函数类型，或上界含函数类型的泛型形参。
fn isFunctionalParamType(db: *db_mod.Database, ty: TypeId) PlatformError!bool {
    switch (db.types.get(ty)) {
        .func => return true,
        .type_param => |tp| {
            const bounds = try subtype_mod.getTypeParamUpperBounds(db, db.gpa, tp);
            defer db.gpa.free(bounds);
            for (bounds) |bound| {
                if (db.types.get(bound) == .func) return true;
            }
            return false;
        },
        else => return false,
    }
}

/// 按候选形参类型完成上下文相关实参的改进与逐位匹配；任一实参不匹配时返回 `false`。
fn matchInstantiatedArgs(
    checker: *checker_mod.ItemChecker,
    scratch: std.mem.Allocator,
    req: CallResolveRequest,
    arg_tys: []const TypeId,
    inst_param_tys: []const TypeId,
) PlatformError!bool {
    const eff_arg_tys = try refineContextualArgTys(checker, scratch, req, arg_tys, inst_param_tys);
    for (0..arg_tys.len) |i| {
        if (!try argMatchesParam(checker, req, i, eff_arg_tys[i], inst_param_tys[i])) return false;
    }
    return true;
}

/// 实参到形参的下标映射结果。
const ArgMapping = struct {
    /// 每个实参位置对应的形参下标；C 变长越界实参为 `params.len`。
    arg_to_param: []const u32,
    /// 位置形参个数（不含命名形参）。
    positional_count: usize,
    /// 仓颉变长打包实参的元素类型；非变长模式为 `null`。
    variadic_elem_ty: ?TypeId,
};

/// 校验位置/命名实参与变长参数，构建实参到形参的下标映射；不匹配时返回 `null`。
fn buildArgToParam(
    checker: *checker_mod.ItemChecker,
    scratch: std.mem.Allocator,
    req: CallResolveRequest,
    sig: *const CallableHeaderSig,
    variadic_mode: bool,
    callee_ref: SymbolRef,
) PlatformError!?ArgMapping {
    const db = checker.db;
    const params = sig.params;
    const total_args = req.args.len + @as(usize, if (req.trailing_lambda != null) 1 else 0);
    const arg_to_param = try scratch.alloc(u32, total_args);
    const param_filled = try scratch.alloc(bool, params.len);
    const param_assigned = try scratch.alloc(bool, params.len);
    for (params, 0..) |p, i| {
        param_filled[i] = p.has_default;
        param_assigned[i] = false;
    }

    var positional_count: usize = 0;
    for (params) |p| {
        if (!p.is_named) positional_count += 1;
    }

    // 变长参数模式要求最后一个位置形参为 Array<T>
    var variadic_elem_ty: ?TypeId = null;
    if (variadic_mode) {
        if (sig.is_enum_ctor or positional_count == 0) return null;
        const last_pos_ty = params[positional_count - 1].ty;
        if (db.types.known.array_struct) |arr_def| {
            if (db.types.get(last_pos_ty) == .nominal and DefId.eql(db.types.get(last_pos_ty).nominal.def, arr_def)) {
                const a_args = db.types.getList(db.types.get(last_pos_ty).nominal.args);
                if (a_args.len == 1) variadic_elem_ty = a_args[0];
            }
        }
        if (variadic_elem_ty == null) return null;
    }

    // C FFI 变长参数：固定形参之后的位置实参按 `CType` 接受任意表达式（对应参考编译器
    // `GetParamTysInArgsOrder` 对 `fd.TestAttr(Attribute::C)` 的 `GetCTypeTy` 处理），
    // 不参与仓颉变长参数的 `Array<T>` 打包。
    const c_variadic = sig.is_variadic and isCVariadicCallee(db, callee_ref);
    var seen_named = false;
    var pos_cursor: usize = 0;
    for (req.args, 0..) |arg, i| {
        if (arg.name) |an| {
            seen_named = true;
            const an_id = try db.strings.intern(an.text);
            var matched_idx: ?usize = null;
            for (params, 0..) |p, p_idx| {
                if (p.is_named and p.name == an_id) {
                    matched_idx = p_idx;
                    break;
                }
            }
            const p_idx = matched_idx orelse return null;
            if (param_assigned[p_idx]) return null;
            arg_to_param[i] = @intCast(p_idx);
            param_filled[p_idx] = true;
            param_assigned[p_idx] = true;
        } else {
            if (seen_named) return null;
            if (variadic_mode and pos_cursor >= positional_count - 1) {
                arg_to_param[i] = @intCast(positional_count - 1);
                param_filled[positional_count - 1] = true;
            } else if (c_variadic and pos_cursor >= positional_count) {
                // 越界哨兵 `params.len` 表示 C 变长实参，后续按无约束类型匹配。
                arg_to_param[i] = @intCast(params.len);
            } else {
                if (pos_cursor >= positional_count) return null;
                if (param_assigned[pos_cursor]) return null;
                arg_to_param[i] = @intCast(pos_cursor);
                param_filled[pos_cursor] = true;
                param_assigned[pos_cursor] = true;
                pos_cursor += 1;
            }
        }
    }

    if (req.trailing_lambda != null) {
        if (params.len == 0) return null;
        const last_idx = params.len - 1;
        // 尾随闭包只允许绑定到函数类型形参：泛型形参按上界判断，非函数类型候选在匹配期淘汰。
        if (!try isFunctionalParamType(db, params[last_idx].ty)) return null;
        if (param_assigned[last_idx]) return null;
        arg_to_param[req.args.len] = @intCast(last_idx);
        param_filled[last_idx] = true;
        param_assigned[last_idx] = true;
    }

    // 变长模式下最后一个位置形参允许 0 个变长实参
    if (variadic_mode and positional_count > 0) {
        param_filled[positional_count - 1] = true;
    }

    for (param_filled) |ok| {
        if (!ok) return null;
    }
    return .{
        .arg_to_param = arg_to_param,
        .positional_count = positional_count,
        .variadic_elem_ty = variadic_elem_ty,
    };
}

/// 匹配单个可调用候选（支持位置/命名/默认参数、尾随闭包、变长参数与泛型实参约束求解）。
fn matchSingleCandidate(
    checker: *checker_mod.ItemChecker,
    scratch: std.mem.Allocator,
    req: CallResolveRequest,
    cand_in: EarlyCandidate,
    sig: *const CallableHeaderSig,
    arg_tys: []const TypeId,
    variadic_mode: bool,
    fail_stats: *MatchFailureStats,
) PlatformError!?MatchedCandidate {
    const db = checker.db;
    var cand = cand_in;
    const params = sig.params;
    const total_args = arg_tys.len;
    // 显式类型实参个数检查
    if (req.explicit_type_args.len > 0 and req.explicit_type_args.len != sig.type_params.len) {
        fail_stats.wrong_type_arg_count = true;
        return null;
    }

    // 校验并映射位置实参与命名实参到形参下标（禁止重复传入同一命名参数）
    const mapping = (try buildArgToParam(checker, scratch, req, sig, variadic_mode, cand.ref)) orelse return null;
    const arg_to_param = mapping.arg_to_param;
    const positional_count = mapping.positional_count;
    const variadic_elem_ty = mapping.variadic_elem_ty;

    // 提取成员所属容器在接收者类型下的具体化类型实参（方法/构造器调用）；未记录容器映射时回退至接收者自身名义类型
    var receiver_tps: []const ids.TypeParamRef = cand.member_type_params;
    var receiver_targs: []const TypeId = if (cand.member_type_args != TypeListId.empty)
        db.types.getList(cand.member_type_args)
    else
        &.{};
    if (receiver_tps.len == 0) {
        if (req.receiver_ty) |rty| {
            if (db.types.get(rty) == .nominal) {
                const rn = db.types.get(rty).nominal;
                if (db.nominalHeaderOf(rn.def)) |nh| {
                    receiver_tps = nh.type_params;
                    receiver_targs = db.types.getList(rn.args);
                } else |_| {}
            }
        }
    }
    // 回填接收者名义类型映射到候选，使省略返回类型时同样能按接收者实参替换宿主泛型参数。
    if (cand.member_type_params.len == 0 and receiver_tps.len > 0 and receiver_targs.len == receiver_tps.len) {
        cand.member_type_params = receiver_tps;
        cand.member_type_args = try db.types.internList(receiver_targs);
    }

    // 构建形参具体化映射（无泛型直查，有泛型调用 LocalSolver 求解）
    const inst_param_tys = try scratch.alloc(TypeId, total_args);
    var resolved_type_args: TypeListId = .empty;
    var ret_ty: TypeId = sig.explicit_ret orelse TypeInterner.quest_ty;

    // 接收者类型已确定的类型形参不再参与本次求解（构造器的类型形参即被构造类型的形参）；
    // 接收者映射中的 `quest`/`err` 表示该位置尚未确定，必须继续交给求解器处理。
    const bound_targs = try scratch.alloc(?TypeId, sig.type_params.len);
    var free_count: usize = 0;
    for (sig.type_params, 0..) |tp, i| {
        bound_targs[i] = receiverBoundArg(receiver_tps, receiver_targs, tp);
        if (bound_targs[i] == null) free_count += 1;
    }

    // 接收者容器自身与声明类型形参无关且未由接收者实参确定的泛型形参（如 `LazySeq.of(iterable)` 的 `LazySeq<T>`）
    // 须与声明类型形参一并参与求解，否则 `LazySeq.of(value.shrink())` 无法推导出 `LazySeq<T>`。
    var free_container_tps: std.ArrayListUnmanaged(ids.TypeParamRef) = .empty;
    for (receiver_tps) |rtp| {
        if (receiverBoundArg(receiver_tps, receiver_targs, rtp) != null) continue;
        var declared = false;
        for (sig.type_params) |stp| {
            if (ids.TypeParamRef.eql(stp, rtp)) {
                declared = true;
                break;
            }
        }
        if (declared) continue;
        try free_container_tps.append(scratch, rtp);
    }

    // 声明返回类型为函数类型且存在外层期望返回类型时，先用期望函数类型的形参结构预绑定类型形参：
    // `xs |> map { x => ... }` 中 `map` 的返回类型 `(Iterable<T>) -> Iterator<R>` 与 `(Array<Int64>) -> _` 的
    // 管道左操作数反推出 `T = Int64`，再由 Lambda 体解出 `R`。期望类型中的 `quest` 位置只匹配不绑定。
    var prebound_from_expected = false;
    if (req.expected_ret.typeId()) |exp_ret| {
        var ret_template: TypeId = sig.explicit_ret orelse TypeInterner.quest_ty;
        if (ret_template != TypeInterner.quest_ty and ret_template != TypeInterner.err_ty) {
            ret_template = try subtype_mod.substituteNominalParams(db, ret_template, receiver_tps, receiver_targs);
            if (db.types.get(ret_template) == .func) {
                const pre = try scratch.alloc(?TypeId, sig.type_params.len);
                for (bound_targs, 0..) |bt, i| pre[i] = bt;
                if (try subtype_mod.prebindParamsFromExpected(db, req.file, ret_template, exp_ret, sig.type_params, pre)) {
                    for (pre, 0..) |p, i| {
                        if (p == null or bound_targs[i] != null) continue;
                        if (p.? == TypeInterner.quest_ty or p.? == TypeInterner.err_ty) continue;
                        bound_targs[i] = p.?;
                        free_count -= 1;
                        prebound_from_expected = true;
                    }
                }
            }
        }
    }

    // 预绑定的类型形参就地替换进形参模板与返回模板，使求解器只需处理剩余类型形参；未绑定的保留为自身。
    const tpl_args = try scratch.alloc(TypeId, sig.type_params.len);
    for (sig.type_params, 0..) |tp, i| {
        tpl_args[i] = bound_targs[i] orelse try db.types.intern(.{ .type_param = tp });
    }
    const param_tpls = try scratch.alloc(TypeId, params.len);
    for (params, 0..) |p, i| {
        param_tpls[i] = if (prebound_from_expected)
            try subtype_mod.substituteNominalParams(db, p.ty, sig.type_params, tpl_args)
        else
            p.ty;
    }
    if (prebound_from_expected and sig.explicit_ret != null) {
        ret_ty = try subtype_mod.substituteNominalParams(db, ret_ty, sig.type_params, tpl_args);
    }

    // 按实参顺序提取声明形参模板（仅做接收者类型实参替换），供最具体候选比较使用：
    // 比较必须基于声明形参而非本次调用实例化后的形参，否则 `Hash<T>(Option<T>)` 与 `Hash(Node)`
    // 对同一实参会被误判为同等具体。
    const arg_param_tpls = try scratch.alloc(TypeId, total_args);
    for (0..total_args) |i| {
        const p_idx = arg_to_param[i];
        const raw_tpl = if (@as(usize, p_idx) >= params.len)
            TypeInterner.quest_ty
        else if (variadic_mode and p_idx == positional_count - 1)
            variadic_elem_ty.?
        else
            param_tpls[p_idx];
        arg_param_tpls[i] = try subtype_mod.substituteNominalParams(db, raw_tpl, receiver_tps, receiver_targs);
    }

    if (sig.type_params.len == 0 and free_container_tps.items.len == 0) {
        for (0..total_args) |i| {
            const p_idx = arg_to_param[i];
            const raw_p = if (@as(usize, p_idx) >= params.len)
                TypeInterner.quest_ty
            else if (variadic_mode and p_idx == positional_count - 1)
                variadic_elem_ty.?
            else
                param_tpls[p_idx];
            inst_param_tys[i] = try subtype_mod.substituteNominalParams(db, raw_p, receiver_tps, receiver_targs);
        }
        if (!try matchInstantiatedArgs(checker, scratch, req, arg_tys, inst_param_tys)) return null;
        if (sig.explicit_ret) |er| {
            ret_ty = try subtype_mod.substituteNominalParams(db, er, receiver_tps, receiver_targs);
        }
    } else if (req.explicit_type_args.len > 0 and req.explicit_type_args.len == sig.type_params.len) {
        // 校验显式类型实参是否满足 where 上界约束
        const no_opt_box: subtype_mod.SubtypeOptions = .{ .implicit_boxed = true, .allow_option_box = false };
        for (sig.where_bounds) |wb| {
            const subj1 = try subtype_mod.substituteNominalParams(db, wb.subject, receiver_tps, receiver_targs);
            const subj = try subtype_mod.substituteNominalParams(db, subj1, sig.type_params, req.explicit_type_args);
            if (subj == TypeInterner.err_ty) continue;
            for (wb.upper_bounds) |ub| {
                const ub1 = try subtype_mod.substituteNominalParams(db, ub, receiver_tps, receiver_targs);
                const ub_inst = try subtype_mod.substituteNominalParams(db, ub1, sig.type_params, req.explicit_type_args);
                if (ub_inst == TypeInterner.err_ty) continue;
                if (!try subtype_mod.isSubtype(db, req.file, subj, ub_inst, no_opt_box)) {
                    fail_stats.where_constraint_failed = true;
                    return null;
                }
            }
        }
        resolved_type_args = try db.types.internList(req.explicit_type_args);
        for (0..total_args) |i| {
            const p_idx = arg_to_param[i];
            const raw_p = if (@as(usize, p_idx) >= params.len)
                TypeInterner.quest_ty
            else if (variadic_mode and p_idx == positional_count - 1)
                variadic_elem_ty.?
            else
                params[p_idx].ty;
            const step1 = try subtype_mod.substituteNominalParams(db, raw_p, receiver_tps, receiver_targs);
            inst_param_tys[i] = try subtype_mod.substituteNominalParams(db, step1, sig.type_params, req.explicit_type_args);
        }
        if (!try matchInstantiatedArgs(checker, scratch, req, arg_tys, inst_param_tys)) return null;
        if (sig.explicit_ret) |er| {
            const step1 = try subtype_mod.substituteNominalParams(db, er, receiver_tps, receiver_targs);
            ret_ty = try subtype_mod.substituteNominalParams(db, step1, sig.type_params, req.explicit_type_args);
        }
    } else if (free_count == 0 and free_container_tps.items.len == 0) {
        // 全部类型形参已由接收者类型或期望返回类型确定：仅做接收者替换，不再引入待解占位符
        if (sig.type_params.len > 0) {
            const known_args = try scratch.alloc(TypeId, sig.type_params.len);
            for (bound_targs, 0..) |bt, i| {
                known_args[i] = bt orelse TypeInterner.err_ty;
            }
            resolved_type_args = try db.types.internList(known_args);
        }
        for (0..total_args) |i| {
            const p_idx = arg_to_param[i];
            const raw_p = if (@as(usize, p_idx) >= params.len)
                TypeInterner.quest_ty
            else if (variadic_mode and p_idx == positional_count - 1)
                variadic_elem_ty.?
            else
                param_tpls[p_idx];
            inst_param_tys[i] = try subtype_mod.substituteNominalParams(db, raw_p, receiver_tps, receiver_targs);
        }
        if (!try matchInstantiatedArgs(checker, scratch, req, arg_tys, inst_param_tys)) return null;
        if (sig.explicit_ret != null) {
            ret_ty = try subtype_mod.substituteNominalParams(db, ret_ty, receiver_tps, receiver_targs);
        }
    } else {
        // 自动泛型类型参数推导
        var solver = LocalSolver.init(db.gpa, db, req.file);
        defer solver.deinit();
        var pack: SubstPack = .{};
        defer pack.deinit(db.gpa);

        const tv_list = try scratch.alloc(solver_mod.TyVarId, sig.type_params.len);
        for (sig.type_params, 0..) |tp, i| {
            if (bound_targs[i] != null) continue;
            const tv = try solver.allocTyVar(tp);
            tv_list[i] = tv;
            try pack.u2i.put(db.gpa, tp, tv);
        }
        for (free_container_tps.items) |rtp| {
            const tv = try solver.allocTyVar(rtp);
            try pack.u2i.put(db.gpa, rtp, tv);
        }
        try solver.initUpperBounds(&pack, sig.where_bounds);

        const s_args = try scratch.alloc(solver_mod.SolverTyId, total_args);
        const s_params = try scratch.alloc(solver_mod.SolverTyId, total_args);
        const probe_params = try scratch.alloc(TypeId, total_args);
        for (0..total_args) |i| {
            const p_idx = arg_to_param[i];
            const raw_p = if (@as(usize, p_idx) >= params.len)
                TypeInterner.quest_ty
            else if (variadic_mode and p_idx == positional_count - 1)
                variadic_elem_ty.?
            else
                param_tpls[p_idx];
            const step1 = try subtype_mod.substituteNominalParams(db, raw_p, receiver_tps, receiver_targs);
            s_params[i] = try solver.liftFromTypeId(step1, &pack.u2i);
            probe_params[i] = try solver.lowerToTypeIdWithQuest(s_params[i], &pack);
        }
        const eff_arg_tys = try refineContextualArgTys(checker, scratch, req, arg_tys, probe_params);
        const ret_sub = try subtype_mod.substituteNominalParams(db, ret_ty, receiver_tps, receiver_targs);
        const s_ret = try solver.liftFromTypeId(ret_sub, &pack.u2i);
        const s_exp = if (req.expected_ret.typeId()) |er| try solver.addSolverTy(.{ .concrete = er }) else null;

        // 声明返回类型为期望返回类型的子类型时（构造器返回构造类型、期望为其父接口或父类），
        // 先沿 `promote` 取前者在期望声明下的具体化形式参与反推，使 `BackwardIterator<K, V>` 这类
        // 返回值也能从 `Iterator<(K, V)>` 提供的期望里绑定类型形参；结果类型仍按原声明返回类型取回。
        const s_ret_ub = if (req.expected_ret.typeId()) |er| blk: {
            const promoted = (try promotedRetForUnify(db, req.file, ret_ty, er)) orelse break :blk s_ret;
            break :blk try solver.liftFromTypeId(promoted, &pack.u2i);
        } else s_ret;

        // 泛型调用含无标注 Lambda 实参：求解未完全收敛时按已解出的形参类型重探 Lambda 函数体，
        // 将得到的函数类型回填实参后继续求解，直至不动点（对应 cjc 多轮 SolveConstraints）。
        var cur_arg_tys: []const TypeId = eff_arg_tys;
        var status: solver_mod.SolveStatus = .conflict;
        var iter: usize = 0;
        while (iter < 16) : (iter += 1) {
            for (0..total_args) |i| {
                s_args[i] = try solver.liftFromTypeId(cur_arg_tys[i], &pack.u2i);
            }
            if (!try solver.unifyCallArgs(s_args, s_params, s_ret_ub, s_exp)) {
                return null;
            }
            status = try solver.solve(&pack, true);
            if (status == .solved) break;
            if (status != .partial) return null;
            var improved = false;
            var new_tys: ?[]TypeId = null;
            for (0..total_args) |i| {
                const expr_opt: ?*const common.HirExpr = if (i < req.args.len) req.args[i].value else req.trailing_lambda;
                const e = expr_opt orelse continue;
                if (e.* != .lambda or !lambdaHasUnannotatedParam(e.lambda)) continue;
                const partial = try solver.lowerToTypeIdWithQuest(s_params[i], &pack);
                if (partial == TypeInterner.quest_ty or partial == TypeInterner.err_ty) continue;
                const probed = try probeArgType(checker, e, partial);
                if (probed == TypeInterner.err_ty or probed == TypeInterner.quest_ty) continue;
                if (isPlaceholderTy(db, probed)) continue;
                if (probed == cur_arg_tys[i]) continue;
                if (isPlaceholderTy(db, cur_arg_tys[i]) or cur_arg_tys[i] == TypeInterner.quest_ty) {
                    if (new_tys == null) new_tys = try scratch.dupe(TypeId, cur_arg_tys);
                    new_tys.?[i] = probed;
                    improved = true;
                }
            }
            if (!improved) break;
            cur_arg_tys = new_tys.?;
        }
        const allow_partial_ret: bool = status == .partial and if (sig.explicit_ret) |er| blk: {
            if (db.types.get(er) == .func) break :blk true;
            if (cand.ref == .def) {
                const ce = db.getDef(cand.ref.def) catch break :blk false;
                if (ce.kind == .enum_variant) break :blk true;
            }
            break :blk false;
        } else false;
        if (status != .solved and !allow_partial_ret) {
            return null;
        }

        const solved_args = try scratch.alloc(TypeId, sig.type_params.len);
        for (sig.type_params, 0..) |_, i| {
            if (bound_targs[i]) |bt| {
                solved_args[i] = bt;
                continue;
            }
            const st_tv = try solver.addSolverTy(.{ .ty_var = tv_list[i] });
            solved_args[i] = if (status == .partial)
                try solver.lowerToTypeIdWithQuest(st_tv, &pack)
            else
                try solver.lowerToTypeId(st_tv, &pack);
        }
        if (status == .solved) {
            if (!try solver.checkWhereConstraints(sig.where_bounds, &pack, null, null, req.call_range)) {
                fail_stats.where_constraint_failed = true;
                return null;
            }
        }

        resolved_type_args = try db.types.internList(solved_args);
        for (0..total_args) |i| {
            inst_param_tys[i] = if (status == .partial)
                try solver.lowerToTypeIdWithQuest(s_params[i], &pack)
            else
                try solver.lowerToTypeId(s_params[i], &pack);
        }
        if (sig.explicit_ret != null) {
            ret_ty = if (status == .partial)
                try solver.lowerToTypeIdWithQuest(s_ret, &pack)
            else
                try solver.lowerToTypeId(s_ret, &pack);
        }
    }

    // 对形参匹配通过且存在外层期望返回类型的候选，按需推导返回类型并做子类型过滤
    switch (req.expected_ret) {
        .none => {},
        .filter, .hint => |exp_ret| {
            if (ret_ty == TypeInterner.quest_ty and cand.ref == .def) {
                ret_ty = try checker.queryReturnType(cand.ref.def);
                if (sig.type_params.len > 0 and resolved_type_args != TypeListId.empty) {
                    ret_ty = try subtype_mod.substituteNominalParams(db, ret_ty, sig.type_params, db.types.getList(resolved_type_args));
                }
                if (cand.member_type_params.len > 0 and cand.member_type_args != TypeListId.empty) {
                    ret_ty = try subtype_mod.substituteNominalParams(db, ret_ty, cand.member_type_params, db.types.getList(cand.member_type_args));
                }
            }
            if (req.expected_ret == .filter and ret_ty != TypeInterner.quest_ty and ret_ty != TypeInterner.err_ty) {
                if (!try subtype_mod.isSubtype(db, req.file, ret_ty, exp_ret, .{})) {
                    fail_stats.matched_ignoring_expected_ret = true;
                    return null;
                }
            }
        },
    }

    return .{
        .cand = cand,
        .sig = sig,
        .inst_param_tys = inst_param_tys,
        .param_tpls = arg_param_tpls,
        .bound_targs = bound_targs,
        .type_args = resolved_type_args,
        .ret_ty = ret_ty,
        .arg_to_param = arg_to_param,
        .is_variadic_desugar = variadic_mode,
    };
}

/// 声明的返回类型与期望返回类型属于不同名义声明时，返回前者在后者声明下的具体化类型（仅取形参个数一致者），
/// 供期望返回类型参与类型实参反推；同一声明或无可提升路径时返回 `null`。
fn promotedRetForUnify(
    db: *db_mod.Database,
    file: common.FileId,
    ret_ty: TypeId,
    exp_ty: TypeId,
) PlatformError!?TypeId {
    const ret_data = db.types.get(ret_ty);
    const exp_data = db.types.get(exp_ty);
    if (ret_data != .nominal or exp_data != .nominal) return null;
    if (DefId.eql(ret_data.nominal.def, exp_data.nominal.def)) return null;
    const exp_args = db.types.getList(exp_data.nominal.args);
    const promoted = try subtype_mod.promote(db, db.gpa, file, ret_ty, exp_data.nominal.def);
    defer db.gpa.free(promoted);
    for (promoted) |p| {
        const p_data = db.types.get(p);
        if (p_data != .nominal) continue;
        if (db.types.getList(p_data.nominal.args).len != exp_args.len) continue;
        return p;
    }
    return null;
}

/// 在多个同等优先级合法候选中按 `CompareFuncCandidates` 选择唯一最具体候选。
fn selectMostSpecific(
    checker: *checker_mod.ItemChecker,
    req: CallResolveRequest,
    legals: []const MatchedCandidate,
) PlatformError!?MatchedCandidate {
    var best_idx: ?usize = null;
    for (legals, 0..) |cand_i, i| {
        var beats_all = true;
        for (legals, 0..) |cand_j, j| {
            if (i == j) continue;
            const i_to_j = try isMoreSpecific(checker, req, cand_i, cand_j);
            const j_to_i = try isMoreSpecific(checker, req, cand_j, cand_i);
            if (!i_to_j or j_to_i) {
                beats_all = false;
                break;
            }
        }
        if (beats_all) {
            if (best_idx != null) return null;
            best_idx = i;
        }
    }
    return if (best_idx) |idx| legals[idx] else null;
}

/// 判定候选 `a` 是否比候选 `b` 更具体（对应 `CompareFuncCandidates`）；
/// 比较基于按实参顺序的**声明形参模板**，而非本次调用实例化后的形参类型。
fn isMoreSpecific(
    checker: *checker_mod.ItemChecker,
    req: CallResolveRequest,
    a: MatchedCandidate,
    b: MatchedCandidate,
) PlatformError!bool {
    const db = checker.db;
    if (a.param_tpls.len != b.param_tpls.len) return false;
    if (a.sig.params.len != b.sig.params.len) return false;
    const a_to_b = try candidateAccepts(checker, req, a, b);
    const b_to_a = try candidateAccepts(checker, req, b, a);
    if (a_to_b != b_to_a) return a_to_b;
    // 双向均可传或双向均不可传：形参模板无法区分具体性，仅在形参完全等价时按声明性质取舍。
    if (!a_to_b) return false;

    var identical = true;
    for (a.param_tpls, b.param_tpls) |ta, tb| {
        if (ta != tb) {
            identical = false;
            break;
        }
    }

    // 形参声明类型完全等价时：非泛型候选优于需要实例化的泛型候选
    if (identical and a.sig.type_params.len == 0 and b.sig.type_params.len > 0) return true;

    // 签名完全一致时按声明性质取舍：有实现的成员优于接口或抽象声明，更派生的声明优于其父类型或接口声明
    if (a.cand.ref == .def and b.cand.ref == .def) {
        const ea = db.getDef(a.cand.ref.def) catch return false;
        const eb = db.getDef(b.cand.ref.def) catch return false;
        const a_decl = isUnimplementedDecl(db, ea);
        const b_decl = isUnimplementedDecl(db, eb);
        if (!a_decl and b_decl) return true;
        if (a_decl and !b_decl) return false;
        if (ea.owner) |oa| {
            if (eb.owner) |ob| {
                if (!DefId.eql(oa, ob)) {
                    if (nominalDerivesFrom(db, oa, ob)) return true;
                    // 接收者自身声明的成员优于其父类型或接口声明的同名成员
                    if (req.receiver_ty) |rty| {
                        if (db.types.get(rty) == .nominal) {
                            const recv_def = db.types.get(rty).nominal.def;
                            if (DefId.eql(oa, recv_def)) return true;
                            if (DefId.eql(ob, recv_def)) return false;
                        }
                    }
                    // 类型自身成员优于 `extend` 扩展成员
                    const oa_is_extend = ownerIsExtend(db, oa);
                    const ob_is_extend = ownerIsExtend(db, ob);
                    if (!oa_is_extend and ob_is_extend) return true;
                    if (oa_is_extend and !ob_is_extend) return false;
                }
            }
        }
    }
    return false;
}

/// 判定候选 `a` 的声明形参模板能否作为实参传入候选 `b`（对应 `CompareFuncCandidates` 的单向比较）：
/// `b` 的形参含泛型类型形参时按局部类型实参推导判定，否则逐位按数值优先级与子类型判定。
fn candidateAccepts(
    checker: *checker_mod.ItemChecker,
    req: CallResolveRequest,
    a: MatchedCandidate,
    b: MatchedCandidate,
) PlatformError!bool {
    const db = checker.db;
    const scratch = checker.scratch.allocator();
    const count = a.param_tpls.len;
    if (count != b.param_tpls.len) return false;

    var b_has_generic_param = false;
    for (b.param_tpls) |tpl| {
        if (templateHasTypeParam(db, tpl)) {
            b_has_generic_param = true;
            break;
        }
    }

    if (!b_has_generic_param or b.sig.type_params.len == 0) {
        for (0..count) |i| {
            switch (compareNumericTemplates(db, a.param_tpls[i], b.param_tpls[i])) {
                .rejects => return false,
                .accepts => continue,
                .not_numeric => {},
            }
            if (!try subtype_mod.isSubtype(db, req.file, a.param_tpls[i], b.param_tpls[i], .{})) return false;
        }
        return true;
    }

    // `b` 含未确定的泛型形参：以 `a` 的声明形参模板为实参，对 `b` 的形参模板做局部类型实参推导。
    var solver = LocalSolver.init(db.gpa, db, req.file);
    defer solver.deinit();
    var pack: SubstPack = .{};
    defer pack.deinit(db.gpa);
    for (b.sig.type_params, 0..) |tp, i| {
        if (b.bound_targs[i] != null) continue;
        const tv = try solver.allocTyVar(tp);
        try pack.u2i.put(db.gpa, tp, tv);
    }
    try solver.initUpperBounds(&pack, b.sig.where_bounds);

    const s_args = try scratch.alloc(SolverTyId, count);
    const s_params = try scratch.alloc(SolverTyId, count);
    for (0..count) |i| {
        switch (compareNumericTemplates(db, a.param_tpls[i], b.param_tpls[i])) {
            .rejects => return false,
            else => {},
        }
        s_args[i] = try solver.addSolverTy(.{ .concrete = a.param_tpls[i] });
        s_params[i] = try solver.liftFromTypeId(b.param_tpls[i], &pack.u2i);
    }
    const s_ret_ph = try solver.addSolverTy(.{ .quest = {} });
    if (!try solver.unifyCallArgs(s_args, s_params, s_ret_ph, null)) return false;
    if (try solver.solve(&pack, false) != .solved) return false;
    return solver.checkWhereConstraints(b.sig.where_bounds, &pack, null, null, req.call_range);
}

/// 声明形参模板的数值优先级比较结果（数值优先级已在逐位比较内处理，数值对不再做子类型判定）。
const NumericTemplateCmp = enum { not_numeric, accepts, rejects };

/// 比较两个声明形参模板的数值优先级：`a` 的优先级低于 `b` 时视为不可传。
fn compareNumericTemplates(db: *db_mod.Database, a_ty: TypeId, b_ty: TypeId) NumericTemplateCmp {
    const da = db.types.get(a_ty);
    const db_ty = db.types.get(b_ty);
    if (da != .prim or db_ty != .prim) return .not_numeric;
    if (!da.prim.isNumeric() or !db_ty.prim.isNumeric()) return .not_numeric;
    return if (literal_mod.compareNumericPriority(da.prim, db_ty.prim) == .gt) .rejects else .accepts;
}

/// 递归判定类型中是否含通用类型形参（对应 `Ty::HasGeneric`）。
fn templateHasTypeParam(db: *db_mod.Database, ty: TypeId) bool {
    return switch (db.types.get(ty)) {
        .type_param => true,
        .err, .quest, .ideal_int, .ideal_float, .prim, .class_this => false,
        .nominal => |n| blk: {
            for (db.types.getList(n.args)) |a| {
                if (templateHasTypeParam(db, a)) break :blk true;
            }
            break :blk false;
        },
        .cpointer => |c| templateHasTypeParam(db, c),
        .raw_array => |r| templateHasTypeParam(db, r),
        .varray => |v| templateHasTypeParam(db, v.elem),
        .tuple => |t| blk: {
            for (db.types.getList(t)) |e| {
                if (templateHasTypeParam(db, e)) break :blk true;
            }
            break :blk false;
        },
        .func => |f| blk: {
            if (templateHasTypeParam(db, f.ret)) break :blk true;
            for (db.types.getList(f.params)) |p| {
                if (templateHasTypeParam(db, p)) break :blk true;
            }
            break :blk false;
        },
    };
}

/// 判定成员是否为待实现声明（`abstract` 方法或接口中无函数体的方法），实现方另提供的同名成员优先。
fn isUnimplementedDecl(db: *db_mod.Database, entry: *const pkg_state_mod.DefEntry) bool {
    if (entry.flags.is_abstract) return true;
    if (entry.flags.has_body) return false;
    const owner = entry.owner orelse return false;
    const oe = db.getDef(owner) catch return false;
    return oe.kind == .interface_;
}

/// 判定声明所属容器是否为 `extend` 块。
fn ownerIsExtend(db: *db_mod.Database, owner: DefId) bool {
    const oe = db.getDef(owner) catch return false;
    return oe.kind == .extend_;
}

/// 判定名义声明 `derived` 是否直接或间接继承 `base`（沿继承头递归，深度上限用于截断异常继承环）。
fn nominalDerivesFrom(db: *db_mod.Database, derived: DefId, base: DefId) bool {
    return nominalDerivesFromDepth(db, derived, base, 0);
}

/// 带递归深度保护的继承关系判定实现。
fn nominalDerivesFromDepth(db: *db_mod.Database, derived: DefId, base: DefId, depth: u32) bool {
    if (depth > 32) return false;
    const nh = db.nominalHeaderOf(derived) catch return false;
    for (nh.supertypes) |st| {
        if (db.types.get(st) != .nominal) continue;
        const sup_def = db.types.get(st).nominal.def;
        if (DefId.eql(sup_def, base)) return true;
        if (nominalDerivesFromDepth(db, sup_def, base, depth + 1)) return true;
    }
    return false;
}

/// 取 `Array(size) { ... }` 构造调用中闭包体尾表达式的类型，用于区分 `Array<UInt8>` 与 `Array<Token>` 等候选。
fn arrayCtorLambdaBodyTy(checker: *checker_mod.ItemChecker, expr: *const common.HirExpr) PlatformError!?TypeId {
    const c = switch (expr.*) {
        .call => |call| call,
        else => return null,
    };
    const tl = c.trailing_lambda orelse return null;
    const lam = switch (tl.*) {
        .lambda => |l| l,
        else => return null,
    };
    const tail = lam.body.tail orelse return null;
    const p = switch (c.callee.*) {
        .path => |path| path,
        else => return null,
    };
    if (p.segments.len == 0 or !std.mem.eql(u8, p.segments[p.segments.len - 1].name.text, "Array")) return null;
    return try probeSuppressedType(checker, tail);
}

/// 校验第 `arg_idx` 个调用实参是否兼容目标形参类型 `param_ty`（支持数组字面量适配 `VArray<T, $N>`、`Array<E>` 与集合接口，并延迟校验 Lambda/空数组形参结构）。
/// 匹配单个实参与形参，失败时输出临时调试信息。
fn argMatchesParam(
    checker: *checker_mod.ItemChecker,
    req: CallResolveRequest,
    arg_idx: usize,
    arg_ty: TypeId,
    param_ty: TypeId,
) PlatformError!bool {
    return argMatchesParamImpl(checker, req, arg_idx, arg_ty, param_ty);
}

fn argMatchesParamImpl(
    checker: *checker_mod.ItemChecker,
    req: CallResolveRequest,
    arg_idx: usize,
    arg_ty: TypeId,
    param_ty: TypeId,
) PlatformError!bool {
    const db = checker.db;
    if (arg_ty == TypeInterner.quest_ty) {
        const arg_expr: ?*const common.HirExpr = if (arg_idx < req.args.len)
            req.args[arg_idx].value
        else
            req.trailing_lambda;
        if (arg_expr) |ae| {
            const unboxed_p = db.types.unboxOption(param_ty);
            switch (ae.*) {
                .lambda => |lam| {
                    if (db.types.get(unboxed_p) != .func) return false;
                    const p_list = db.types.getList(db.types.get(unboxed_p).func.params);
                    const package_mod = @import("../resolve/package.zig");
                    var lam_arity: usize = 0;
                    for (lam.params) |p| {
                        if (package_mod.unwrapHirParam(p) != null) lam_arity += 1;
                    }
                    if (lam_arity != p_list.len) return false;
                    return lambda_mod.lambdaParamsConstraintCompatible(checker, lam, p_list);
                },
                .array_lit => |al| {
                    if (al.elements.len == 0) {
                        return switch (db.types.get(unboxed_p)) {
                            .varray => |va| va.len == 0,
                            .nominal => |nom| blk: {
                                if (db.types.known.array_struct) |arr_def| {
                                    if (DefId.eql(nom.def, arr_def)) break :blk true;
                                    const tgt_def = db.getDef(nom.def) catch break :blk false;
                                    if (tgt_def.kind == .interface_) {
                                        break :blk (try subtype_mod.downgrade(db, req.file, arr_def, unboxed_p)) != null;
                                    }
                                }
                                break :blk false;
                            },
                            else => false,
                        };
                    }
                },
                else => {},
            }
        }
        return true;
    }
    if (arg_idx <= req.args.len) {
        const arg_expr: ?*const common.HirExpr = if (arg_idx < req.args.len)
            req.args[arg_idx].value
        else
            req.trailing_lambda;
        if (arg_expr) |ae| {
            // 仅在存在未标注形参时按形参个数放行（形参类型由目标函数类型注入）；
            // 全部形参已标注的 Lambda 必须走后续按函数逆变规则的子类型判定，
            // 否则 `{ _: Block => ... }` 会同时匹配 `(Expression) -> VR` 与 `(Block) -> VR` 并按逆变错选前者。
            if (ae.* == .lambda and lambdaHasUnannotatedParam(ae.lambda)) {
                const unboxed_p = db.types.unboxOption(param_ty);
                if (db.types.get(unboxed_p) == .func) {
                    const p_list = db.types.getList(db.types.get(unboxed_p).func.params);
                    const package_mod = @import("../resolve/package.zig");
                    var lam_arity: usize = 0;
                    for (ae.lambda.params) |p| {
                        if (package_mod.unwrapHirParam(p) != null) lam_arity += 1;
                    }
                    if (lam_arity == p_list.len) {
                        return lambda_mod.lambdaParamsConstraintCompatible(checker, ae.lambda, p_list);
                    }
                }
            }
        }
    }
    if (arg_idx < req.args.len and req.args[arg_idx].value.* == .call) {
        if (try arrayCtorLambdaBodyTy(checker, req.args[arg_idx].value)) |actual_elem| {
            const unboxed_p = db.types.unboxOption(param_ty);
            if (db.types.get(unboxed_p) == .nominal and db.types.known.array_struct != null and
                DefId.eql(db.types.get(unboxed_p).nominal.def, db.types.known.array_struct.?))
            {
                const p_args = db.types.getList(db.types.get(unboxed_p).nominal.args);
                if (p_args.len == 1 and !try subtype_mod.isSubtype(db, req.file, actual_elem, p_args[0], .{})) return false;
            }
        }
    }
    if (arg_idx < req.args.len and req.args[arg_idx].is_inout) {
        const pt = db.types.get(param_ty);
        const at = db.types.get(arg_ty);
        if (pt == .cpointer and at == .varray and at.varray.elem == pt.cpointer) return true;
    }
    if (try subtype_mod.isSubtype(db, req.file, arg_ty, param_ty, .{})) return true;

    // 元组字面量无目标类型综合时元素已默认化为 Int64/Float64，按元素表达式重新按形参元素类型做窄化判断
    if (arg_idx < req.args.len and req.args[arg_idx].value.* == .tuple_lit) {
        const tl = req.args[arg_idx].value.tuple_lit;
        const unboxed_p = db.types.unboxOption(param_ty);
        if (db.types.get(unboxed_p) == .tuple) {
            const p_elems = db.types.getList(db.types.get(unboxed_p).tuple);
            if (tl.elements.len != p_elems.len) return false;
            for (tl.elements, p_elems) |*el, p_ty| {
                if (!try arrayLitElemMatches(checker, req, el, p_ty)) return false;
            }
            return true;
        }
        if (db.types.get(unboxed_p) == .nominal and db.types.known.array_struct != null and
            DefId.eql(db.types.get(unboxed_p).nominal.def, db.types.known.array_struct.?))
        {
            const p_args = db.types.getList(db.types.get(unboxed_p).nominal.args);
            if (p_args.len == 1) return true;
        }
    }

    // 数组字面量无目标类型综合时默认产出 Array<T>，目标形参为 VArray<T, $N>、Array<E> 或数组可向下匹配的集合接口时，按元素类型逐项校验
    if (arg_idx < req.args.len and req.args[arg_idx].value.* == .array_lit) {
        const al = req.args[arg_idx].value.array_lit;
        const unboxed_p = db.types.unboxOption(param_ty);
        switch (db.types.get(unboxed_p)) {
            .varray => |va| {
                if (al.elements.len != va.len) return false;
                if (db.types.known.array_struct) |arr_def| {
                    if (db.types.get(arg_ty) == .nominal and DefId.eql(db.types.get(arg_ty).nominal.def, arr_def)) {
                        const a_args = db.types.getList(db.types.get(arg_ty).nominal.args);
                        if (a_args.len == 1) {
                            return subtype_mod.isSubtype(db, req.file, a_args[0], va.elem, .{});
                        }
                    }
                }
            },
            .nominal => |nom| {
                const arr_def = db.types.known.array_struct orelse return false;
                if (DefId.eql(nom.def, arr_def)) {
                    const p_args = db.types.getList(nom.args);
                    if (p_args.len != 1) return false;
                    return arrayLitMatchesElem(checker, req, al, arg_ty, p_args[0]);
                }
                const tgt_def = db.getDef(nom.def) catch return false;
                if (tgt_def.kind != .interface_) return false;
                const down = (try subtype_mod.downgrade(db, req.file, arr_def, unboxed_p)) orelse return false;
                if (db.types.get(down) != .nominal) return false;
                const d_args = db.types.getList(db.types.get(down).nominal.args);
                if (d_args.len != 1) return false;
                return arrayLitMatchesElem(checker, req, al, arg_ty, d_args[0]);
            },
            else => {},
        }
    }
    return false;
}

/// 判定数组字面量能否作为元素类型为 `elem_ty` 的数组实参：
/// 整体元素联合类型可子类型化时直接通过，否则按元素已推导类型或不含后缀数值字面量的窄化能力逐项校验。
fn arrayLitMatchesElem(
    checker: *checker_mod.ItemChecker,
    req: CallResolveRequest,
    al: common.ArrayLit,
    arg_ty: TypeId,
    elem_ty: TypeId,
) PlatformError!bool {
    const db = checker.db;
    const arr_def = db.types.known.array_struct orelse return false;
    if (db.types.get(arg_ty) == .nominal and DefId.eql(db.types.get(arg_ty).nominal.def, arr_def)) {
        const a_args = db.types.getList(db.types.get(arg_ty).nominal.args);
        if (a_args.len == 1 and try subtype_mod.isSubtype(db, req.file, a_args[0], elem_ty, .{})) return true;
    }
    for (al.elements) |el| {
        if (!try arrayLitElemMatches(checker, req, el.value, elem_ty)) return false;
    }
    return true;
}

/// 判定单个数组字面量元素是否兼容目标元素类型（已推导出的元素类型按子类型判定，其余按上下文窄化能力判定）。
fn arrayLitElemMatches(
    checker: *checker_mod.ItemChecker,
    req: CallResolveRequest,
    expr: *const common.HirExpr,
    elem_ty: TypeId,
) PlatformError!bool {
    const db = checker.db;
    if (checker.nodeTypeOf(expr.id())) |prev_ty| {
        if (prev_ty != TypeInterner.err_ty and prev_ty != TypeInterner.quest_ty) {
            if (try subtype_mod.isSubtype(db, req.file, prev_ty, elem_ty, .{})) return true;
        }
    }
    return arrayLitElemNarrowable(checker, req, expr, elem_ty);
}

/// 判定单个数组字面量元素是否能由上下文目标元素类型确定类型（无后缀数值字面量与嵌套数组字面量）。
fn arrayLitElemNarrowable(
    checker: *checker_mod.ItemChecker,
    req: CallResolveRequest,
    expr: *const common.HirExpr,
    elem_ty: TypeId,
) PlatformError!bool {
    const db = checker.db;
    const tgt = db.types.unboxOption(elem_ty);
    const tgt_prim: ?ids.PrimKind = if (db.types.get(tgt) == .prim) db.types.get(tgt).prim else null;
    switch (expr.*) {
        .int_lit => |il| return il.suffix == null and tgt_prim != null and tgt_prim.?.isInteger(),
        .float_lit => |fl| return fl.suffix == null and tgt_prim != null and tgt_prim.?.isFloat(),
        .unary => |u| {
            if (u.op != .neg) return false;
            return switch (u.operand.*) {
                .int_lit => |il| il.suffix == null and tgt_prim != null and tgt_prim.?.isInteger(),
                .float_lit => |fl| fl.suffix == null and tgt_prim != null and tgt_prim.?.isFloat(),
                else => false,
            };
        },
        .array_lit => |nested| {
            const arr_def = db.types.known.array_struct orelse return false;
            if (db.types.get(tgt) != .nominal or !DefId.eql(db.types.get(tgt).nominal.def, arr_def)) return false;
            const args = db.types.getList(db.types.get(tgt).nominal.args);
            if (args.len != 1) return false;
            for (nested.elements) |el| {
                if (!try arrayLitElemMatches(checker, req, el.value, args[0])) return false;
            }
            return true;
        },
        .tuple_lit => |tup| {
            if (db.types.get(tgt) != .tuple) return false;
            const elems = db.types.getList(db.types.get(tgt).tuple);
            if (tup.elements.len != elems.len) return false;
            for (tup.elements, elems) |*el, ety| {
                if (!try arrayLitElemMatches(checker, req, el, ety)) return false;
            }
            return true;
        },
        .lambda => |lam| {
            if (db.types.get(tgt) != .func) return false;
            const p_list = db.types.getList(db.types.get(tgt).func.params);
            const package_mod = @import("../resolve/package.zig");
            var arity: usize = 0;
            for (lam.params) |p| {
                if (package_mod.unwrapHirParam(p) != null) arity += 1;
            }
            return arity == p_list.len;
        },
        else => return false,
    }
}

/// 唯一胜出后按需获取最终返回类型（若尚未求得则调用 `queryReturnType`），并按接收者实例化映射替换方法返回类型中的泛型形参。
fn finalizeCandidateReturn(checker: *checker_mod.ItemChecker, best: MatchedCandidate) PlatformError!TypeId {
    // `ret_ty` 已经在候选匹配阶段按接收者与求解出的类型实参完成实例化；只有省略返回类型、
    // 需要按需推导时才回查声明返回类型并补做替换。
    if (best.ret_ty != TypeInterner.quest_ty) return best.ret_ty;
    const raw_ret = switch (best.cand.ref) {
        .def => |d| try checker.queryReturnType(d),
        .local => |l| try checker.getLocalReturnType(l),
        else => TypeInterner.err_ty,
    };
    if (raw_ret == TypeInterner.err_ty or raw_ret == TypeInterner.quest_ty) return raw_ret;
    var ret = raw_ret;
    if (best.sig.type_params.len > 0 and best.type_args != TypeListId.empty) {
        ret = try subtype_mod.substituteNominalParams(checker.db, ret, best.sig.type_params, checker.db.types.getList(best.type_args));
    }
    if (best.cand.member_type_params.len == 0 or best.cand.member_type_args == TypeListId.empty) return ret;
    const out = try subtype_mod.substituteNominalParams(
        checker.db,
        ret,
        best.cand.member_type_params,
        checker.db.types.getList(best.cand.member_type_args),
    );
    return out;
}

/// 唯一胜出后校验 `inout` 实参的操作数，并仅对需要上下文窄化或参数注入的实参执行重检，
/// 避免对已定型的嵌套调用产生重复诊断与指数级重算。
fn recheckCallArguments(
    checker: *checker_mod.ItemChecker,
    req: CallResolveRequest,
    best: MatchedCandidate,
    arg_tys: []const TypeId,
    arg_base_tys: []const TypeId,
) PlatformError!void {
    // `inout` 仅允许用于 CFunc 调用；先按目标可调用类型拒绝非 CFunc 位置。
    const target_is_cfunc: bool = switch (best.cand.ref) {
        .def => |d| blk: {
            const de = checker.db.getDef(d) catch break :blk false;
            if (de.flags.is_foreign or de.flags.is_c) break :blk true;
            const sig = checker.db.callableHeaderSig(.{ .def = d }) catch break :blk false;
            break :blk sig.is_variadic;
        },
        else => false,
    };
    for (req.args) |arg| {
        if (!arg.is_inout) continue;
        if (!target_is_cfunc) {
            try checker.emitId(arg.range, .sema_inout_can_only_used_in_cfunc_calling);
        }
    }
    // `inout` 操作数的约束与候选无关，每个 `is_inout` 实参只检查一次（`arg_tys` 已被包装为指针类型）。
    for (req.args, 0..) |arg, i| {
        if (!arg.is_inout or i >= arg_base_tys.len) continue;
        if (target_is_cfunc) try checker.checkInoutOperand(arg.value, arg_base_tys[i]);
    }
    for (req.args, 0..) |arg, i| {
        if (arg.value.* == .tuple_lit) {
            const p_unboxed = checker.db.types.unboxOption(best.inst_param_tys[i]);
            if (checker.db.types.get(p_unboxed) == .nominal and checker.db.types.known.array_struct != null and
                DefId.eql(checker.db.types.get(p_unboxed).nominal.def, checker.db.types.known.array_struct.?))
            {
                const p_args = checker.db.types.getList(checker.db.types.get(p_unboxed).nominal.args);
                if (p_args.len == 1) {
                    _ = try checker.checkExpr(arg.value, p_args[0]);
                    continue;
                }
            }
        }
        if (needsContextualRecheck(checker, arg.value, arg_tys[i])) {
            _ = try checker.checkExpr(arg.value, best.inst_param_tys[i]);
        }
    }
    if (req.trailing_lambda) |tl| {
        if (needsContextualRecheck(checker, tl, arg_tys[req.args.len])) {
            _ = try checker.checkExpr(tl, best.inst_param_tys[req.args.len]);
        }
    }
}

/// 判定实参表达式是否依赖目标形参类型完成字面量窄化、`VArray` 构造、Lambda 形参注入或未定型 `quest`/`Ideal` 传播。
fn needsContextualRecheck(checker: *checker_mod.ItemChecker, expr: *const common.HirExpr, prev_ty: TypeId) bool {
    if (prev_ty == TypeInterner.quest_ty or checker.db.types.hasIdeal(prev_ty)) return true;
    return switch (expr.*) {
        .int_lit, .float_lit => true,
        .unary => |u| u.op == .neg and (u.operand.* == .int_lit or u.operand.* == .float_lit),
        else => isContextualArgExpr(checker, expr) or
            (expr.* == .call and isUnresolvedGenericNominal(checker.db, prev_ty)),
    };
}

/// 判定实参表达式是否必须依据目标形参类型完成窄化或参数注入（延迟综合、候选改进与最终重检共用同一判定）。
fn isContextualArgExpr(checker: *checker_mod.ItemChecker, expr: *const common.HirExpr) bool {
    return switch (expr.*) {
        .lambda, .array_lit, .tuple_lit, .if_expr, .match_expr => true,
        .call => isGenericCtorCall(checker, expr) or isBuiltinContextualCtorCall(checker, expr),
        else => false,
    };
}

/// 判定表达式是否为泛型构造器调用；此类调用需要外层形参提供构造类型的类型实参。
fn isGenericCtorCall(checker: *checker_mod.ItemChecker, expr: *const common.HirExpr) bool {
    const c = switch (expr.*) {
        .call => |call| call,
        else => return false,
    };
    const p = switch (c.callee.*) {
        .path => |path| path,
        else => return false,
    };
    const key: common.HirKey = .{ .item = checker.global_item.item, .hir = p.id };
    if (checker.resolve_data.early_bindings.get(key)) |sym| {
        if (sym == .def) {
            if (ctorOwnerIsGeneric(checker.db, sym.def)) return true;
        }
    }
    if (p.segments.len == 0) return false;
    const name_id = checker.db.strings.intern(p.segments[p.segments.len - 1].name.text) catch return false;
    if (checker.pkg_state.enum_ctors.get(name_id)) |ctors| {
        for (ctors) |ctor| if (ctorOwnerIsGeneric(checker.db, ctor)) return true;
    }
    for (checker.pkg_state.lookupImportedEnumCtors(name_id)) |ctor| {
        if (ctorOwnerIsGeneric(checker.db, ctor)) return true;
    }
    return false;
}

/// 判定表达式是否为无显式类型实参、且元素类型实参可由外层形参补全的内建类型构造调用
/// （`CPointer(x)` 与 `RawArray(...)`）：其元素类型由外层形参（`CPointer<T>` / `RawArray<T>`）提供。
///
/// 种类按 `$builtin` 目录的 `type_specs` 判定，不依赖逐个名称的比较。
fn isBuiltinContextualCtorCall(checker: *checker_mod.ItemChecker, expr: *const common.HirExpr) bool {
    const c = switch (expr.*) {
        .call => |call| call,
        else => return false,
    };
    const p = switch (c.callee.*) {
        .path => |path| path,
        else => return false,
    };
    if (p.segments.len != 1) return false;
    const seg = p.segments[0];
    if (seg.name.is_raw or seg.type_args.len != 0) return false;
    const key: common.HirKey = .{ .item = checker.global_item.item, .hir = p.id };
    if (checker.resolve_data.early_bindings.get(key) != null) return false;
    if (checker.resolve_data.early_overloads.get(key) != null) return false;
    const kind = builtin_catalog_mod.typeKindByName(seg.name.text) orelse return false;
    return switch (kind) {
        .cpointer, .raw_array => true,
        .varray, .cstring, .cfunc => false,
    };
}

/// 判定声明是否为泛型类/结构/枚举的构造器（含枚举变体）；返回其所属类型是否声明了类型形参。
fn ctorOwnerIsGeneric(db: *db_mod.Database, def_id: DefId) bool {
    const entry = db.getDef(def_id) catch return false;
    const owner_def: DefId = switch (entry.kind) {
        .class_, .struct_, .enum_ => def_id,
        .enum_variant => entry.owner orelse return false,
        else => return false,
    };
    const nh = db.nominalHeaderOf(owner_def) catch return false;
    return nh.type_params.len > 0;
}

/// 判定 `ty` 是否为尚未确定类型实参的名义类型，此类构造结果需要按外层形参类型重新检查。
fn isUnresolvedGenericNominal(db: *db_mod.Database, ty: TypeId) bool {
    if (db.types.hasErr(ty) or db.types.hasQuest(ty)) return true;
    if (db.types.get(ty) != .nominal) return false;
    const nom = db.types.get(ty).nominal;
    if (db.types.getList(nom.args).len > 0) return false;
    const nh = db.nominalHeaderOf(nom.def) catch return false;
    return nh.type_params.len > 0;
}

/// 针对无限定名称查找未命中常规声明时，按 `(name, arg_count)` 搜索并按外层目标类型过滤无限定枚举构造器候选。
/// 返回切片由调用者传入的 `alloc` 分配，结束后须由调用者通过 `alloc.free` 释放。
pub fn findEnumSugarCandidates(
    checker: *checker_mod.ItemChecker,
    alloc: std.mem.Allocator,
    name: InternedId,
    arg_count: ?usize,
    type_arg_count: ?usize,
    expected_ty: ?TypeId,
) PlatformError![]DefId {
    const db = checker.db;
    const rd = checker.resolve_data;

    var local_pkg_hits: std.ArrayListUnmanaged(DefId) = .empty;
    defer local_pkg_hits.deinit(alloc);
    var imported_hits: std.ArrayListUnmanaged(DefId) = .empty;
    defer imported_hits.deinit(alloc);

    // 1. 当前包内枚举构造器
    if (checker.pkg_state.enum_ctors.get(name)) |ctors| {
        for (ctors) |cdef| {
            if (try matchEnumCtorArity(db, cdef, arg_count, type_arg_count)) {
                try local_pkg_hits.append(alloc, cdef);
            }
        }
    }

    // 2. 包内任一文件显式导入的枚举类型展开构造器（包级可见）
    for (checker.pkg_state.lookupImportedEnumCtors(name)) |cdef| {
        if (try matchEnumCtorArity(db, cdef, arg_count, type_arg_count)) {
            try imported_hits.append(alloc, cdef);
        }
    }

    // 3. 当前文件显式导入的枚举类型（含别名导入与指向枚举的类型别名）展开构造器
    var enum_imp_it = rd.explicit_imports.valueIterator();
    while (enum_imp_it.next()) |entries| {
        for (entries.*) |exp| {
            const enum_def = (try db.enumDeclOf(exp.def)) orelse continue;
            const enum_entry = db.getDef(enum_def) catch |err| switch (err) {
                error.FileCompacted => return err,
                else => continue,
            };
            for (enum_entry.members) |m_def| {
                const me = db.getDef(m_def) catch |err| switch (err) {
                    error.FileCompacted => return err,
                    else => continue,
                };
                if (me.kind != .enum_variant or me.name != name) continue;
                if (try matchEnumCtorArity(db, m_def, arg_count, type_arg_count)) {
                    try imported_hits.append(alloc, m_def);
                }
            }
        }
    }

    // 4. 通配符导入包（含 std.core 的 Some/None）
    for (rd.glob_import_pkgs) |gp| {
        const ps = db.packageState(gp) catch |err| switch (err) {
            error.FileCompacted => return err,
            else => continue,
        };
        if (ps.enum_ctors.get(name)) |ctors| {
            for (ctors) |cdef| {
                if (try matchEnumCtorArity(db, cdef, arg_count, type_arg_count)) {
                    try imported_hits.append(alloc, cdef);
                }
            }
        }
    }

    // 有期望类型时合并筛选；无期望类型时当前包优先
    var pool: std.ArrayListUnmanaged(DefId) = .empty;
    errdefer pool.deinit(alloc);
    if (expected_ty) |raw_exp| {
        const raw_owner: ?DefId = if (db.types.get(raw_exp) == .nominal) db.types.get(raw_exp).nominal.def else null;
        const unboxed = db.types.unboxOption(raw_exp);
        const unboxed_owner: ?DefId = if (db.types.get(unboxed) == .nominal) db.types.get(unboxed).nominal.def else null;
        var preferred: ?DefId = null;
        if (raw_owner) |ro| {
            search: for ([_][]const DefId{ local_pkg_hits.items, imported_hits.items }) |group| {
                for (group) |cdef| {
                    const entry = db.getDef(cdef) catch continue;
                    if (entry.owner != null and DefId.eql(entry.owner.?, ro)) {
                        preferred = ro;
                        break :search;
                    }
                }
            }
        }
        if (preferred == null) {
            if (unboxed_owner) |uo| {
                search: for ([_][]const DefId{ local_pkg_hits.items, imported_hits.items }) |group| {
                    for (group) |cdef| {
                        const entry = db.getDef(cdef) catch continue;
                        if (entry.owner != null and DefId.eql(entry.owner.?, uo)) {
                            preferred = uo;
                            break :search;
                        }
                    }
                }
            }
        }
        for ([_][]const DefId{ local_pkg_hits.items, imported_hits.items }) |group| {
            for (group) |cdef| {
                const entry = db.getDef(cdef) catch continue;
                if (preferred == null or (entry.owner != null and DefId.eql(entry.owner.?, preferred.?))) {
                    try pool.append(alloc, cdef);
                }
            }
        }
    }
    if (pool.items.len == 0) {
        if (local_pkg_hits.items.len > 0) {
            try pool.appendSlice(alloc, local_pkg_hits.items);
        } else {
            try pool.appendSlice(alloc, imported_hits.items);
        }
    }
    var seen: std.AutoHashMapUnmanaged(DefId, void) = .empty;
    defer seen.deinit(alloc);
    var unique: std.ArrayListUnmanaged(DefId) = .empty;
    errdefer unique.deinit(alloc);
    for (pool.items) |cdef| {
        if (seen.contains(cdef)) continue;
        try seen.put(alloc, cdef, {});
        try unique.append(alloc, cdef);
    }
    pool.deinit(alloc);
    return unique.toOwnedSlice(alloc);
}

/// 校验枚举构造器是否匹配期望的实参个数（无参枚举构造器 `arg_count == null` 或 `0`）。
fn matchEnumCtorArity(db: *db_mod.Database, cdef: DefId, arg_count: ?usize, type_arg_count: ?usize) PlatformError!bool {
    const ce = db.getDef(cdef) catch |err| switch (err) {
        error.FileCompacted => return err,
        else => return false,
    };
    if (type_arg_count) |need| {
        const owner = ce.owner orelse return false;
        const nh = db.nominalHeaderOf(owner) catch |err| switch (err) {
            error.FileCompacted => return err,
            else => return false,
        };
        if (nh.type_params.len != need) return false;
    }
    const ps = db.packageState(cdef.pkg) catch |err| switch (err) {
        error.FileCompacted => return err,
        else => return false,
    };
    if (ps.callable_headers.get(cdef.idx)) |sig| {
        return if (arg_count) |n| sig.params.len == n else sig.params.len == 0;
    }
    return arg_count == null or arg_count.? == 0;
}

/// 测试辅助：断言诊断列表为空，否则打印全部诊断并返回失败。
fn expectNoDiags(label: []const u8, diags: []const common.Diagnostic) !void {
    if (diags.len == 0) return;
    std.debug.print("\n{s}（{d} 条诊断）\n", .{ label, diags.len });
    for (diags) |d| std.debug.print("  - [{d}..{d}] {s}: {s}\n", .{ d.range.start, d.range.end, @tagName(d.severity), d.message });
    return error.TestUnexpectedDiags;
}

test "泛型构造器按元组字面量逐元素反推类型实参（无期望返回类型）" {
    const gpa = std.testing.allocator;
    var db = try db_mod.Database.init(gpa, .{});
    defer db.deinit();

    const lib_src =
        \\package fix7.tuple
        \\
        \\public struct TupleWrapper2<T0, T1> {
        \\    public TupleWrapper2(public let tuple: (T0, T1)) {}
        \\}
    ;
    const use_src =
        \\package fix7.tuple.use
        \\
        \\import fix7.tuple.*
        \\
        \\public func inferPair(t0: Int64, t1: String) {
        \\    let w = TupleWrapper2((t0, t1))
        \\    w
        \\}
    ;
    const f_lib = try db.addWorkspaceFile("/fix7/tuple/lib.cj", lib_src, .{});
    const f_use = try db.addWorkspaceFile("/fix7/tuple/use.cj", use_src, .{});
    const diags = try db.allDiagnostics(gpa, f_use);
    defer gpa.free(diags);
    try expectNoDiags("跨包元组构造器推断", diags);

    const lib_pkg = try db.packageOfFile(f_lib);
    const lib_ps = try db.packageState(lib_pkg);
    const s_wrapper = try db.strings.intern("TupleWrapper2");
    const wrapper_def = lib_ps.lookupTop(s_wrapper)[0].def;

    const use_pkg = try db.packageOfFile(f_use);
    const use_ps = try db.packageState(use_pkg);
    const s_infer = try db.strings.intern("inferPair");
    const infer_def = use_ps.lookupTop(s_infer)[0].def;

    const expected = try db.types.intern(.{ .nominal = .{
        .def = wrapper_def,
        .args = try db.types.internList(&.{ TypeInterner.int64_ty, try db.types.internString() }),
    } });
    try std.testing.expectEqual(expected, try db.returnTypeOf(infer_def));
}
