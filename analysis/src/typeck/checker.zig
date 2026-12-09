// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 顶层声明项双向类型检查、晚绑定决议与按需省略类型推导（`typeCheckItem`、`ItemChecker`）。

const std = @import("std");
const common = @import("common");
const frontend = @import("frontend");
const ids = @import("../ids.zig");
const diag_specs = @import("../diag/Specs.zig");
const DiagId = @import("../diag/Ids.zig").Id;
const file_state_mod = @import("../db/FileState.zig");
const pkg_state_mod = @import("../db/PackageState.zig");
const db_mod = @import("../db/Database.zig");
const scope_mod = @import("../resolve/scope.zig");
const file_resolve_mod = @import("../resolve/file.zig");
const access_mod = @import("../resolve/access.zig");
const package_mod = @import("../resolve/package.zig");
const type_interner_mod = @import("../interner/TypeInterner.zig");
const when_mod = @import("../platform/When.zig");
const context_mod = @import("Context.zig");
const flow_mod = @import("Flow.zig");
const capture_mod = @import("Capture.zig");
const const_domain_mod = @import("ConstDomain.zig");
const const_rules_mod = @import("../const/Rules.zig");
const member_lookup = @import("MemberLookup.zig");
const operators_mod = @import("Operators.zig");
const type_apply_mod = @import("TypeApply.zig");
const subtype_mod = @import("subtype.zig");
const join_meet_mod = @import("join_meet.zig");
const literal_mod = @import("literal.zig");
const overload_mod = @import("overload.zig");
const lambda_mod = @import("lambda.zig");
const builtin_expr_mod = @import("builtin_expr.zig");
const builtin_type_mod = @import("builtin_type.zig");

const AccessContext = ids.AccessContext;
const CallableFrame = context_mod.CallableFrame;
const Database = db_mod.Database;
const DefId = ids.DefId;
const EarlyCandidate = scope_mod.EarlyCandidate;
const ExtendEntry = pkg_state_mod.ExtendEntry;
const FileResolveData = scope_mod.FileResolveData;
const GlobalItemId = ids.GlobalItemId;
const InferredDep = db_mod.InferredDep;
const InternedId = ids.InternedId;
const LocalSymId = ids.LocalSymId;
const PackageState = pkg_state_mod.PackageState;
const PlatformError = file_state_mod.PlatformError;
const PrimKind = ids.PrimKind;
const ReferenceKind = ids.ReferenceKind;
const ResolvedIdentOccurrence = scope_mod.ResolvedIdentOccurrence;
const SymbolRef = ids.SymbolRef;
const TypeId = ids.TypeId;
const TypeInterner = type_interner_mod.TypeInterner;
const TypeListId = ids.TypeListId;

/// 调用表达式的接收者分类（用于静态/实例匹配与 `mut` 接收者可变性检查）。
const CallReceiverKind = enum(u8) {
    none,
    type_name,
    instance,
    this_or_super,
};

/// 表达式综合推导位置标记（与 `cangjie_compiler` 的 `SynPos` 一致）。
pub const SynPos = enum(u8) {
    none,
    expr_arg,
    /// 语句或 `Unit` 目标位置：`if`/`try` 分支值不参与消费，整体类型为 `Unit`。
    unused,
    /// 语句块末尾表达式位置。
    implicit_return,
    /// 赋值左值位置。
    left_value,
};

/// 跨项对外引用边（供 `references`、`rename`、`callHierarchy` 与静态检查使用）。
pub const OutgoingSymbolRef = struct {
    target: DefId,
    range: common.TextRange,
    kind: ReferenceKind,
};

/// 单个顶层声明项类型检查与晚绑定的不可变只读产物（分配于 `FileQueryState.sema_arena`）。
pub const ItemTypeckData = struct {
    global_item: GlobalItemId,
    file_version: u32,
    /// 记录最后一次核验 `inferred_deps` 通过时的 `Database.revision`。
    verified_revision: u64,

    /// 长度等于 `LoweredItem.nodes.len`，按 `HirId.index()` 以 `O(1)` 查询项内任意节点的最终 `TypeId`。
    node_types: []const TypeId,
    /// 晚绑定决议出的节点目标（成员字段/方法、重载函数、运算符重载、无限定枚举构造器）。
    late_bindings: std.AutoHashMapUnmanaged(common.HirId, SymbolRef) = .empty,
    /// 泛型调用或构造表达式推导出的最终类型参数列表（按调用点 `HirId` 查询）。
    instantiated_type_args: std.AutoHashMapUnmanaged(common.HirId, TypeListId) = .empty,
    /// 本项内全部晚绑定段级定位记录（按 `range.start` 升序）。
    late_occurrences: []const ResolvedIdentOccurrence = &.{},
    /// 按目标 `DefId` 记录的对外引用边。
    outgoing_refs: []const OutgoingSymbolRef = &.{},
    /// 检查本项期间实际观测过的跨项省略类型推导依赖列表。
    inferred_deps: []const InferredDep = &.{},
    diagnostics: []const common.Diagnostic = &.{},

    /// 按项内 `HirId` 在 `O(1)` 时间内获取节点类型。
    pub inline fn typeOf(self: *const ItemTypeckData, hir: common.HirId) ?TypeId {
        const idx = hir.index();
        return if (idx < self.node_types.len) self.node_types[idx] else null;
    }
};

/// 单个顶层声明项的双向类型检查器上下文。
pub const ItemChecker = struct {
    db: *Database,
    arena: std.mem.Allocator,
    scratch: std.heap.ArenaAllocator,
    global_item: GlobalItemId,
    resolve_data: *const FileResolveData,
    pkg_state: *const PackageState,
    lowered_item: *const frontend.LoweredItem,

    node_types: []TypeId,
    local_types: std.AutoHashMapUnmanaged(u32, TypeId) = .empty,
    local_ret_types: std.AutoHashMapUnmanaged(u32, TypeId) = .empty,
    late_bindings: std.AutoHashMapUnmanaged(common.HirId, SymbolRef) = .empty,
    instantiated_type_args: std.AutoHashMapUnmanaged(common.HirId, TypeListId) = .empty,
    late_occurrences: std.ArrayListUnmanaged(ResolvedIdentOccurrence) = .empty,
    outgoing_refs: std.ArrayListUnmanaged(OutgoingSymbolRef) = .empty,
    inferred_deps: std.ArrayListUnmanaged(InferredDep) = .empty,
    diagnostics: std.ArrayListUnmanaged(common.Diagnostic) = .empty,

    /// 当前所处的调用上下文帧（统一承载静态性、可变性、unsafe、const、构造器与封闭容器信息）。
    frame: *const CallableFrame = &context_mod.root_frame,
    /// 当前是否位于期望类型为 `CFunc` 的 lambda 体内，以及该 lambda 体的源码区间（用于区分自身形参与捕获外层变量）。
    cfunc_lambda_range: ?common.TextRange = null,
    /// 当前是否处于可选链接收者中间求值过程（仅在最外层包裹唯一一层 `Option`）。
    in_optional_chain: bool = false,
    /// 当前被检查可调用体的返回类型目标（`null` 表示正在推导省略返回类型）。
    current_expected_ret: ?TypeId = null,
    /// 当前省略返回类型函数体收集到的全部 `return` 表达式类型。
    collected_returns: ?*std.ArrayListUnmanaged(TypeId) = null,
    /// 当前正在推导省略返回类型的包级函数或方法定义与声明区间（用于检测无标注递归并产生诊断）。
    current_inferring_ret_def: ?DefId = null,
    current_inferring_ret_range: common.TextRange = common.TextRange.zero,
    /// 当前正在推导省略类型的包级变量或字段定义与声明区间（用于检测循环初始化并产生诊断）。
    current_inferring_var_def: ?DefId = null,
    current_inferring_var_range: common.TextRange = common.TextRange.zero,
    /// 当前正在推导省略返回类型的局部函数符号与声明区间。
    current_inferring_local_fn: ?LocalSymId = null,
    current_inferring_local_range: common.TextRange = common.TextRange.zero,
    /// 标记当前正在推导的声明是否已发射过递归截断诊断，避免单函数体内多次递归调用重复报错。
    reported_infer_cycle: bool = false,
    /// 当前是否正处于函数实参位置的 Lambda 检查深度。
    in_func_arg_lambda_depth: u32 = 0,
    /// 管道 `lhs |> rhs(...)` 中右操作数调用表达式的目标函数类型（仅用于约束被调用者，不参与调用结果期望类型）。
    pipeline_callee_expected: ?TypeId = null,
    /// 管道左侧已综合出的类型，供合成调用复用，避免左操作数二次综合。
    pipeline_lhs_ty: ?TypeId = null,
    /// 当前是否在循环体内（检查 `break`/`continue`）。
    loop_depth: u32 = 0,
    /// 是否处于重载候选试探阶段（按形参类型重检实参时抑制试探产生的重复诊断）。
    suppressing_diags: bool = false,
    /// 当前控制流路径上已确定初始化的未初始化 `let` 局部符号下标（升序唯一）。
    initialized_lets: std.ArrayListUnmanaged(u32) = .empty,
    /// 当前项内未初始化 `let` 局部符号的声明节点到 `resolve_data.locals` 下标的映射。
    uninit_let_locals: std.AutoHashMapUnmanaged(common.HirId, u32) = .empty,
    /// 当前检查体内的局部常量与区间抽象域。
    const_domain: const_domain_mod.DomainEnv = .{},

    /// 初始化项级检查器；返回后须调用 `deinit` 释放临时缓冲。
    pub fn init(
        db: *Database,
        arena: std.mem.Allocator,
        global_item: GlobalItemId,
        resolve_data: *const FileResolveData,
        pkg_state: *const PackageState,
        lowered_item: *const frontend.LoweredItem,
    ) std.mem.Allocator.Error!ItemChecker {
        const extra_hir_count = resolve_data.item_extra_hir_counts.get(global_item.item) orelse 0;
        const node_count = @max(lowered_item.nodes.len, @as(usize, extra_hir_count));
        const node_types = try arena.alloc(TypeId, node_count);
        @memset(node_types, TypeInterner.err_ty);
        var uninit_let_locals: std.AutoHashMapUnmanaged(common.HirId, u32) = .empty;
        errdefer uninit_let_locals.deinit(db.gpa);
        for (resolve_data.locals, 0..) |loc, i| {
            if (!loc.is_uninitialized_let) continue;
            if (loc.decl_key.item != global_item.item) continue;
            try uninit_let_locals.put(db.gpa, loc.decl_key.hir, @intCast(i));
        }
        return .{
            .db = db,
            .arena = arena,
            .scratch = .init(db.gpa),
            .global_item = global_item,
            .resolve_data = resolve_data,
            .pkg_state = pkg_state,
            .lowered_item = lowered_item,
            .node_types = node_types,
            .uninit_let_locals = uninit_let_locals,
        };
    }

    /// 释放检查器内部临时容器（写入 `arena` 的只读产物不在此释放）。
    pub fn deinit(self: *ItemChecker) void {
        self.local_types.deinit(self.db.gpa);
        self.local_ret_types.deinit(self.db.gpa);
        self.initialized_lets.deinit(self.db.gpa);
        self.uninit_let_locals.deinit(self.db.gpa);
        self.const_domain.deinit(self.db.gpa);
        self.scratch.deinit();
    }

    /// 返回当前所在函数/方法声明上的 `@Overflow*` 溢出策略（默认返回 `.default`）。
    pub fn currentOverflowStrategy(self: *const ItemChecker) pkg_state_mod.OverflowStrategy {
        const def_id = self.frame.def orelse return .default;
        const entry = self.db.getDef(def_id) catch return .default;
        return entry.annotation.overflow;
    }

    /// 写入指定项内 `HirId` 的最终语义类型。
    pub inline fn setNodeType(self: *ItemChecker, hir: common.HirId, ty: TypeId) void {
        const idx = hir.index();
        if (idx < self.node_types.len) {
            self.node_types[idx] = ty;
        }
    }

    /// 读取指定项内 `HirId` 当前已推导的语义类型（尚未推导时为 `null`）。
    pub inline fn nodeTypeOf(self: *const ItemChecker, hir: common.HirId) ?TypeId {
        const idx = hir.index();
        return if (idx < self.node_types.len) self.node_types[idx] else null;
    }

    /// 判定未初始化 `let` 局部符号是否已在当前路径完成初始化。
    fn isInitializedLet(self: *const ItemChecker, idx: u32) bool {
        for (self.initialized_lets.items) |item| {
            if (item == idx) return true;
            if (item > idx) return false;
        }
        return false;
    }

    /// 标记未初始化 `let` 局部符号已在当前路径完成初始化（保持下标升序唯一）。
    fn markInitializedLet(self: *ItemChecker, idx: u32) std.mem.Allocator.Error!void {
        var pos: usize = 0;
        while (pos < self.initialized_lets.items.len) : (pos += 1) {
            const item = self.initialized_lets.items[pos];
            if (item == idx) return;
            if (item > idx) break;
        }
        try self.initialized_lets.insert(self.db.gpa, pos, idx);
    }

    /// 清除未初始化 `let` 局部符号的初始化标记（重新声明使其回到未初始化状态）。
    fn unmarkInitializedLet(self: *ItemChecker, idx: u32) void {
        for (self.initialized_lets.items, 0..) |item, pos| {
            if (item != idx) continue;
            _ = self.initialized_lets.orderedRemove(pos);
            return;
        }
    }

    /// 按声明模式清除重新声明的未初始化 `let` 初始化标记。
    fn resetDeclaredLets(self: *ItemChecker, pat: *const common.HirPattern) void {
        switch (pat.*) {
            .binding => |bp| self.resetDeclaredLet(bp.id),
            .typed => |tp| if (tp.name != null) self.resetDeclaredLet(tp.id),
            .tuple => |tp| {
                for (tp.elements) |*el| self.resetDeclaredLets(el);
            },
            .enum_ => |ep| {
                for (ep.args) |*arg| self.resetDeclaredLets(arg);
            },
            .except_type, .command_type => |cp| if (cp.name != null) self.resetDeclaredLet(cp.id),
            .const_, .wildcard => {},
        }
    }

    /// 按声明 `HirId` 清除对应未初始化 `let` 的初始化标记（非未初始化 `let` 不处理）。
    fn resetDeclaredLet(self: *ItemChecker, hir: common.HirId) void {
        if (self.uninit_let_locals.get(hir)) |idx| self.unmarkInitializedLet(idx);
    }

    /// 复制当前未初始化 `let` 初始化状态为快照。
    pub fn snapshotInitializedLets(self: *ItemChecker, alloc: std.mem.Allocator) std.mem.Allocator.Error![]u32 {
        return alloc.dupe(u32, self.initialized_lets.items);
    }

    /// 用快照覆盖当前未初始化 `let` 初始化状态。
    pub fn restoreInitializedLets(self: *ItemChecker, snapshot: []const u32) std.mem.Allocator.Error!void {
        self.initialized_lets.clearRetainingCapacity();
        try self.initialized_lets.appendSlice(self.db.gpa, snapshot);
    }

    /// 将当前初始化状态与另一分支状态按交集合并：两条路径都必须完成初始化才算确定初始化。
    fn mergeInitializedLets(self: *ItemChecker, other: []const u32) std.mem.Allocator.Error!void {
        var merged: std.ArrayListUnmanaged(u32) = .empty;
        defer merged.deinit(self.db.gpa);
        for (self.initialized_lets.items) |item| {
            for (other) |candidate| {
                if (candidate != item) continue;
                try merged.append(self.db.gpa, item);
                break;
            }
        }
        self.initialized_lets.clearRetainingCapacity();
        try self.initialized_lets.appendSlice(self.db.gpa, merged.items);
    }

    /// 预扫描循环体，把循环体内任意位置赋值的未初始化 `let` 标记为已初始化，
    /// 以便循环体分析能发现第二次迭代对同一 `let` 的重复赋值。
    pub fn markLetsAssignedInLoop(self: *ItemChecker, blk: *const common.BlockExpr) PlatformError!void {
        for (blk.stmts) |*stmt| {
            switch (stmt.*) {
                .binding => |b| {
                    if (b.init) |ie| try self.markLetsAssignedInExpr(ie);
                },
                .expr => |es| try self.markLetsAssignedInExpr(es.value),
                .item => {},
            }
        }
        if (blk.tail) |tail| try self.markLetsAssignedInExpr(tail);
    }

    /// 递归预扫描表达式中的普通赋值，标记目标为未初始化 `let` 的局部符号。
    fn markLetsAssignedInExpr(self: *ItemChecker, expr: *const common.HirExpr) PlatformError!void {
        switch (expr.*) {
            .assign => |asg| {
                if (asg.op == .assign and asg.lhs.* == .path) {
                    const binding = self.resolve_data.early_bindings.get(.{ .item = self.global_item.item, .hir = asg.lhs.path.id });
                    if (binding != null and binding.? == .local) {
                        const loc = self.resolve_data.getLocal(binding.?.local.idx);
                        if (loc != null and loc.?.is_uninitialized_let) try self.markInitializedLet(binding.?.local.idx);
                    }
                }
                try self.markLetsAssignedInExpr(asg.lhs);
                try self.markLetsAssignedInExpr(asg.rhs);
            },
            .block => |*b| try self.markLetsAssignedInLoop(b),
            .if_expr => |ie| {
                try self.markLetsAssignedInCondition(ie.condition);
                try self.markLetsAssignedInLoop(ie.then_branch);
                if (ie.else_branch) |eb| try self.markLetsAssignedInExpr(eb);
            },
            .while_expr => |we| {
                try self.markLetsAssignedInCondition(we.condition);
                try self.markLetsAssignedInLoop(we.body);
            },
            .do_while_expr => |dw| {
                try self.markLetsAssignedInLoop(dw.body);
                try self.markLetsAssignedInExpr(dw.condition);
            },
            .for_in_expr => |fi| {
                try self.markLetsAssignedInExpr(fi.iterable);
                if (fi.guard) |g| try self.markLetsAssignedInExpr(g);
                try self.markLetsAssignedInLoop(fi.body);
            },
            .match_expr => |me| {
                if (me.selector) |sel| try self.markLetsAssignedInExpr(sel);
                for (me.cases) |mc| {
                    switch (mc) {
                        .pattern => |pc| {
                            if (pc.guard) |g| try self.markLetsAssignedInExpr(g);
                            try self.markLetsAssignedInLoop(pc.body);
                        },
                        .expr => |ec| {
                            if (ec.value.* != .wildcard) try self.markLetsAssignedInExpr(ec.value);
                            try self.markLetsAssignedInLoop(ec.body);
                        },
                    }
                }
            },
            .try_expr => |te| {
                try self.markLetsAssignedInLoop(te.body);
                for (te.clauses) |cl| {
                    switch (cl) {
                        .catch_ => |cc| try self.markLetsAssignedInLoop(cc.body),
                        .handle => |hc| try self.markLetsAssignedInLoop(hc.body),
                    }
                }
                if (te.finally) |fin| try self.markLetsAssignedInLoop(fin);
            },
            .synchronized => |sy| try self.markLetsAssignedInLoop(sy.body),
            .unsafe => |us| try self.markLetsAssignedInLoop(us.body),
            .call => |c| {
                try self.markLetsAssignedInExpr(c.callee);
                for (c.args) |arg| try self.markLetsAssignedInExpr(arg.value);
                if (c.trailing_lambda) |tl| try self.markLetsAssignedInExpr(tl);
            },
            .field => |f| try self.markLetsAssignedInExpr(f.base),
            .optional => |o| try self.markLetsAssignedInExpr(o.operand),
            .index => |idx| {
                try self.markLetsAssignedInExpr(idx.base);
                for (idx.indices) |*i| try self.markLetsAssignedInExpr(i);
            },
            .inc_dec => |id_expr| try self.markLetsAssignedInExpr(id_expr.operand),
            .unary => |u| try self.markLetsAssignedInExpr(u.operand),
            .binary => |b| {
                try self.markLetsAssignedInExpr(b.lhs);
                try self.markLetsAssignedInExpr(b.rhs);
            },
            .let_destructor => |ld| try self.markLetsAssignedInExpr(ld.value),
            .range_expr => |r| {
                if (r.start) |s| try self.markLetsAssignedInExpr(s);
                if (r.end) |e| try self.markLetsAssignedInExpr(e);
                if (r.step) |st| try self.markLetsAssignedInExpr(st);
            },
            .is_expr => |is_e| try self.markLetsAssignedInExpr(is_e.operand),
            .as_expr => |as_e| try self.markLetsAssignedInExpr(as_e.operand),
            .type_conv => |tc| try self.markLetsAssignedInExpr(tc.value),
            .varray => |va| {
                for (va.args) |arg| try self.markLetsAssignedInExpr(arg.value);
                if (va.trailing_lambda) |tl| try self.markLetsAssignedInExpr(tl);
            },
            .tuple_lit => |t| {
                for (t.elements) |*el| try self.markLetsAssignedInExpr(el);
            },
            .array_lit => |al| {
                for (al.elements) |el| try self.markLetsAssignedInExpr(el.value);
            },
            .str_interp => |si| {
                for (si.parts) |part| {
                    if (part == .interpolation) try self.markLetsAssignedInLoop(part.interpolation.body);
                }
            },
            .spawn => |sp| {
                if (sp.context) |ctx_e| try self.markLetsAssignedInExpr(ctx_e);
                try self.markLetsAssignedInExpr(sp.task);
            },
            .throw_expr => |th| try self.markLetsAssignedInExpr(th.value),
            .return_expr => |ret| if (ret.value) |v| try self.markLetsAssignedInExpr(v),
            .perform => |pf| try self.markLetsAssignedInExpr(pf.value),
            .resume_expr => |re| {
                if (re.value) |v| try self.markLetsAssignedInExpr(v);
                if (re.modifier_value) |mv| try self.markLetsAssignedInExpr(mv);
            },
            .if_available => |ia| {
                for (ia.args) |arg| try self.markLetsAssignedInExpr(arg.value);
            },
            .quote => |q| {
                for (q.parts) |part| {
                    if (part == .interpolation) try self.markLetsAssignedInExpr(part.interpolation);
                }
            },
            .lambda => {},
            else => {},
        }
    }

    /// 预扫描条件表达式中的普通赋值（`let` 解构只遍历右侧被解构表达式）。
    fn markLetsAssignedInCondition(self: *ItemChecker, cond: *const common.HirExpr) PlatformError!void {
        if (cond.* == .let_destructor) {
            try self.markLetsAssignedInExpr(cond.let_destructor.value);
            return;
        }
        try self.markLetsAssignedInExpr(cond);
    }

    /// 记录局部符号声明 `HirId` 对应的推导类型（同步映射至 `LocalSymbol.id.idx`）。
    pub fn setLocalTypeByDeclHir(self: *ItemChecker, decl_hir: common.HirId, ty: TypeId) std.mem.Allocator.Error!void {
        const key: common.HirKey = .{ .item = self.global_item.item, .hir = decl_hir };
        for (self.resolve_data.locals) |loc| {
            if (common.HirKey.eql(loc.decl_key, key)) {
                try self.local_types.put(self.db.gpa, loc.id.idx, ty);
            }
        }
    }

    /// 获取局部符号当前已知类型（优先推导结果，其次显式注解，局部函数返回对应 `FuncTy`）。
    pub fn getLocalType(self: *ItemChecker, loc_id: LocalSymId) PlatformError!TypeId {
        if (self.local_types.get(loc_id.idx)) |ty| return ty;
        const loc = self.resolve_data.getLocal(loc_id.idx) orelse return TypeInterner.err_ty;
        if (loc.annotated_ty) |aty| return aty;
        if (loc.kind == .func_) {
            if (loc.callable_sig_idx) |sidx| {
                if (self.resolve_data.getLocalCallable(sidx)) |sig| {
                    return try self.funcTypeFromCallableSig(sig, self.local_ret_types.get(loc_id.idx));
                }
            }
        }
        return TypeInterner.err_ty;
    }

    /// 获取局部函数的返回类型（显式返回类型或已推导返回类型）。
    pub fn getLocalReturnType(self: *ItemChecker, loc_id: LocalSymId) PlatformError!TypeId {
        if (self.local_ret_types.get(loc_id.idx)) |r| return r;
        const loc = self.resolve_data.getLocal(loc_id.idx) orelse return TypeInterner.err_ty;
        if (loc.callable_sig_idx) |sidx| {
            if (self.resolve_data.getLocalCallable(sidx)) |sig| {
                if (sig.explicit_ret) |er| return er;
            }
        }
        if (self.current_inferring_local_fn) |cur_loc| {
            if (LocalSymId.eql(cur_loc, loc_id)) {
                if (!self.reported_infer_cycle) {
                    self.reported_infer_cycle = true;
                    try self.emitDiag(self.current_inferring_local_range, .err, "无显式返回类型标注的递归局部函数无法推导返回类型");
                }
                return TypeInterner.err_ty;
            }
        }
        return TypeInterner.unit_ty;
    }

    /// 按诊断规则 `id` 发射一条类型检查诊断，严重级别与稳定名称统一由 `Specs` 提供。
    pub fn emitId(
        self: *ItemChecker,
        range: common.TextRange,
        id: DiagId,
    ) std.mem.Allocator.Error!void {
        if (self.suppressing_diags) return;
        const spec = diag_specs.get(id);
        try self.diagnostics.append(self.arena, .{
            .id = spec.name,
            .file = self.global_item.file,
            .range = range,
            .severity = spec.severity,
            .source = .typeck,
            .message = spec.template,
        });
    }

    /// 按指定诊断规则 `id` 与自定义消息发射一条类型检查诊断。
    pub fn emitDiagWithId(
        self: *ItemChecker,
        id: DiagId,
        range: common.TextRange,
        message: []const u8,
    ) std.mem.Allocator.Error!void {
        if (self.suppressing_diags) return;
        const spec = diag_specs.get(id);
        try self.diagnostics.append(self.arena, .{
            .id = spec.name,
            .file = self.global_item.file,
            .range = range,
            .severity = spec.severity,
            .source = .typeck,
            .message = message,
        });
    }

    /// 发射一条类型检查诊断并写入本项诊断列表（处于候选试探阶段时丢弃）。
    pub fn emitDiag(
        self: *ItemChecker,
        range: common.TextRange,
        severity: common.Severity,
        message: []const u8,
    ) std.mem.Allocator.Error!void {
        if (self.suppressing_diags) return;
        const inferred = diag_specs.inferIdFromMessage(message);
        const eff_sev = if (inferred) |id|
            if (id == .sema_float_literal_too_large or id == .sema_float_literal_too_small)
                diag_specs.get(id).severity
            else
                severity
        else
            severity;
        try self.diagnostics.append(self.arena, .{
            .id = if (inferred) |id| diag_specs.get(id).name else null,
            .file = self.global_item.file,
            .range = range,
            .severity = eff_sev,
            .source = .typeck,
            .message = message,
        });
    }

    /// 判定定义是否带 `unsafe` 修饰；`@C` 与 `foreign` 函数体仍为普通上下文。
    fn defIsUnsafe(self: *ItemChecker, def: DefId) bool {
        const entry = self.db.getDef(def) catch return false;
        return entry.flags.is_unsafe;
    }

    /// 判定定义是否带 `const` 修饰。
    fn defIsConst(self: *ItemChecker, def: DefId) bool {
        const entry = self.db.getDef(def) catch return false;
        return entry.flags.is_const;
    }

    /// 在普通上下文里调用 `unsafe`、`foreign` 或 `@C` 函数时报告诊断。
    pub fn checkUnsafeCallTarget(self: *ItemChecker, range: common.TextRange, target: SymbolRef) PlatformError!void {
        if (self.frame.unsafe_ or target != .def) return;
        const entry = try self.db.getDef(target.def);
        if (entry.flags.is_unsafe or entry.flags.is_foreign or entry.flags.is_c) {
            try self.emitDiag(range, .err, "必须在 unsafe 上下文中调用");
        }
    }

    /// 判定 `recv_ty` 上名为 `member_name` 的可见成员中存在 `unsafe` 声明。
    ///
    /// 仅供绕过成员调用决议的内建快捷分支（`CPointer` 方法）使用，成员属性以引导
    /// 包或源码登记的 `DefFlags.is_unsafe` 为真源。
    fn memberIsUnsafe(self: *ItemChecker, recv_ty: TypeId, member_name: []const u8) PlatformError!bool {
        const name_id = try self.db.strings.intern(member_name);
        for (try self.collectMemberCandidates(recv_ty, name_id, false)) |cand| {
            if (cand.ref != .def) continue;
            const entry = try self.db.getDef(cand.ref.def);
            if (entry.flags.is_unsafe) return true;
        }
        return false;
    }

    /// 在普通上下文里调用 `CFunc` 函数值时报告诊断。
    fn checkUnsafeCallValue(self: *ItemChecker, range: common.TextRange, callee_ty: TypeId) PlatformError!void {
        if (self.frame.unsafe_) return;
        const raw_ty = try self.db.types.replaceIdeal(callee_ty);
        const data = self.db.types.get(raw_ty);
        if (data == .func and data.func.is_cfunc) {
            try self.emitDiag(range, .err, "必须在 unsafe 上下文中调用");
        }
    }

    /// 在未被调用的值位置上引用 `unsafe` 或 `@Intrinsic` 函数时报告诊断（两者共用该诊断文本）。
    fn checkUnsafeFunctionValue(self: *ItemChecker, range: common.TextRange, target: SymbolRef) PlatformError!void {
        if (target != .def) return;
        const entry = self.db.getDef(target.def) catch return;
        if (entry.flags.is_unsafe or entry.annotation.is_intrinsic) {
            try self.emitDiag(range, .err, "unsafe 或 @Intrinsic 函数只能被调用，不能作为值引用");
        }
    }

    /// 记录晚绑定段级定位并按需登记跨项引用边。
    pub fn recordLateRef(
        self: *ItemChecker,
        hir: ?common.HirId,
        range: common.TextRange,
        target: SymbolRef,
        kind: ReferenceKind,
    ) std.mem.Allocator.Error!void {
        if (hir) |h| {
            try self.late_bindings.put(self.arena, h, target);
        }
        if (!range.isEmpty()) {
            try self.late_occurrences.append(self.arena, .{
                .range = range,
                .target = target,
                .kind = kind,
                .owner_def = self.frame.owner,
            });
            if (target == .def) {
                try self.outgoing_refs.append(self.arena, .{
                    .target = target.def,
                    .range = range,
                    .kind = kind,
                });
            }
        }
    }

    /// 构造当前位置的访问权限上下文 `AccessContext`。
    pub fn currentAccessContext(self: *const ItemChecker) AccessContext {
        return .{
            .module_id = self.pkg_state.module_id,
            .pkg_id = self.pkg_state.pkg_id,
            .file_id = self.global_item.file,
            .enclosing_defs = self.frame.ownerSlice(),
            .is_static_context = self.frame.isStatic(),
        };
    }

    /// 查询可调用声明的返回类型，并自动向当前项的 `inferred_deps` 登记省略类型依赖。
    pub fn queryReturnType(self: *ItemChecker, def_id: DefId) PlatformError!TypeId {
        if (self.current_inferring_ret_def) |cur_def| {
            if (DefId.eql(cur_def, def_id)) {
                try self.db.cyclic_inferred_defs.put(self.db.gpa, def_id, {});
                if (!self.reported_infer_cycle) {
                    self.reported_infer_cycle = true;
                    try self.emitDiag(self.current_inferring_ret_range, .err, "无显式返回类型标注的递归函数无法推导返回类型");
                }
                return TypeInterner.err_ty;
            }
        }
        const ret = try self.db.returnTypeOf(def_id);
        const ps = self.db.packageState(def_id.pkg) catch return ret;
        if (ps.callable_headers.get(def_id.idx)) |sig| {
            if (sig.explicit_ret == null) {
                try self.inferred_deps.append(self.arena, .{
                    .def = def_id,
                    .observed_ty = ret,
                    .kind = .return_ty,
                });
            }
        }
        return ret;
    }

    /// 查询顶层或成员变量的类型，并自动向当前项的 `inferred_deps` 登记省略类型依赖。
    pub fn queryVarType(self: *ItemChecker, def_id: DefId) PlatformError!TypeId {
        if (self.current_inferring_var_def) |cur_def| {
            if (DefId.eql(cur_def, def_id)) {
                try self.db.cyclic_inferred_defs.put(self.db.gpa, def_id, {});
                if (!self.reported_infer_cycle) {
                    self.reported_infer_cycle = true;
                    try self.emitDiag(self.current_inferring_var_range, .err, "无显式类型标注的变量存在循环初始化依赖，无法推导类型");
                }
                return TypeInterner.err_ty;
            }
        }
        const ty = try self.db.varTypeOf(def_id);
        const ps = self.db.packageState(def_id.pkg) catch return ty;
        if (!ps.explicit_var_types.contains(def_id.idx)) {
            try self.inferred_deps.append(self.arena, .{
                .def = def_id,
                .observed_ty = ty,
                .kind = .var_ty,
            });
        }
        return ty;
    }

    /// 由 `CallableHeaderSig` 构造对应 `FuncTy`。
    fn funcTypeFromCallableSig(self: *ItemChecker, sig: *const pkg_state_mod.CallableHeaderSig, ret_override: ?TypeId) PlatformError!TypeId {
        const p_tys = try self.db.gpa.alloc(TypeId, sig.params.len);
        defer self.db.gpa.free(p_tys);
        for (sig.params, 0..) |p, i| p_tys[i] = p.ty;
        const p_list = try self.db.types.internList(p_tys);
        const ret = sig.explicit_ret orelse ret_override orelse switch (sig.owner) {
            .def => |d| try self.queryReturnType(d),
            .local => |l| try self.getLocalReturnType(l),
        };
        return self.db.types.intern(.{ .func = .{
            .params = p_list,
            .ret = ret,
            .is_cfunc = switch (sig.owner) {
                .def => |d| if (self.db.getDef(d)) |e| e.flags.is_foreign or e.flags.is_c else |_| false,
                .local => false,
            },
        } });
    }

    /// 综合检查表达式并返回其推导出的 `TypeId`（对应 `cangjie_compiler` 的 `Synthesize`）。
    pub fn synthExpr(self: *ItemChecker, expr: *const common.HirExpr, pos: SynPos) PlatformError!TypeId {
        // 重载候选试探只用于筛选候选，不应把试探中的 `let` 初始化状态泄漏到正式检查。
        if (self.suppressing_diags) {
            const state = try self.snapshotInitializedLets(self.scratch.allocator());
            const ty = try self.synthExprInner(expr, pos);
            try self.restoreInitializedLets(state);
            self.setNodeType(expr.id(), ty);
            return ty;
        }
        const ty = try self.synthExprInner(expr, pos);
        self.setNodeType(expr.id(), ty);
        return ty;
    }

    /// 带上下文期望类型的双向检查入口（对应 `cangjie_compiler` 的 `Check`）。
    pub fn checkExpr(self: *ItemChecker, expr: *const common.HirExpr, expected: TypeId) PlatformError!TypeId {
        if (expected == TypeInterner.err_ty or expected == TypeInterner.quest_ty) {
            return self.synthExpr(expr, .none);
        }
        // 重载候选试探只用于筛选候选，不应把试探中的 `let` 初始化状态泄漏到正式检查。
        if (self.suppressing_diags) {
            const state = try self.snapshotInitializedLets(self.scratch.allocator());
            const ty = try self.checkExprInner(expr, expected);
            try self.restoreInitializedLets(state);
            self.setNodeType(expr.id(), ty);
            return ty;
        }
        const ty = try self.checkExprInner(expr, expected);
        self.setNodeType(expr.id(), ty);
        return ty;
    }

    /// 带单字符字符串字面量隐式转换的检查入口：`'A'` 可直接初始化/赋值给 `Rune` 或 `Byte`。
    /// 编译器仅在变量声明、普通赋值与常量模式处允许该转换，函数实参等位置仍按普通 `String` 匹配。
    fn checkExprWithCharLiteral(self: *ItemChecker, expr: *const common.HirExpr, expected: TypeId) PlatformError!TypeId {
        if (expr.* == .string_lit) {
            const lit = expr.string_lit;
            if (lit.kind == .single) {
                if (frontend.lower.singleQuotedChar(lit.text)) |cp| {
                    if (self.db.types.get(expected) == .prim) {
                        const pk = self.db.types.get(expected).prim;
                        if (pk == .rune or (pk == .uint8 and cp <= 255)) {
                            self.setNodeType(lit.id, expected);
                            return expected;
                        }
                    }
                }
            }
        }
        return self.checkExpr(expr, expected);
    }

    /// `checkExpr` 内部实现：按节点类型分派向下检查、字面量窄化、Lambda 形参注入与子类型校验。
    fn checkExprInner(self: *ItemChecker, expr: *const common.HirExpr, expected: TypeId) PlatformError!TypeId {
        const db = self.db;
        const unboxed_exp = db.types.unboxOption(expected);

        switch (expr.*) {
            .int_lit => |il| {
                if (il.suffix != null) {
                    const syn = try self.synthIntLit(il);
                    try self.checkAssignable(expr.range(), syn, expected);
                    return syn;
                }
                const target_ty = switch (db.types.get(unboxed_exp)) {
                    .prim => |pk| if (pk.isInteger()) unboxed_exp else TypeInterner.int64_ty,
                    else => TypeInterner.int64_ty,
                };
                if (literal_mod.checkNumericLiteralRange(db.config.target, il.text, false, target_ty) != .ok) {
                    try self.emitDiag(il.range, .err, "整数字面量超出目标整数类型表示范围");
                }
                if (db.types.get(unboxed_exp) == .prim and db.types.get(unboxed_exp).prim.isInteger()) {
                    return expected;
                }
                try self.checkAssignable(il.range, TypeInterner.ideal_int_ty, expected);
                return target_ty;
            },
            .float_lit => |fl| {
                if (fl.suffix != null) {
                    const syn = try self.synthFloatLit(fl);
                    try self.checkAssignable(expr.range(), syn, expected);
                    return syn;
                }
                const target_ty = switch (db.types.get(unboxed_exp)) {
                    .prim => |pk| if (pk.isFloat()) unboxed_exp else TypeInterner.float64_ty,
                    else => TypeInterner.float64_ty,
                };
                const st = literal_mod.checkNumericLiteralRange(db.config.target, fl.text, false, target_ty);
                if (st == .float_overflow) {
                    try self.emitDiag(fl.range, .err, "浮点字面量超出目标浮点类型范围");
                }
                if (db.types.get(unboxed_exp) == .prim and db.types.get(unboxed_exp).prim.isFloat()) {
                    return expected;
                }
                try self.checkAssignable(fl.range, TypeInterner.ideal_float_ty, expected);
                return target_ty;
            },
            .unary => |u| {
                // 处理负数字面量 `-128i8` / `-128` 以保证最小值不误报溢出
                if (u.op == .neg and u.operand.* == .int_lit and u.operand.int_lit.suffix == null) {
                    if (db.types.get(unboxed_exp) == .prim and db.types.get(unboxed_exp).prim.isInteger()) {
                        const st = literal_mod.checkNumericLiteralRange(db.config.target, u.operand.int_lit.text, true, unboxed_exp);
                        if (st != .ok) {
                            try self.emitDiag(u.range, .err, "负整数字面量超出目标整数类型表示范围");
                        }
                        self.setNodeType(u.operand.id(), unboxed_exp);
                        return expected;
                    }
                }
                if (u.op == .neg and u.operand.* == .float_lit and u.operand.float_lit.suffix == null) {
                    if (db.types.get(unboxed_exp) == .prim and db.types.get(unboxed_exp).prim.isFloat()) {
                        const st = literal_mod.checkNumericLiteralRange(db.config.target, u.operand.float_lit.text, true, unboxed_exp);
                        if (st == .float_overflow) {
                            try self.emitDiag(u.range, .err, "负浮点字面量超出目标浮点类型范围");
                        }
                        self.setNodeType(u.operand.id(), unboxed_exp);
                        return expected;
                    }
                }
                const syn = try self.synthExpr(expr, .none);
                try self.checkAssignable(u.range, syn, expected);
                return syn;
            },
            .lambda => |lam| return lambda_mod.checkLambda(self, &lam, expected),
            .rune_lit => {
                const syn = try self.synthExpr(expr, .none);
                try self.checkAssignable(expr.range(), syn, expected);
                return syn;
            },
            .array_lit => |al| return builtin_expr_mod.checkArrayLit(self, &al, expected),
            .range_expr => |re| return builtin_expr_mod.checkRangeExpr(self, &re, expected),
            .try_expr => |te| return builtin_expr_mod.checkTryExpr(self, &te, expected, .none),
            .spawn => |sp| return builtin_expr_mod.checkSpawnExpr(self, &sp, expected),
            .synchronized => |sy| return builtin_expr_mod.checkSynchronizedExpr(self, &sy, expected, .none),
            .block => |*blk| return self.checkBlock(blk, expected),
            .unsafe => |us| {
                const uf = self.frame.withUnsafe();
                const prev = self.frame;
                self.frame = &uf;
                defer self.frame = prev;
                return self.checkBlock(us.body, expected);
            },
            .if_expr => |ie| return self.checkIfExpr(&ie, expected, .none),
            .match_expr => |me| return self.checkMatchExpr(&me, expected, .none),
            .call => |c| return self.checkCallExpr(&c, expected, .none),
            .field => |f| {
                const syn = try self.resolveFieldExpr(&f, expected, .none);
                try self.checkAssignable(f.range, syn, expected);
                return syn;
            },
            .tuple_lit => |t| {
                if (db.types.get(unboxed_exp) == .tuple) {
                    const exp_elems = db.types.getList(db.types.get(unboxed_exp).tuple);
                    if (exp_elems.len == t.elements.len) {
                        for (t.elements, exp_elems) |*el, ety| {
                            try self.checkTupleElementType(el.range(), ety);
                            _ = try self.checkExpr(el, ety);
                        }
                        return expected;
                    }
                }
                // 目标名义类型只有 1 个类型实参且该实参是元组时，元组字面量按该元组类型逐元素检查
                // （如 `HashMap<K, V>((k, v))` 与嵌套集合构造器的单元素元组参数）。
                if (db.types.get(unboxed_exp) == .nominal) {
                    const nom = db.types.get(unboxed_exp).nominal;
                    const eargs = db.types.getList(nom.args);
                    if (eargs.len == 1 and db.types.get(eargs[0]) == .tuple) {
                        const elem_elems = db.types.getList(db.types.get(eargs[0]).tuple);
                        if (elem_elems.len == t.elements.len) {
                            for (t.elements, elem_elems) |*el, ety| {
                                try self.checkTupleElementType(el.range(), ety);
                                _ = try self.checkExpr(el, ety);
                            }
                            return expected;
                        }
                    }
                }
                const syn = try self.synthExpr(expr, .none);
                try self.checkAssignable(t.range, syn, expected);
                return syn;
            },
            .binary => |b| {
                if (b.op == .coalescing) {
                    return builtin_expr_mod.checkCoalescing(self, &b, expected);
                }
                const syn = try self.checkBinaryExpr(&b, expected);
                try self.checkAssignable(b.range, syn, expected);
                return syn;
            },
            .path => |p| {
                const syn = try self.resolvePathExpr(&p, expected, false);
                try self.checkAssignable(p.range, syn, expected);
                return syn;
            },
            else => {
                const syn = try self.synthExpr(expr, if (expected == TypeInterner.unit_ty) .unused else .none);
                try self.checkAssignable(expr.range(), syn, expected);
                return syn;
            },
        }
    }

    /// 校验 `actual <: expected` 并在失败时发射诊断。
    pub fn checkAssignable(self: *ItemChecker, range: common.TextRange, actual: TypeId, expected: TypeId) PlatformError!void {
        if (self.db.types.hasErr(actual) or self.db.types.hasErr(expected) or expected == TypeInterner.quest_ty) return;
        if (!try subtype_mod.isSubtype(self.db, self.global_item.file, actual, expected, .{})) {
            try self.emitDiag(range, .err, "表达式类型与期望类型不兼容");
            return;
        }
        // `@C` 结构体只能与自身或同类型互操作，不能借隐式装箱转换为接口类型。
        if (try subtype_mod.isCStructBoxedToInterface(self.db, actual, expected)) {
            try self.emitDiag(range, .err, "@C 结构体实例不能自动装箱为接口");
        }
    }

    /// 校验元组元素类型：`@C` 结构体实例不能作为元组成员。
    fn checkTupleElementType(self: *ItemChecker, range: common.TextRange, ty: TypeId) PlatformError!void {
        if (try subtype_mod.isCStructType(self.db, ty)) {
            try self.emitDiag(range, .err, "@C 结构体不能作为元组成员类型");
        }
    }

    /// 校验当前 `@C` 结构体内的成员变量类型：不能为 `Unit`，且必须满足 `CType` 约束。
    fn checkCStructMemberType(self: *ItemChecker, range: common.TextRange, ty: TypeId) PlatformError!void {
        const owner = self.frame.owner orelse return;
        const nh = self.db.nominalHeaderOf(owner) catch return;
        if (!nh.is_c_type) return;
        if (ty == TypeInterner.err_ty) return;
        if (ty == TypeInterner.unit_ty) {
            try self.emitDiag(range, .err, "@C 结构体成员类型不能为 Unit");
            return;
        }
        if (!try builtin_type_mod.isValidCPointerElement(self.db, ty)) {
            try self.emitDiag(range, .err, "@C 结构体成员类型必须满足 CType 约束");
        }
    }

    /// 在可选链中间求值上下文中综合操作数类型，使嵌套成员/调用/下标不重复包裹 `Option`。
    fn synthOptionalChainOperand(self: *ItemChecker, expr: *const common.HirExpr) PlatformError!TypeId {
        const prev = self.in_optional_chain;
        self.in_optional_chain = true;
        defer self.in_optional_chain = prev;
        return self.synthExpr(expr, .none);
    }

    /// 判定基础类型显式转换 `Target(val)` 是否符合仓颉语言规范。
    fn isValidPrimTypeConv(target_data: type_interner_mod.TypeData, val_data: type_interner_mod.TypeData) bool {
        if (target_data != .prim or val_data != .prim) return false;
        const is_nothing = (target_data.prim == .rune or target_data.prim.isNumeric()) and val_data.prim == .nothing;
        const is_rune_to_u32 = target_data.prim == .uint32 and val_data.prim == .rune;
        const is_int_to_rune = target_data.prim == .rune and val_data.prim.isInteger();
        const is_num_to_num = target_data.prim.isNumeric() and val_data.prim.isNumeric();
        return is_nothing or is_rune_to_u32 or is_int_to_rune or is_num_to_num;
    }

    /// `synthExpr` 内部分派实现。
    fn synthExprInner(self: *ItemChecker, expr: *const common.HirExpr, pos: SynPos) PlatformError!TypeId {
        const db = self.db;
        switch (expr.*) {
            .int_lit => |il| return self.synthIntLit(il),
            .float_lit => |fl| return self.synthFloatLit(fl),
            .rune_lit => |rl| return if (rl.is_byte) TypeInterner.uint8_ty else TypeInterner.rune_ty,
            .string_lit => return db.types.internString(),
            .str_interp => |si| return builtin_expr_mod.checkStrInterp(self, &si),
            .bool_lit => return TypeInterner.bool_ty,
            .unit_lit => return TypeInterner.unit_ty,
            .wildcard => |w| {
                if (pos != .left_value) {
                    try self.emitDiag(w.range, .err, "通配符 _ 不能作为表达式值使用");
                }
                return TypeInterner.err_ty;
            },
            .path => |p| return self.resolvePathExpr(&p, null, false),
            .field => |f| return self.resolveFieldExpr(&f, null, pos),
            .optional => |o| {
                const op_ty = try self.synthOptionalChainOperand(o.operand);
                if (op_ty == TypeInterner.err_ty) return TypeInterner.err_ty;
                return db.types.unwrapOptionOnce(op_ty) orelse blk: {
                    try self.emitDiag(o.range, .err, "可选链运算符 ? 的操作数必须为 Option<T> 类型");
                    break :blk TypeInterner.err_ty;
                };
            },
            .call => |c| return self.checkCallExpr(&c, null, pos),
            .index => |idx| return self.checkIndexExpr(&idx, pos),
            .inc_dec => |id_e| {
                const op_ty = try self.synthExpr(id_e.operand, .left_value);
                try self.checkAssignableLValue(id_e.operand, false);
                if (op_ty != TypeInterner.err_ty) {
                    const d = db.types.get(op_ty);
                    if (d != .prim or !d.prim.isInteger()) {
                        try self.emitDiag(id_e.range, .err, "自增自减运算符仅适用于整数类型");
                    }
                }
                return TypeInterner.unit_ty;
            },
            .unary => |u| return self.checkUnaryExpr(&u),
            .binary => |b| {
                if (b.op == .coalescing) {
                    return builtin_expr_mod.checkCoalescing(self, &b, null);
                }
                return self.checkBinaryExpr(&b, null);
            },
            .assign => |asg| {
                if (asg.lhs.* == .wildcard) {
                    if (asg.op != .assign) {
                        try self.emitDiag(asg.range, .err, "通配符 _ 不支持复合赋值运算");
                    }
                    _ = try self.synthExpr(asg.rhs, .none);
                    return TypeInterner.unit_ty;
                }
                if (asg.lhs.* == .tuple_lit) {
                    if (asg.op != .assign) {
                        try self.emitDiag(asg.range, .err, "多赋值表达式不支持复合赋值运算符");
                    }
                    const rhs_ty = try db.types.replaceIdeal(try self.synthExpr(asg.rhs, .none));
                    try self.checkMultiAssignTuple(&asg.lhs.tuple_lit, rhs_ty);
                    self.setNodeType(asg.lhs.id(), rhs_ty);
                    return TypeInterner.unit_ty;
                }
                const lhs_ty = try self.synthExpr(asg.lhs, .left_value);
                try self.checkAssignableLValue(asg.lhs, asg.op == .assign);
                if (asg.lhs.* == .path) {
                    const lkey: common.HirKey = .{ .item = self.global_item.item, .hir = asg.lhs.path.id };
                    if (self.resolve_data.early_bindings.get(lkey)) |lb| {
                        if (lb == .local) self.const_domain.invalidate(lb.local.idx);
                    }
                }
                if (asg.op == .assign) {
                    if (lhs_ty != TypeInterner.err_ty) {
                        _ = try self.checkExprWithCharLiteral(asg.rhs, lhs_ty);
                    } else {
                        _ = try self.synthExpr(asg.rhs, .none);
                    }
                } else {
                    _ = try self.checkCompoundAssignOp(asg.op, lhs_ty, asg.rhs, asg.range);
                }
                return TypeInterner.unit_ty;
            },
            .range_expr => |re| return builtin_expr_mod.checkRangeExpr(self, &re, null),
            .is_expr => |is_e| {
                _ = try self.synthExpr(is_e.operand, .none);
                return TypeInterner.bool_ty;
            },
            .as_expr => |as_e| {
                _ = try self.synthExpr(as_e.operand, .none);
                const target = self.resolve_data.resolved_types.get(.{ .item = self.global_item.item, .hir = as_e.ty.id() }) orelse TypeInterner.err_ty;
                if (target == TypeInterner.err_ty) return TypeInterner.err_ty;
                return db.types.internOption(target);
            },
            .type_conv => |tc| {
                const raw_val = try self.synthExpr(tc.value, .none);
                const val_ty = try db.types.replaceIdeal(raw_val);
                const target_ty = self.resolve_data.resolved_types.get(.{ .item = self.global_item.item, .hir = tc.ty.id() }) orelse TypeInterner.err_ty;
                if (val_ty == TypeInterner.err_ty or target_ty == TypeInterner.err_ty) return target_ty;

                if (!isValidPrimTypeConv(db.types.get(target_ty), db.types.get(val_ty))) {
                    try self.emitDiag(tc.range, .err, "不支持将该类型转换为目标基础类型");
                    return TypeInterner.err_ty;
                }
                try const_domain_mod.checkTypeConvOverflow(self, &tc, val_ty, target_ty);
                return target_ty;
            },
            .varray => |va| {
                const va_ty = self.resolve_data.resolved_types.get(.{ .item = self.global_item.item, .hir = va.ty.id() }) orelse TypeInterner.err_ty;
                if (va_ty != TypeInterner.err_ty and db.types.get(va_ty) == .varray) {
                    const elem_ty = db.types.get(va_ty).varray.elem;
                    const init_fn_ty = try db.types.intern(.{ .func = .{
                        .params = try db.types.internList(&.{TypeInterner.int64_ty}),
                        .ret = elem_ty,
                        .is_cfunc = false,
                    } });
                    if (va.args.len == 1 and va.trailing_lambda == null) {
                        const arg = va.args[0];
                        if (arg.name) |an| {
                            if (std.mem.eql(u8, an.text, "repeat")) {
                                _ = try self.checkExpr(arg.value, elem_ty);
                            } else {
                                try self.emitDiag(an.range, .err, "VArray 构造器只接受命名实参 repeat");
                                _ = try self.synthExpr(arg.value, .expr_arg);
                            }
                        } else {
                            _ = try self.checkExpr(arg.value, init_fn_ty);
                        }
                    } else if (va.args.len == 0 and va.trailing_lambda != null) {
                        _ = try self.checkExpr(va.trailing_lambda.?, init_fn_ty);
                    } else {
                        try self.emitDiag(va.range, .err, "VArray 构造器只接受一个实参");
                        for (va.args) |arg| _ = try self.synthExpr(arg.value, .expr_arg);
                        if (va.trailing_lambda) |tl| _ = try self.synthExpr(tl, .expr_arg);
                    }
                    return va_ty;
                }
                for (va.args) |arg| _ = try self.synthExpr(arg.value, .expr_arg);
                if (va.trailing_lambda) |tl| _ = try self.synthExpr(tl, .expr_arg);
                return va_ty;
            },
            .tuple_lit => |t| {
                const elem_tys = try db.gpa.alloc(TypeId, t.elements.len);
                defer db.gpa.free(elem_tys);
                for (t.elements, 0..) |*el, i| {
                    elem_tys[i] = try db.types.replaceIdeal(try self.synthExpr(el, .none));
                    try self.checkTupleElementType(el.range(), elem_tys[i]);
                }
                const list = try db.types.internList(elem_tys);
                return db.types.intern(.{ .tuple = list });
            },
            .array_lit => |al| return builtin_expr_mod.checkArrayLit(self, &al, null),
            .block => |*blk| return self.synthBlock(blk, pos),
            .let_destructor => |ld| {
                const v_ty = try db.types.replaceIdeal(try self.synthExpr(ld.value, .none));
                for (ld.patterns) |*pat| {
                    try self.checkPattern(pat, v_ty);
                }
                return TypeInterner.bool_ty;
            },
            .if_expr => |ie| return self.checkIfExpr(&ie, null, pos),
            .match_expr => |me| return self.checkMatchExpr(&me, null, pos),
            .while_expr => |we| {
                try self.checkCondition(we.condition);
                const scratch = self.scratch.allocator();
                const entry_state = try self.snapshotInitializedLets(scratch);
                try self.markLetsAssignedInLoop(we.body);
                self.loop_depth += 1;
                defer self.loop_depth -= 1;
                _ = try self.synthBlock(we.body, .unused);
                // while 体可能 0 次执行，循环结束后的初始化状态回到循环之前。
                try self.restoreInitializedLets(entry_state);
                return TypeInterner.unit_ty;
            },
            .do_while_expr => |dw| {
                try self.markLetsAssignedInLoop(dw.body);
                self.loop_depth += 1;
                _ = try self.synthBlock(dw.body, .unused);
                self.loop_depth -= 1;
                _ = try self.checkExpr(dw.condition, TypeInterner.bool_ty);
                return TypeInterner.unit_ty;
            },
            .for_in_expr => |fi| {
                self.loop_depth += 1;
                defer self.loop_depth -= 1;
                return builtin_expr_mod.checkForInExpr(self, &fi);
            },
            .try_expr => |te| return builtin_expr_mod.checkTryExpr(self, &te, null, pos),
            .throw_expr => |th| {
                const v_ty = try self.synthExpr(th.value, .none);
                if (v_ty != TypeInterner.err_ty) {
                    const is_exc = if (db.types.known.exception_class) |ed|
                        try subtype_mod.isSubtype(db, self.global_item.file, v_ty, try db.types.intern(.{ .nominal = .{ .def = ed, .args = TypeListId.empty } }), .{})
                    else
                        true;
                    const is_err = if (db.types.known.error_class) |ed|
                        try subtype_mod.isSubtype(db, self.global_item.file, v_ty, try db.types.intern(.{ .nominal = .{ .def = ed, .args = TypeListId.empty } }), .{})
                    else
                        false;
                    if (!is_exc and !is_err) {
                        try self.emitDiag(th.value.range(), .err, "throw 表达式抛出值必须为 Exception 或 Error 子类型");
                    }
                }
                return TypeInterner.nothing_ty;
            },
            .return_expr => |ret| {
                const ret_ty = if (ret.value) |v| blk: {
                    if (self.current_expected_ret) |exp| {
                        break :blk try self.checkExpr(v, exp);
                    }
                    break :blk try db.types.replaceIdeal(try self.synthExpr(v, .none));
                } else blk: {
                    if (self.current_expected_ret) |exp| {
                        try self.checkAssignable(ret.range, TypeInterner.unit_ty, exp);
                    }
                    break :blk TypeInterner.unit_ty;
                };
                if (self.collected_returns) |list| {
                    try list.append(db.gpa, ret_ty);
                }
                return TypeInterner.nothing_ty;
            },
            .jump => |jp| {
                if (self.loop_depth == 0) {
                    try self.emitDiag(jp.range, .err, "break 或 continue 只能出现在循环体内");
                }
                return TypeInterner.nothing_ty;
            },
            .lambda => |lam| return lambda_mod.synthLambda(self, &lam),
            .spawn => |sp| return builtin_expr_mod.checkSpawnExpr(self, &sp, null),
            .synchronized => |sy| return builtin_expr_mod.checkSynchronizedExpr(self, &sy, null, pos),
            .unsafe => |us| {
                const uf = self.frame.withUnsafe();
                const prev = self.frame;
                self.frame = &uf;
                defer self.frame = prev;
                return self.synthBlock(us.body, pos);
            },
            .quote => |q| {
                for (q.parts) |part| {
                    if (part == .interpolation) _ = try self.synthExpr(part.interpolation, .none);
                }
                // `quote(...)` 的求值结果是词法单元序列 `std.ast.Tokens`。
                if (db.types.known.tokens_struct) |td|
                    return try db.types.intern(.{ .nominal = .{ .def = td, .args = TypeListId.empty } });
                return TypeInterner.err_ty;
            },
            .macro_call => return TypeInterner.err_ty,
            .if_available => |ia| {
                for (ia.args) |arg| _ = try self.synthExpr(arg.value, .expr_arg);
                return TypeInterner.unit_ty;
            },
            .perform => |pf| {
                _ = try self.synthExpr(pf.value, .none);
                return TypeInterner.err_ty;
            },
            .resume_expr => |re| {
                if (re.value) |v| _ = try self.synthExpr(v, .none);
                if (re.modifier_value) |mv| _ = try self.synthExpr(mv, .none);
                return TypeInterner.nothing_ty;
            },
        }
    }

    /// 推导整数字面量类型（带后缀直接具体化并校验范围；无后缀返回 `IdealInt`）。
    fn synthIntLit(self: *ItemChecker, il: common.IntLit) PlatformError!TypeId {
        if (il.suffix) |suf| {
            const ty: TypeId = switch (suf) {
                .i8 => TypeInterner.int8_ty,
                .i16 => TypeInterner.int16_ty,
                .i32 => TypeInterner.int32_ty,
                .i64 => TypeInterner.int64_ty,
                .u8 => TypeInterner.uint8_ty,
                .u16 => TypeInterner.uint16_ty,
                .u32 => TypeInterner.uint32_ty,
                .u64 => TypeInterner.uint64_ty,
            };
            if (literal_mod.checkNumericLiteralRange(self.db.config.target, il.text, false, ty) != .ok) {
                try self.emitDiag(il.range, .err, "带后缀整数字面量超出目标类型范围");
            }
            return ty;
        }
        if (literal_mod.checkNumericLiteralRange(self.db.config.target, il.text, false, TypeInterner.ideal_int_ty) != .ok) {
            try self.emitDiag(il.range, .err, "整数字面量超出 64 位整数宽范围");
        }
        return TypeInterner.ideal_int_ty;
    }

    /// 递归检查多赋值表达式左侧元组与右侧元组类型的元素个数、左值可变性及逐位兼容性。
    fn checkMultiAssignTuple(
        self: *ItemChecker,
        lhs_tuple: *const common.TupleLit,
        rhs_ty: TypeId,
    ) PlatformError!void {
        const db = self.db;
        const rhs_elems: ?[]const TypeId = if (rhs_ty == TypeInterner.err_ty)
            null
        else if (db.types.get(rhs_ty) == .tuple)
            db.types.getList(db.types.get(rhs_ty).tuple)
        else blk: {
            try self.emitDiag(lhs_tuple.range, .err, "多赋值右侧表达式必须为元组类型");
            break :blk null;
        };

        if (rhs_elems) |re| {
            if (re.len != lhs_tuple.elements.len) {
                try self.emitDiag(lhs_tuple.range, .err, "多赋值左侧与右侧元组元素个数不匹配");
            }
        }

        for (lhs_tuple.elements, 0..) |*el, i| {
            const elem_rhs_ty: TypeId = if (rhs_elems) |re|
                (if (i < re.len) re[i] else TypeInterner.err_ty)
            else
                TypeInterner.err_ty;
            switch (el.*) {
                .wildcard => {
                    self.setNodeType(el.id(), elem_rhs_ty);
                },
                .tuple_lit => |*sub_tup| {
                    try self.checkMultiAssignTuple(sub_tup, elem_rhs_ty);
                    self.setNodeType(el.id(), elem_rhs_ty);
                },
                else => {
                    const el_ty = try self.synthExpr(el, .left_value);
                    try self.checkAssignableLValue(el, true);
                    if (el_ty != TypeInterner.err_ty and elem_rhs_ty != TypeInterner.err_ty) {
                        try self.checkAssignable(el.range(), elem_rhs_ty, el_ty);
                    }
                },
            }
        }
    }

    /// 判定语义类型是否为值类型（基础类型、`struct`、`enum`、`VArray`、元组）。
    fn isValueType(self: *ItemChecker, ty: TypeId) bool {
        return switch (self.db.types.get(ty)) {
            .prim, .varray, .tuple => true,
            .nominal => |nom| blk: {
                const de = self.db.getDef(nom.def) catch break :blk false;
                break :blk de.kind == .struct_ or de.kind == .enum_;
            },
            else => false,
        };
    }

    /// 校验可选链赋值中所有 `?` 解包接收者均为引用类型（仓颉禁止对值类型的可选链表达式赋值）。
    fn checkOptionalChainRefReceivers(self: *ItemChecker, expr: *const common.HirExpr) PlatformError!void {
        switch (expr.*) {
            .optional => |o| {
                const idx = o.id.index();
                const unwrapped_ty = if (idx < self.node_types.len) self.node_types[idx] else TypeInterner.err_ty;
                if (unwrapped_ty != TypeInterner.err_ty and self.isValueType(unwrapped_ty)) {
                    try self.emitDiag(o.range, .err, "值类型的可选链表达式不能作为赋值左值");
                }
                try self.checkOptionalChainRefReceivers(o.operand);
            },
            .field => |f| try self.checkOptionalChainRefReceivers(f.base),
            .call => |c| try self.checkOptionalChainRefReceivers(c.callee),
            .index => |i| try self.checkOptionalChainRefReceivers(i.base),
            else => {},
        }
    }

    /// 判定容器定义是否为 `struct` 值类型。
    fn isStructDef(self: *ItemChecker, def_id: DefId) bool {
        const de = self.db.getDef(def_id) catch return false;
        return de.kind == .struct_;
    }

    /// 校验赋值或自增自减的左值表达式合法性与可变性。
    pub fn checkAssignableLValue(self: *ItemChecker, lhs: *const common.HirExpr, is_plain_assign: bool) PlatformError!void {
        const db = self.db;
        switch (lhs.*) {
            .index => |idx| {
                if (self.isOptionalChainBase(idx.base)) {
                    try self.checkOptionalChainRefReceivers(idx.base);
                }
                const b_idx = idx.base.id().index();
                var base_ty = if (b_idx < self.node_types.len) self.node_types[b_idx] else TypeInterner.err_ty;
                if (base_ty == TypeInterner.err_ty) return;
                if (self.isOptionalChainBase(idx.base) and idx.base.* != .optional) {
                    base_ty = db.types.unwrapOptionOnce(base_ty) orelse base_ty;
                }
                try operators_mod.checkIndexSetForm(self, base_ty, &idx, is_plain_assign);
            },
            .path => |p| {
                const key: common.HirKey = .{ .item = self.global_item.item, .hir = p.id };
                const sym_opt: ?SymbolRef = if (p.segments.len == 1)
                    self.resolve_data.early_bindings.get(key)
                else
                    self.late_bindings.get(p.id);
                const sym = sym_opt orelse return;
                const is_this_prefix = p.segments.len >= 2 and !p.segments[0].name.is_raw and std.mem.eql(u8, p.segments[0].name.text, "this");
                const is_this_member = p.segments.len == 1 or (p.segments.len == 2 and is_this_prefix);
                try self.checkSymbolMutable(lhs.range(), sym, is_this_member, is_plain_assign);

                // 校验 struct 值类型实例字段的接收者可变性
                if (sym == .def) {
                    const entry = db.getDef(sym.def) catch return;
                    if (entry.kind == .field and !entry.flags.is_static) {
                        if (is_this_member) {
                            if (entry.owner != null and self.isStructDef(entry.owner.?) and !self.frame.isInstanceCtor() and !self.frame.isMutMember()) {
                                try self.emitDiag(lhs.range(), .err, "在 struct 非 mut 方法中不能修改实例字段");
                            }
                        } else if (p.segments.len >= 2 and entry.owner != null and self.isStructDef(entry.owner.?)) {
                            if (self.resolve_data.early_bindings.get(key)) |root_sym| {
                                const root_ty = try self.typeOfSymbolRef(root_sym, p.segments[0].type_args, null);
                                if (root_ty != TypeInterner.err_ty and self.isValueType(root_ty)) {
                                    const root_mut = switch (root_sym) {
                                        .local => |lid| if (self.resolve_data.getLocal(lid.idx)) |loc| loc.is_mut else true,
                                        .def => |did| if (db.getDef(did)) |de| switch (de.kind) {
                                            .variable, .constant, .field => de.flags.is_mut,
                                            else => true,
                                        } else |_| true,
                                        else => true,
                                    };
                                    if (!root_mut) {
                                        try self.emitDiag(lhs.range(), .err, "不能修改不可变值类型的字段");
                                    }
                                }
                            }
                        }
                    }
                }
            },
            .field => |f| {
                if (self.isOptionalChainBase(f.base)) {
                    try self.checkOptionalChainRefReceivers(f.base);
                }
                const sym = self.late_bindings.get(f.id) orelse return;
                try self.checkSymbolMutable(lhs.range(), sym, false, is_plain_assign);
                if (sym == .def) {
                    const entry = db.getDef(sym.def) catch return;
                    if (entry.kind == .field and !entry.flags.is_static and !self.isOptionalChainBase(f.base)) {
                        const b_idx = f.base.id().index();
                        const base_ty = if (b_idx < self.node_types.len) self.node_types[b_idx] else TypeInterner.err_ty;
                        if (base_ty != TypeInterner.err_ty and self.isValueType(base_ty)) {
                            try self.checkAssignableLValue(f.base, is_plain_assign);
                        }
                    }
                }
            },
            else => {
                const lhs_ty = if (lhs.id().index() < self.node_types.len) self.node_types[lhs.id().index()] else TypeInterner.err_ty;
                if (lhs_ty != TypeInterner.err_ty or lhs.* == .tuple_lit) {
                    try self.emitId(lhs.range(), .sema_assign_to_invalid_lvalue);
                }
            },
        }
    }

    /// 校验目标符号是否允许作为赋值或自增自减目标。
    fn checkSymbolMutable(
        self: *ItemChecker,
        range: common.TextRange,
        sym: SymbolRef,
        is_this_member: bool,
        is_plain_assign: bool,
    ) PlatformError!void {
        switch (sym) {
            .local => |loc_id| {
                const loc = self.resolve_data.getLocal(loc_id.idx) orelse return;
                if (loc.is_mut) return;
                if (loc.is_uninitialized_let and is_plain_assign) {
                    if (self.isInitializedLet(loc_id.idx)) {
                        try self.emitDiag(range, .err, "不能对不可变局部变量或形参赋值");
                    } else {
                        try self.markInitializedLet(loc_id.idx);
                    }
                    return;
                }
                try self.emitDiag(range, .err, "不能对不可变局部变量或形参赋值");
            },
            .def => |def_id| {
                const entry = self.db.getDef(def_id) catch return;
                switch (entry.kind) {
                    .variable, .constant => {
                        if (!entry.flags.is_mut) {
                            try self.emitDiag(range, .err, "不能对不可变变量或常量赋值");
                        }
                    },
                    .field => {
                        if (!entry.flags.is_mut) {
                            // 仅允许在对应静态/实例构造器体内以普通赋值 `=` 对自身 `let` 字段执行初始化
                            const ctor_match = if (entry.flags.is_static)
                                self.frame.isStaticCtor()
                            else
                                self.frame.isInstanceCtor();
                            const ctor_init_ok = is_plain_assign and ctor_match and is_this_member and
                                self.frame.owner != null and entry.owner != null and
                                DefId.eql(self.frame.owner.?, entry.owner.?);
                            if (!ctor_init_ok) {
                                try self.emitDiag(range, .err, "不能对不可变字段赋值");
                            }
                        }
                    },
                    .prop => {
                        if (!entry.flags.is_mut) {
                            try self.emitDiag(range, .err, "不能对只读属性赋值");
                        }
                    },
                    else => {
                        try self.emitDiag(range, .err, "赋值左侧必须为可修改的左值表达式");
                    },
                }
            },
            else => {
                try self.emitDiag(range, .err, "赋值左侧必须为可修改的左值表达式");
            },
        }
    }

    /// 推导浮点字面量类型（带后缀直接具体化；无后缀返回 `IdealFloat`）。
    fn synthFloatLit(self: *ItemChecker, fl: common.FloatLit) PlatformError!TypeId {
        if (fl.suffix) |suf| {
            const ty: TypeId = switch (suf) {
                .f16 => TypeInterner.float16_ty,
                .f32 => TypeInterner.float32_ty,
                .f64 => TypeInterner.float64_ty,
            };
            if (literal_mod.checkNumericLiteralRange(self.db.config.target, fl.text, false, ty) == .float_overflow) {
                try self.emitDiag(fl.range, .err, "浮点字面量超出目标类型范围");
            }
            return ty;
        }
        if (literal_mod.checkNumericLiteralRange(self.db.config.target, fl.text, false, TypeInterner.ideal_float_ty) == .float_overflow) {
            try self.emitDiag(fl.range, .err, "浮点字面量超出 Float64 表示范围");
        }
        return TypeInterner.ideal_float_ty;
    }

    /// 检查单目运算表达式 `-x` 与 `!x`（支持数值/布尔内置、负字面量边界校验与 `operator func` 重载）。
    fn checkUnaryExpr(self: *ItemChecker, u: *const common.UnaryExpr) PlatformError!TypeId {
        const db = self.db;
        // 负整数字面量统一按 `is_negated = true` 执行范围校验（支持 `-128i8` 与 `-9223372036854775808`）
        if (u.op == .neg) {
            if (u.operand.* == .int_lit) {
                const il = u.operand.int_lit;
                if (il.suffix) |suf| {
                    const ty: TypeId = switch (suf) {
                        .i8 => TypeInterner.int8_ty,
                        .i16 => TypeInterner.int16_ty,
                        .i32 => TypeInterner.int32_ty,
                        .i64 => TypeInterner.int64_ty,
                        .u8 => TypeInterner.uint8_ty,
                        .u16 => TypeInterner.uint16_ty,
                        .u32 => TypeInterner.uint32_ty,
                        .u64 => TypeInterner.uint64_ty,
                    };
                    if (literal_mod.checkNumericLiteralRange(db.config.target, il.text, true, ty) != .ok) {
                        try self.emitDiag(u.range, .err, "负整数字面量超出目标整数类型表示范围");
                    }
                    self.setNodeType(u.operand.id(), ty);
                    return ty;
                }
                if (literal_mod.checkNumericLiteralRange(db.config.target, il.text, true, TypeInterner.ideal_int_ty) != .ok) {
                    try self.emitDiag(u.range, .err, "负整数字面量超出 64 位整数宽范围");
                }
                self.setNodeType(u.operand.id(), TypeInterner.ideal_int_ty);
                return TypeInterner.ideal_int_ty;
            }
            if (u.operand.* == .float_lit and u.operand.float_lit.suffix == null) {
                if (literal_mod.checkNumericLiteralRange(db.config.target, u.operand.float_lit.text, true, TypeInterner.ideal_float_ty) == .float_overflow) {
                    try self.emitDiag(u.range, .err, "负浮点字面量超出 Float64 表示范围");
                }
                self.setNodeType(u.operand.id(), TypeInterner.ideal_float_ty);
                return TypeInterner.ideal_float_ty;
            }
        }
        const op_ty = try self.synthExpr(u.operand, .none);
        if (op_ty == TypeInterner.err_ty) return TypeInterner.err_ty;
        const d = db.types.get(op_ty);
        switch (u.op) {
            .neg => {
                if (d == .ideal_int or d == .ideal_float or (d == .prim and (d.prim.isInteger() or d.prim.isFloat()))) {
                    try const_domain_mod.checkUnaryOverflow(self, u, op_ty);
                    return op_ty;
                }
                return self.resolveUnaryOperatorOverload(op_ty, "-", u.range);
            },
            .not => {
                if (d == .ideal_int or (d == .prim and (d.prim == .bool_ or d.prim.isInteger()))) return op_ty;
                return self.resolveUnaryOperatorOverload(op_ty, "!", u.range);
            },
        }
    }

    /// 单参数可调用对象的参数与返回类型对。
    const UnaryCallableSig = struct {
        param: TypeId,
        ret: TypeId,
    };

    /// 单参数可调用对象的签名提取结果（覆盖函数类型与单参数 `operator func ()`）。
    const UnaryCallableResult = union(enum) {
        ok: UnaryCallableSig,
        wrong_arity,
        not_callable,
    };

    /// 提取单参数函数类型或单参数 `operator func ()` 重载的参数与返回类型。
    fn extractUnaryCallableSig(self: *ItemChecker, ty: TypeId) PlatformError!UnaryCallableResult {
        const db = self.db;
        if (db.types.get(ty) == .func) {
            const f = db.types.get(ty).func;
            const ps = db.types.getList(f.params);
            if (ps.len != 1) return .wrong_arity;
            return .{ .ok = .{ .param = ps[0], .ret = f.ret } };
        }
        const call_op_id = try db.strings.intern("()");
        const cands = try self.collectMemberCandidates(ty, call_op_id, true);
        if (cands.len == 0) return .not_callable;
        const access_ctx = self.currentAccessContext();
        var saw_any_visible = false;
        var matched: ?UnaryCallableSig = null;
        for (cands) |c| {
            if (c.ref != .def) continue;
            if (!try access_mod.checkAccess(db, c.ref.def, access_ctx)) continue;
            saw_any_visible = true;
            const sig = db.callableHeaderSig(.{ .def = c.ref.def }) catch continue;
            if (sig.params.len != 1) continue;
            var p_ty = sig.params[0].ty;
            var r_ty = sig.explicit_ret orelse try self.queryReturnType(c.ref.def);
            if (db.types.get(ty) == .nominal) {
                const nom = db.types.get(ty).nominal;
                if (db.nominalHeaderOf(nom.def)) |nh| {
                    const targs = db.types.getList(nom.args);
                    p_ty = try subtype_mod.substituteNominalParams(db, p_ty, nh.type_params, targs);
                    r_ty = try subtype_mod.substituteNominalParams(db, r_ty, nh.type_params, targs);
                } else |_| {}
            }
            if (matched != null) return .not_callable;
            matched = .{ .param = p_ty, .ret = r_ty };
        }
        if (matched) |m| return .{ .ok = m };
        return if (saw_any_visible) .wrong_arity else .not_callable;
    }

    /// 判定两类型是否支持内建等值比较（数值、基础类型、`String`、`Range<T>`、`Option<T>`/裸 `None` 及同维度元组递归）。
    fn supportsBuiltinEquality(self: *ItemChecker, lhs_ty: TypeId, rhs_ty: TypeId) PlatformError!bool {
        const db = self.db;
        if (lhs_ty == TypeInterner.err_ty or rhs_ty == TypeInterner.err_ty) return false;
        const ld = db.types.get(lhs_ty);
        const rd = db.types.get(rhs_ty);

        // 相同基础类型（含 Ideal 与数值类型配对）
        const lhs_int = ld == .ideal_int or (ld == .prim and ld.prim.isInteger());
        const rhs_int = rd == .ideal_int or (rd == .prim and rd.prim.isInteger());
        if (lhs_int and rhs_int) {
            return lhs_ty == rhs_ty or ld == .ideal_int or rd == .ideal_int;
        }
        const lhs_flt = ld == .ideal_float or (ld == .prim and ld.prim.isFloat());
        const rhs_flt = rd == .ideal_float or (rd == .prim and rd.prim.isFloat());
        if (lhs_flt and rhs_flt) {
            return lhs_ty == rhs_ty or ld == .ideal_float or rd == .ideal_float;
        }
        if (ld == .prim and rd == .prim and lhs_ty == rhs_ty) {
            return ld.prim == .bool_ or ld.prim == .rune or ld.prim == .unit;
        }

        // String 内建相等比较
        if (db.types.known.string_struct) |sdef| {
            if (ld == .nominal and rd == .nominal and DefId.eql(ld.nominal.def, sdef) and DefId.eql(rd.nominal.def, sdef)) {
                return true;
            }
        }

        // Range<T> 内建相等比较
        if (db.types.known.range_struct) |rdef| {
            if (ld == .nominal and rd == .nominal and DefId.eql(ld.nominal.def, rdef) and DefId.eql(rd.nominal.def, rdef)) {
                return subtype_mod.isTypeEqual(db, self.global_item.file, lhs_ty, rhs_ty);
            }
        }

        // Option<T> 等值比较（支持无期望类型时的裸 None，其类型为 Option<> 且 args 为空）
        if (db.types.known.option_enum) |odef| {
            if (ld == .nominal and rd == .nominal and DefId.eql(ld.nominal.def, odef) and DefId.eql(rd.nominal.def, odef)) {
                if (ld.nominal.args == TypeListId.empty or rd.nominal.args == TypeListId.empty) {
                    return true;
                }
                return subtype_mod.isTypeEqual(db, self.global_item.file, lhs_ty, rhs_ty);
            }
        }

        // 元组按逐元素等值性递归判定
        if (ld == .tuple and rd == .tuple) {
            const le = db.types.getList(ld.tuple);
            const re = db.types.getList(rd.tuple);
            if (le.len != re.len) return false;
            const eq_id = try db.strings.intern("==");
            for (le, re) |lt, rt| {
                if (try self.supportsBuiltinEquality(lt, rt)) continue;
                // 若元素类型自身重载了 `operator func ==`，亦允许元组等值比较
                const cands = try self.collectMemberCandidates(lt, eq_id, true);
                var elem_eq = false;
                for (cands) |c| {
                    if (c.ref != .def) continue;
                    const sig = db.callableHeaderSig(.{ .def = c.ref.def }) catch continue;
                    if (sig.params.len != 1) continue;
                    var p_ty = sig.params[0].ty;
                    if (c.member_type_params.len > 0 and c.member_type_args != TypeListId.empty) {
                        p_ty = try subtype_mod.substituteNominalParams(db, p_ty, c.member_type_params, db.types.getList(c.member_type_args));
                    }
                    if (try subtype_mod.isSubtype(db, self.global_item.file, rt, p_ty, .{})) {
                        elem_eq = true;
                        break;
                    }
                }
                if (!elem_eq) return false;
            }
            return true;
        }

        return false;
    }

    /// 检查二元运算表达式：遵循仓颉算术运算字面量双向窄化、求幂规则、内置等值比较与运算符重载。
    fn checkBinaryExpr(self: *ItemChecker, b: *const common.BinaryExpr, expected: ?TypeId) PlatformError!TypeId {
        const db = self.db;

        switch (b.op) {
            .logical_and, .logical_or => {
                _ = try self.checkExpr(b.lhs, TypeInterner.bool_ty);
                _ = try self.checkExpr(b.rhs, TypeInterner.bool_ty);
                return TypeInterner.bool_ty;
            },
            .pipeline => {
                // `lhs |> rhs` 等价于 `rhs(lhs)`：右侧为部分应用时先按 `(T_lhs) -> _` 求出可调用值，
                // 再应用到左操作数；`map/filter` 等自由函数返回 `(Iterable<T>) -> ...` 的闭包。
                const synth_arg: common.HirCallArg = .{
                    .name = null,
                    .is_inout = false,
                    .value = b.lhs,
                    .range = b.lhs.range(),
                };
                const synth_call: common.CallExpr = .{
                    .id = b.id,
                    .callee = b.rhs,
                    .args = &.{synth_arg},
                    .trailing_lambda = null,
                    .range = b.range,
                };
                const prev_callee_expected = self.pipeline_callee_expected;
                const prev_lhs_ty = self.pipeline_lhs_ty;
                defer {
                    self.pipeline_callee_expected = prev_callee_expected;
                    self.pipeline_lhs_ty = prev_lhs_ty;
                }
                if (b.rhs.* == .call) {
                    const lhs_ty = blk: {
                        const prev_suppress = self.suppressing_diags;
                        self.suppressing_diags = true;
                        defer self.suppressing_diags = prev_suppress;
                        break :blk try self.synthExpr(b.lhs, .none);
                    };
                    if (lhs_ty != TypeInterner.err_ty) {
                        self.pipeline_lhs_ty = lhs_ty;
                        self.pipeline_callee_expected = try db.types.intern(.{ .func = .{
                            .params = try db.types.internList(&.{lhs_ty}),
                            .ret = TypeInterner.quest_ty,
                            .is_cfunc = false,
                        } });
                    }
                }
                return self.checkCallExpr(&synth_call, expected, .none);
            },
            .composition => {
                const l_ty = try self.synthExpr(b.lhs, .none);
                const r_ty = try self.synthExpr(b.rhs, .none);
                if (l_ty == TypeInterner.err_ty or r_ty == TypeInterner.err_ty) return TypeInterner.err_ty;
                const l_res = try self.extractUnaryCallableSig(l_ty);
                const r_res = try self.extractUnaryCallableSig(r_ty);
                if (l_res == .not_callable or r_res == .not_callable) {
                    try self.emitDiag(b.range, .err, "函数组合运算符 ~> 两侧必须为函数类型或可调用类型");
                    return TypeInterner.err_ty;
                }
                if (l_res == .wrong_arity or r_res == .wrong_arity) {
                    try self.emitDiag(b.range, .err, "函数组合运算符 ~> 两侧必须为单参数函数或可调用类型");
                    return TypeInterner.err_ty;
                }
                const l_sig = l_res.ok;
                const r_sig = r_res.ok;
                if (!try subtype_mod.isSubtype(db, self.global_item.file, l_sig.ret, r_sig.param, .{})) {
                    try self.emitDiag(b.range, .err, "函数组合运算符 ~> 左侧返回类型与右侧形参类型不兼容");
                    return TypeInterner.err_ty;
                }
                return db.types.intern(.{ .func = .{
                    .params = try db.types.internList(&.{l_sig.param}),
                    .ret = r_sig.ret,
                    .is_cfunc = false,
                } });
            },
            .add, .sub, .mul, .div, .mod, .exp, .bit_and, .bit_or, .bit_xor, .lshift, .rshift, .eq, .ne, .lt, .le, .gt, .ge => {
                const is_eq_op = b.op == .eq or b.op == .ne;
                const is_ord_op = b.op == .lt or b.op == .le or b.op == .gt or b.op == .ge;
                const is_cmp = is_eq_op or is_ord_op;
                const is_shift = b.op == .lshift or b.op == .rshift;
                const is_exp = b.op == .exp;
                const is_int_only = b.op == .mod or b.op == .bit_and or b.op == .bit_or or b.op == .bit_xor;

                // 先综合两侧实际类型，避免对返回数值的自定义运算符重载错误传播期望类型
                const lhs_raw = try self.synthExpr(b.lhs, .none);
                const rhs_raw = try self.synthExpr(b.rhs, .none);

                if (lhs_raw == TypeInterner.err_ty or rhs_raw == TypeInterner.err_ty) {
                    return if (is_cmp) TypeInterner.bool_ty else TypeInterner.err_ty;
                }

                var lhs_ty = lhs_raw;
                var rhs_ty = rhs_raw;

                // 仅当两侧均属于上下文数值期望类型或可窄化 Ideal 字面量时，执行期望数值类型窄化与范围检查
                if (!is_cmp and !is_shift and !is_exp) {
                    if (expected) |exp| {
                        const u_exp = db.types.unboxOption(exp);
                        if (db.types.get(u_exp) == .prim) {
                            const pk = db.types.get(u_exp).prim;
                            const op_supported = if (is_int_only) pk.isInteger() else pk.isNumeric();
                            if (op_supported) {
                                const lhs_ok = lhs_ty == u_exp or isIdealCompatible(db, lhs_ty, u_exp);
                                const rhs_ok = rhs_ty == u_exp or isIdealCompatible(db, rhs_ty, u_exp);
                                if (lhs_ok and rhs_ok) {
                                    if (db.types.hasIdeal(lhs_ty)) lhs_ty = try self.checkExpr(b.lhs, u_exp);
                                    if (db.types.hasIdeal(rhs_ty)) rhs_ty = try self.checkExpr(b.rhs, u_exp);
                                    try const_domain_mod.checkBinaryOverflow(self, b, lhs_ty, rhs_ty, u_exp);
                                    return u_exp;
                                }
                            }
                        }
                    }
                }

                // 仓颉求幂 `**` 仅内置支持 Int64 ** UInt64 -> Int64、Float64 ** Int64 -> Float64 与 Float64 ** Float64 -> Float64
                if (is_exp) {
                    const lhs_i64 = lhs_ty == TypeInterner.int64_ty or lhs_ty == TypeInterner.ideal_int_ty;
                    const rhs_u64 = rhs_ty == TypeInterner.uint64_ty or rhs_ty == TypeInterner.ideal_int_ty;
                    if (lhs_i64 and rhs_u64) {
                        if (lhs_ty == TypeInterner.ideal_int_ty) _ = try self.checkExpr(b.lhs, TypeInterner.int64_ty);
                        if (rhs_ty == TypeInterner.ideal_int_ty) _ = try self.checkExpr(b.rhs, TypeInterner.uint64_ty);
                        try const_domain_mod.checkBinaryOverflow(self, b, TypeInterner.int64_ty, TypeInterner.uint64_ty, TypeInterner.int64_ty);
                        return TypeInterner.int64_ty;
                    }
                    const lhs_f64 = lhs_ty == TypeInterner.float64_ty or lhs_ty == TypeInterner.ideal_float_ty;
                    const rhs_i64 = rhs_ty == TypeInterner.int64_ty or rhs_ty == TypeInterner.ideal_int_ty;
                    const rhs_f64 = rhs_ty == TypeInterner.float64_ty or rhs_ty == TypeInterner.ideal_float_ty;
                    if (lhs_f64 and (rhs_i64 or rhs_f64)) {
                        if (lhs_ty == TypeInterner.ideal_float_ty) _ = try self.checkExpr(b.lhs, TypeInterner.float64_ty);
                        if (rhs_ty == TypeInterner.ideal_int_ty) _ = try self.checkExpr(b.rhs, TypeInterner.int64_ty);
                        if (rhs_ty == TypeInterner.ideal_float_ty) _ = try self.checkExpr(b.rhs, TypeInterner.float64_ty);
                        return TypeInterner.float64_ty;
                    }
                }

                // 仓颉二元字面量双向传播：先右侧后左侧，再左侧后右侧
                if (!is_shift and !is_exp) {
                    if (db.types.hasIdeal(lhs_ty) and !db.types.hasIdeal(rhs_ty)) {
                        if (isIdealCompatible(db, lhs_ty, rhs_ty)) {
                            lhs_ty = try self.checkExpr(b.lhs, rhs_ty);
                        }
                    } else if (!db.types.hasIdeal(lhs_ty) and db.types.hasIdeal(rhs_ty)) {
                        if (isIdealCompatible(db, rhs_ty, lhs_ty)) {
                            rhs_ty = try self.checkExpr(b.rhs, lhs_ty);
                        }
                    }
                }

                const ld = db.types.get(lhs_ty);
                const rd = db.types.get(rhs_ty);

                if (is_shift) {
                    const lhs_int = ld == .ideal_int or (ld == .prim and ld.prim.isInteger());
                    const rhs_int = rd == .ideal_int or (rd == .prim and rd.prim.isInteger());
                    if (lhs_int and rhs_int) {
                        try const_domain_mod.checkBinaryOverflow(self, b, lhs_ty, rhs_ty, lhs_ty);
                        return lhs_ty;
                    }
                } else if (!is_exp) {
                    const same_numeric_ty: ?TypeId = blk: {
                        const lhs_int = ld == .ideal_int or (ld == .prim and ld.prim.isInteger());
                        const rhs_int = rd == .ideal_int or (rd == .prim and rd.prim.isInteger());
                        if (lhs_int and rhs_int) {
                            if (lhs_ty == rhs_ty) break :blk lhs_ty;
                            if (ld == .ideal_int and rd == .prim) break :blk rhs_ty;
                            if (rd == .ideal_int and ld == .prim) break :blk lhs_ty;
                            break :blk null;
                        }
                        if (!is_int_only) {
                            const lhs_flt = ld == .ideal_float or (ld == .prim and ld.prim.isFloat());
                            const rhs_flt = rd == .ideal_float or (rd == .prim and rd.prim.isFloat());
                            if (lhs_flt and rhs_flt) {
                                if (lhs_ty == rhs_ty) break :blk lhs_ty;
                                if (ld == .ideal_float and rd == .prim) break :blk rhs_ty;
                                if (rd == .ideal_float and ld == .prim) break :blk lhs_ty;
                                break :blk null;
                            }
                        }
                        break :blk null;
                    };

                    if (same_numeric_ty) |num_ty| {
                        if (!is_cmp) {
                            try const_domain_mod.checkBinaryOverflow(self, b, lhs_ty, rhs_ty, num_ty);
                        }
                        return if (is_cmp) TypeInterner.bool_ty else num_ty;
                    }

                    if (ld == .prim and rd == .prim and lhs_ty == rhs_ty) {
                        if (is_eq_op and (ld.prim == .bool_ or ld.prim == .rune or ld.prim == .unit)) {
                            return TypeInterner.bool_ty;
                        }
                        if (is_ord_op and ld.prim == .rune) {
                            return TypeInterner.bool_ty;
                        }
                    }
                }

                // 通过成员或扩展 `operator func` 重载决议（支持泛型替换、访问控制与最具体消歧）
                const op_name = binaryOpName(b.op);
                const ov_res = try self.resolveBinaryOperatorOverload(lhs_ty, b.rhs, rhs_ty, op_name, b.range);
                switch (ov_res) {
                    .resolved => |res_ty| return res_ty,
                    .diagnosed_err => return TypeInterner.err_ty,
                    .not_found => {},
                }

                // 字符串内置 `+`、`==`、`!=`、`<`、`<=`、`>`、`>=` 快捷支持（最小内置核心包无完整 operator func 时）
                if (db.types.known.string_struct) |sdef| {
                    if (ld == .nominal and rd == .nominal and DefId.eql(ld.nominal.def, sdef) and DefId.eql(rd.nominal.def, sdef)) {
                        if (b.op == .add) return lhs_ty;
                        if (is_cmp) return TypeInterner.bool_ty;
                    }
                }

                // Option / Range / Tuple 等内建等值比较
                if (is_eq_op and try self.supportsBuiltinEquality(lhs_ty, rhs_ty)) {
                    return TypeInterner.bool_ty;
                }

                try self.emitDiag(b.range, .err, "未找到匹配的二元运算符实现");
                return TypeInterner.err_ty;
            },
            .coalescing => unreachable,
        }
    }

    /// 判定未加后缀数值字面量中间类型是否可窄化至目标基础类型。
    fn isIdealCompatible(db: *const Database, ideal_ty: TypeId, target_ty: TypeId) bool {
        const td = db.types.get(target_ty);
        if (td != .prim) return false;
        if (ideal_ty == TypeInterner.ideal_int_ty) return td.prim.isInteger();
        if (ideal_ty == TypeInterner.ideal_float_ty) return td.prim.isFloat();
        return false;
    }

    /// 检查复合赋值运算符右侧与目标类型的兼容性及运算符是否适用。
    fn checkCompoundAssignOp(
        self: *ItemChecker,
        op: common.AssignOp,
        lhs_ty: TypeId,
        rhs: *const common.HirExpr,
        range: common.TextRange,
    ) PlatformError!void {
        const db = self.db;
        if (lhs_ty == TypeInterner.err_ty) {
            _ = try self.synthExpr(rhs, .none);
            return;
        }
        const ld = db.types.get(lhs_ty);
        switch (op) {
            .logical_and_assign, .logical_or_assign => {
                if (ld != .prim or ld.prim != .bool_) {
                    try self.emitDiag(range, .err, "逻辑复合赋值运算符仅适用于 Bool 类型");
                }
                _ = try self.checkExpr(rhs, TypeInterner.bool_ty);
            },
            .lshift_assign, .rshift_assign => {
                const rhs_ty = try self.synthExpr(rhs, .none);
                const lhs_int = ld == .prim and ld.prim.isInteger();
                const rd = db.types.get(rhs_ty);
                const rhs_int = rhs_ty == TypeInterner.err_ty or rd == .ideal_int or (rd == .prim and rd.prim.isInteger());
                if (!lhs_int or !rhs_int) {
                    const op_name = if (op == .lshift_assign) "<<" else ">>";
                    switch (try self.resolveBinaryOperatorOverload(lhs_ty, rhs, rhs_ty, op_name, range)) {
                        .resolved => |res_ty| try self.checkAssignable(range, res_ty, lhs_ty),
                        .diagnosed_err => {},
                        .not_found => try self.emitDiag(range, .err, "移位复合赋值运算符仅适用于整数类型"),
                    }
                }
            },
            .mod_assign, .bit_and_assign, .bit_or_assign, .bit_xor_assign => {
                const rhs_ty = if (ld == .prim and ld.prim.isInteger())
                    try self.checkExpr(rhs, lhs_ty)
                else
                    try self.synthExpr(rhs, .none);
                if (ld == .prim and ld.prim.isInteger()) return;
                if (rhs_ty == TypeInterner.err_ty) return;
                const op_name = switch (op) {
                    .mod_assign => "%",
                    .bit_and_assign => "&",
                    .bit_or_assign => "|",
                    .bit_xor_assign => "^",
                    else => "",
                };
                switch (try self.resolveBinaryOperatorOverload(lhs_ty, rhs, rhs_ty, op_name, range)) {
                    .resolved => |res_ty| try self.checkAssignable(range, res_ty, lhs_ty),
                    .diagnosed_err => {},
                    .not_found => try self.emitDiag(range, .err, "该类型不支持对应的复合赋值运算符"),
                }
            },
            .exp_assign => {
                if (lhs_ty == TypeInterner.int64_ty) {
                    _ = try self.checkExpr(rhs, TypeInterner.uint64_ty);
                    return;
                }
                const rhs_ty = try self.synthExpr(rhs, .none);
                if (rhs_ty == TypeInterner.err_ty) return;
                if (lhs_ty == TypeInterner.float64_ty) {
                    if (rhs_ty == TypeInterner.int64_ty or rhs_ty == TypeInterner.ideal_int_ty) {
                        if (rhs_ty == TypeInterner.ideal_int_ty) _ = try self.checkExpr(rhs, TypeInterner.int64_ty);
                        return;
                    }
                    if (rhs_ty == TypeInterner.float64_ty or rhs_ty == TypeInterner.ideal_float_ty) {
                        if (rhs_ty == TypeInterner.ideal_float_ty) _ = try self.checkExpr(rhs, TypeInterner.float64_ty);
                        return;
                    }
                }
                switch (try self.resolveBinaryOperatorOverload(lhs_ty, rhs, rhs_ty, "**", range)) {
                    .resolved => |res_ty| try self.checkAssignable(range, res_ty, lhs_ty),
                    .diagnosed_err => {},
                    .not_found => try self.emitDiag(range, .err, "该类型不支持对应的复合赋值运算符"),
                }
            },
            .add_assign, .sub_assign, .mul_assign, .div_assign => {
                const is_string_add = op == .add_assign and db.types.known.string_struct != null and
                    ld == .nominal and DefId.eql(ld.nominal.def, db.types.known.string_struct.?);
                if ((ld == .prim and ld.prim.isNumeric()) or is_string_add) {
                    _ = try self.checkExpr(rhs, lhs_ty);
                    return;
                }
                const rhs_ty = try self.synthExpr(rhs, .none);
                if (rhs_ty == TypeInterner.err_ty) return;
                const op_name = switch (op) {
                    .add_assign => "+",
                    .sub_assign => "-",
                    .mul_assign => "*",
                    .div_assign => "/",
                    else => "",
                };
                switch (try self.resolveBinaryOperatorOverload(lhs_ty, rhs, rhs_ty, op_name, range)) {
                    .resolved => |res_ty| try self.checkAssignable(range, res_ty, lhs_ty),
                    .diagnosed_err => {},
                    .not_found => try self.emitDiag(range, .err, "该类型不支持对应的复合赋值运算符"),
                }
            },
            .assign => unreachable,
        }
    }

    /// 二元运算符重载决议结果。
    const BinaryOverloadRes = union(enum) {
        resolved: TypeId,
        diagnosed_err,
        not_found,
    };

    /// 在目标类型成员与当前文件可见 `extend` 中查找一元运算符重载 `operator func op()`。
    fn resolveUnaryOperatorOverload(self: *ItemChecker, recv_ty: TypeId, op_text: []const u8, range: common.TextRange) PlatformError!TypeId {
        const op_id = try self.db.strings.intern(op_text);
        const cands = try self.collectMemberCandidates(recv_ty, op_id, true);
        if (cands.len == 0) {
            try self.emitDiag(range, .err, "该类型未定义对应的一元运算符");
            return TypeInterner.err_ty;
        }
        const outcome = try overload_mod.resolveCallOverload(self, .{
            .file = self.global_item.file,
            .access_ctx = self.currentAccessContext(),
            .call_range = range,
            .candidates = cands,
            .args = &.{},
            .receiver_ty = recv_ty,
        });
        return switch (outcome) {
            .resolved => |r| blk: {
                try self.recordLateRef(null, range, r.target, .call);
                break :blk r.ret_ty;
            },
            .ambiguous => blk: {
                try self.emitDiag(range, .err, "一元运算符重载命中多个候选，存在二义性");
                break :blk TypeInterner.err_ty;
            },
            .no_match => |nm| blk: {
                if (nm.inaccessible_candidates.len > 0) {
                    try self.emitDiag(range, .err, "对应的一元运算符重载在当前作用域不可访问");
                } else {
                    try self.emitDiag(range, .err, "未找到匹配的一元运算符重载实现");
                }
                break :blk TypeInterner.err_ty;
            },
        };
    }

    /// 在左操作数类型成员与当前文件可见 `extend` 中查找二元运算符重载 `operator func op(rhs)`。
    fn resolveBinaryOperatorOverload(
        self: *ItemChecker,
        lhs_ty: TypeId,
        rhs_expr: *const common.HirExpr,
        rhs_ty: TypeId,
        op_text: []const u8,
        range: common.TextRange,
    ) PlatformError!BinaryOverloadRes {
        const op_id = try self.db.strings.intern(op_text);
        const cands = try self.collectMemberCandidates(lhs_ty, op_id, true);
        if (cands.len == 0) return .not_found;
        const synth_args = [_]common.HirCallArg{.{
            .name = null,
            .is_inout = false,
            .value = rhs_expr,
            .range = rhs_expr.range(),
        }};
        const pre_tys = [_]TypeId{rhs_ty};
        const outcome = try overload_mod.resolveCallOverload(self, .{
            .file = self.global_item.file,
            .access_ctx = self.currentAccessContext(),
            .call_range = range,
            .candidates = cands,
            .args = &synth_args,
            .receiver_ty = lhs_ty,
            .precomputed_arg_tys = &pre_tys,
        });
        return switch (outcome) {
            .resolved => |r| blk: {
                try self.recordLateRef(null, range, r.target, .call);
                try self.checkUnsafeCallTarget(range, r.target);
                break :blk .{ .resolved = r.ret_ty };
            },
            .ambiguous => blk: {
                try self.emitDiag(range, .err, "二元运算符重载命中多个候选，存在二义性");
                break :blk .diagnosed_err;
            },
            .no_match => |nm| blk: {
                if (nm.inaccessible_candidates.len > 0) {
                    try self.emitDiag(range, .err, "目标二元运算符重载在当前作用域不可访问");
                    break :blk .diagnosed_err;
                }
                break :blk .not_found;
            },
        };
    }

    /// 检查下标索引表达式 `base[idx...]`（委托 `Operators.resolveIndexGet` 统一决议）。
    fn checkIndexExpr(self: *ItemChecker, idx: *const common.IndexExpr, pos: SynPos) PlatformError!TypeId {
        const db = self.db;
        const is_opt_chain = self.isOptionalChainBase(idx.base);
        const raw_base = if (is_opt_chain)
            try self.synthOptionalChainOperand(idx.base)
        else
            try self.synthExpr(idx.base, .none);
        const elem_res = try operators_mod.resolveIndexGet(self, raw_base, idx);
        if (elem_res == TypeInterner.err_ty) return TypeInterner.err_ty;
        if (idx.indices.len == 1) {
            const idx_ty = self.nodeTypeOf(idx.indices[0].id()) orelse TypeInterner.int64_ty;
            try const_domain_mod.checkIndexBounds(self, idx.base, raw_base, &idx.indices[0], idx_ty, idx.range);
        }
        const wrap_opt = is_opt_chain and !self.in_optional_chain and pos != .left_value;
        return if (wrap_opt) try db.types.internOption(elem_res) else elem_res;
    }

    /// 判定接收者表达式是否源自可选链（`a?`、`a?.b`、`a?(x)`、`a?[0]`）。
    /// 圆括号包裹的接收者（如 `(a?.b).c`）构成边界，`?` 不向外传播。
    fn isOptionalChainBase(self: *const ItemChecker, expr: *const common.HirExpr) bool {
        return switch (expr.*) {
            .optional => true,
            .field => |f| self.fieldContinuesOptionalChain(&f),
            .call => |c| !c.base_parenthesized and self.isOptionalChainBase(c.callee),
            .index => |i| !i.base_parenthesized and self.isOptionalChainBase(i.base),
            else => false,
        };
    }

    /// 判定字段访问是否延续可选链：接收者未被圆括号包裹且自身源自可选链。
    fn fieldContinuesOptionalChain(self: *const ItemChecker, f: *const common.FieldExpr) bool {
        return !f.base_parenthesized and self.isOptionalChainBase(f.base);
    }

    /// 判定路径表达式是否为含多个候选的重载函数组：作为实参使用时应由目标形参类型收敛，
    /// 不能先无期望地综合（否则会误报“重载函数作为值使用时存在二义性”）。
    pub fn isOverloadGroupPath(self: *const ItemChecker, p: *const common.PathExpr) bool {
        const key: common.HirKey = .{ .item = self.global_item.item, .hir = p.id };
        const ov = self.resolve_data.early_overloads.get(key) orelse return false;
        return ov.candidates.len > 1;
    }

    /// 根据重载决议 `.no_match` 的详细原因发射诊断（若仅因实参本身含 `err_ty` 导致则不产生重复级联诊断）。
    pub fn emitCallNoMatchDiag(
        self: *ItemChecker,
        range: common.TextRange,
        nm: anytype,
        fallback_msg: []const u8,
    ) PlatformError!void {
        if (nm.inaccessible_candidates.len > 0) {
            try self.emitDiag(range, .err, "目标可调用声明在当前作用域不可访问");
            return;
        }
        if (nm.has_err_arg) return;
        if (nm.matched_ignoring_expected_ret) {
            try self.emitDiag(range, .err, "函数调用返回类型与期望类型不兼容");
        } else if (nm.where_constraint_failed) {
            try self.emitDiag(range, .err, "泛型类型实参不满足 where 约束上界");
        } else if (nm.wrong_type_arg_count) {
            try self.emitDiag(range, .err, "泛型类型实参个数与目标声明不匹配");
        } else {
            try self.emitDiag(range, .err, fallback_msg);
        }
    }

    /// 解析路径表达式 `a`、`a.b.c`、`this.x`、`T.static_m` 与无限定枚举构造器糖。
    fn resolvePathExpr(
        self: *ItemChecker,
        p: *const common.PathExpr,
        expected: ?TypeId,
        allow_type_or_pkg: bool,
    ) PlatformError!TypeId {
        const db = self.db;
        if (p.segments.len == 0) return TypeInterner.err_ty;
        const key: common.HirKey = .{ .item = self.global_item.item, .hir = p.id };

        const seg0 = p.segments[0];
        if (!seg0.name.is_raw) {
            if (std.mem.eql(u8, seg0.name.text, "this")) {
                if (self.frame.owner != null and self.frame.isStatic()) {
                    try self.emitId(seg0.name.range, .sema_use_this_in_static);
                    return TypeInterner.err_ty;
                }
                const this_ty = try self.enclosingSelfType();
                if (this_ty == TypeInterner.err_ty) {
                    try self.emitDiag(seg0.name.range, .err, "this 只能在类型或 extend 声明内部使用");
                    return TypeInterner.err_ty;
                }
                if (p.segments.len == 1 and self.frame.isMutMember() and self.frame.owner != null and self.isStructDef(self.frame.owner.?)) {
                    try self.emitId(seg0.name.range, .sema_this_as_expr_in_mut_func);
                }
                if (self.frame.kind == .lambda or self.frame.kind == .nested_func) {
                    try capture_mod.checkCaptureThis(.{
                        .db = db,
                        .diags = &self.diagnostics,
                        .arena = self.arena,
                        .file = self.global_item.file,
                        .frame = self.frame,
                        .is_cfunc_lambda = self.cfunc_lambda_range != null,
                    }, seg0.name.range);
                }
                return self.resolveRemainingSegments(p.id, this_ty, p.segments[1..], expected, false, true);
            }
            if (std.mem.eql(u8, seg0.name.text, "super")) {
                if (self.frame.owner != null and self.frame.isStatic()) {
                    try self.emitId(seg0.name.range, .sema_use_this_in_static);
                    return TypeInterner.err_ty;
                }
                const super_ty = try self.enclosingSuperType();
                if (super_ty == TypeInterner.err_ty) {
                    try self.emitDiag(seg0.name.range, .err, "super 只能在存在父类的 class 声明内部使用");
                    return TypeInterner.err_ty;
                }
                return self.resolveRemainingSegments(p.id, super_ty, p.segments[1..], expected, false, true);
            }
        }

        if (self.resolve_data.early_bindings.get(key)) |sym| {
            if (sym == .def) {
                if (!try access_mod.checkAccess(db, sym.def, self.currentAccessContext())) {
                    try self.emitDiag(seg0.name.range, .err, "目标标识符在当前作用域不可访问");
                    return TypeInterner.err_ty;
                }
                try self.checkDirectMemberAccessContext(seg0.name.range, sym.def);
                if (self.frame.kind == .lambda or self.frame.kind == .nested_func) {
                    try capture_mod.checkCaptureInstanceMember(.{
                        .db = db,
                        .diags = &self.diagnostics,
                        .arena = self.arena,
                        .file = self.global_item.file,
                        .frame = self.frame,
                        .is_cfunc_lambda = self.cfunc_lambda_range != null,
                    }, seg0.name.range, sym.def);
                }
            } else if (sym == .local) {
                if (self.resolve_data.getLocal(sym.local.idx)) |loc| {
                    if (self.cfunc_lambda_range) |lr| {
                        // 声明位置在 CFunc lambda 范围之外的局部符号即被捕获的外层变量
                        if (loc.name_range.start < lr.start or loc.name_range.end > lr.end) {
                            const is_init = !loc.is_uninitialized_let or self.isInitializedLet(sym.local.idx);
                            try capture_mod.checkCaptureLocal(.{
                                .db = db,
                                .diags = &self.diagnostics,
                                .arena = self.arena,
                                .file = self.global_item.file,
                                .frame = self.frame,
                                .is_cfunc_lambda = true,
                            }, seg0.name.range, is_init);
                        }
                    } else if (loc.is_uninitialized_let and !self.isInitializedLet(sym.local.idx)) {
                        if (self.frame.kind == .lambda or self.frame.kind == .nested_func) {
                            try capture_mod.checkCaptureLocal(.{
                                .db = db,
                                .diags = &self.diagnostics,
                                .arena = self.arena,
                                .file = self.global_item.file,
                                .frame = self.frame,
                                .is_cfunc_lambda = false,
                            }, seg0.name.range, false);
                        }
                    }
                }
            }
            if (p.segments.len == 1) {
                if (!allow_type_or_pkg and try self.isTypeOrPkgSymbol(sym)) {
                    try self.emitDiag(seg0.name.range, .err, "类型名或包名不能直接作为表达式值使用");
                    return TypeInterner.err_ty;
                }
                const cur_ty = try self.typeOfSymbolRef(sym, seg0.type_args, expected);
                if (!allow_type_or_pkg) {
                    try self.checkUnsafeFunctionValue(seg0.name.range, sym);
                    try capture_mod.checkMutableFuncAsValue(db, &self.diagnostics, self.arena, self.global_item.file, seg0.name.range, sym);
                }
                if (sym == .def) {
                    try self.outgoing_refs.append(self.arena, .{
                        .target = sym.def,
                        .range = seg0.name.range,
                        .kind = .read,
                    });
                }
                return cur_ty;
            }
            // 多段路径：支持 `pkg.Item`、`Type.member`、`val.field.sub`
            var cur_ty = try self.typeOfSymbolRef(sym, seg0.type_args, expected);
            var seg_start: usize = 1;
            var next_is_type_recv = try self.isTypeReceiverSymbol(sym);
            if (sym == .pkg and p.segments.len >= 2) {
                const seg1 = p.segments[1];
                const seg1_id = try db.strings.intern(seg1.name.text);
                const ps = db.packageState(sym.pkg) catch {
                    try self.emitDiag(seg1.name.range, .err, "无法解析目标包中的符号");
                    return TypeInterner.err_ty;
                };
                const exps = ps.lookupTop(seg1_id);
                if (exps.len == 0) {
                    try self.emitDiag(seg1.name.range, .err, "目标包中未找到指定符号");
                    return TypeInterner.err_ty;
                }
                const rel = db.pkg_interner.relation(self.pkg_state.pkg_id, sym.pkg);
                var visible_cands: std.ArrayListUnmanaged(EarlyCandidate) = .empty;
                const scratch = self.scratch.allocator();
                for (exps) |exp| {
                    if (!access_mod.isVisibleInRelation(exp.vis, rel)) continue;
                    try visible_cands.append(scratch, .{ .ref = .{ .def = exp.def }, .scope_level = 0, .is_reexport = exp.is_reexport });
                }
                if (visible_cands.items.len == 0) {
                    try self.emitDiag(seg1.name.range, .err, "目标包中的该符号在当前作用域不可访问");
                    return TypeInterner.err_ty;
                }
                const target_sym: SymbolRef = if (visible_cands.items.len == 1)
                    visible_cands.items[0].ref
                else switch (try self.pickFunctionValueCandidate(visible_cands.items, expected)) {
                    .resolved => |r| r,
                    .ambiguous => {
                        try self.emitDiag(seg1.name.range, .err, "重载函数作为值使用时存在二义性");
                        return TypeInterner.err_ty;
                    },
                    .no_match => {
                        try self.emitDiag(seg1.name.range, .err, "没有与期望函数类型匹配的重载函数");
                        return TypeInterner.err_ty;
                    },
                };
                if (p.segments.len == 2 and !allow_type_or_pkg and try self.isTypeOrPkgSymbol(target_sym)) {
                    try self.emitDiag(seg1.name.range, .err, "类型名或包名不能直接作为表达式值使用");
                    return TypeInterner.err_ty;
                }
                if (p.segments.len == 2 and !allow_type_or_pkg) try self.checkUnsafeFunctionValue(seg1.name.range, target_sym);
                try self.recordLateRef(p.id, seg1.name.range, target_sym, .read);
                cur_ty = try self.typeOfSymbolRef(target_sym, seg1.type_args, expected);
                next_is_type_recv = try self.isTypeReceiverSymbol(target_sym);
                seg_start = 2;
            }
            return self.resolveRemainingSegments(p.id, cur_ty, p.segments[seg_start..], expected, next_is_type_recv, false);
        }

        // 若为重载函数组（作为高阶函数值使用）
        if (self.resolve_data.early_overloads.get(key)) |ov| {
            if (ov.candidates.len > 0) {
                switch (try self.pickFunctionValueCandidate(ov.candidates, expected)) {
                    .resolved => |c_ref| {
                        if (p.segments.len == 1 and !allow_type_or_pkg) try self.checkUnsafeFunctionValue(seg0.name.range, c_ref);
                        try self.recordLateRef(p.id, seg0.name.range, c_ref, .read);
                        const fn_ty = try self.typeOfSymbolRef(c_ref, seg0.type_args, expected);
                        return self.resolveRemainingSegments(p.id, fn_ty, p.segments[1..], expected, false, false);
                    },
                    .ambiguous => {
                        try self.emitDiag(seg0.name.range, .err, "重载函数作为值使用时存在二义性");
                        return TypeInterner.err_ty;
                    },
                    .no_match => {
                        try self.emitDiag(seg0.name.range, .err, "没有与期望函数类型匹配的重载函数");
                        return TypeInterner.err_ty;
                    },
                }
            }
            return TypeInterner.err_ty;
        }

        // 未命中常规声明时尝试无限定无参枚举构造器（如 `None`）
        if (p.segments.len == 1) {
            const name_id = try db.strings.intern(seg0.name.text);
            const enum_cands = try overload_mod.findEnumSugarCandidates(self, db.gpa, name_id, null, expected);
            defer db.gpa.free(enum_cands);
            if (enum_cands.len == 1) {
                const cdef = enum_cands[0];
                try self.recordLateRef(p.id, seg0.name.range, .{ .def = cdef }, .read);
                return self.instantiateEnumCtorValueType(cdef, seg0.type_args, expected);
            } else if (enum_cands.len > 1) {
                try self.emitDiag(seg0.name.range, .err, "无限定枚举构造器存在二义性");
                return TypeInterner.err_ty;
            }
        }

        try self.emitDiag(seg0.name.range, .err, "未定义的标识符");
        return TypeInterner.err_ty;
    }

    /// 判定符号是否为不能直接充当普通表达式值的类型名或包名。
    fn isTypeOrPkgSymbol(self: *ItemChecker, sym: SymbolRef) PlatformError!bool {
        return switch (sym) {
            .pkg, .prim, .type_param => true,
            .def => |d| blk: {
                const entry = self.db.getDef(d) catch break :blk false;
                break :blk switch (entry.kind) {
                    .class_, .struct_, .enum_, .interface_, .type_alias, .extend_ => true,
                    else => false,
                };
            },
            .local => false,
        };
    }

    /// 判定符号是否为类型名接收者（用于区分 `Type.member` 与 `instance.member`）。
    fn isTypeReceiverSymbol(self: *ItemChecker, sym: SymbolRef) PlatformError!bool {
        return switch (sym) {
            .prim, .type_param => true,
            .def => |d| blk: {
                const entry = self.db.getDef(d) catch break :blk false;
                break :blk switch (entry.kind) {
                    .class_, .struct_, .enum_, .interface_, .type_alias => true,
                    else => false,
                };
            },
            .pkg, .local => false,
        };
    }

    /// 校验无限定直接访问当前容器成员时的静态上下文与 open/abstract 构造器限制。
    fn checkDirectMemberAccessContext(self: *ItemChecker, range: common.TextRange, def_id: DefId) PlatformError!void {
        const owner = self.frame.owner orelse return;
        const entry = self.db.getDef(def_id) catch return;
        if (entry.kind != .field and entry.kind != .prop and entry.kind != .method) return;
        if (!try context_mod.isMemberOfOrInheritedBy(self.db, owner, def_id)) return;
        if (self.frame.isStatic() and !entry.flags.is_static) {
            try self.emitId(range, .sema_non_static_member_in_static);
            return;
        }
        if (self.frame.isInstanceCtor() and !entry.flags.is_static and (entry.kind == .method or entry.kind == .prop)) {
            if (try context_mod.isOpenOrAbstractClass(self.db, owner)) {
                try self.emitId(range, .sema_illegal_member_used_in_open_constructor);
            }
        }
    }

    /// 校验调用决议目标在当前调用帧中的上下文合法性（静态/实例、`mut` 接收者、`const` 调用链、open/abstract 构造器）。
    fn checkCallContextRules(
        self: *ItemChecker,
        range: common.TextRange,
        target: SymbolRef,
        recv_kind: CallReceiverKind,
        receiver_ty: ?TypeId,
        recv_expr: ?*const common.HirExpr,
    ) PlatformError!void {
        if (target != .def) return;
        const db = self.db;
        const entry = db.getDef(target.def) catch return;

        // 1. 静态与实例上下文匹配
        if (entry.kind == .method) {
            switch (recv_kind) {
                .type_name => {
                    if (!entry.flags.is_static) {
                        try self.emitId(range, .sema_non_static_member_by_type);
                    }
                },
                .instance, .this_or_super => {
                    if (entry.flags.is_static) {
                        try self.emitId(range, .sema_static_member_by_instance);
                    }
                },
                .none => {
                    if (self.frame.isStatic() and !entry.flags.is_static) {
                        if (self.frame.owner) |owner| {
                            if (try context_mod.isMemberOfOrInheritedBy(db, owner, target.def)) {
                                try self.emitId(range, .sema_non_static_member_in_static);
                            }
                        }
                    }
                },
            }
        }

        // 2. open/abstract 类构造器内调用本类或父类的实例方法
        if ((recv_kind == .none or recv_kind == .this_or_super) and self.frame.isInstanceCtor() and entry.kind == .method and !entry.flags.is_static) {
            if (self.frame.owner) |owner| {
                if (try context_mod.isOpenOrAbstractClass(db, owner) and try context_mod.isMemberOfOrInheritedBy(db, owner, target.def)) {
                    try self.emitId(range, .sema_illegal_member_used_in_open_constructor);
                }
            }
        }

        // 3. 不可变值调用 mut 方法
        if (entry.kind == .method and entry.flags.is_mut and !entry.flags.is_static) {
            switch (recv_kind) {
                .none, .this_or_super => {
                    if (self.frame.owner) |owner| {
                        const self_ty = try self.enclosingSelfType();
                        if (self_ty != TypeInterner.err_ty and self.isValueType(self_ty) and !self.frame.isInstanceCtor() and !self.frame.isMutMember()) {
                            _ = owner;
                            try self.emitId(range, .sema_immutable_access_mutable_func);
                        }
                    }
                },
                .instance => {
                    if (receiver_ty) |rty| {
                        if (rty != TypeInterner.err_ty and self.isValueType(rty)) {
                            if (recv_expr) |re| {
                                if (!self.isReceiverMutableForMutCall(re)) {
                                    try self.emitId(range, .sema_immutable_access_mutable_func);
                                }
                            }
                        }
                    }
                },
                .type_name => {},
            }
        }

        // 4. const 函数/构造器调用非 const 源码函数
        if (self.frame.isConst() and entry.origin != null and !entry.flags.is_const and !entry.annotation.is_intrinsic) {
            if (entry.kind == .func_ or entry.kind == .method or entry.kind == .constructor or entry.kind == .primary_ctor) {
                try self.emitId(range, .sema_const_func_calls_non_const);
            }
        }
    }

    /// 判定值类型接收者表达式是否可变（用于 `mut` 方法调用合法性检查）。
    fn isReceiverMutableForMutCall(self: *ItemChecker, expr: *const common.HirExpr) bool {
        return switch (expr.*) {
            .path => |p| blk: {
                if (p.segments.len == 0) break :blk true;
                const key: common.HirKey = .{ .item = self.global_item.item, .hir = p.id };
                const sym = self.resolve_data.early_bindings.get(key) orelse break :blk true;
                break :blk switch (sym) {
                    .local => |lid| if (self.resolve_data.getLocal(lid.idx)) |loc| loc.is_mut else true,
                    .def => |did| if (self.db.getDef(did)) |de| switch (de.kind) {
                        .variable, .constant, .field, .prop => de.flags.is_mut,
                        else => true,
                    } else |_| true,
                    else => true,
                };
            },
            .field => |f| blk: {
                const sym = self.late_bindings.get(f.id) orelse break :blk true;
                if (sym == .def) {
                    if (self.db.getDef(sym.def)) |de| {
                        if ((de.kind == .field or de.kind == .prop) and !de.flags.is_mut) break :blk false;
                    } else |_| {}
                }
                const b_idx = f.base.id().index();
                const base_ty = if (b_idx < self.node_types.len) self.node_types[b_idx] else TypeInterner.err_ty;
                if (base_ty != TypeInterner.err_ty and self.isValueType(base_ty)) {
                    break :blk self.isReceiverMutableForMutCall(f.base);
                }
                break :blk true;
            },
            .index => true,
            else => false,
        };
    }

    /// 沿路径后续点分段逐段解析成员字段、属性、枚举构造器或方法。
    fn resolveRemainingSegments(
        self: *ItemChecker,
        hir_id: common.HirId,
        start_ty: TypeId,
        segs: []const common.ExprPathSegment,
        expected: ?TypeId,
        first_is_type_recv: bool,
        first_is_this_or_super: bool,
    ) PlatformError!TypeId {
        var cur_ty = start_ty;
        for (segs, 0..) |seg, i| {
            const is_type_recv = if (i == 0) first_is_type_recv else false;
            const is_this_super = if (i == 0) first_is_this_or_super else false;
            cur_ty = try self.lookupMemberType(hir_id, cur_ty, seg.name, seg.type_args, expected, false, is_type_recv, is_this_super);
        }
        return cur_ty;
    }

    /// 解析显式 `FieldExpr`（`base.name` 或可选链 `base?.name`）。
    fn resolveFieldExpr(self: *ItemChecker, f: *const common.FieldExpr, expected: ?TypeId, pos: SynPos) PlatformError!TypeId {
        const is_opt_chain = self.fieldContinuesOptionalChain(f);
        const raw_base = if (is_opt_chain)
            try self.synthOptionalChainOperand(f.base)
        else
            try self.synthExpr(f.base, .none);
        const wrap_opt = is_opt_chain and !self.in_optional_chain and pos != .left_value;
        return self.lookupMemberType(f.id, raw_base, f.name, f.type_args, expected, wrap_opt, false, false);
    }

    /// 按接收者类型与成员名称查找字段、属性、方法或枚举构造器并记录晚绑定。
    fn lookupMemberType(
        self: *ItemChecker,
        hir_id: common.HirId,
        recv_ty: TypeId,
        member_name: common.Name,
        type_args: []const common.HirType,
        expected: ?TypeId,
        wrap_option_result: bool,
        is_type_receiver: bool,
        is_this_or_super: bool,
    ) PlatformError!TypeId {
        const db = self.db;
        if (recv_ty == TypeInterner.err_ty) return TypeInterner.err_ty;

        // 内建类型成员：`VArray<T, $N>.size` 与 `CPointer<T>` 常用内建方法值
        switch (db.types.get(recv_ty)) {
            .varray => {
                if (std.mem.eql(u8, member_name.text, "size")) {
                    const ty = TypeInterner.int64_ty;
                    return if (wrap_option_result) try db.types.internOption(ty) else ty;
                }
            },
            .cpointer => |elem_ty| {
                const builtin_fn: ?TypeId = if (std.mem.eql(u8, member_name.text, "isNull") or std.mem.eql(u8, member_name.text, "isNotNull"))
                    try db.types.intern(.{ .func = .{ .params = TypeListId.empty, .ret = TypeInterner.bool_ty, .is_cfunc = false } })
                else if (std.mem.eql(u8, member_name.text, "read"))
                    try db.types.intern(.{ .func = .{ .params = TypeListId.empty, .ret = elem_ty, .is_cfunc = false } })
                else if (std.mem.eql(u8, member_name.text, "write"))
                    try db.types.intern(.{ .func = .{ .params = try db.types.internList(&.{elem_ty}), .ret = TypeInterner.unit_ty, .is_cfunc = false } })
                else
                    null;
                if (builtin_fn) |bf| {
                    return if (wrap_option_result) try db.types.internOption(bf) else bf;
                }
            },
            else => {},
        }

        const name_id = try db.strings.intern(member_name.text);
        const cands = try self.collectMemberCandidatesWithKind(recv_ty, name_id, false, is_type_receiver);
        if (cands.len == 0) {
            try self.emitDiag(member_name.range, .err, "该类型不存在指定成员");
            return TypeInterner.err_ty;
        }

        const access_ctx = self.currentAccessContext();
        var visible_cands: std.ArrayListUnmanaged(EarlyCandidate) = .empty;
        const scratch = self.scratch.allocator();
        for (cands) |cand| {
            if (cand.ref != .def) continue;
            if (!try access_mod.checkAccess(db, cand.ref.def, access_ctx)) continue;
            try visible_cands.append(scratch, cand);
        }
        if (visible_cands.items.len == 0) {
            try self.emitDiag(member_name.range, .err, "目标成员在当前作用域不可访问");
            return TypeInterner.err_ty;
        }

        const chosen: EarlyCandidate = if (visible_cands.items.len == 1)
            visible_cands.items[0]
        else blk: {
            // 若存在非方法成员（字段/属性/枚举变体）优先选择
            for (visible_cands.items) |vc| {
                const ve = db.getDef(vc.ref.def) catch continue;
                if (ve.kind != .method and ve.kind != .func_) break :blk vc;
            }
            // 按接收者替换后的形参签名去重，使子类 override/redef 覆写方法遮蔽父类同签名方法而不触发二义性
            var dedup_cands: std.ArrayListUnmanaged(EarlyCandidate) = .empty;
            var seen_param_lists: std.ArrayListUnmanaged(TypeListId) = .empty;
            for (visible_cands.items) |vc| {
                const sig = db.callableHeaderSig(.{ .def = vc.ref.def }) catch {
                    try dedup_cands.append(scratch, vc);
                    continue;
                };
                const inst_ps = try scratch.alloc(TypeId, sig.params.len);
                for (sig.params, 0..) |p, pi| {
                    var p_ty = p.ty;
                    if (vc.member_type_params.len > 0 and vc.member_type_args != TypeListId.empty) {
                        p_ty = try subtype_mod.substituteNominalParams(db, p_ty, vc.member_type_params, db.types.getList(vc.member_type_args));
                    } else if (db.types.get(recv_ty) == .nominal) {
                        const nom = db.types.get(recv_ty).nominal;
                        if (db.nominalHeaderOf(nom.def)) |nh| {
                            p_ty = try subtype_mod.substituteNominalParams(db, p_ty, nh.type_params, db.types.getList(nom.args));
                        } else |_| {}
                    }
                    inst_ps[pi] = p_ty;
                }
                const p_list = try db.types.internList(inst_ps);
                var dup_sig = false;
                for (seen_param_lists.items) |existing_pl| {
                    if (existing_pl == p_list) {
                        dup_sig = true;
                        break;
                    }
                }
                if (!dup_sig) {
                    try seen_param_lists.append(scratch, p_list);
                    try dedup_cands.append(scratch, vc);
                }
            }
            if (dedup_cands.items.len == 1) break :blk dedup_cands.items[0];
            const expected_inner = if (wrap_option_result and expected != null) db.types.unwrapOptionOnce(expected.?) else expected;
            const picked: SymbolRef = switch (try self.pickFunctionValueCandidate(dedup_cands.items, expected_inner)) {
                .resolved => |r| r,
                .ambiguous => {
                    try self.emitDiag(member_name.range, .err, "成员重载方法作为值使用时存在二义性");
                    return TypeInterner.err_ty;
                },
                .no_match => {
                    try self.emitDiag(member_name.range, .err, "没有与期望函数类型匹配的成员方法");
                    return TypeInterner.err_ty;
                },
            };
            for (visible_cands.items) |vc| {
                if (SymbolRef.eql(vc.ref, picked)) break :blk vc;
            }
            break :blk visible_cands.items[0];
        };

        const entry = db.getDef(chosen.ref.def) catch return TypeInterner.err_ty;
        if (is_type_receiver and !entry.flags.is_static and entry.kind != .enum_variant and entry.kind != .constructor and entry.kind != .primary_ctor) {
            try self.emitId(member_name.range, .sema_non_static_member_by_type);
        } else if (!is_type_receiver and entry.flags.is_static) {
            try self.emitId(member_name.range, .sema_static_member_by_instance);
        }
        if (is_this_or_super and self.frame.isInstanceCtor() and !entry.flags.is_static and (entry.kind == .method or entry.kind == .prop)) {
            if (self.frame.owner) |owner| {
                if (try context_mod.isOpenOrAbstractClass(db, owner)) {
                    try self.emitId(member_name.range, .sema_illegal_member_used_in_open_constructor);
                }
            }
        }
        try self.recordLateRef(hir_id, member_name.range, chosen.ref, .read);

        var raw_ty: TypeId = switch (entry.kind) {
            .field, .variable, .constant => try self.queryVarType(chosen.ref.def),
            .prop => try db.propTypeOf(chosen.ref.def),
            .enum_variant => blk: {
                // 经具名类型限定访问的枚举构造器（如 `Option<FileInfo>.None`）直接取接收者具体化枚举类型；
                // 未经类型实参化的泛型枚举类型名（如 `Option.None`）按期望类型实例化，避免得到缺少类型实参的枚举类型。
                if (db.types.get(recv_ty) == .nominal and entry.owner != null and
                    DefId.eql(db.types.get(recv_ty).nominal.def, entry.owner.?))
                {
                    const nom = db.types.get(recv_ty).nominal;
                    const instantiated = if (db.nominalHeaderOf(nom.def)) |nh|
                        nh.type_params.len == 0 or db.types.getList(nom.args).len == nh.type_params.len
                    else |_|
                        false;
                    if (instantiated) break :blk recv_ty;
                }
                break :blk try self.instantiateEnumCtorValueType(chosen.ref.def, &.{}, expected);
            },
            .method, .func_, .constructor, .primary_ctor => blk: {
                const sig = db.callableHeaderSig(.{ .def = chosen.ref.def }) catch break :blk TypeInterner.err_ty;
                break :blk try self.funcTypeFromCallableSig(sig, null);
            },
            else => TypeInterner.err_ty,
        };

        // 使用命中选择记录的宿主泛型映射（自身实参化、父类型实参化或 extend 目标实参化）替换成员签名中的类型形参
        if (chosen.member_type_params.len > 0 and chosen.member_type_args != TypeListId.empty) {
            raw_ty = try subtype_mod.substituteNominalParams(db, raw_ty, chosen.member_type_params, db.types.getList(chosen.member_type_args));
        } else if (db.types.get(recv_ty) == .nominal) {
            const nom = db.types.get(recv_ty).nominal;
            if (db.nominalHeaderOf(nom.def)) |nh| {
                raw_ty = try subtype_mod.substituteNominalParams(db, raw_ty, nh.type_params, db.types.getList(nom.args));
            } else |_| {}
        }
        _ = type_args;
        if (raw_ty == TypeInterner.err_ty) return TypeInterner.err_ty;
        return if (wrap_option_result) try db.types.internOption(raw_ty) else raw_ty;
    }

    /// 检查 `CPointer<T>` 内建成员方法调用（`isNull`、`isNotNull`、`read`、`write`）。
    fn checkCPointerMethodCall(
        self: *ItemChecker,
        c: *const common.CallExpr,
        recv_ty: TypeId,
        method_name: []const u8,
        expected: ?TypeId,
        wrap_opt: bool,
    ) PlatformError!?TypeId {
        const db = self.db;
        const elem_ty = db.types.get(recv_ty).cpointer;
        // 该快捷分支绕过普通成员调用检查和 `DefFlags` 调用位检查，因此在这里按成员的 `is_unsafe` 复核。
        if (!self.frame.unsafe_ and try self.memberIsUnsafe(recv_ty, method_name)) {
            try self.emitDiag(c.range, .err, "必须在 unsafe 上下文中调用");
        }
        const ret_inner: TypeId = if (std.mem.eql(u8, method_name, "isNull") or std.mem.eql(u8, method_name, "isNotNull")) blk: {
            if (c.args.len != 0 or c.trailing_lambda != null) {
                try self.emitDiag(c.range, .err, "CPointer 判空方法不接受任何实参");
                for (c.args) |arg| _ = try self.synthExpr(arg.value, .expr_arg);
                if (c.trailing_lambda) |tl| _ = try self.synthExpr(tl, .expr_arg);
            }
            break :blk TypeInterner.bool_ty;
        } else if (std.mem.eql(u8, method_name, "read")) blk: {
            if (c.trailing_lambda != null or c.args.len > 1) {
                try self.emitDiag(c.range, .err, "CPointer.read 仅接受 0 个或 1 个 Int64 偏移参数");
                for (c.args) |arg| _ = try self.synthExpr(arg.value, .expr_arg);
                if (c.trailing_lambda) |tl| _ = try self.synthExpr(tl, .expr_arg);
            } else if (c.args.len == 1) {
                _ = try self.checkExpr(c.args[0].value, TypeInterner.int64_ty);
            }
            break :blk elem_ty;
        } else if (std.mem.eql(u8, method_name, "write")) blk: {
            if (c.trailing_lambda == null and c.args.len == 1) {
                _ = try self.checkExpr(c.args[0].value, elem_ty);
            } else if (c.trailing_lambda == null and c.args.len == 2) {
                _ = try self.checkExpr(c.args[0].value, TypeInterner.int64_ty);
                _ = try self.checkExpr(c.args[1].value, elem_ty);
            } else {
                try self.emitDiag(c.range, .err, "CPointer.write 实参个数不合法");
                for (c.args) |arg| _ = try self.synthExpr(arg.value, .expr_arg);
                if (c.trailing_lambda) |tl| _ = try self.synthExpr(tl, .expr_arg);
            }
            break :blk TypeInterner.unit_ty;
        } else return null;

        const final_ret = if (wrap_opt and ret_inner != TypeInterner.err_ty)
            try db.types.internOption(ret_inner)
        else
            ret_inner;
        if (expected) |exp| {
            try self.checkAssignable(c.range, final_ret, exp);
        }
        return final_ret;
    }

    /// 检查类型别名调用（覆盖基础类型转换如 `Byte(65)`、`Int(3.14)` 与泛型/非泛型构造器别名如 `IntEmpty()`）。
    fn checkTypeAliasCall(
        self: *ItemChecker,
        c: *const common.CallExpr,
        alias_def: DefId,
        explicit_targs: []const TypeId,
        expected: ?TypeId,
    ) PlatformError!TypeId {
        const db = self.db;
        const tah = db.typeAliasHeaderOf(alias_def) catch return TypeInterner.err_ty;
        switch (type_apply_mod.checkArity(tah.type_params.len, explicit_targs.len, true)) {
            .ok => {},
            .non_generic_type_args => {
                try self.emitId(c.range, .sema_non_generic_type_args);
                for (c.args) |arg| _ = try self.synthExpr(arg.value, .expr_arg);
                if (c.trailing_lambda) |tl| _ = try self.synthExpr(tl, .expr_arg);
                return TypeInterner.err_ty;
            },
            .wrong_type_arg_count, .bare_generic => {
                try self.emitDiag(c.range, .err, "类型别名泛型类型实参个数不匹配");
                for (c.args) |arg| _ = try self.synthExpr(arg.value, .expr_arg);
                if (c.trailing_lambda) |tl| _ = try self.synthExpr(tl, .expr_arg);
                return TypeInterner.err_ty;
            },
        }

        const inst_target = if (tah.type_params.len > 0 and explicit_targs.len == tah.type_params.len)
            try subtype_mod.substituteNominalParams(db, tah.target, tah.type_params, explicit_targs)
        else
            tah.target;

        if (inst_target == TypeInterner.err_ty) {
            for (c.args) |arg| _ = try self.synthExpr(arg.value, .expr_arg);
            if (c.trailing_lambda) |tl| _ = try self.synthExpr(tl, .expr_arg);
            return TypeInterner.err_ty;
        }

        switch (db.types.get(inst_target)) {
            .cpointer => {
                if (c.args.len != 0 or c.trailing_lambda != null) {
                    try self.emitDiag(c.range, .err, "CPointer 类型别名构造调用不接受实参");
                    for (c.args) |arg| _ = try self.synthExpr(arg.value, .expr_arg);
                    if (c.trailing_lambda) |tl| _ = try self.synthExpr(tl, .expr_arg);
                    return TypeInterner.err_ty;
                }
                try self.recordLateRef(c.id, c.callee.range(), .{ .def = alias_def }, .call);
                if (expected) |exp| try self.checkAssignable(c.range, inst_target, exp);
                return inst_target;
            },
            .prim => {
                if (c.args.len != 1 or c.trailing_lambda != null or c.args[0].name != null) {
                    try self.emitDiag(c.range, .err, "基础类型转换仅接受 1 个位置实参");
                    for (c.args) |arg| _ = try self.synthExpr(arg.value, .expr_arg);
                    if (c.trailing_lambda) |tl| _ = try self.synthExpr(tl, .expr_arg);
                    return TypeInterner.err_ty;
                }
                const raw_val = try self.synthExpr(c.args[0].value, .expr_arg);
                const val_ty = try db.types.replaceIdeal(raw_val);
                if (val_ty == TypeInterner.err_ty) return inst_target;
                if (!isValidPrimTypeConv(db.types.get(inst_target), db.types.get(val_ty))) {
                    try self.emitDiag(c.range, .err, "不支持将该类型转换为目标基础类型");
                    return TypeInterner.err_ty;
                }
                try self.recordLateRef(c.id, c.callee.range(), .{ .def = alias_def }, .call);
                if (expected) |exp| {
                    try self.checkAssignable(c.range, inst_target, exp);
                }
                return inst_target;
            },
            .func => |f| {
                // `type F = CFunc<(A) -> B>` 的别名调用等价于 `CFunc` 构造器：恰好 1 个 CPointer 位置实参；
                // 普通函数类型别名的调用仍不受支持。
                if (!f.is_cfunc) {
                    try self.emitDiag(c.callee.range(), .err, "目标类型别名不支持直接调用");
                    for (c.args) |arg| _ = try self.synthExpr(arg.value, .expr_arg);
                    if (c.trailing_lambda) |tl| _ = try self.synthExpr(tl, .expr_arg);
                    return TypeInterner.err_ty;
                }
                if (c.args.len != 1 or c.args[0].name != null or c.trailing_lambda != null) {
                    try self.emitDiag(c.range, .err, "CFunc 构造器必须恰好提供 1 个 CPointer 实参");
                    try self.synthArgsOfFailedCall(c);
                    return TypeInterner.err_ty;
                }
                const arg_ty = try db.types.replaceIdeal(try self.synthExpr(c.args[0].value, .expr_arg));
                if (arg_ty != TypeInterner.err_ty and db.types.get(arg_ty) != .cpointer) {
                    try self.emitDiag(c.args[0].range, .err, "CFunc 构造器实参必须是 CPointer");
                }
                try self.recordLateRef(c.id, c.callee.range(), .{ .def = alias_def }, .call);
                if (expected) |exp| try self.checkAssignable(c.range, inst_target, exp);
                return inst_target;
            },
            .nominal => |nom| {
                const de = db.getDef(nom.def) catch return TypeInterner.err_ty;
                if (de.kind == .class_ or de.kind == .struct_) {
                    const fwd_targs: []const TypeId = if (tah.type_params.len > 0 and explicit_targs.len == 0)
                        &.{}
                    else
                        db.types.getList(nom.args);
                    return self.checkConstructorCall(c, nom.def, fwd_targs, expected, false);
                }
                try self.emitDiag(c.callee.range(), .err, "目标类型别名不是可构造类型");
                for (c.args) |arg| _ = try self.synthExpr(arg.value, .expr_arg);
                if (c.trailing_lambda) |tl| _ = try self.synthExpr(tl, .expr_arg);
                return TypeInterner.err_ty;
            },
            else => {
                try self.emitDiag(c.callee.range(), .err, "目标类型别名不支持直接调用");
                for (c.args) |arg| _ = try self.synthExpr(arg.value, .expr_arg);
                if (c.trailing_lambda) |tl| _ = try self.synthExpr(tl, .expr_arg);
                return TypeInterner.err_ty;
            },
        }
    }

    /// 从期望类型（剥离 `Option`）中推导 `CPointer` 的元素类型：`CPointer<T>` 取 `T`，`CString` 取 `UInt8`。
    fn cpointerElemOfExpected(self: *ItemChecker, expected: ?TypeId) ?TypeId {
        const exp = expected orelse return null;
        const unboxed = self.db.types.unboxOption(exp);
        return switch (self.db.types.get(unboxed)) {
            .cpointer => |elem| elem,
            .prim => |pk| if (pk == .cstring) TypeInterner.uint8_ty else null,
            else => null,
        };
    }

    /// 从期望类型（剥离 `Option`）中推导 `RawArray` 的元素类型。
    fn rawArrayElemOfExpected(self: *ItemChecker, expected: ?TypeId) ?TypeId {
        const exp = expected orelse return null;
        const unboxed = self.db.types.unboxOption(exp);
        return switch (self.db.types.get(unboxed)) {
            .raw_array => |elem| elem,
            else => null,
        };
    }

    /// 校验 `inout` 实参的操作数与类型：必须为可写变量，类型满足 `CType` 约束且不能为 `CString`。
    ///
    /// 对应编译器 `ChkInoutFuncArg` / `ChkInoutRefExpr` 的基本约束；成员访问的容器可变性由既有
    /// 赋值可写性检查覆盖，本函数只拒绝明显非变量的操作数与不满足约束的类型。
    ///
    /// 指针内存约定：`expr` 与 `ty` 仅作只读借用，不转移所有权。
    pub fn checkInoutOperand(self: *ItemChecker, expr: *const common.HirExpr, ty: TypeId) PlatformError!void {
        const db = self.db;
        if (ty == TypeInterner.err_ty) return;
        switch (expr.*) {
            .path => |p| if (p.segments.len == 1) {
                const key: common.HirKey = .{ .item = self.global_item.item, .hir = p.id };
                var mutable = false;
                if (self.resolve_data.early_bindings.get(key)) |sym| switch (sym) {
                    .local => |id| {
                        if (self.resolve_data.getLocal(id.idx)) |loc| mutable = loc.is_mut;
                    },
                    .def => |d| {
                        if (db.getDef(d)) |de| mutable = de.flags.is_mut else |_| {}
                    },
                    else => {},
                };
                if (!mutable) {
                    try self.emitDiag(expr.range(), .err, "'inout' 只能修饰用 'var' 定义的变量");
                    return;
                }
            },
            .int_lit, .float_lit, .string_lit, .rune_lit, .bool_lit, .unit_lit, .lambda, .call, .binary, .unary, .if_expr, .match_expr, .array_lit, .tuple_lit, .spawn, .try_expr, .synchronized, .range_expr, .block, .quote, .str_interp => {
                try self.emitDiag(expr.range(), .err, "'inout' 只能修饰变量");
                return;
            },
            else => {},
        }
        if (!try subtype_mod.isCType(db, ty)) {
            try self.emitDiag(expr.range(), .err, "'inout' 操作数的类型必须满足 CType 约束");
            return;
        }
        if (db.types.get(ty) == .prim and db.types.get(ty).prim == .cstring) {
            try self.emitDiag(expr.range(), .err, "'inout' 操作数不能为 CString");
        }
    }

    /// 构造 `(Int64) -> ret` 的初始化函数类型。
    fn initFnTy(self: *ItemChecker, ret: TypeId) PlatformError!TypeId {
        return self.db.types.intern(.{ .func = .{
            .params = try self.db.types.internList(&.{TypeInterner.int64_ty}),
            .ret = ret,
            .is_cfunc = false,
        } });
    }

    /// 判定函数类型是否为单 `Int64` 形参的初始化函数。
    fn isInitFnType(self: *ItemChecker, ty: TypeId) bool {
        const data = self.db.types.get(ty);
        if (data != .func) return false;
        const params = self.db.types.getList(data.func.params);
        return params.len == 1 and params[0] == TypeInterner.int64_ty;
    }

    /// 从 `Array<T>` 或实现 `Collection<T>` 的实参类型提取元素类型。
    fn collectionElemOfType(self: *ItemChecker, ty: TypeId) PlatformError!?TypeId {
        const db = self.db;
        if (db.types.get(ty) == .nominal) {
            const nom = db.types.get(ty).nominal;
            if (db.types.known.array_struct) |arr_def| {
                if (DefId.eql(nom.def, arr_def)) {
                    const args = db.types.getList(nom.args);
                    if (args.len == 1) return args[0];
                }
            }
        }
        const coll_def = db.types.known.collection_iface orelse return null;
        const promoted = try subtype_mod.promote(db, db.gpa, self.global_item.file, ty, coll_def);
        defer db.gpa.free(promoted);
        for (promoted) |p| {
            if (db.types.get(p) != .nominal) continue;
            const nom = db.types.get(p).nominal;
            if (!DefId.eql(nom.def, coll_def)) continue;
            const args = db.types.getList(nom.args);
            if (args.len == 1) return args[0];
        }
        return null;
    }

    /// 检查 `RawArray<T>(...)` 构造调用：空构造、`size + repeat/位置实参` 与集合构造。
    fn checkRawArrayCtor(
        self: *ItemChecker,
        c: *const common.CallExpr,
        explicit_targs: []const TypeId,
        expected: ?TypeId,
    ) PlatformError!TypeId {
        const db = self.db;
        if (explicit_targs.len > 1) {
            try self.emitDiag(c.range, .err, "RawArray 构造调用最多提供 1 个类型实参");
            try self.synthArgsOfFailedCall(c);
            return TypeInterner.err_ty;
        }
        var elem_ty: ?TypeId = if (explicit_targs.len == 1) explicit_targs[0] else self.rawArrayElemOfExpected(expected);
        if (elem_ty == TypeInterner.err_ty) return TypeInterner.err_ty;

        const total_args = c.args.len + @as(usize, if (c.trailing_lambda != null) 1 else 0);
        switch (total_args) {
            0 => {
                const elem = elem_ty orelse {
                    try self.emitDiag(c.range, .err, "无法从上下文推导 RawArray 的元素类型");
                    return TypeInterner.err_ty;
                };
                return self.finishRawArrayCtor(c.range, elem, expected);
            },
            1 => {
                if (c.trailing_lambda != null) {
                    try self.emitDiag(c.range, .err, "RawArray 构造器不接受尾随闭包作为集合实参");
                    try self.synthArgsOfFailedCall(c);
                    return TypeInterner.err_ty;
                }
                const arg = c.args[0];
                if (arg.name) |arg_name| {
                    if (!std.mem.eql(u8, arg_name.text, "elements")) {
                        try self.emitDiag(arg_name.range, .err, "RawArray 构造器不识别该命名实参");
                        _ = try self.synthExpr(arg.value, .expr_arg);
                        return TypeInterner.err_ty;
                    }
                }
                // 元素类型已确定且实参为数组字面量时按 `Array<elem>` 重检：无目标类型综合会把
                // `[1, 2, 3]` 默认化为 `Array<Int64>`，随后只比较集合元素类型会误判为与 `UInt8` 不兼容。
                if (elem_ty) |elem| {
                    const arr_ty = try db.types.internArray(elem);
                    if (arg.value.* == .array_lit and arr_ty != TypeInterner.err_ty) {
                        _ = try self.checkExpr(arg.value, arr_ty);
                        return self.finishRawArrayCtor(c.range, elem, expected);
                    }
                }
                const arg_ty = try db.types.replaceIdeal(try self.synthExpr(arg.value, .expr_arg));
                if (arg_ty == TypeInterner.err_ty) return TypeInterner.err_ty;
                const collection_elem = try self.collectionElemOfType(arg_ty);
                const elem = elem_ty orelse collection_elem orelse {
                    try self.emitDiag(arg.range, .err, "无法从 RawArray 的集合实参推导元素类型");
                    return TypeInterner.err_ty;
                };
                if (collection_elem) |ce| {
                    if (db.types.get(arg_ty) == .nominal and db.types.known.array_struct != null and
                        DefId.eql(db.types.get(arg_ty).nominal.def, db.types.known.array_struct.?))
                    {
                        try self.checkAssignable(arg.value.range(), ce, elem);
                    } else {
                        try self.checkCollectionAssignable(arg.range, arg_ty, elem);
                    }
                } else {
                    try self.emitDiag(arg.range, .err, "RawArray 构造器的集合实参必须为 Array 或实现 Collection<T>");
                    return TypeInterner.err_ty;
                }
                return self.finishRawArrayCtor(c.range, elem, expected);
            },
            2 => {
                const size_arg = c.args[0];
                if (size_arg.name != null) {
                    try self.emitDiag(size_arg.name.?.range, .err, "RawArray 构造器的长度实参必须为位置实参");
                }
                _ = try self.checkExpr(size_arg.value, TypeInterner.int64_ty);
                const second_name: ?common.Name = if (c.args.len == 2) c.args[1].name else null;
                const second_expr: *const common.HirExpr = if (c.args.len == 2) c.args[1].value else c.trailing_lambda.?;
                if (second_name) |arg_name| {
                    if (!std.mem.eql(u8, arg_name.text, "repeat")) {
                        try self.emitDiag(arg_name.range, .err, "RawArray 构造器的第二个实参必须使用命名参数 repeat 或作为第二个位置实参");
                        _ = try self.synthExpr(second_expr, .expr_arg);
                        return TypeInterner.err_ty;
                    }
                }
                // `repeat:` 是按值重复的命名形参，不能把 Lambda 当作 `(Int64) -> T` 初始化函数；
                // 初始化函数只能作为第二个位置实参传入（对应编译器 `array's second argument cannot be
                // named argument when type is (Int64)->T`）。
                const named_repeat = second_name != null;
                if (named_repeat and second_expr.* == .lambda) {
                    const unboxed_elem = db.types.unboxOption(elem_ty orelse TypeInterner.quest_ty);
                    if (elem_ty == null or db.types.get(unboxed_elem) != .func) {
                        try self.emitDiag(second_expr.range(), .err, "RawArray 构造器的命名参数 repeat 不接受初始化函数；初始化函数必须作为第二个位置实参");
                        return TypeInterner.err_ty;
                    }
                }
                if (elem_ty == null) {
                    if (second_expr.* == .lambda and !named_repeat) {
                        const fn_ty = try self.checkExpr(second_expr, try self.initFnTy(TypeInterner.quest_ty));
                        if (db.types.get(fn_ty) == .func) {
                            const ret = db.types.get(fn_ty).func.ret;
                            if (ret != TypeInterner.err_ty) elem_ty = ret;
                        }
                    } else {
                        const arg_ty = try db.types.replaceIdeal(try self.synthExpr(second_expr, .expr_arg));
                        if (arg_ty == TypeInterner.err_ty) return TypeInterner.err_ty;
                        if (named_repeat) {
                            elem_ty = arg_ty;
                        } else if (self.isInitFnType(arg_ty)) {
                            elem_ty = db.types.get(arg_ty).func.ret;
                        } else {
                            try self.emitDiag(second_expr.range(), .err, "RawArray 构造器的第二个位置实参必须为初始化函数 (Int64) -> T；按值重复请使用命名参数 repeat");
                            return TypeInterner.err_ty;
                        }
                    }
                } else {
                    const elem = elem_ty.?;
                    if (!named_repeat and second_expr.* == .lambda) {
                        _ = try self.checkExpr(second_expr, try self.initFnTy(elem));
                    } else {
                        const raw_ty = try self.synthExpr(second_expr, .expr_arg);
                        const arg_ty = try db.types.replaceIdeal(raw_ty);
                        if (arg_ty == TypeInterner.err_ty) return TypeInterner.err_ty;
                        if (!named_repeat) {
                            if (db.types.get(arg_ty) != .func) {
                                try self.emitDiag(second_expr.range(), .err, "RawArray 构造器的第二个位置实参必须为初始化函数 (Int64) -> T；按值重复请使用命名参数 repeat");
                                return TypeInterner.err_ty;
                            }
                            try self.checkAssignable(second_expr.range(), arg_ty, try self.initFnTy(elem));
                        } else if (db.types.hasIdeal(raw_ty)) {
                            // `repeat: 0` 这类需要上下文的字面量：按形参类型重新检查以完成窄化（如 `UInt64`/`UInt8`）
                            _ = try self.checkExpr(second_expr, elem);
                        } else {
                            try self.checkAssignable(second_expr.range(), arg_ty, elem);
                        }
                    }
                }
                const elem = elem_ty orelse {
                    try self.emitDiag(c.range, .err, "无法从 RawArray 的初始化实参推导元素类型");
                    return TypeInterner.err_ty;
                };
                return self.finishRawArrayCtor(c.range, elem, expected);
            },
            else => {
                try self.emitDiag(c.range, .err, "RawArray 构造器实参个数不合法");
                try self.synthArgsOfFailedCall(c);
                return TypeInterner.err_ty;
            },
        }
    }

    /// 检查集合实参可赋值给 `Collection<elem>`；未绑定 `Collection` 锚点时报告错误。
    fn checkCollectionAssignable(self: *ItemChecker, range: common.TextRange, arg_ty: TypeId, elem: TypeId) PlatformError!void {
        const db = self.db;
        const coll_def = db.types.known.collection_iface orelse {
            try self.emitDiag(range, .err, "RawArray 构造器的集合实参必须为 Array 或实现 Collection<T>");
            return;
        };
        const args = try db.types.internList(&.{elem});
        const coll_ty = try db.types.intern(.{ .nominal = .{ .def = coll_def, .args = args } });
        try self.checkAssignable(range, arg_ty, coll_ty);
    }

    /// 完成 `RawArray<T>` 构造结果并检查与期望类型兼容。
    fn finishRawArrayCtor(self: *ItemChecker, range: common.TextRange, elem: TypeId, expected: ?TypeId) PlatformError!TypeId {
        const raw_ty = try self.db.types.internRawArray(elem);
        if (expected) |exp| try self.checkAssignable(range, raw_ty, exp);
        return raw_ty;
    }

    /// 综合被调用者或接收者已为错误类型的调用的实参与尾随闭包类型：此时 Lambda 形参缺少类型标注属于派生噪音，
    /// 按 `in_func_arg_lambda_depth` 抑制该诊断，实参自身的其余诊断仍然保留。
    fn synthArgsOfFailedCall(self: *ItemChecker, c: *const common.CallExpr) PlatformError!void {
        self.in_func_arg_lambda_depth += 1;
        defer self.in_func_arg_lambda_depth -= 1;
        for (c.args) |arg| _ = try self.synthExpr(arg.value, .expr_arg);
        if (c.trailing_lambda) |tl| _ = try self.synthExpr(tl, .expr_arg);
    }

    /// 检查调用表达式 `callee(args)`（统一覆盖函数调用、方法调用、构造器与 `this`/`super` 委托调用、类型别名、枚举构造器与高阶函数值）。
    fn checkCallExpr(self: *ItemChecker, c: *const common.CallExpr, expected: ?TypeId, pos: SynPos) PlatformError!TypeId {
        const db = self.db;
        const scratch = self.scratch.allocator();
        // 管道右操作数期望类型仅用于本层被调用者（`lhs |> callee` 中 `callee` 的期望类型），
        // 取出后立即清空，避免泄漏到被调用者内部或实参中的嵌套调用而误判类型
        const pipeline_callee_expected = self.pipeline_callee_expected;
        const pipeline_lhs_ty = self.pipeline_lhs_ty;
        self.pipeline_callee_expected = null;
        self.pipeline_lhs_ty = null;
        const key_callee: common.HirKey = .{ .item = self.global_item.item, .hir = c.callee.id() };
        const is_opt_chain = self.isOptionalChainBase(c.callee);
        const wrap_opt = is_opt_chain and !self.in_optional_chain and pos != .left_value;
        // `lhs |> callee(...)` 中被调用者返回类型必须是以 `lhs` 类型为形参的函数类型；该期望仅供被调用者
        // 泛型实参推导，调用结果的期望类型仍只按 `expected` 判定。
        const call_expected = if (wrap_opt and expected != null)
            db.types.unwrapOptionOnce(expected.?)
        else
            expected;
        var pipeline_pre_tys: [1]TypeId = undefined;
        if (pipeline_lhs_ty) |lhs_ty| pipeline_pre_tys[0] = lhs_ty;

        var explicit_targs: std.ArrayListUnmanaged(TypeId) = .empty;
        var receiver_ty: ?TypeId = null;
        var candidates: std.ArrayListUnmanaged(EarlyCandidate) = .empty;
        var callee_range = c.callee.range();
        var call_recv_kind: CallReceiverKind = .none;
        var call_recv_expr: ?*const common.HirExpr = null;

        switch (c.callee.*) {
            .path => |p| {
                if (p.segments.len == 1) {
                    const seg0 = p.segments[0];
                    callee_range = seg0.name.range;
                    for (seg0.type_args) |*ta| {
                        const t = self.resolve_data.resolved_types.get(.{ .item = self.global_item.item, .hir = ta.id() }) orelse TypeInterner.err_ty;
                        try explicit_targs.append(scratch, t);
                    }
                    // 构造器内委托调用 `this(...)` / `super(...)`
                    if (!seg0.name.is_raw and (std.mem.eql(u8, seg0.name.text, "this") or std.mem.eql(u8, seg0.name.text, "super"))) {
                        const is_super = std.mem.eql(u8, seg0.name.text, "super");
                        if (!self.frame.isInstanceCtor()) {
                            try self.emitDiag(c.range, .err, "this(...) 或 super(...) 构造器委托调用只能出现在实例构造器内部");
                            for (c.args) |arg| _ = try self.synthExpr(arg.value, .expr_arg);
                            if (c.trailing_lambda) |tl| _ = try self.synthExpr(tl, .expr_arg);
                            return TypeInterner.err_ty;
                        }
                        const target_ty = if (is_super) try self.enclosingSuperType() else try self.enclosingSelfType();
                        if (target_ty == TypeInterner.err_ty or db.types.get(target_ty) != .nominal) {
                            try self.emitDiag(c.range, .err, if (is_super)
                                "super(...) 只能在存在父类的 class 构造器内部使用"
                            else
                                "this(...) 只能在 class 或 struct 构造器内部使用");
                            for (c.args) |arg| _ = try self.synthExpr(arg.value, .expr_arg);
                            if (c.trailing_lambda) |tl| _ = try self.synthExpr(tl, .expr_arg);
                            return TypeInterner.err_ty;
                        }
                        const nom = db.types.get(target_ty).nominal;
                        _ = try self.checkConstructorCall(c, nom.def, db.types.getList(nom.args), null, true);
                        return TypeInterner.unit_ty;
                    }
                    // `CString(cString)` 内建转换调用；`CString` 在路径解析中命中基础类型关键字
                    if (!seg0.name.is_raw and std.mem.eql(u8, seg0.name.text, "CString") and p.segments.len == 1) {
                        const is_builtin_cstring = if (self.resolve_data.early_bindings.get(key_callee)) |sym| blk: {
                            break :blk sym == .prim and sym.prim == .cstring and
                                self.resolve_data.early_overloads.get(key_callee) == null;
                        } else self.resolve_data.early_overloads.get(key_callee) == null;
                        if (is_builtin_cstring and explicit_targs.items.len == 0) {
                            if (c.args.len != 1 or c.trailing_lambda != null) {
                                try self.emitDiag(c.range, .err, "CString 构造调用必须恰好提供 1 个位置实参或命名参数 cString");
                                try self.synthArgsOfFailedCall(c);
                                return TypeInterner.err_ty;
                            }
                            if (c.args[0].name) |arg_name| {
                                if (!std.mem.eql(u8, arg_name.text, "cString")) {
                                    try self.emitDiag(arg_name.range, .err, "CString 构造器不识别该命名实参");
                                    _ = try self.synthExpr(c.args[0].value, .expr_arg);
                                    return TypeInterner.err_ty;
                                }
                            }
                            const cptr_u8_ty = try db.types.intern(.{ .cpointer = TypeInterner.uint8_ty });
                            _ = try self.checkExpr(c.args[0].value, cptr_u8_ty);
                            if (expected) |exp| try self.checkAssignable(c.range, TypeInterner.cstring_ty, exp);
                            return TypeInterner.cstring_ty;
                        }
                    }
                    // 内建 `CPointer<T>(...)`、`RawArray<T>(...)` 与 `CFunc<Fn>(...)` 构造调用：
                    // 按内置目录声明的种类分派，名称与声明只以 `$builtin` 目录为真源。
                    if (!seg0.name.is_raw and self.resolve_data.early_bindings.get(key_callee) == null and self.resolve_data.early_overloads.get(key_callee) == null) {
                        if (db.builtinTypeDefByName(seg0.name.text)) |builtin_def| builtin_blk: {
                            if (!try db.builtinTypeVisible(builtin_def, self.pkg_state.pkg_id)) break :builtin_blk;
                            const builtin_entry = try db.getDef(builtin_def);
                            switch (builtin_entry.builtin orelse break :builtin_blk) {
                                .cpointer => {
                                    if (explicit_targs.items.len > 1) {
                                        try self.emitDiag(c.range, .err, "CPointer 构造调用最多提供 1 个类型实参");
                                        try self.synthArgsOfFailedCall(c);
                                        return TypeInterner.err_ty;
                                    }
                                    var arg_ty: ?TypeId = null;
                                    for (c.args) |arg| {
                                        if (arg.name) |arg_name| {
                                            try self.emitDiag(arg_name.range, .err, "CPointer 构造器不支持命名实参");
                                        }
                                        const base_ty = try self.synthExpr(arg.value, .expr_arg);
                                        // `inout x` 实参在构造器中按地址传递：先校验操作数与 CType 约束，
                                        // 再包装为 `CPointer<T>`（`VArray` 取元素）。
                                        if (arg.is_inout) {
                                            try self.checkInoutOperand(arg.value, base_ty);
                                            arg_ty = try overload_mod.inoutArgType(db, base_ty);
                                        } else {
                                            arg_ty = base_ty;
                                        }
                                    }
                                    if (c.trailing_lambda) |tl| _ = try self.synthExpr(tl, .expr_arg);
                                    if (c.args.len > 1 or c.trailing_lambda != null) {
                                        try self.emitDiag(c.range, .err, "CPointer 构造器实参个数不合法");
                                        return TypeInterner.err_ty;
                                    }
                                    const expected_elem = self.cpointerElemOfExpected(expected);
                                    const elem_ty = if (explicit_targs.items.len == 1) explicit_targs.items[0] else expected_elem orelse blk: {
                                        if (arg_ty) |at| {
                                            const val_ty = try db.types.replaceIdeal(at);
                                            if (db.types.get(val_ty) == .cpointer) break :blk db.types.get(val_ty).cpointer;
                                        }
                                        try self.emitDiag(c.range, .err, "无法从上下文推导 CPointer 的元素类型");
                                        return TypeInterner.err_ty;
                                    };
                                    if (elem_ty == TypeInterner.err_ty) return TypeInterner.err_ty;
                                    if (!try builtin_type_mod.isValidCPointerElement(db, elem_ty)) {
                                        try self.emitDiag(c.range, .err, "CPointer 的元素类型必须满足 CType 约束且不能为 Float16");
                                    }
                                    if (arg_ty) |at| {
                                        const val_ty = try db.types.replaceIdeal(at);
                                        if (val_ty != TypeInterner.err_ty) switch (db.types.get(val_ty)) {
                                            .cpointer => {},
                                            .func => |f| if (!f.is_cfunc) {
                                                try self.emitDiag(c.range, .err, "CPointer 构造器实参必须是 CPointer 或 CFunc");
                                            },
                                            else => try self.emitDiag(c.range, .err, "CPointer 构造器实参必须是 CPointer 或 CFunc"),
                                        };
                                    }
                                    const cp_ty = try db.types.intern(.{ .cpointer = elem_ty });
                                    if (expected) |exp| try self.checkAssignable(c.range, cp_ty, exp);
                                    return cp_ty;
                                },
                                .cfunc => {
                                    if (explicit_targs.items.len != 1 or db.types.get(explicit_targs.items[0]) != .func) {
                                        try self.emitDiag(c.range, .err, "CFunc 构造调用必须提供 1 个函数类型实参");
                                        try self.synthArgsOfFailedCall(c);
                                        return TypeInterner.err_ty;
                                    }
                                    const func_targ = explicit_targs.items[0];
                                    if (func_targ == TypeInterner.err_ty) return TypeInterner.err_ty;
                                    if (try builtin_type_mod.cfuncViolation(db, func_targ)) |violation| {
                                        const msg: []const u8 = switch (violation) {
                                            .param_unit => "CFunc 的形参类型不能为 Unit",
                                            .param_local => "CFunc 的形参类型不能为局部类型",
                                            .ret_varray => "CFunc 的返回类型不能为 VArray",
                                            .param_not_ctype, .ret_not_ctype => "CFunc 的形参与返回类型必须满足 CType 约束",
                                        };
                                        try self.emitDiag(c.range, .err, msg);
                                    }
                                    if (c.args.len != 1 or c.args[0].name != null or c.trailing_lambda != null) {
                                        try self.emitDiag(c.range, .err, "CFunc 构造器必须恰好提供 1 个 CPointer 实参");
                                        try self.synthArgsOfFailedCall(c);
                                        return TypeInterner.err_ty;
                                    }
                                    const arg_ty = try db.types.replaceIdeal(try self.synthExpr(c.args[0].value, .expr_arg));
                                    if (arg_ty != TypeInterner.err_ty and db.types.get(arg_ty) != .cpointer) {
                                        try self.emitDiag(c.args[0].range, .err, "CFunc 构造器实参必须是 CPointer");
                                    }
                                    const f_info = db.types.get(func_targ).func;
                                    const cf_ty = try db.types.intern(.{ .func = .{
                                        .params = f_info.params,
                                        .ret = f_info.ret,
                                        .is_cfunc = true,
                                    } });
                                    if (expected) |exp| try self.checkAssignable(c.range, cf_ty, exp);
                                    return cf_ty;
                                },
                                .raw_array => return self.checkRawArrayCtor(c, explicit_targs.items, expected),
                                else => break :builtin_blk,
                            }
                        }
                    }
                    // 检查是否为无限定类型名或类型别名调用构造器/基础类型转换（如 `Foo(1)` / `Byte(65)` / `IntEmpty()`）
                    if (self.resolve_data.early_bindings.get(key_callee)) |sym| {
                        if (sym == .def) {
                            const de = db.getDef(sym.def) catch null;
                            if (de != null and (de.?.kind == .class_ or de.?.kind == .struct_)) {
                                return self.checkConstructorCall(c, sym.def, explicit_targs.items, expected, false);
                            }
                            if (de != null and de.?.kind == .type_alias) {
                                return self.checkTypeAliasCall(c, sym.def, explicit_targs.items, expected);
                            }
                        }
                    }
                    if (self.resolve_data.early_overloads.get(key_callee)) |ov| {
                        try candidates.appendSlice(scratch, ov.candidates);
                    } else if (self.resolve_data.early_bindings.get(key_callee)) |sym| {
                        if (sym == .def) {
                            const de = db.getDef(sym.def) catch null;
                            if (de != null and (de.?.kind == .func_ or de.?.kind == .method or de.?.kind == .constructor or de.?.kind == .primary_ctor)) {
                                try candidates.append(scratch, .{ .ref = sym, .scope_level = 0, .is_reexport = false });
                            }
                        } else if (sym == .local) {
                            const loc = self.resolve_data.getLocal(sym.local.idx);
                            if (loc != null and loc.?.kind == .func_) {
                                try candidates.append(scratch, .{ .ref = sym, .scope_level = 2, .is_reexport = false });
                            }
                        }
                    }
                    // 若未命中常规候选，尝试无限定带参枚举构造器（如 `Some(42)`）
                    if (candidates.items.len == 0) {
                        const name_id = try db.strings.intern(seg0.name.text);
                        const total_args = c.args.len + @as(usize, if (c.trailing_lambda != null) 1 else 0);
                        const ecands = try overload_mod.findEnumSugarCandidates(self, db.gpa, name_id, total_args, expected);
                        defer db.gpa.free(ecands);
                        for (ecands) |edef| {
                            var member_tps: []const ids.TypeParamRef = &.{};
                            var member_targs: TypeListId = .empty;
                            if (db.getDef(edef)) |ee| {
                                if (ee.owner) |owner| {
                                    if (db.nominalHeaderOf(owner)) |nh| member_tps = nh.type_params else |_| {}
                                    if (expected) |exp| {
                                        if (db.types.get(exp) == .nominal and DefId.eql(db.types.get(exp).nominal.def, owner)) {
                                            const exp_args = db.types.get(exp).nominal.args;
                                            // 期望类型中含未解占位符的类型实参并不能确定枚举变体的类型形参，
                                            // 交给重载求解器从 payload 实参反推（否则 `Some(n)` 会实例化为 `Option<quest>`）。
                                            var has_undetermined = false;
                                            for (db.types.getList(exp_args)) |ea| {
                                                if (db.types.hasQuest(ea)) has_undetermined = true;
                                            }
                                            if (!has_undetermined) member_targs = exp_args;
                                        }
                                    }
                                }
                            } else |_| {}
                            try candidates.append(scratch, .{
                                .ref = .{ .def = edef },
                                .scope_level = -1,
                                .is_reexport = false,
                                .member_type_params = member_tps,
                                .member_type_args = member_targs,
                            });
                        }
                    }
                    // 无限定成员调用（`f()` 等价于 `this.f()`）：以当前封闭类型作为隐式接收者，
                    // 使方法签名中的宿主泛型形参按封闭类型实参替换（如 `extend<K, V> Box<K, V>` 中的 K/V）。
                    if (receiver_ty == null and candidates.items.len > 0 and try self.hasEnclosingMemberCandidate(candidates.items)) {
                        receiver_ty = try self.enclosingSelfType();
                    }
                } else if (p.segments.len >= 2) {
                    const last = p.segments[p.segments.len - 1];
                    callee_range = last.name.range;
                    for (last.type_args) |*ta| {
                        const t = self.resolve_data.resolved_types.get(.{ .item = self.global_item.item, .hir = ta.id() }) orelse TypeInterner.err_ty;
                        try explicit_targs.append(scratch, t);
                    }
                    // 构造前缀类型或包前缀
                    const prefix_path: common.PathExpr = .{
                        .id = p.id,
                        .segments = p.segments[0 .. p.segments.len - 1],
                        .range = p.range,
                    };
                    if (self.resolve_data.early_bindings.get(key_callee)) |sym0| {
                        if (sym0 == .pkg and p.segments.len == 2) {
                            const m_id = try db.strings.intern(last.name.text);
                            if (db.packageState(sym0.pkg)) |ps| {
                                const rel = db.pkg_interner.relation(self.pkg_state.pkg_id, sym0.pkg);
                                for (ps.lookupTop(m_id)) |exp| {
                                    if (!access_mod.isVisibleInRelation(exp.vis, rel)) continue;
                                    const de = db.getDef(exp.def) catch continue;
                                    if (de.kind == .class_ or de.kind == .struct_) {
                                        return self.checkConstructorCall(c, exp.def, explicit_targs.items, expected, false);
                                    }
                                    if (de.kind == .type_alias) {
                                        return self.checkTypeAliasCall(c, exp.def, explicit_targs.items, expected);
                                    }
                                    if (de.kind == .func_ or de.kind == .method) {
                                        try candidates.append(scratch, .{ .ref = .{ .def = exp.def }, .scope_level = 0, .is_reexport = exp.is_reexport });
                                    }
                                }
                            } else |_| {}
                        } else {
                            const rty = try self.resolvePathExpr(&prefix_path, null, true);
                            if (rty == TypeInterner.err_ty) {
                                for (c.args) |arg| _ = try self.synthExpr(arg.value, .expr_arg);
                                if (c.trailing_lambda) |tl| _ = try self.synthExpr(tl, .expr_arg);
                                return TypeInterner.err_ty;
                            }
                            if (p.segments.len == 2 and !p.segments[0].name.is_raw and
                                (std.mem.eql(u8, p.segments[0].name.text, "this") or std.mem.eql(u8, p.segments[0].name.text, "super")))
                            {
                                call_recv_kind = .this_or_super;
                            } else if (p.segments.len == 2 and try self.isTypeReceiverSymbol(sym0)) {
                                call_recv_kind = .type_name;
                            } else {
                                call_recv_kind = .instance;
                                call_recv_expr = c.callee;
                            }
                            receiver_ty = try db.types.replaceIdeal(rty);
                            if (db.types.get(receiver_ty.?) == .cpointer) {
                                if (try self.checkCPointerMethodCall(c, receiver_ty.?, last.name.text, expected, wrap_opt)) |cp_res| {
                                    return cp_res;
                                }
                            }
                            const m_id = try db.strings.intern(last.name.text);
                            const mcands = try self.collectMemberCandidates(receiver_ty.?, m_id, false);
                            for (mcands) |mc| {
                                if (mc.ref == .def) {
                                    const mde = db.getDef(mc.ref.def) catch continue;
                                    if (mde.kind == .method or mde.kind == .func_ or mde.kind == .enum_variant) {
                                        try candidates.append(scratch, mc);
                                    }
                                }
                            }
                        }
                    } else {
                        const rty = try self.resolvePathExpr(&prefix_path, null, true);
                        if (rty == TypeInterner.err_ty) {
                            for (c.args) |arg| _ = try self.synthExpr(arg.value, .expr_arg);
                            if (c.trailing_lambda) |tl| _ = try self.synthExpr(tl, .expr_arg);
                            return TypeInterner.err_ty;
                        }
                        if (p.segments.len == 2 and !p.segments[0].name.is_raw and
                            (std.mem.eql(u8, p.segments[0].name.text, "this") or std.mem.eql(u8, p.segments[0].name.text, "super")))
                        {
                            call_recv_kind = .this_or_super;
                        } else {
                            call_recv_kind = .instance;
                            call_recv_expr = c.callee;
                        }
                        receiver_ty = try db.types.replaceIdeal(rty);
                        if (db.types.get(receiver_ty.?) == .cpointer) {
                            if (try self.checkCPointerMethodCall(c, receiver_ty.?, last.name.text, expected, wrap_opt)) |cp_res| {
                                return cp_res;
                            }
                        }
                        const m_id = try db.strings.intern(last.name.text);
                        const mcands = try self.collectMemberCandidates(receiver_ty.?, m_id, false);
                        for (mcands) |mc| {
                            if (mc.ref == .def) {
                                const mde = db.getDef(mc.ref.def) catch continue;
                                if (mde.kind == .method or mde.kind == .func_ or mde.kind == .enum_variant) {
                                    try candidates.append(scratch, mc);
                                }
                            }
                        }
                    }
                }
            },
            .field => |f| {
                callee_range = f.name.range;
                for (f.type_args) |*ta| {
                    const t = self.resolve_data.resolved_types.get(.{ .item = self.global_item.item, .hir = ta.id() }) orelse TypeInterner.err_ty;
                    try explicit_targs.append(scratch, t);
                }
                const raw_recv = if (self.fieldContinuesOptionalChain(&f))
                    try self.synthOptionalChainOperand(f.base)
                else
                    try self.synthExpr(f.base, .none);
                const rty = try db.types.replaceIdeal(raw_recv);
                if (rty == TypeInterner.err_ty) {
                    try self.synthArgsOfFailedCall(c);
                    return TypeInterner.err_ty;
                }
                receiver_ty = rty;
                call_recv_kind = .instance;
                call_recv_expr = f.base;
                if (db.types.get(rty) == .cpointer) {
                    if (try self.checkCPointerMethodCall(c, rty, f.name.text, expected, wrap_opt)) |cp_res| {
                        return cp_res;
                    }
                }
                const m_id = try db.strings.intern(f.name.text);
                const mcands = try self.collectMemberCandidates(rty, m_id, false);
                for (mcands) |mc| {
                    if (mc.ref == .def) {
                        const mde = db.getDef(mc.ref.def) catch continue;
                        if (mde.kind == .method or mde.kind == .func_ or mde.kind == .enum_variant) {
                            try candidates.append(scratch, mc);
                        }
                    }
                }
            },
            else => {},
        }

        if (candidates.items.len > 0) {
            self.in_func_arg_lambda_depth += 1;
            defer self.in_func_arg_lambda_depth -= 1;

            const outcome = try overload_mod.resolveCallOverload(self, .{
                .file = self.global_item.file,
                .access_ctx = self.currentAccessContext(),
                .call_range = c.range,
                .candidates = candidates.items,
                .args = c.args,
                .trailing_lambda = c.trailing_lambda,
                .explicit_type_args = explicit_targs.items,
                .expected_ret = call_expected,
                .receiver_ty = receiver_ty,
                .precomputed_arg_tys = if (pipeline_lhs_ty != null and c.args.len == 1) pipeline_pre_tys[0..1] else null,
            });
            switch (outcome) {
                .resolved => |res| {
                    try self.recordLateRef(c.id, callee_range, res.target, .call);
                    try self.checkUnsafeCallTarget(c.range, res.target);
                    try self.checkCallContextRules(callee_range, res.target, call_recv_kind, receiver_ty, call_recv_expr);
                    if (res.type_args != TypeListId.empty) {
                        try self.instantiated_type_args.put(self.arena, c.id, res.type_args);
                    }
                    const final_ret = if (wrap_opt and res.ret_ty != TypeInterner.err_ty)
                        try db.types.internOption(res.ret_ty)
                    else
                        res.ret_ty;
                    if (expected) |exp| {
                        try self.checkAssignable(c.range, final_ret, exp);
                    }
                    return final_ret;
                },
                .ambiguous => {
                    try self.emitDiag(c.range, .err, "调用命中多个同等具体的重载候选，存在二义性");
                    return TypeInterner.err_ty;
                },
                .no_match => |nm| {
                    try self.emitCallNoMatchDiag(c.range, nm, "未找到匹配实参列表的函数重载");
                    return TypeInterner.err_ty;
                },
            }
        }

        // 回退至高阶函数值直接调用（`fn_val(a, b)`）或自定义 `operator func ()` 重载
        self.in_func_arg_lambda_depth += 1;
        defer self.in_func_arg_lambda_depth -= 1;

        const callee_ty = if (is_opt_chain)
            try self.synthOptionalChainOperand(c.callee)
        else if (pipeline_callee_expected) |ce|
            try self.checkExpr(c.callee, ce)
        else
            try self.synthExpr(c.callee, .none);
        if (callee_ty == TypeInterner.err_ty) {
            try self.synthArgsOfFailedCall(c);
            return TypeInterner.err_ty;
        }

        if (db.types.get(callee_ty) == .func) {
            const f = db.types.get(callee_ty).func;
            try self.checkUnsafeCallValue(c.range, callee_ty);
            const p_tys = db.types.getList(f.params);
            const total_args = c.args.len + @as(usize, if (c.trailing_lambda != null) 1 else 0);
            if (total_args != p_tys.len) {
                try self.emitDiag(c.range, .err, "函数调用实参个数与形参个数不匹配");
            }
            for (c.args, 0..) |arg, i| {
                if (arg.name != null) {
                    try self.emitDiag(arg.range, .err, "函数类型值调用不支持命名实参");
                }
                if (i < p_tys.len) {
                    if (arg.is_inout) {
                        const actual = try self.synthExpr(arg.value, .expr_arg);
                        try self.checkInoutOperand(arg.value, actual);
                        const wrapped = try overload_mod.inoutArgType(db, actual);
                        try self.checkAssignable(arg.range, wrapped, p_tys[i]);
                    } else {
                        _ = try self.checkExpr(arg.value, p_tys[i]);
                    }
                } else {
                    _ = try self.synthExpr(arg.value, .expr_arg);
                }
            }
            if (c.trailing_lambda) |tl| {
                if (c.args.len < p_tys.len) {
                    _ = try self.checkExpr(tl, p_tys[c.args.len]);
                } else {
                    _ = try self.synthExpr(tl, .expr_arg);
                }
            }
            const final_ret = if (wrap_opt and f.ret != TypeInterner.err_ty)
                try db.types.internOption(f.ret)
            else
                f.ret;
            if (expected) |exp| {
                try self.checkAssignable(c.range, final_ret, exp);
            }
            return final_ret;
        }

        // 尝试查找自定义类型的 `operator func ()` 重载
        const call_op_id = try db.strings.intern("()");
        const call_op_cands = try self.collectMemberCandidates(callee_ty, call_op_id, true);
        if (call_op_cands.len > 0) {
            const outcome = try overload_mod.resolveCallOverload(self, .{
                .file = self.global_item.file,
                .access_ctx = self.currentAccessContext(),
                .call_range = c.range,
                .candidates = call_op_cands,
                .args = c.args,
                .trailing_lambda = c.trailing_lambda,
                .explicit_type_args = explicit_targs.items,
                .expected_ret = call_expected,
                .receiver_ty = callee_ty,
            });
            switch (outcome) {
                .resolved => |res| {
                    try self.recordLateRef(c.id, callee_range, res.target, .call);
                    try self.checkUnsafeCallTarget(c.range, res.target);
                    try self.checkCallContextRules(callee_range, res.target, .instance, callee_ty, c.callee);
                    const final_ret = if (wrap_opt and res.ret_ty != TypeInterner.err_ty)
                        try db.types.internOption(res.ret_ty)
                    else
                        res.ret_ty;
                    if (expected) |exp| {
                        try self.checkAssignable(c.range, final_ret, exp);
                    }
                    return final_ret;
                },
                .ambiguous => {
                    try self.emitDiag(c.range, .err, "调用运算符 () 命中多个重载候选，存在二义性");
                    return TypeInterner.err_ty;
                },
                .no_match => |nm| {
                    try self.emitCallNoMatchDiag(c.range, nm, "未找到匹配的调用运算符 () 重载实现");
                    return TypeInterner.err_ty;
                },
            }
        }

        try self.emitDiag(c.callee.range(), .err, "目标表达式不是可调用类型");
        for (c.args) |arg| _ = try self.synthExpr(arg.value, .expr_arg);
        if (c.trailing_lambda) |tl| _ = try self.synthExpr(tl, .expr_arg);
        return TypeInterner.err_ty;
    }

    /// 临时调试判定：仅对关注的目标类型打印构造器匹配信息。
    /// 检查类型构造器调用 `TypeName<Args>(call_args)`（`allow_abstract` 仅在 `super(...)` 委托时置 `true`）。
    fn checkConstructorCall(
        self: *ItemChecker,
        c: *const common.CallExpr,
        type_def: DefId,
        explicit_targs: []const TypeId,
        expected: ?TypeId,
        allow_abstract: bool,
    ) PlatformError!TypeId {
        const db = self.db;
        const scratch = self.scratch.allocator();
        const entry = db.getDef(type_def) catch return TypeInterner.err_ty;
        const nh = db.nominalHeaderOf(type_def) catch return TypeInterner.err_ty;
        // 构造器不返回 Option：外层期望 `?T` 时按 payload `T` 约束构造结果与返回类型筛选。
        const ctor_expected: ?TypeId = if (expected) |exp| blk: {
            const u = db.types.unboxOption(exp);
            if (db.types.get(u) == .nominal and DefId.eql(db.types.get(u).nominal.def, type_def)) break :blk u;
            break :blk exp;
        } else null;

        if (!allow_abstract and entry.kind == .class_ and entry.flags.is_abstract) {
            try self.emitDiag(c.range, .err, "不能直接实例化抽象类");
            for (c.args) |arg| _ = try self.synthExpr(arg.value, .expr_arg);
            if (c.trailing_lambda) |tl| _ = try self.synthExpr(tl, .expr_arg);
            return TypeInterner.err_ty;
        }

        switch (type_apply_mod.checkArity(nh.type_params.len, explicit_targs.len, true)) {
            .ok => {},
            .non_generic_type_args => {
                try self.emitId(c.range, .sema_non_generic_type_args);
                for (c.args) |arg| _ = try self.synthExpr(arg.value, .expr_arg);
                if (c.trailing_lambda) |tl| _ = try self.synthExpr(tl, .expr_arg);
                return TypeInterner.err_ty;
            },
            .wrong_type_arg_count, .bare_generic => {
                try self.emitDiag(c.range, .err, "构造器泛型类型实参个数与类型声明不匹配");
                for (c.args) |arg| _ = try self.synthExpr(arg.value, .expr_arg);
                if (c.trailing_lambda) |tl| _ = try self.synthExpr(tl, .expr_arg);
                return TypeInterner.err_ty;
            },
        }

        const targs_id: TypeListId = if (explicit_targs.len == nh.type_params.len)
            try db.types.internList(explicit_targs)
        else if (nh.type_params.len == 0)
            TypeListId.empty
        else blk: {
            if (ctor_expected) |exp| {
                const u = db.types.unboxOption(exp);
                if (db.types.get(u) == .nominal and DefId.eql(db.types.get(u).nominal.def, type_def)) {
                    break :blk db.types.get(u).nominal.args;
                }
            }
            break :blk TypeListId.empty;
        };

        // 构造器形参与返回类型都按宿主类型的形参书写，显式类型实参或外层期望类型需要映射到这些形参上。
        var ctors: std.ArrayListUnmanaged(EarlyCandidate) = .empty;
        for (entry.members) |m_def| {
            const me = db.getDef(m_def) catch continue;
            if ((me.kind == .constructor and !me.flags.is_static) or me.kind == .primary_ctor) {
                try ctors.append(scratch, .{
                    .ref = .{ .def = m_def },
                    .scope_level = 1,
                    .is_reexport = false,
                    .member_type_params = nh.type_params,
                    .member_type_args = targs_id,
                });
            }
        }

        const constructed_ty = try db.types.intern(.{ .nominal = .{ .def = type_def, .args = targs_id } });

        if (ctors.items.len > 0) {
            self.in_func_arg_lambda_depth += 1;
            defer self.in_func_arg_lambda_depth -= 1;

            const outcome = try overload_mod.resolveCallOverload(self, .{
                .file = self.global_item.file,
                .access_ctx = self.currentAccessContext(),
                .call_range = c.range,
                .candidates = ctors.items,
                .args = c.args,
                .trailing_lambda = c.trailing_lambda,
                .explicit_type_args = explicit_targs,
                .expected_ret = ctor_expected,
                .receiver_ty = if (targs_id != TypeListId.empty) constructed_ty else null,
            });
            switch (outcome) {
                .resolved => |res| {
                    try self.recordLateRef(c.id, c.callee.range(), res.target, .call);
                    if (ctor_expected) |exp| {
                        try self.checkAssignable(c.range, res.ret_ty, exp);
                    }
                    return res.ret_ty;
                },
                .ambiguous => {
                    try self.emitDiag(c.range, .err, "构造器调用命中多个同等具体的重载候选，存在二义性");
                    return TypeInterner.err_ty;
                },
                .no_match => |nm| {
                    try self.emitCallNoMatchDiag(c.range, nm, "未找到匹配实参列表的构造器");
                    return TypeInterner.err_ty;
                },
            }
        }

        // 无显式构造器时使用默认无参构造器
        if (c.args.len > 0 or c.trailing_lambda != null) {
            try self.emitDiag(c.range, .err, "默认无参构造器不接受任何实参");
            for (c.args) |arg| _ = try self.synthExpr(arg.value, .expr_arg);
            if (c.trailing_lambda) |tl| _ = try self.synthExpr(tl, .expr_arg);
            return TypeInterner.err_ty;
        }
        if (nh.type_params.len > 0 and targs_id == TypeListId.empty) {
            try self.emitDiag(c.range, .err, "无法推导泛型构造器的类型实参，请显式指定类型参数");
            return TypeInterner.err_ty;
        }
        if (ctor_expected) |exp| {
            try self.checkAssignable(c.range, constructed_ty, exp);
        }
        try self.recordLateRef(c.id, c.callee.range(), .{ .def = type_def }, .call);
        return constructed_ty;
    }

    /// 收集指定接收者类型中匹配名称的成员或运算符候选（委托 `MemberLookup.collect`）。
    /// 返回切片借用自 `self.scratch`，在当前声明项检查结束前有效，调用者不得释放。
    pub fn collectMemberCandidates(
        self: *ItemChecker,
        recv_ty: TypeId,
        member_name: InternedId,
        operators_only: bool,
    ) PlatformError![]const EarlyCandidate {
        return self.collectMemberCandidatesWithKind(recv_ty, member_name, operators_only, false);
    }

    /// 按接收者类型与是否为类型名接收者统一收集成员或运算符候选（委托 `MemberLookup.collect`）。
    /// 返回切片借用自 `self.scratch`，在当前声明项检查结束前有效，调用者不得释放。
    pub fn collectMemberCandidatesWithKind(
        self: *ItemChecker,
        recv_ty: TypeId,
        member_name: InternedId,
        operators_only: bool,
        is_type_name: bool,
    ) PlatformError![]const EarlyCandidate {
        const recv = (try member_lookup.receiverFromType(self.db, recv_ty, is_type_name)) orelse return &.{};
        return member_lookup.collect(
            self.db,
            self.scratch.allocator(),
            &self.resolve_data.visible_extends,
            .{
                .receiver = recv,
                .name = member_name,
                .operators_only = operators_only,
                .file = self.global_item.file,
            },
        );
    }

    /// 检查 `if` 表达式（含 `if-let`、省略 `else` 固定为 `Unit` 与多分支 `computeJoin`）。
    fn checkIfExpr(self: *ItemChecker, ie: *const common.IfExpr, expected: ?TypeId, pos: SynPos) PlatformError!TypeId {
        try self.checkCondition(ie.condition);
        const scratch = self.scratch.allocator();
        const entry_state = try self.snapshotInitializedLets(scratch);

        if (ie.else_branch == null) {
            _ = try self.synthBlock(ie.then_branch, .unused);
            // 无 else 时分支可能不执行，未初始化 `let` 的初始化状态回到分支之前。
            try self.restoreInitializedLets(entry_state);
            if (expected) |exp| {
                try self.checkAssignable(ie.range, TypeInterner.unit_ty, exp);
            }
            return TypeInterner.unit_ty;
        }
        const else_e = ie.else_branch.?;

        if (expected) |exp| {
            const then_ty = try self.checkBlock(ie.then_branch, exp);
            const then_state = try self.snapshotInitializedLets(scratch);
            try self.restoreInitializedLets(entry_state);
            const else_ty = try self.checkExpr(else_e, exp);
            try self.mergeInitializedLets(then_state);
            // 重载候选试探时，分支与目标类型不符必须让试探失败（正式检查仍只产生一次诊断）。
            if (self.suppressing_diags and
                (!try self.matchesExpectedForProbe(then_ty, exp) or !try self.matchesExpectedForProbe(else_ty, exp)))
            {
                return TypeInterner.err_ty;
            }
            return exp;
        }

        if (pos == .unused) {
            _ = try self.synthBlock(ie.then_branch, .unused);
            const then_state = try self.snapshotInitializedLets(scratch);
            try self.restoreInitializedLets(entry_state);
            _ = try self.synthExpr(else_e, .unused);
            try self.mergeInitializedLets(then_state);
            return TypeInterner.unit_ty;
        }

        const then_ty = try self.db.types.replaceIdeal(try self.synthBlock(ie.then_branch, .none));
        const then_state = try self.snapshotInitializedLets(scratch);
        try self.restoreInitializedLets(entry_state);
        const else_ty = try self.db.types.replaceIdeal(try self.synthExpr(else_e, .none));
        try self.mergeInitializedLets(then_state);
        return switch (try join_meet_mod.computeJoin(self.db, self.global_item.file, &.{ then_ty, else_ty })) {
            .ok => |j| j,
            .ambiguous_or_none => blk: {
                try self.emitDiag(ie.range, .err, "if 与 else 分支不存在唯一最小公共父类型");
                break :blk TypeInterner.err_ty;
            },
            .has_error => TypeInterner.err_ty,
        };
    }

    /// 判定 `actual` 是否与期望类型一致：`nothing` 与错误类型已由正式检查处理，
    /// 试探阶段只关心分支实际推导类型是否足以满足目标类型。
    fn matchesExpectedForProbe(self: *ItemChecker, actual: TypeId, expected: TypeId) PlatformError!bool {
        if (!self.suppressing_diags) return true;
        if (actual == TypeInterner.nothing_ty or expected == TypeInterner.quest_ty) return true;
        if (self.db.types.hasErr(actual) or self.db.types.hasErr(expected)) return false;
        return subtype_mod.isSubtype(self.db, self.global_item.file, actual, expected, .{});
    }

    /// 检查 `match` 表达式（支持有选择器模式匹配与无选择器布尔分支匹配）。
    fn checkMatchExpr(self: *ItemChecker, me: *const common.MatchExpr, expected: ?TypeId, pos: SynPos) PlatformError!TypeId {
        const db = self.db;
        const scratch = self.scratch.allocator();
        const sel_ty: ?TypeId = if (me.selector) |sel| try db.types.replaceIdeal(try self.synthExpr(sel, .none)) else null;
        const entry_state = try self.snapshotInitializedLets(scratch);

        var branch_tys: std.ArrayListUnmanaged(TypeId) = .empty;
        defer branch_tys.deinit(db.gpa);
        var probe_failed = false;
        var merged_state: ?[]u32 = null;

        for (me.cases) |mc| {
            try self.restoreInitializedLets(entry_state);
            switch (mc) {
                .pattern => |pc| {
                    for (pc.patterns) |*pat| {
                        try self.checkPattern(pat, sel_ty orelse TypeInterner.err_ty);
                    }
                    if (pc.guard) |g| _ = try self.checkExpr(g, TypeInterner.bool_ty);
                    if (expected) |exp| {
                        const body_ty = try self.checkBlock(pc.body, exp);
                        if (!try self.matchesExpectedForProbe(body_ty, exp)) probe_failed = true;
                    } else if (pos == .unused) {
                        _ = try self.synthBlock(pc.body, .unused);
                    } else {
                        try branch_tys.append(db.gpa, try db.types.replaceIdeal(try self.synthBlock(pc.body, .none)));
                    }
                },
                .expr => |ec| {
                    if (ec.value.* != .wildcard) {
                        _ = try self.checkExpr(ec.value, TypeInterner.bool_ty);
                    }
                    if (expected) |exp| {
                        const body_ty = try self.checkBlock(ec.body, exp);
                        if (!try self.matchesExpectedForProbe(body_ty, exp)) probe_failed = true;
                    } else if (pos == .unused) {
                        _ = try self.synthBlock(ec.body, .unused);
                    } else {
                        try branch_tys.append(db.gpa, try db.types.replaceIdeal(try self.synthBlock(ec.body, .none)));
                    }
                },
            }
            const case_state = try self.snapshotInitializedLets(scratch);
            if (merged_state) |merged| {
                try self.restoreInitializedLets(merged);
                try self.mergeInitializedLets(case_state);
                merged_state = try self.snapshotInitializedLets(scratch);
            } else {
                merged_state = case_state;
            }
        }
        if (merged_state) |merged| {
            try self.restoreInitializedLets(merged);
        } else {
            try self.restoreInitializedLets(entry_state);
        }

        if (me.cases.len == 0) {
            if (expected) |exp| {
                try self.checkAssignable(me.range, TypeInterner.unit_ty, exp);
            }
            return TypeInterner.unit_ty;
        }
        if (expected) |exp| {
            if (self.suppressing_diags and probe_failed) return TypeInterner.err_ty;
            return exp;
        }
        if (pos == .unused) return TypeInterner.unit_ty;
        if (branch_tys.items.len == 0) return TypeInterner.unit_ty;

        return switch (try join_meet_mod.computeJoin(db, self.global_item.file, branch_tys.items)) {
            .ok => |j| j,
            .ambiguous_or_none => blk: {
                try self.emitDiag(me.range, .err, "match 各分支不存在唯一最小公共父类型");
                break :blk TypeInterner.err_ty;
            },
            .has_error => TypeInterner.err_ty,
        };
    }

    /// 检查 `if`/`while` 条件（普通布尔表达式或 `let pat <- expr` 模式解构）。
    fn checkCondition(self: *ItemChecker, cond: *const common.HirExpr) PlatformError!void {
        if (cond.* == .let_destructor) {
            const ld = cond.let_destructor;
            const v_ty = try self.db.types.replaceIdeal(try self.synthExpr(ld.value, .none));
            for (ld.patterns) |*pat| {
                try self.checkPattern(pat, v_ty);
            }
            return;
        }
        try self.checkNoVarsInOrCondition(cond);
        _ = try self.checkExpr(cond, TypeInterner.bool_ty);
    }

    /// 检查由 `||` 连接的条件分支不能引入 `let` 模式绑定变量（对应编译器 `sema_var_in_or_condition`）。
    /// 只在条件子树真正引入绑定变量时诊断，`let None <- x` 这类匹配枚举构造器的模式不引入变量。
    fn checkNoVarsInOrCondition(self: *ItemChecker, expr: *const common.HirExpr) PlatformError!void {
        if (expr.* != .binary) return;
        const b = expr.binary;
        if (b.op != .logical_and and b.op != .logical_or) return;
        if (b.op == .logical_or and try self.exprIntroducesPatternVars(expr)) {
            try self.emitDiag(b.range, .err, "由 '||' 连接的条件不能引入 let 模式变量");
            return;
        }
        try self.checkNoVarsInOrCondition(b.lhs);
        try self.checkNoVarsInOrCondition(b.rhs);
    }

    /// 判定条件表达式子树是否通过 `let` 模式解构引入绑定变量（对应编译器 `CollectVariables`）。
    fn exprIntroducesPatternVars(self: *ItemChecker, expr: *const common.HirExpr) PlatformError!bool {
        return switch (expr.*) {
            .let_destructor => |ld| blk: {
                for (ld.patterns) |*pat| {
                    if (try self.patternIntroducesVar(pat)) break :blk true;
                }
                break :blk false;
            },
            .binary => |b| blk: {
                if (b.op != .logical_and and b.op != .logical_or) break :blk false;
                if (try self.exprIntroducesPatternVars(b.lhs)) break :blk true;
                break :blk try self.exprIntroducesPatternVars(b.rhs);
            },
            else => false,
        };
    }

    /// 判定单个模式是否引入绑定变量：绑定模式（含 `let None <- x` 这类 HIR 中仍为绑定名、按可见枚举构造器
    /// 解析为构造器模式的名字）与具名类型/异常模式引入变量，元组与枚举构造器模式按子模式递归判定。
    fn patternIntroducesVar(self: *ItemChecker, pat: *const common.HirPattern) PlatformError!bool {
        return switch (pat.*) {
            .binding => |bp| !(try self.isVisibleEnumConstructor(bp.name)),
            .tuple => |tp| blk: {
                for (tp.elements) |*el| {
                    if (try self.patternIntroducesVar(el)) break :blk true;
                }
                break :blk false;
            },
            .enum_ => |ep| blk: {
                for (ep.args) |*arg| {
                    if (try self.patternIntroducesVar(arg)) break :blk true;
                }
                break :blk false;
            },
            .typed => |tp| tp.name != null,
            .except_type, .command_type => |cp| cp.name != null,
            .wildcard, .const_ => false,
        };
    }

    /// 判定名称是否为当前文件可见的无限定枚举构造器；实现与名字消解共用，避免两处口径漂移。
    fn isVisibleEnumConstructor(self: *ItemChecker, name: common.Name) PlatformError!bool {
        return file_resolve_mod.isVisibleEnumCtorName(
            self.db,
            self.global_item.file,
            self.pkg_state,
            &self.resolve_data.explicit_imports,
            self.resolve_data.glob_import_pkgs,
            name,
        );
    }

    /// 将枚举模式选择器类型归一化为可匹配的枚举类型：解包 `class_this`、沿类型形参上界查找名义枚举，
    /// 并在选择器为父类/接口时按构造器名查找实现该类型的枚举。
    fn resolveEnumPatternTarget(
        self: *ItemChecker,
        target_ty: TypeId,
        ctor_id: InternedId,
        arg_count: usize,
    ) PlatformError!?TypeId {
        const db = self.db;
        switch (db.types.get(target_ty)) {
            .nominal => |nom| {
                const entry = db.getDef(nom.def) catch return null;
                if (entry.kind == .enum_) return target_ty;
                if (entry.kind == .class_ or entry.kind == .interface_ or entry.kind == .struct_) {
                    return self.findEnumImplementingTarget(target_ty, ctor_id, arg_count);
                }
                return null;
            },
            .class_this => |def_id| {
                const entry = db.getDef(def_id) catch return null;
                if (entry.kind != .enum_) return null;
                return try self.nominalSelfTypeOf(def_id);
            },
            .type_param => |tp| {
                const bounds = try subtype_mod.getTypeParamUpperBounds(db, db.gpa, tp);
                defer db.gpa.free(bounds);
                for (bounds) |bound| {
                    if (db.types.get(bound) != .nominal) continue;
                    const bound_entry = db.getDef(db.types.get(bound).nominal.def) catch continue;
                    if (bound_entry.kind == .enum_) return bound;
                    if (bound_entry.kind == .class_ or bound_entry.kind == .interface_) {
                        if (try self.findEnumImplementingTarget(bound, ctor_id, arg_count)) |found| return found;
                    }
                }
                return null;
            },
            else => return null,
        }
    }

    /// 构造名义类型 `def_id` 的自身模板类型（泛型形参以 `type_param` 占位）。
    fn nominalSelfTypeOf(self: *ItemChecker, def_id: DefId) PlatformError!TypeId {
        const db = self.db;
        const empty_ty = try db.types.intern(.{ .nominal = .{ .def = def_id, .args = .empty } });
        const nh = db.nominalHeaderOf(def_id) catch return empty_ty;
        if (nh.type_params.len == 0) return empty_ty;
        const args = try db.gpa.alloc(TypeId, nh.type_params.len);
        defer db.gpa.free(args);
        for (nh.type_params, 0..) |tp, i| args[i] = try db.types.intern(.{ .type_param = tp });
        return db.types.intern(.{ .nominal = .{ .def = def_id, .args = try db.types.internList(args) } });
    }

    /// 选择器为父类/接口时，按构造器名在可见枚举构造器中查找属于实现该类型之枚举的构造器。
    fn findEnumImplementingTarget(
        self: *ItemChecker,
        target_ty: TypeId,
        ctor_id: InternedId,
        arg_count: usize,
    ) PlatformError!?TypeId {
        const db = self.db;
        const ctors = try overload_mod.findEnumSugarCandidates(self, db.gpa, ctor_id, arg_count, null);
        defer db.gpa.free(ctors);
        for (ctors) |ctor_def| {
            const ctor_entry = db.getDef(ctor_def) catch continue;
            const enum_def = ctor_entry.owner orelse continue;
            const enum_entry = db.getDef(enum_def) catch continue;
            if (enum_entry.kind != .enum_) continue;
            const enum_ty = try self.nominalSelfTypeOf(enum_def);
            if (try subtype_mod.isSubtype(db, self.global_item.file, enum_ty, target_ty, .{})) return enum_ty;
        }
        return null;
    }

    /// 检查模式并向下绑定模式内各局部变量的类型。
    pub fn checkPattern(self: *ItemChecker, pat: *const common.HirPattern, target_ty: TypeId) PlatformError!void {
        const db = self.db;
        switch (pat.*) {
            .wildcard => {},
            .binding => |bp| {
                try self.setLocalTypeByDeclHir(bp.id, target_ty);
                self.setNodeType(bp.id, target_ty);
            },
            .const_ => |cp| {
                if (target_ty != TypeInterner.err_ty) {
                    _ = try self.checkExprWithCharLiteral(cp.value, target_ty);
                } else {
                    _ = try self.synthExpr(cp.value, .none);
                }
            },
            .tuple => |tp| {
                if (db.types.get(target_ty) == .tuple) {
                    const elem_tys = db.types.getList(db.types.get(target_ty).tuple);
                    if (elem_tys.len != tp.elements.len) {
                        try self.emitDiag(tp.range, .err, "元组模式元素个数与目标元组类型不匹配");
                    }
                    for (tp.elements, 0..) |*el, i| {
                        const et = if (i < elem_tys.len) elem_tys[i] else TypeInterner.err_ty;
                        try self.checkPattern(el, et);
                    }
                } else {
                    if (target_ty != TypeInterner.err_ty) {
                        try self.emitDiag(tp.range, .err, "元组模式只能匹配元组类型");
                    }
                    for (tp.elements) |*el| try self.checkPattern(el, TypeInterner.err_ty);
                }
            },
            .enum_ => |ep| {
                // 匹配枚举构造器（含 Option::Some(x) 与同名重载构造器）并展开荷载类型
                const ctor_seg = if (ep.path.segments.len > 0) &ep.path.segments[ep.path.segments.len - 1] else null;
                const ctor_name = if (ctor_seg) |cs| cs.name.text else "";
                var payload_tys: []const TypeId = &.{};
                var payload_buf: [16]TypeId = undefined;
                var found_ctor = false;
                var matched_arity = false;

                if (target_ty != TypeInterner.err_ty) {
                    const ctor_id = try db.strings.intern(ctor_name);
                    if (try self.resolveEnumPatternTarget(target_ty, ctor_id, ep.args.len)) |enum_ty| {
                        const nom = db.types.get(enum_ty).nominal;
                        if (db.getDef(nom.def)) |enum_entry| {
                            for (enum_entry.members) |m_def| {
                                const me = db.getDef(m_def) catch continue;
                                if (me.kind != .enum_variant or me.name != ctor_id) continue;
                                found_ctor = true;
                                const sig_opt = db.callableHeaderSig(.{ .def = m_def }) catch null;
                                const arity: usize = if (sig_opt) |s| s.params.len else 0;
                                if (arity != ep.args.len) continue;

                                matched_arity = true;
                                if (ctor_seg) |cs| {
                                    try self.recordLateRef(ep.id, cs.name.range, .{ .def = m_def }, .read);
                                }
                                if (sig_opt) |sig| {
                                    const nh = db.nominalHeaderOf(nom.def) catch null;
                                    const targs = db.types.getList(nom.args);
                                    const n = @min(sig.params.len, payload_buf.len);
                                    for (0..n) |i| {
                                        payload_buf[i] = if (nh) |h|
                                            try subtype_mod.substituteNominalParams(db, sig.params[i].ty, h.type_params, targs)
                                        else
                                            sig.params[i].ty;
                                    }
                                    payload_tys = payload_buf[0..n];
                                }
                                break;
                            }
                            if (!found_ctor) {
                                try self.emitDiag(ep.range, .err, "目标枚举类型中不存在该构造器");
                            } else if (!matched_arity) {
                                try self.emitDiag(ep.range, .err, "枚举模式参数个数与构造器定义不匹配");
                            }
                        } else |_| {}
                    } else {
                        try self.emitDiag(ep.range, .err, "枚举模式只能匹配枚举类型");
                    }
                }
                for (ep.args, 0..) |*arg, i| {
                    const pt = if (i < payload_tys.len) payload_tys[i] else TypeInterner.err_ty;
                    try self.checkPattern(arg, pt);
                }
            },
            .typed => |tp| {
                const ann = self.resolve_data.resolved_types.get(.{ .item = self.global_item.item, .hir = tp.ty.id() }) orelse TypeInterner.err_ty;
                try self.setLocalTypeByDeclHir(tp.id, ann);
                self.setNodeType(tp.id, ann);
            },
            .except_type, .command_type => try self.checkClausePattern(pat),
        }
    }

    /// 检查 `catch`/`handle` 异常模式并绑定异常变量类型。
    pub fn checkClausePattern(self: *ItemChecker, pat: *const common.HirPattern) PlatformError!void {
        const db = self.db;
        switch (pat.*) {
            .except_type => |cp| {
                var ty: TypeId = TypeInterner.err_ty;
                if (cp.types.len > 0) {
                    ty = self.resolve_data.resolved_types.get(.{ .item = self.global_item.item, .hir = cp.types[0].id() }) orelse TypeInterner.err_ty;
                    for (cp.types) |*ct| {
                        const c_ty = self.resolve_data.resolved_types.get(.{ .item = self.global_item.item, .hir = ct.id() }) orelse TypeInterner.err_ty;
                        if (c_ty == TypeInterner.err_ty) continue;
                        const is_exc = if (db.types.known.exception_class) |ed|
                            try subtype_mod.isSubtype(db, self.global_item.file, c_ty, try db.types.intern(.{ .nominal = .{ .def = ed, .args = TypeListId.empty } }), .{})
                        else
                            true;
                        const is_err = if (db.types.known.error_class) |ed|
                            try subtype_mod.isSubtype(db, self.global_item.file, c_ty, try db.types.intern(.{ .nominal = .{ .def = ed, .args = TypeListId.empty } }), .{})
                        else
                            false;
                        if (!is_exc and !is_err) {
                            try self.emitDiag(ct.range(), .err, "catch 子句捕获的类型必须为 Exception 或 Error 子类型");
                        }
                    }
                } else if (db.types.known.exception_class) |ed| {
                    ty = try db.types.intern(.{ .nominal = .{ .def = ed, .args = TypeListId.empty } });
                }
                try self.setLocalTypeByDeclHir(cp.id, ty);
                self.setNodeType(cp.id, ty);
            },
            .command_type => |cp| {
                var ty: TypeId = TypeInterner.err_ty;
                if (cp.types.len > 0) {
                    ty = self.resolve_data.resolved_types.get(.{ .item = self.global_item.item, .hir = cp.types[0].id() }) orelse TypeInterner.err_ty;
                }
                try self.setLocalTypeByDeclHir(cp.id, ty);
                self.setNodeType(cp.id, ty);
            },
            else => try self.checkPattern(pat, TypeInterner.err_ty),
        }
    }

    /// 综合推导语句块类型，维护控制流 `diverged` 可达性追踪。
    pub fn synthBlock(self: *ItemChecker, blk: *const common.BlockExpr, pos: SynPos) PlatformError!TypeId {
        var diverged = false;
        for (blk.stmts) |*stmt| {
            const st_ty = try self.checkStmt(stmt);
            if (st_ty == TypeInterner.nothing_ty) diverged = true;
        }
        const res_ty = if (blk.tail) |tail| blk_res: {
            const t_ty = try self.synthExpr(tail, pos);
            if (t_ty == TypeInterner.nothing_ty) diverged = true;
            break :blk_res if (diverged) TypeInterner.nothing_ty else t_ty;
        } else if (diverged) TypeInterner.nothing_ty else TypeInterner.unit_ty;

        self.setNodeType(blk.id, res_ty);
        return res_ty;
    }

    /// 带上下文期望类型检查语句块，维持 `diverged` 可达性追踪。
    pub fn checkBlock(self: *ItemChecker, blk: *const common.BlockExpr, expected: TypeId) PlatformError!TypeId {
        var diverged = false;
        for (blk.stmts) |*stmt| {
            const st_ty = try self.checkStmt(stmt);
            if (st_ty == TypeInterner.nothing_ty) diverged = true;
        }
        if (blk.tail) |tail| {
            const t_ty = try self.checkExpr(tail, expected);
            if (t_ty == TypeInterner.nothing_ty) diverged = true;
            const out_ty = if (diverged) TypeInterner.nothing_ty else t_ty;
            self.setNodeType(blk.id, out_ty);
            return out_ty;
        }
        if (!diverged and expected != TypeInterner.unit_ty and expected != TypeInterner.err_ty and expected != TypeInterner.quest_ty) {
            try self.checkAssignable(blk.range, TypeInterner.unit_ty, expected);
        }
        const out_ty = if (diverged) TypeInterner.nothing_ty else TypeInterner.unit_ty;
        self.setNodeType(blk.id, out_ty);
        return out_ty;
    }

    /// 推导可调用体（函数或 Lambda）的返回类型（汇总显式 `return` 与末尾隐式返回并计算 `computeJoin`）。
    pub fn synthCallableBody(self: *ItemChecker, blk: *const common.BlockExpr) PlatformError!TypeId {
        const db = self.db;
        const prev_exp = self.current_expected_ret;
        const prev_col = self.collected_returns;
        var returns: std.ArrayListUnmanaged(TypeId) = .empty;
        defer returns.deinit(db.gpa);

        self.current_expected_ret = null;
        self.collected_returns = &returns;
        defer {
            self.current_expected_ret = prev_exp;
            self.collected_returns = prev_col;
        }

        const tail_ty = try db.types.replaceIdeal(try self.synthBlock(blk, .implicit_return));
        if (tail_ty != TypeInterner.nothing_ty or returns.items.len == 0) {
            try returns.append(db.gpa, tail_ty);
        }
        if (returns.items.len == 1) return returns.items[0];
        return switch (try join_meet_mod.computeJoin(db, self.global_item.file, returns.items)) {
            .ok => |j| j,
            .ambiguous_or_none => blk_j: {
                try self.emitDiag(blk.range, .err, "函数体多个返回路径不存在唯一最小公共父类型");
                break :blk_j TypeInterner.err_ty;
            },
            .has_error => TypeInterner.err_ty,
        };
    }

    /// 使用给定返回类型检查可调用体（设置 `current_expected_ret` 以校验所有内部 `return` 语句）。
    ///
    /// 返回类型为 `Unit` 时按 `cangjie_compiler` 的 `CheckBodyRetType` 处理：函数体走综合模式、
    /// 尾表达式值被丢弃（`match` 分支体等同理），只有显式 `return` 的实参仍按 `Unit` 校验。
    pub fn checkCallableBody(self: *ItemChecker, blk: *const common.BlockExpr, expected_ret: TypeId) PlatformError!TypeId {
        const prev_exp = self.current_expected_ret;
        const prev_col = self.collected_returns;
        self.current_expected_ret = expected_ret;
        self.collected_returns = null;
        defer {
            self.current_expected_ret = prev_exp;
            self.collected_returns = prev_col;
        }
        if (expected_ret == TypeInterner.unit_ty) {
            _ = try self.synthBlock(blk, .unused);
            return TypeInterner.unit_ty;
        }
        return self.checkBlock(blk, expected_ret);
    }

    /// 检查单条语句并返回其类型（发散语句返回 `Nothing`，常规语句返回 `Unit`）。
    fn checkStmt(self: *ItemChecker, stmt: *const common.HirStmt) PlatformError!TypeId {
        const db = self.db;
        switch (stmt.*) {
            .binding => |b| {
                if (!try when_mod.isBindingActive(.{ .db = db, .file = self.global_item.file, .arena = self.arena }, &b)) return TypeInterner.unit_ty;
                // 重新声明未初始化 `let` 时回到未初始化状态，使循环体内的声明不继承上一轮迭代的初始化标记。
                self.resetDeclaredLets(b.pattern);
                var var_ty: TypeId = TypeInterner.err_ty;
                if (b.ty) |t| {
                    var_ty = self.resolve_data.resolved_types.get(.{ .item = self.global_item.item, .hir = t.id() }) orelse TypeInterner.err_ty;
                    if (b.init) |ie| _ = try self.checkExprWithCharLiteral(ie, var_ty);
                } else if (b.init) |ie| {
                    var_ty = try db.types.replaceIdeal(try self.synthExpr(ie, .none));
                } else {
                    try self.emitDiag(b.range, .err, "局部变量声明缺少类型标注或初始化表达式");
                }
                try self.checkPattern(b.pattern, var_ty);
                if (b.pattern.* == .binding) {
                    const pkey: common.HirKey = .{ .item = self.global_item.item, .hir = b.pattern.binding.id };
                    for (self.resolve_data.locals) |loc| {
                        if (!common.HirKey.eql(loc.decl_key, pkey)) continue;
                        const loc_idx = loc.id.idx;
                        if (b.init) |ie| {
                            const dom = const_domain_mod.evalDomain(self, ie, var_ty);
                            if (dom != .unknown) {
                                try self.const_domain.values.put(db.gpa, loc_idx, dom);
                            } else {
                                self.const_domain.invalidate(loc_idx);
                            }
                            if (ie.* == .array_lit) {
                                try self.const_domain.array_lens.put(db.gpa, loc_idx, ie.array_lit.elements.len);
                            }
                        } else {
                            self.const_domain.invalidate(loc_idx);
                        }
                    }
                }
                self.setNodeType(b.id, var_ty);
                return TypeInterner.unit_ty;
            },
            .expr => |es| {
                const ty = try self.synthExpr(es.value, .unused);
                return if (ty == TypeInterner.nothing_ty) TypeInterner.nothing_ty else TypeInterner.unit_ty;
            },
            .item => |*local_item| {
                if (!try when_mod.isItemActive(.{ .db = db, .file = self.global_item.file, .arena = self.arena }, local_item)) return TypeInterner.unit_ty;
                try self.checkItemCustomAnnotations(local_item, .local);
                const actual_local = package_mod.unwrapMacroItem(local_item);
                if (actual_local.* == .func) {
                    try self.checkLocalFunc(&actual_local.func);
                }
                return TypeInterner.unit_ty;
            },
        }
    }

    /// 检查局部函数定义（含形参默认值检查、返回类型推导与递归状态记录）。
    fn checkLocalFunc(self: *ItemChecker, f: *const common.FuncItem) PlatformError!void {
        const key: common.HirKey = .{ .item = self.global_item.item, .hir = f.id };
        var loc_opt: ?*const scope_mod.LocalSymbol = null;
        for (self.resolve_data.locals) |*loc| {
            if (common.HirKey.eql(loc.decl_key, key)) {
                loc_opt = loc;
                break;
            }
        }
        const loc = loc_opt orelse return;
        const sig = if (loc.callable_sig_idx) |sidx| self.resolve_data.getLocalCallable(sidx) else null;

        try self.bindFuncParamTypes(f.params, sig);
        if (f.body) |body| {
            const is_unsafe = std.mem.indexOfScalar(common.Modifier, f.modifiers, .unsafe) != null;
            const is_const = std.mem.indexOfScalar(common.Modifier, f.modifiers, .const_) != null;
            const nested_frame = CallableFrame.forNestedCallable(self.frame, .nested_func, is_unsafe, is_const);
            const prev_frame = self.frame;
            self.frame = &nested_frame;
            defer self.frame = prev_frame;
            const ret_ty = if (sig != null and sig.?.explicit_ret != null)
                try self.checkCallableBody(body, sig.?.explicit_ret.?)
            else blk: {
                const prev_fn = self.current_inferring_local_fn;
                const prev_range = self.current_inferring_local_range;
                const prev_rep = self.reported_infer_cycle;
                self.current_inferring_local_fn = loc.id;
                self.current_inferring_local_range = f.range;
                self.reported_infer_cycle = false;
                defer {
                    self.current_inferring_local_fn = prev_fn;
                    self.current_inferring_local_range = prev_range;
                    self.reported_infer_cycle = prev_rep;
                }
                break :blk try self.synthCallableBody(body);
            };
            try self.local_ret_types.put(self.db.gpa, loc.id.idx, ret_ty);
            if (sig) |s| {
                const fn_ty = try self.funcTypeFromCallableSig(s, ret_ty);
                self.setNodeType(f.id, fn_ty);
            }
        }
    }

    /// 为函数或构造器形参绑定局部符号类型并检查默认实参表达式。
    fn bindFuncParamTypes(
        self: *ItemChecker,
        params: []const common.Param,
        sig: ?*const pkg_state_mod.CallableHeaderSig,
    ) PlatformError!void {
        var idx: usize = 0;
        for (params) |param| {
            if (!try when_mod.isParamActive(.{ .db = self.db, .file = self.global_item.file, .arena = self.arena }, &param)) continue;
            try self.checkParamCustomAnnotations(param);
            if (package_mod.unwrapHirParam(param)) |hp| {
                const p_ty = if (sig != null and idx < sig.?.params.len)
                    sig.?.params[idx].ty
                else if (hp.ty) |ht|
                    self.resolve_data.resolved_types.get(.{ .item = self.global_item.item, .hir = ht.id() }) orelse TypeInterner.err_ty
                else
                    TypeInterner.err_ty;
                try self.setLocalTypeByDeclHir(hp.id, p_ty);
                self.setNodeType(hp.id, p_ty);
                if (hp.default_value) |dv| {
                    _ = try self.checkExpr(dv, p_ty);
                }
                idx += 1;
            }
        }
    }

    /// 获取当前封闭名义类型或 `extend` 的 `This` 类型。
    fn enclosingSelfType(self: *ItemChecker) PlatformError!TypeId {
        if (self.frame.self_ty) |st| return st;
        const db = self.db;
        const enc = self.frame.owner orelse return TypeInterner.err_ty;
        const entry = db.getDef(enc) catch return TypeInterner.err_ty;
        if (entry.kind == .extend_) {
            const ps = try db.packageState(enc.pkg);
            if (ps.findExtend(enc)) |ext| return ext.target_ty;
            return TypeInterner.err_ty;
        }
        const nh = db.nominalHeaderOf(enc) catch return TypeInterner.err_ty;
        const arg_tys = try db.gpa.alloc(TypeId, nh.type_params.len);
        defer db.gpa.free(arg_tys);
        for (nh.type_params, 0..) |tp, i| {
            arg_tys[i] = try db.types.intern(.{ .type_param = tp });
        }
        const args = try db.types.internList(arg_tys);
        return db.types.intern(.{ .nominal = .{ .def = enc, .args = args } });
    }

    /// 判定重载候选中是否存在当前封闭类型（含 `extend` 目标）的无接收者成员，
    /// 供无限定成员调用补充隐式接收者类型。
    fn hasEnclosingMemberCandidate(self: *ItemChecker, cands: []const EarlyCandidate) PlatformError!bool {
        const enc = self.frame.owner orelse return false;
        const self_ty = try self.enclosingSelfType();
        const target_def: ?DefId = if (self_ty != TypeInterner.err_ty and self.db.types.get(self_ty) == .nominal)
            self.db.types.get(self_ty).nominal.def
        else
            null;
        for (cands) |cand| {
            if (cand.ref != .def) continue;
            const de = self.db.getDef(cand.ref.def) catch continue;
            if (de.kind != .method and de.kind != .func_) continue;
            const owner = de.owner orelse continue;
            if (DefId.eql(owner, enc)) return true;
            if (target_def) |td| {
                if (DefId.eql(owner, td)) return true;
            }
        }
        return false;
    }

    /// 获取当前封闭类的直接父类类型（仅当封闭类型为 `class` 且存在 `class` 直接父类时合法）。
    fn enclosingSuperType(self: *ItemChecker) PlatformError!TypeId {
        const db = self.db;
        const enc = self.frame.owner orelse return TypeInterner.err_ty;
        const enc_entry = db.getDef(enc) catch return TypeInterner.err_ty;
        if (enc_entry.kind != .class_) return TypeInterner.err_ty;
        const nh = db.nominalHeaderOf(enc) catch return TypeInterner.err_ty;
        if (nh.supertypes.len == 0) return TypeInterner.err_ty;
        const super_ty = nh.supertypes[0];
        if (db.types.get(super_ty) != .nominal) return TypeInterner.err_ty;
        const super_entry = db.getDef(db.types.get(super_ty).nominal.def) catch return TypeInterner.err_ty;
        if (super_entry.kind != .class_) return TypeInterner.err_ty;
        return super_ty;
    }

    /// 将成员声明类型中宿主名义类型的泛型形参替换为当前封闭类型（自身或 `extend` 目标）在该宿主上的具体化实参。
    /// 供无限定成员访问使用：如 `extend<T> BufferedInputStream<T> where T <: Resource` 中字段 `inputStream: T`
    /// 的 `T` 应取 `extend` 的 T，从而沿 `Resource` 上界查找 `close` 等成员。
    fn substituteEnclosingSelfParams(self: *ItemChecker, member_def: DefId, ty: TypeId) PlatformError!TypeId {
        const db = self.db;
        const entry = db.getDef(member_def) catch return ty;
        const owner = entry.owner orelse return ty;
        const owner_entry = db.getDef(owner) catch return ty;
        if (owner_entry.type_param_names.len == 0) return ty;
        const self_ty = try self.enclosingSelfType();
        if (self_ty == TypeInterner.err_ty) return ty;
        const nh = db.nominalHeaderOf(owner) catch return ty;
        if (db.types.get(self_ty) == .nominal) {
            const self_nom = db.types.get(self_ty).nominal;
            if (DefId.eql(self_nom.def, owner)) {
                return subtype_mod.substituteNominalParams(db, ty, nh.type_params, db.types.getList(self_nom.args));
            }
        }
        const promoted = try subtype_mod.promote(db, db.gpa, self.global_item.file, self_ty, owner);
        defer db.gpa.free(promoted);
        for (promoted) |p_ty| {
            if (db.types.get(p_ty) != .nominal) continue;
            const pn = db.types.get(p_ty).nominal;
            if (!DefId.eql(pn.def, owner)) continue;
            return subtype_mod.substituteNominalParams(db, ty, nh.type_params, db.types.getList(pn.args));
        }
        return ty;
    }

    /// 计算单个 `SymbolRef` 作为表达式值使用时的语义类型。
    fn typeOfSymbolRef(
        self: *ItemChecker,
        sym: SymbolRef,
        type_args: []const common.HirType,
        expected: ?TypeId,
    ) PlatformError!TypeId {
        const db = self.db;
        return switch (sym) {
            .local => |l| self.getLocalType(l),
            .prim => |pk| TypeInterner.prim(pk),
            .type_param => |tp| db.types.intern(.{ .type_param = tp }),
            .pkg => TypeInterner.err_ty,
            .def => |d| {
                const entry = db.getDef(d) catch return TypeInterner.err_ty;
                return switch (entry.kind) {
                    .variable, .field, .constant => try self.substituteEnclosingSelfParams(d, try self.queryVarType(d)),
                    .prop => try self.substituteEnclosingSelfParams(d, try db.propTypeOf(d)),
                    .func_, .method, .constructor, .primary_ctor => blk: {
                        const sig = db.callableHeaderSig(.{ .def = d }) catch break :blk TypeInterner.err_ty;
                        var fn_ty = try self.funcTypeFromCallableSig(sig, null);
                        if (type_args.len > 0 and type_args.len == sig.type_params.len) {
                            const targs = try db.gpa.alloc(TypeId, type_args.len);
                            defer db.gpa.free(targs);
                            for (type_args, 0..) |*ta, i| {
                                targs[i] = self.resolve_data.resolved_types.get(.{ .item = self.global_item.item, .hir = ta.id() }) orelse TypeInterner.err_ty;
                            }
                            fn_ty = try subtype_mod.substituteNominalParams(db, fn_ty, sig.type_params, targs);
                        }
                        break :blk fn_ty;
                    },
                    .enum_variant => self.instantiateEnumCtorValueType(d, type_args, expected),
                    .class_, .struct_, .enum_, .interface_ => blk: {
                        const targs = try db.gpa.alloc(TypeId, type_args.len);
                        defer db.gpa.free(targs);
                        for (type_args, 0..) |*ta, i| {
                            targs[i] = self.resolve_data.resolved_types.get(.{ .item = self.global_item.item, .hir = ta.id() }) orelse TypeInterner.err_ty;
                        }
                        const list = try db.types.internList(targs);
                        break :blk try db.types.intern(.{ .nominal = .{ .def = d, .args = list } });
                    },
                    .type_alias => db.typeAliasTargetOf(d),
                    else => TypeInterner.err_ty,
                };
            },
        };
    }

    /// 实例化无参枚举构造器（如 `None`）的值类型：显式类型实参优先，其次按上下文期望类型推导，均无则保留占位符。
    fn instantiateEnumCtorValueType(
        self: *ItemChecker,
        ctor_def: DefId,
        type_args: []const common.HirType,
        expected: ?TypeId,
    ) PlatformError!TypeId {
        const db = self.db;
        const entry = db.getDef(ctor_def) catch return TypeInterner.err_ty;
        const owner = entry.owner orelse return TypeInterner.err_ty;
        const nh = db.nominalHeaderOf(owner) catch {
            return db.types.intern(.{ .nominal = .{ .def = owner, .args = TypeListId.empty } });
        };
        // `None<Future<Unit>>`：显式类型实参直接确定枚举声明的类型形参
        if (nh.type_params.len > 0 and type_args.len == nh.type_params.len) {
            const targs = try self.scratch.allocator().alloc(TypeId, type_args.len);
            for (type_args, 0..) |*ta, i| {
                targs[i] = self.resolve_data.resolved_types.get(.{ .item = self.global_item.item, .hir = ta.id() }) orelse TypeInterner.err_ty;
            }
            return db.types.intern(.{ .nominal = .{ .def = owner, .args = try db.types.internList(targs) } });
        }
        if (expected) |exp| {
            // 优先直接匹配 `exp` 自身（避免 `Option<T>` 被 `unboxOption` 剥去外层导致 `None` 丢失泛型实参 `T`）
            if (db.types.get(exp) == .nominal and DefId.eql(db.types.get(exp).nominal.def, owner)) {
                return exp;
            }
            const u = db.types.unboxOption(exp);
            if (db.types.get(u) == .nominal and DefId.eql(db.types.get(u).nominal.def, owner)) {
                return u;
            }
        }
        // 无上下文时可推导的泛型实参以占位符保留，使 `None` 等构造器值在后续形参匹配与分支 merge 中按目标类型统一
        if (nh.type_params.len == 0) {
            return db.types.intern(.{ .nominal = .{ .def = owner, .args = TypeListId.empty } });
        }
        const args = try db.gpa.alloc(TypeId, nh.type_params.len);
        defer db.gpa.free(args);
        for (args) |*a| a.* = TypeInterner.quest_ty;
        return db.types.intern(.{ .nominal = .{ .def = owner, .args = try db.types.internList(args) } });
    }

    /// 重载函数值消歧结果。
    const FuncValuePickResult = union(enum) {
        resolved: SymbolRef,
        ambiguous,
        no_match,
    };

    /// 从重载候选组中根据上下文期望函数类型选取唯一匹配的函数值。
    /// 多个候选都匹配时不立刻判二义性：先取最高 `scope_level`（同作用域同名分组），同级多个匹配才二义。
    fn pickFunctionValueCandidate(
        self: *ItemChecker,
        candidates: []const EarlyCandidate,
        expected: ?TypeId,
    ) PlatformError!FuncValuePickResult {
        if (candidates.len == 0) return .no_match;
        if (candidates.len == 1) return .{ .resolved = candidates[0].ref };
        if (expected) |exp| {
            const u = self.db.types.unboxOption(exp);
            if (self.db.types.get(u) == .func) {
                var matched: ?EarlyCandidate = null;
                var tie = false;
                for (candidates) |c| {
                    const fty = try self.typeOfSymbolRef(c.ref, &.{}, null);
                    if (!try subtype_mod.isSubtype(self.db, self.global_item.file, fty, u, .{})) continue;
                    if (matched) |best| {
                        if (c.scope_level > best.scope_level) {
                            matched = c;
                            tie = false;
                        } else if (c.scope_level == best.scope_level) {
                            tie = true;
                        }
                    } else {
                        matched = c;
                    }
                }
                if (tie) return .ambiguous;
                if (matched) |m| return .{ .resolved = m.ref };
                return .no_match;
            }
        }
        return .ambiguous;
    }

    /// 对声明签名执行低可见性类型暴露检查并在违规时发射诊断。
    fn checkDeclVisibilityExposure(self: *ItemChecker, decl_def: DefId, ty: TypeId, range: common.TextRange) PlatformError!void {
        if (try access_mod.checkVisibilityExposure(self.db, decl_def, ty)) |_| {
            try self.emitDiag(range, .err, "公开声明签名中暴露了低可见性类型");
        }
    }

    /// 检查顶层或容器成员绑定声明（按各绑定变量的 `pat_ordinal` 精准写入推导缓存并执行可见性检查）。
    fn checkBindingItem(
        self: *ItemChecker,
        b: *const common.Binding,
        member_idx: ?u32,
    ) PlatformError!void {
        const scratch = self.scratch.allocator();
        const item_id = self.global_item.item;
        const b_defs = try collectBindingDefs(self.pkg_state, scratch, self.global_item.file, item_id, member_idx);

        var var_ty: TypeId = TypeInterner.err_ty;
        if (b.ty) |t| {
            var_ty = self.resolve_data.resolved_types.get(.{ .item = item_id, .hir = t.id() }) orelse TypeInterner.err_ty;
            if (b.init) |ie| _ = try self.checkExprWithCharLiteral(ie, var_ty);
        } else if (b.init) |ie| {
            const prev_def = self.current_inferring_var_def;
            const prev_range = self.current_inferring_var_range;
            const prev_rep = self.reported_infer_cycle;
            self.current_inferring_var_def = if (b_defs.len == 1) b_defs[0] else null;
            self.current_inferring_var_range = b.range;
            self.reported_infer_cycle = false;

            var inserted: std.ArrayListUnmanaged(DefId) = .empty;
            for (b_defs) |bd| {
                if (!self.db.inferred_var_cache.contains(bd)) {
                    try self.db.inferred_var_cache.put(self.db.gpa, bd, .computing);
                    try self.db.active_infer_chain.append(self.db.gpa, bd);
                    try inserted.append(scratch, bd);
                }
            }
            defer {
                for (inserted.items) |bd| {
                    if (self.db.inferred_var_cache.get(bd)) |st| {
                        if (st == .computing) {
                            _ = self.db.inferred_var_cache.fetchRemove(bd);
                        }
                    }
                    _ = self.db.active_infer_chain.pop();
                }
                self.current_inferring_var_def = prev_def;
                self.current_inferring_var_range = prev_range;
                self.reported_infer_cycle = prev_rep;
            }

            var_ty = try self.db.types.replaceIdeal(try self.synthExpr(ie, .none));
            for (inserted.items) |bd| {
                const de = self.db.getDef(bd) catch continue;
                const ord: u32 = if (de.origin != null and de.origin.? == .binding_var) de.origin.?.binding_var.pat_ordinal else 0;
                const sub_ty = extractPatternTypeAt(self.db, b.pattern, var_ty, ord);
                try self.db.inferred_var_cache.put(self.db.gpa, bd, .{ .computed = sub_ty });
            }
            for (b_defs) |bd| {
                if (!self.reported_infer_cycle and self.db.cyclic_inferred_defs.contains(bd)) {
                    self.reported_infer_cycle = true;
                    try self.emitDiag(b.range, .err, "无显式类型标注的变量存在循环初始化依赖，无法推导类型");
                    break;
                }
            }
        } else {
            try self.emitDiag(b.range, .err, if (member_idx != null) "成员变量声明缺少类型标注或初始化表达式" else "变量声明缺少类型标注或初始化表达式");
        }

        try self.checkPattern(b.pattern, var_ty);
        self.setNodeType(b.id, var_ty);
        for (b_defs) |bd| {
            const de = self.db.getDef(bd) catch continue;
            const ord: u32 = if (de.origin != null and de.origin.? == .binding_var) de.origin.?.binding_var.pat_ordinal else 0;
            const sub_ty = extractPatternTypeAt(self.db, b.pattern, var_ty, ord);
            if (member_idx != null) try self.checkCStructMemberType(b.range, sub_ty);
            try self.checkDeclVisibilityExposure(bd, sub_ty, b.range);
        }
    }

    /// 检查顶层声明项及其递归成员。
    fn checkTopItem(self: *ItemChecker, item: *const common.HirItem) PlatformError!void {
        const item_id = self.global_item.item;
        const def_opt = findDefForTopItem(self.pkg_state, self.global_item.file, item_id);

        switch (item.*) {
            .func => |f| {
                const def_id = def_opt orelse return;
                const sig = self.db.callableHeaderSig(.{ .def = def_id }) catch null;
                try self.bindFuncParamTypes(f.params, sig);
                if (sig) |s| {
                    for (s.params) |p| try self.checkDeclVisibilityExposure(def_id, p.ty, f.range);
                    if (s.explicit_ret) |er| try self.checkDeclVisibilityExposure(def_id, er, f.range);
                }
                if (f.body) |body| {
                    const is_const = self.defIsConst(def_id);
                    const fn_frame = CallableFrame.forTopCallable(.func, def_id, self.defIsUnsafe(def_id), is_const);
                    const prev_frame = self.frame;
                    self.frame = &fn_frame;
                    defer self.frame = prev_frame;
                    self.const_domain.clear();
                    if (is_const) try const_rules_mod.checkConstBodyNoVar(self, body);
                    const ret = if (sig != null and sig.?.explicit_ret != null)
                        try self.checkCallableBody(body, sig.?.explicit_ret.?)
                    else blk: {
                        const prev_def = self.current_inferring_ret_def;
                        const prev_range = self.current_inferring_ret_range;
                        const prev_rep = self.reported_infer_cycle;
                        self.current_inferring_ret_def = def_id;
                        self.current_inferring_ret_range = f.range;
                        self.reported_infer_cycle = false;
                        const inserted_computing = !self.db.inferred_ret_cache.contains(def_id);
                        if (inserted_computing) {
                            try self.db.inferred_ret_cache.put(self.db.gpa, def_id, .computing);
                            try self.db.active_infer_chain.append(self.db.gpa, def_id);
                        }
                        defer {
                            if (inserted_computing) {
                                if (self.db.inferred_ret_cache.get(def_id) != null and self.db.inferred_ret_cache.get(def_id).? == .computing) {
                                    _ = self.db.inferred_ret_cache.fetchRemove(def_id);
                                }
                                _ = self.db.active_infer_chain.pop();
                            }
                            self.current_inferring_ret_def = prev_def;
                            self.current_inferring_ret_range = prev_range;
                            self.reported_infer_cycle = prev_rep;
                        }
                        const r = try self.synthCallableBody(body);
                        if (inserted_computing) {
                            try self.db.inferred_ret_cache.put(self.db.gpa, def_id, .{ .computed = r });
                        }
                        if (!self.reported_infer_cycle and self.db.cyclic_inferred_defs.contains(def_id)) {
                            self.reported_infer_cycle = true;
                            try self.emitDiag(f.range, .err, "无显式返回类型标注的递归函数无法推导返回类型");
                        }
                        break :blk r;
                    };
                    if (sig == null or sig.?.explicit_ret == null) {
                        try self.checkDeclVisibilityExposure(def_id, ret, f.range);
                    }
                }
            },
            .main => |m| {
                try self.bindFuncParamTypes(m.params, null);
                const main_is_unsafe = if (def_opt) |d| self.defIsUnsafe(d) else std.mem.indexOfScalar(common.Modifier, m.modifiers, .unsafe) != null;
                const main_frame = CallableFrame.forTopCallable(.main, def_opt, main_is_unsafe, false);
                const prev_frame = self.frame;
                self.frame = &main_frame;
                defer self.frame = prev_frame;
                if (m.ret_type) |rt| {
                    const rty = self.resolve_data.resolved_types.get(.{ .item = item_id, .hir = rt.id() }) orelse TypeInterner.unit_ty;
                    _ = try self.checkCallableBody(m.body, rty);
                } else {
                    _ = try self.synthCallableBody(m.body);
                }
            },
            .binding => |b| try self.checkBindingItem(&b, null),
            .class => |c| if (def_opt) |d| {
                try const_rules_mod.checkContainerConstRules(self, d, .class_, c.members);
                try self.checkContainerMembers(d, c.members);
            },
            .struct_ => |s| if (def_opt) |d| {
                try const_rules_mod.checkContainerConstRules(self, d, .struct_, s.members);
                try self.checkContainerMembers(d, s.members);
            },
            .enum_ => |e| if (def_opt) |d| {
                for (e.variants) |*v| {
                    if (!try when_mod.isVariantActive(.{ .db = self.db, .file = self.global_item.file, .arena = self.arena }, v)) continue;
                    try self.checkVariantCustomAnnotations(v);
                }
                try self.checkContainerMembers(d, e.members);
            },
            .interface => |i| if (def_opt) |d| try self.checkContainerMembers(d, i.members),
            .extend_ => |ex| if (def_opt) |d| try self.checkContainerMembers(d, ex.members),
            .type_alias => |ta| {
                if (def_opt) |d| {
                    const target = try self.db.typeAliasTargetOf(d);
                    try self.checkDeclVisibilityExposure(d, target, ta.range);
                }
            },
            else => {},
        }
    }

    /// 自定义注解声明出现的作用域位置分类。
    const CustomAnnotationSite = enum {
        top_level,
        member,
        local,
    };

    /// 计算声明项在当前位置对应的 `AnnotationTarget` 允许位掩码；不允许使用自定义注解的位置返回 0。
    fn customAnnotationMaskOfItem(item: *const common.HirItem, site: CustomAnnotationSite) u16 {
        if (site == .local) return 0;
        return switch (item.*) {
            .class, .struct_, .enum_, .interface => pkg_state_mod.annotationTargetMask(.type),
            .extend_ => pkg_state_mod.annotationTargetMask(.extension),
            .func => pkg_state_mod.annotationTargetMask(if (site == .member) .member_function else .global_function),
            .binding => pkg_state_mod.annotationTargetMask(if (site == .member) .member_variable else .global_variable),
            .prop => pkg_state_mod.annotationTargetMask(.member_property),
            .init, .primary_ctor => pkg_state_mod.annotationTargetMask(.init),
            else => 0,
        };
    }

    /// 检查声明项外层包裹的所有自定义注解链（含目标位置、const 构造器重载与 const 实参校验）。
    fn checkItemCustomAnnotations(
        self: *ItemChecker,
        item: *const common.HirItem,
        site: CustomAnnotationSite,
    ) PlatformError!void {
        const inner = package_mod.unwrapMacroItem(item);
        const site_mask = customAnnotationMaskOfItem(inner, site);
        var cur = item;
        while (cur.* == .macro_expand) {
            const me = &cur.macro_expand;
            try self.checkCustomAnnotationNode(me.id, site_mask);
            cur = me.wrapped orelse break;
        }
    }

    /// 检查函数或构造器形参上的自定义注解链。
    fn checkParamCustomAnnotations(self: *ItemChecker, param: common.Param) PlatformError!void {
        const unwrapped = package_mod.unwrapHirParam(param);
        var site_mask = pkg_state_mod.annotationTargetMask(.parameter);
        if (unwrapped) |hp| {
            if (hp.binding != null) {
                site_mask |= pkg_state_mod.annotationTargetMask(.member_variable);
            }
        }
        var cur = param;
        while (cur == .macro_call) {
            const pm = cur.macro_call;
            try self.checkCustomAnnotationNode(pm.id, site_mask);
            cur = (pm.param orelse break).*;
        }
    }

    /// 检查枚举构造器上的自定义注解链。
    fn checkVariantCustomAnnotations(self: *ItemChecker, variant: *const common.EnumVariant) PlatformError!void {
        const site_mask = pkg_state_mod.annotationTargetMask(.enum_constructor);
        var cur = variant;
        while (cur.* == .macro_call) {
            const vm = &cur.macro_call;
            try self.checkCustomAnnotationNode(vm.id, site_mask);
            const inner = vm.constructor orelse break;
            cur = inner;
        }
    }

    /// 校验单个自定义注解应用点：检查 `target` 使用位置约束、匹配 `const init` 构造器重载，
    /// 并验证每个实参均为编译期常量表达式。
    fn checkCustomAnnotationNode(
        self: *ItemChecker,
        hir_id: common.HirId,
        site_mask: u16,
    ) PlatformError!void {
        const key: common.HirKey = .{ .item = self.global_item.item, .hir = hir_id };
        const resolved = self.resolve_data.custom_annotations.get(key) orelse return;
        const anno_def = resolved.def orelse return;
        const db = self.db;
        const scratch = self.scratch.allocator();
        const entry = db.getDef(anno_def) catch return;
        const anno_name = db.strings.get(entry.name);

        // 1. 目标使用位置（target）校验
        if (site_mask == 0 or (entry.annotation.annotation_targets & site_mask) == 0) {
            const msg = try std.fmt.allocPrint(self.arena, "自定义注解 '@{s}' 不能应用于当前声明位置", .{anno_name});
            try self.emitDiagWithId(.sema_annotation_target_invalid, resolved.name_range, msg);
        }

        if (resolved.has_arg_parse_error) {
            const msg = try std.fmt.allocPrint(self.arena, "自定义注解 '@{s}' 的实参语法不合法", .{anno_name});
            try self.emitDiagWithId(.sema_annotation_arg, resolved.name_range, msg);
            return;
        }

        // 2. 收集自定义注解类的 const 构造器并执行重载决议
        const nh = db.nominalHeaderOf(anno_def) catch return;
        var ctors: std.ArrayListUnmanaged(EarlyCandidate) = .empty;
        for (entry.members) |m_def| {
            const me = db.getDef(m_def) catch continue;
            if (((me.kind == .constructor and !me.flags.is_static) or me.kind == .primary_ctor) and me.flags.is_const) {
                try ctors.append(scratch, .{
                    .ref = .{ .def = m_def },
                    .scope_level = 1,
                    .is_reexport = false,
                    .member_type_params = nh.type_params,
                    .member_type_args = TypeListId.empty,
                });
            }
        }

        if (ctors.items.len == 0) {
            for (resolved.args) |arg| {
                _ = try self.synthExpr(arg.value, .expr_arg);
                try self.checkAnnotationConstExpr(arg.value);
            }
            return;
        }

        const saved_frame = self.frame;
        self.frame = &context_mod.root_frame;
        defer self.frame = saved_frame;

        const outcome = try overload_mod.resolveCallOverload(self, .{
            .file = self.global_item.file,
            .access_ctx = self.currentAccessContext(),
            .call_range = resolved.name_range,
            .candidates = ctors.items,
            .args = resolved.args,
            .trailing_lambda = null,
            .explicit_type_args = &.{},
            .expected_ret = null,
            .receiver_ty = null,
        });
        switch (outcome) {
            .resolved => |res| {
                try self.recordLateRef(hir_id, resolved.name_range, res.target, .call);
            },
            .ambiguous => {
                const msg = try std.fmt.allocPrint(self.arena, "自定义注解 '@{s}' 的 const 构造器调用存在二义性", .{anno_name});
                try self.emitDiagWithId(.sema_annotation_arg, resolved.name_range, msg);
            },
            .no_match => |nm| {
                if (!nm.has_err_arg) {
                    const msg = try std.fmt.allocPrint(self.arena, "自定义注解 '@{s}' 没有匹配的 const 构造器", .{anno_name});
                    try self.emitDiagWithId(.sema_annotation_arg, resolved.name_range, msg);
                }
            },
        }

        // 3. 校验所有实参表达式均为编译期 const 表达式
        for (resolved.args) |arg| {
            try self.checkAnnotationConstExpr(arg.value);
        }
    }

    /// 递归校验自定义注解实参表达式是否为编译期常量表达式。
    fn checkAnnotationConstExpr(self: *ItemChecker, expr: *const common.HirExpr) PlatformError!void {
        switch (expr.*) {
            .int_lit, .float_lit, .rune_lit, .string_lit, .bool_lit, .unit_lit => return,
            .str_interp => |si| {
                for (si.parts) |part| {
                    if (part == .interpolation) {
                        if (part.interpolation.body.stmts.len != 0 or part.interpolation.body.tail == null) {
                            try self.emitDiagWithId(.sema_const_expr_required, expr.range(), "自定义注解的实参必须是编译期常量表达式");
                            return;
                        }
                        try self.checkAnnotationConstExpr(part.interpolation.body.tail.?);
                    }
                }
            },
            .unary => |u| try self.checkAnnotationConstExpr(u.operand),
            .binary => |b| {
                try self.checkAnnotationConstExpr(b.lhs);
                try self.checkAnnotationConstExpr(b.rhs);
            },
            .type_conv => |tc| try self.checkAnnotationConstExpr(tc.value),
            .tuple_lit => |tl| {
                for (tl.elements) |*el| try self.checkAnnotationConstExpr(el);
            },
            .array_lit => |al| {
                for (al.elements) |el| try self.checkAnnotationConstExpr(el.value);
            },
            .range_expr => |re| {
                if (re.start) |s| try self.checkAnnotationConstExpr(s);
                if (re.end) |e| try self.checkAnnotationConstExpr(e);
                if (re.step) |st| try self.checkAnnotationConstExpr(st);
            },
            .path => |p| {
                const key: common.HirKey = .{ .item = self.global_item.item, .hir = p.id };
                const sym = self.late_bindings.get(p.id) orelse self.resolve_data.early_bindings.get(key) orelse return;
                if (!self.isConstSymbolRef(sym)) {
                    try self.emitDiagWithId(.sema_const_expr_required, p.range, "自定义注解的实参必须是编译期常量表达式");
                }
            },
            .field => |f| {
                if (self.late_bindings.get(f.id)) |sym| {
                    if (!self.isConstSymbolRef(sym)) {
                        try self.emitDiagWithId(.sema_const_expr_required, f.range, "自定义注解的实参必须是编译期常量表达式");
                        return;
                    }
                }
                try self.checkAnnotationConstExpr(f.base);
            },
            .call => |c| {
                if (self.late_bindings.get(c.id)) |sym| {
                    if (!self.isConstCallableSymbolRef(sym)) {
                        try self.emitDiagWithId(.sema_const_expr_required, c.range, "自定义注解的实参只能调用 const 函数或 const 构造器");
                    }
                }
                for (c.args) |arg| try self.checkAnnotationConstExpr(arg.value);
                if (c.trailing_lambda != null) {
                    try self.emitDiagWithId(.sema_const_expr_required, c.range, "自定义注解的实参必须是编译期常量表达式");
                }
            },
            .if_expr => |ie| {
                try self.checkAnnotationConstExpr(ie.condition);
                if (ie.then_branch.stmts.len == 0 and ie.then_branch.tail != null) {
                    try self.checkAnnotationConstExpr(ie.then_branch.tail.?);
                } else {
                    try self.emitDiagWithId(.sema_const_expr_required, ie.range, "自定义注解的实参必须是编译期常量表达式");
                }
                if (ie.else_branch) |eb| try self.checkAnnotationConstExpr(eb);
            },
            .block => |*blk| {
                if (blk.stmts.len == 0 and blk.tail != null) {
                    try self.checkAnnotationConstExpr(blk.tail.?);
                } else {
                    try self.emitDiagWithId(.sema_const_expr_required, blk.range, "自定义注解的实参必须是编译期常量表达式");
                }
            },
            else => {
                try self.emitDiagWithId(.sema_const_expr_required, expr.range(), "自定义注解的实参必须是编译期常量表达式");
            },
        }
    }

    /// 判定符号引用是否允许出现在编译期常量表达式的值位置。
    fn isConstSymbolRef(self: *ItemChecker, sym: SymbolRef) bool {
        return switch (sym) {
            .prim, .pkg => true,
            .def => |did| blk: {
                const de = self.db.getDef(did) catch break :blk true;
                break :blk switch (de.kind) {
                    .constant, .enum_variant, .class_, .struct_, .enum_, .interface_, .type_alias => true,
                    .variable, .field, .prop, .func_, .method, .constructor, .primary_ctor => de.flags.is_const or de.annotation.is_intrinsic,
                    else => false,
                };
            },
            .local => |lid| blk: {
                const loc = self.resolve_data.getLocal(lid.idx) orelse break :blk false;
                break :blk loc.kind == .constant;
            },
            else => false,
        };
    }

    /// 判定被调用符号引用是否为编译期可调用目标（`const` 函数、`const` 构造器或枚举构造器）。
    fn isConstCallableSymbolRef(self: *ItemChecker, sym: SymbolRef) bool {
        return switch (sym) {
            .def => |did| blk: {
                const de = self.db.getDef(did) catch break :blk true;
                break :blk switch (de.kind) {
                    .enum_variant => true,
                    .func_, .method, .constructor, .primary_ctor => de.flags.is_const or de.annotation.is_intrinsic,
                    else => false,
                };
            },
            else => false,
        };
    }

    /// 检查容器声明内部全部成员的方法体、构造器体、属性访问器与字段初始化表达式。
    fn checkContainerMembers(self: *ItemChecker, owner_def: DefId, members: []const common.HirItem) PlatformError!void {
        const container_frame = CallableFrame.forContainer(owner_def, null);
        const prev_frame = self.frame;
        self.frame = &container_frame;
        defer self.frame = prev_frame;
        const self_ty_resolved = try self.enclosingSelfType();
        const self_ty_opt: ?TypeId = if (self_ty_resolved != TypeInterner.err_ty) self_ty_resolved else null;
        const container_frame_with_ty = CallableFrame.forContainer(owner_def, self_ty_opt);
        self.frame = &container_frame_with_ty;

        try flow_mod.checkContainerInitRules(self.db, &self.diagnostics, self.arena, self.global_item.file, owner_def, members);

        const item_id = self.global_item.item;
        for (members, 0..) |*mem, m_idx| {
            if (!try when_mod.isItemActive(.{ .db = self.db, .file = self.global_item.file, .arena = self.arena }, mem)) continue;
            try self.checkItemCustomAnnotations(mem, .member);
            const m_def = findDefForMember(self.pkg_state, self.global_item.file, item_id, @intCast(m_idx));
            const actual_mem = package_mod.unwrapMacroItem(mem);
            switch (actual_mem.*) {
                .func => |f| {
                    try operators_mod.checkOperatorDecl(self.db, &self.diagnostics, self.arena, self.global_item.file, owner_def, &f, m_def);
                    const sig = if (m_def) |md| self.db.callableHeaderSig(.{ .def = md }) catch null else null;
                    try self.bindFuncParamTypes(f.params, sig);
                    if (m_def) |md| {
                        if (sig) |s| {
                            for (s.params) |p| try self.checkDeclVisibilityExposure(md, p.ty, f.range);
                            if (s.explicit_ret) |er| try self.checkDeclVisibilityExposure(md, er, f.range);
                        }
                    }
                    const m_entry = if (m_def) |md| self.db.getDef(md) catch null else null;
                    const is_static = if (m_entry) |de| de.flags.is_static else std.mem.indexOfScalar(common.Modifier, f.modifiers, .static) != null;
                    const is_mut = if (m_entry) |de| de.flags.is_mut else std.mem.indexOfScalar(common.Modifier, f.modifiers, .mut) != null;
                    const is_const = if (m_entry) |de| de.flags.is_const else std.mem.indexOfScalar(common.Modifier, f.modifiers, .const_) != null;
                    const is_unsafe = if (m_entry) |de| de.flags.is_unsafe else std.mem.indexOfScalar(common.Modifier, f.modifiers, .unsafe) != null;

                    if (f.body) |body| {
                        const m_frame = CallableFrame.forMemberCallable(.method, m_def, owner_def, self_ty_opt, is_static, is_mut, is_const, is_unsafe);
                        const saved = self.frame;
                        self.frame = &m_frame;
                        defer self.frame = saved;
                        self.const_domain.clear();
                        if (is_const) try const_rules_mod.checkConstBodyNoVar(self, body);
                        const ret = if (sig != null and sig.?.explicit_ret != null)
                            try self.checkCallableBody(body, sig.?.explicit_ret.?)
                        else blk: {
                            const prev_def = self.current_inferring_ret_def;
                            const prev_range = self.current_inferring_ret_range;
                            const prev_rep = self.reported_infer_cycle;
                            self.current_inferring_ret_def = m_def;
                            self.current_inferring_ret_range = f.range;
                            self.reported_infer_cycle = false;
                            const inserted_computing = if (m_def) |md| !self.db.inferred_ret_cache.contains(md) else false;
                            if (inserted_computing) {
                                try self.db.inferred_ret_cache.put(self.db.gpa, m_def.?, .computing);
                                try self.db.active_infer_chain.append(self.db.gpa, m_def.?);
                            }
                            defer {
                                if (inserted_computing) {
                                    const md = m_def.?;
                                    if (self.db.inferred_ret_cache.get(md) != null and self.db.inferred_ret_cache.get(md).? == .computing) {
                                        _ = self.db.inferred_ret_cache.fetchRemove(md);
                                    }
                                    _ = self.db.active_infer_chain.pop();
                                }
                                self.current_inferring_ret_def = prev_def;
                                self.current_inferring_ret_range = prev_range;
                                self.reported_infer_cycle = prev_rep;
                            }
                            const r = try self.synthCallableBody(body);
                            if (inserted_computing) {
                                try self.db.inferred_ret_cache.put(self.db.gpa, m_def.?, .{ .computed = r });
                            }
                            if (m_def) |md| {
                                if (!self.reported_infer_cycle and self.db.cyclic_inferred_defs.contains(md)) {
                                    self.reported_infer_cycle = true;
                                    try self.emitDiag(f.range, .err, "无显式返回类型标注的递归函数无法推导返回类型");
                                }
                            }
                            break :blk r;
                        };
                        if (m_def) |md| {
                            if (sig == null or sig.?.explicit_ret == null) {
                                try self.checkDeclVisibilityExposure(md, ret, f.range);
                            }
                        }
                    }
                },
                .init => |in| {
                    const sig = if (m_def) |md| self.db.callableHeaderSig(.{ .def = md }) catch null else null;
                    try self.bindFuncParamTypes(in.params, sig);
                    const m_entry = if (m_def) |md| self.db.getDef(md) catch null else null;
                    const is_static_init = if (m_entry) |de| de.flags.is_static else std.mem.indexOfScalar(common.Modifier, in.modifiers, .static) != null;
                    const is_const = if (m_entry) |de| de.flags.is_const else std.mem.indexOfScalar(common.Modifier, in.modifiers, .const_) != null;
                    const is_unsafe = if (m_entry) |de| de.flags.is_unsafe else std.mem.indexOfScalar(common.Modifier, in.modifiers, .unsafe) != null;
                    const ctor_frame = CallableFrame.forMemberCallable(
                        if (is_static_init) .static_init else .init,
                        m_def,
                        owner_def,
                        self_ty_opt,
                        is_static_init,
                        false,
                        is_const,
                        is_unsafe,
                    );
                    const saved = self.frame;
                    self.frame = &ctor_frame;
                    defer self.frame = saved;
                    self.const_domain.clear();
                    if (is_const) try const_rules_mod.checkConstBodyNoVar(self, in.body);
                    _ = try self.checkCallableBody(in.body, TypeInterner.unit_ty);
                },
                .primary_ctor => |pc| {
                    const sig = if (m_def) |md| self.db.callableHeaderSig(.{ .def = md }) catch null else null;
                    try self.bindFuncParamTypes(pc.params, sig);
                    const m_entry = if (m_def) |md| self.db.getDef(md) catch null else null;
                    const is_const = if (m_entry) |de| de.flags.is_const else std.mem.indexOfScalar(common.Modifier, pc.modifiers, .const_) != null;
                    const is_unsafe = if (m_entry) |de| de.flags.is_unsafe else std.mem.indexOfScalar(common.Modifier, pc.modifiers, .unsafe) != null;
                    const pctor_frame = CallableFrame.forMemberCallable(.primary_ctor, m_def, owner_def, self_ty_opt, false, false, is_const, is_unsafe);
                    const saved = self.frame;
                    self.frame = &pctor_frame;
                    defer self.frame = saved;
                    self.const_domain.clear();
                    if (is_const) try const_rules_mod.checkConstBodyNoVar(self, pc.body);
                    _ = try self.checkCallableBody(pc.body, TypeInterner.unit_ty);
                },
                .finalizer => |fin| {
                    try self.bindFuncParamTypes(fin.params, null);
                    const fin_frame = CallableFrame.forMemberCallable(.finalizer, m_def, owner_def, self_ty_opt, false, false, false, false);
                    const saved = self.frame;
                    self.frame = &fin_frame;
                    defer self.frame = saved;
                    _ = try self.checkCallableBody(fin.body, TypeInterner.unit_ty);
                },
                .prop => |p| {
                    const pty = if (m_def) |md| try self.db.propTypeOf(md) else TypeInterner.err_ty;
                    if (m_def) |md| try self.checkDeclVisibilityExposure(md, pty, p.range);
                    const m_entry = if (m_def) |md| self.db.getDef(md) catch null else null;
                    const is_static = if (m_entry) |de| de.flags.is_static else std.mem.indexOfScalar(common.Modifier, p.modifiers, .static) != null;
                    const is_mut = if (m_entry) |de| de.flags.is_mut else std.mem.indexOfScalar(common.Modifier, p.modifiers, .mut) != null;
                    for (p.accessors) |acc| {
                        const is_get = std.mem.eql(u8, acc.name.text, "get");
                        const acc_frame = CallableFrame.forMemberCallable(
                            if (is_get) .prop_get else .prop_set,
                            m_def,
                            owner_def,
                            self_ty_opt,
                            is_static,
                            is_mut,
                            false,
                            false,
                        );
                        const saved = self.frame;
                        self.frame = &acc_frame;
                        defer self.frame = saved;
                        if (is_get) {
                            _ = try self.checkCallableBody(acc.body, pty);
                        } else {
                            for (acc.params) |param| {
                                if (!try when_mod.isParamActive(.{ .db = self.db, .file = self.global_item.file, .arena = self.arena }, &param)) continue;
                                try self.checkParamCustomAnnotations(param);
                                if (package_mod.unwrapHirParam(param)) |hp| {
                                    try self.setLocalTypeByDeclHir(hp.id, pty);
                                    self.setNodeType(hp.id, pty);
                                }
                            }
                            _ = try self.checkCallableBody(acc.body, TypeInterner.unit_ty);
                        }
                    }
                },
                .binding => |b| {
                    const is_static = std.mem.indexOfScalar(common.Modifier, b.modifiers, .static) != null;
                    const is_const = b.kind == .const_ or std.mem.indexOfScalar(common.Modifier, b.modifiers, .const_) != null;
                    if (is_static) {
                        const sf_frame = CallableFrame.forStaticFieldInit(owner_def, self_ty_opt, is_const);
                        const saved = self.frame;
                        self.frame = &sf_frame;
                        defer self.frame = saved;
                        try self.checkBindingItem(&b, @intCast(m_idx));
                    } else {
                        try self.checkBindingItem(&b, @intCast(m_idx));
                    }
                },
                else => {},
            }
        }
    }
};

/// 将二元运算符标签映射为仓颉 `operator func` 符号文本。
fn binaryOpName(op: common.BinaryOp) []const u8 {
    return switch (op) {
        .add => "+",
        .sub => "-",
        .mul => "*",
        .div => "/",
        .mod => "%",
        .exp => "**",
        .eq => "==",
        .ne => "!=",
        .lt => "<",
        .le => "<=",
        .gt => ">",
        .ge => ">=",
        .bit_and => "&",
        .bit_or => "|",
        .bit_xor => "^",
        .lshift => "<<",
        .rshift => ">>",
        else => "",
    };
}

/// 按 `(file, item_id)` 查找顶层声明对应的 `DefId`。
///
/// 产物项的 `item` 下标可能与调用点项重合，必须同时比较来源文件。
fn findDefForTopItem(ps: *const PackageState, file: common.FileId, item_id: common.ItemId) ?DefId {
    const file_defs = ps.file_defs.get(file) orelse return null;
    for (file_defs) |def_id| {
        const entry = ps.getDef(def_id.idx) orelse continue;
        if (entry.origin) |orig| {
            if (orig == .top_item and common.FileId.eql(orig.top_item.file, file) and orig.top_item.item == item_id) return def_id;
        }
    }
    return null;
}

/// 按 `(file, item_id, member_idx)` 查找容器成员对应的 `DefId`。
fn findDefForMember(ps: *const PackageState, file: common.FileId, item_id: common.ItemId, member_idx: u32) ?DefId {
    const file_defs = ps.file_defs.get(file) orelse return null;
    for (file_defs) |def_id| {
        const entry = ps.getDef(def_id.idx) orelse continue;
        if (entry.origin) |orig| {
            if (orig == .member and common.FileId.eql(orig.member.file, file) and orig.member.item == item_id and orig.member.member_idx == member_idx) return def_id;
        }
    }
    return null;
}

/// 收集顶层或成员绑定声明对应的全部变量 `DefId`（支持解构模式绑定多个变量）。
/// 返回切片由调用者传入的 `alloc` 分配，使用结束后由调用者负责释放。
fn collectBindingDefs(
    ps: *const PackageState,
    alloc: std.mem.Allocator,
    file: common.FileId,
    item_id: common.ItemId,
    member_idx: ?u32,
) std.mem.Allocator.Error![]const DefId {
    var list: std.ArrayListUnmanaged(DefId) = .empty;
    const file_defs = ps.file_defs.get(file) orelse return list.items;
    for (file_defs) |def_id| {
        const entry = ps.getDef(def_id.idx) orelse continue;
        if (entry.origin) |orig| {
            if (orig == .binding_var and orig.binding_var.item == item_id and orig.binding_var.member_idx == member_idx) {
                try list.append(alloc, def_id);
            }
        }
    }
    return list.items;
}

/// 执行单个顶层声明项的双向类型检查与晚绑定。
/// 返回指针借用自 `FileQueryState.sema_arena`，在下次文件编辑或包失效前有效，调用者不得释放。
pub fn typeCheckItem(db: *Database, global_item: GlobalItemId) PlatformError!*const ItemTypeckData {
    const fstate = db.file_states.get(global_item.file) orelse return error.InvalidFileId;
    const lowered = try db.lower(global_item.file);
    const idx = global_item.item.index();
    if (idx >= lowered.lowered_items.len) return error.InvalidItemId;

    const item = lowered.lowered_items[idx].item;
    const a = fstate.sema_arena.allocator();
    if (!try when_mod.isItemActive(.{ .db = db, .file = global_item.file, .arena = a }, item)) {
        // 非活跃平台分支不进入名字解析与类型检查，返回空产物保持查询接口形状稳定。
        const out = try a.create(ItemTypeckData);
        out.* = .{
            .global_item = global_item,
            .file_version = lowered.hir_file.version,
            .verified_revision = db.revision,
            .node_types = &.{},
        };
        return out;
    }

    const resolve_data = try db.resolve(global_item.file);
    const pkg_state = try db.packageState(resolve_data.pkg_id);

    var checker = try ItemChecker.init(db, a, global_item, resolve_data, pkg_state, &lowered.lowered_items[idx]);
    defer checker.deinit();

    try checker.checkItemCustomAnnotations(item, .top_level);
    try checker.checkTopItem(package_mod.unwrapMacroItem(item));

    std.mem.sort(ResolvedIdentOccurrence, checker.late_occurrences.items, {}, ResolvedIdentOccurrence.lessThan);

    const out = try a.create(ItemTypeckData);
    out.* = .{
        .global_item = global_item,
        .file_version = lowered.hir_file.version,
        .verified_revision = db.revision,
        .node_types = checker.node_types,
        .late_bindings = checker.late_bindings,
        .instantiated_type_args = checker.instantiated_type_args,
        .late_occurrences = try checker.late_occurrences.toOwnedSlice(a),
        .outgoing_refs = try checker.outgoing_refs.toOwnedSlice(a),
        .inferred_deps = try checker.inferred_deps.toOwnedSlice(a),
        .diagnostics = try checker.diagnostics.toOwnedSlice(a),
    };
    return out;
}

/// 按需推导省略返回类型函数或方法的最终返回类型（供 `Database.returnTypeOf` 调用）。
pub fn inferFuncReturnType(db: *Database, def_id: DefId) PlatformError!TypeId {
    const entry = try db.getDef(def_id);
    const origin = entry.origin orelse return TypeInterner.unit_ty;
    const file = origin.fileId();
    const item_id = origin.itemId();
    const lowered = try db.lower(file);
    if (item_id.index() >= lowered.lowered_items.len) return TypeInterner.err_ty;

    const resolve_data = try db.resolve(file);
    const pkg_state = try db.packageState(def_id.pkg);

    var tmp_arena = std.heap.ArenaAllocator.init(db.gpa);
    defer tmp_arena.deinit();

    var checker = try ItemChecker.init(db, tmp_arena.allocator(), .{ .file = file, .item = item_id }, resolve_data, pkg_state, &lowered.lowered_items[item_id.index()]);
    defer checker.deinit();

    const top = package_mod.unwrapMacroItem(lowered.lowered_items[item_id.index()].item);
    const fn_item: ?*const common.FuncItem = switch (origin) {
        .top_item => if (top.* == .func) &top.func else null,
        .member => |m| blk: {
            const mem = package_mod.getContainerMember(top, m.member_idx) orelse break :blk null;
            break :blk if (mem.* == .func) &mem.func else null;
        },
        else => null,
    };
    const f = fn_item orelse return TypeInterner.unit_ty;
    const sig = db.callableHeaderSig(.{ .def = def_id }) catch null;
    try checker.bindFuncParamTypes(f.params, sig);
    const body = f.body orelse return TypeInterner.unit_ty;
    const infer_frame = if (entry.owner) |owner_def|
        CallableFrame.forMemberCallable(.method, def_id, owner_def, null, entry.flags.is_static, entry.flags.is_mut, entry.flags.is_const, entry.flags.is_unsafe)
    else
        CallableFrame.forTopCallable(.func, def_id, entry.flags.is_unsafe, entry.flags.is_const);
    checker.frame = &infer_frame;
    return checker.synthCallableBody(body);
}

/// 按需推导省略类型注解的顶层或成员 `let`/`var`/`const` 变量类型（供 `Database.varTypeOf` 调用）。
pub fn inferVarType(db: *Database, def_id: DefId) PlatformError!TypeId {
    const entry = try db.getDef(def_id);
    const origin = entry.origin orelse return TypeInterner.err_ty;
    if (origin != .binding_var) return TypeInterner.err_ty;
    const bv = origin.binding_var;
    const lowered = try db.lower(bv.file);
    if (bv.item.index() >= lowered.lowered_items.len) return TypeInterner.err_ty;

    const resolve_data = try db.resolve(bv.file);
    const pkg_state = try db.packageState(def_id.pkg);

    var tmp_arena = std.heap.ArenaAllocator.init(db.gpa);
    defer tmp_arena.deinit();

    var checker = try ItemChecker.init(db, tmp_arena.allocator(), .{ .file = bv.file, .item = bv.item }, resolve_data, pkg_state, &lowered.lowered_items[bv.item.index()]);
    defer checker.deinit();
    const var_frame = if (entry.owner) |owner_def|
        (if (entry.flags.is_static)
            CallableFrame.forStaticFieldInit(owner_def, null, entry.flags.is_const)
        else
            CallableFrame.forContainer(owner_def, null))
    else
        context_mod.root_frame;
    checker.frame = &var_frame;

    const top = package_mod.unwrapMacroItem(lowered.lowered_items[bv.item.index()].item);
    const b_item = if (bv.member_idx) |midx|
        package_mod.getContainerMember(top, midx) orelse return TypeInterner.err_ty
    else
        top;
    if (b_item.* != .binding) return TypeInterner.err_ty;
    const init_e = b_item.binding.init orelse return TypeInterner.err_ty;
    const init_ty = try db.types.replaceIdeal(try checker.synthExpr(init_e, .none));
    return extractPatternTypeAt(db, b_item.binding.pattern, init_ty, bv.pat_ordinal);
}

/// 从解构绑定模式中按第 `target` 个绑定位置提取对应的元素类型。
fn extractPatternTypeAt(
    db: *Database,
    pat: *const common.HirPattern,
    whole_ty: TypeId,
    target: u32,
) TypeId {
    var cursor: u32 = 0;
    return extractPatternTypeRec(db, pat, whole_ty, target, &cursor) orelse whole_ty;
}

/// 递归查找模式中第 `target` 个绑定对应的子类型。
fn extractPatternTypeRec(
    db: *Database,
    pat: *const common.HirPattern,
    cur_ty: TypeId,
    target: u32,
    cursor: *u32,
) ?TypeId {
    switch (pat.*) {
        .binding => {
            const c = cursor.*;
            cursor.* += 1;
            return if (c == target) cur_ty else null;
        },
        .typed => |tp| {
            if (tp.name != null) {
                const c = cursor.*;
                cursor.* += 1;
                return if (c == target) cur_ty else null;
            }
            return null;
        },
        .tuple => |tup| {
            const elems = if (db.types.get(cur_ty) == .tuple) db.types.getList(db.types.get(cur_ty).tuple) else &.{};
            for (tup.elements, 0..) |*el, i| {
                const sub_ty = if (i < elems.len) elems[i] else TypeInterner.err_ty;
                if (extractPatternTypeRec(db, el, sub_ty, target, cursor)) |found| return found;
            }
            return null;
        },
        else => return null,
    }
}

/// 返回名义类型声明头中的泛型形参列表；声明不是名义类型（例如 `extend` 块）时返回空切片。
fn typeParamsOf(db: *Database, def: DefId) []const ids.TypeParamRef {
    const nh = db.nominalHeaderOf(def) catch return &.{};
    return nh.type_params;
}

/// 测试辅助：返回指定严重级别且消息包含 `needle` 的诊断条数。
fn countErrDiagsContaining(diags: []const common.Diagnostic, needle: []const u8) usize {
    var count: usize = 0;
    for (diags) |d| {
        if (d.severity == .err and std.mem.indexOf(u8, d.message, needle) != null) count += 1;
    }
    return count;
}

/// 测试辅助：断言消息包含 `needle` 的错误诊断恰有 `expected` 条，不一致时打印全部诊断。
fn expectErrDiagsContaining(label: []const u8, diags: []const common.Diagnostic, needle: []const u8, expected: usize) !void {
    if (countErrDiagsContaining(diags, needle) == expected) return;
    dumpDiags(label, diags);
    return error.TestUnexpectedDiagCount;
}

/// 测试辅助：断言单文件诊断总条数为 `expected`，不一致时打印全部诊断。
fn expectTotalDiags(label: []const u8, diags: []const common.Diagnostic, expected: usize) !void {
    if (diags.len == expected) return;
    dumpDiags(label, diags);
    return error.TestUnexpectedDiagCount;
}

/// 测试辅助：打印单文件全部诊断，供断言失败时定位。
fn dumpDiags(label: []const u8, diags: []const common.Diagnostic) void {
    std.debug.print("\n{s} ({d} 条诊断)\n", .{ label, diags.len });
    for (diags) |d| std.debug.print("  - [{d}..{d}] {s}: {s}\n", .{ d.range.start, d.range.end, @tagName(d.severity), d.message });
}

test "@Intrinsic 函数只能被调用：作为值引用报错，直接调用通过" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const src =
        \\package std.math
        \\
        \\@Intrinsic
        \\public func intrin(): Int64
        \\
        \\public func asValue(): () -> Int64 {
        \\    intrin
        \\}
        \\
        \\public func called(): Int64 {
        \\    intrin()
        \\}
    ;
    const f = try db.addWorkspaceFile("/std/math/intrin_value.cj", src, .{});
    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    try expectErrDiagsContaining("@Intrinsic 值引用", diags, "unsafe 或 @Intrinsic 函数只能被调用，不能作为值引用", 1);
    try expectTotalDiags("@Intrinsic 值引用", diags, 1);
}

test "CPointer 的 += 与 -= 在普通上下文报错，unsafe 块内通过" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    // 普通上下文：`+=` 与 `-=` 各一条 unsafe 诊断。
    const plain_src =
        \\package demo.cp_plain
        \\
        \\func shift(p: CPointer<UInt8>): CPointer<UInt8> {
        \\    var q = p
        \\    q += 1
        \\    q
        \\}
        \\
        \\func dec(p: CPointer<UInt8>): CPointer<UInt8> {
        \\    var q = p
        \\    q -= 1
        \\    q
        \\}
    ;
    const plain_f = try db.addWorkspaceFile("/demo/cp_plain/plain.cj", plain_src, .{});
    const plain_diags = try db.allDiagnostics(gpa, plain_f);
    defer gpa.free(plain_diags);
    try expectErrDiagsContaining("CPointer 普通上下文复合赋值", plain_diags, "必须在 unsafe 上下文中调用", 2);
    try expectTotalDiags("CPointer 普通上下文复合赋值", plain_diags, 2);

    // unsafe 块内不报错；数值复合赋值不受影响。
    const unsafe_src =
        \\package demo.cp_unsafe
        \\
        \\func shift(p: CPointer<UInt8>): CPointer<UInt8> {
        \\    var q = p
        \\    unsafe {
        \\        q += 1
        \\    }
        \\    q
        \\}
        \\
        \\func numeric(): Int64 {
        \\    var n: Int64 = 1
        \\    n += 1
        \\    n *= 3
        \\    n
        \\}
    ;
    const unsafe_f = try db.addWorkspaceFile("/demo/cp_unsafe/unsafe.cj", unsafe_src, .{});
    const unsafe_diags = try db.allDiagnostics(gpa, unsafe_f);
    defer gpa.free(unsafe_diags);
    try expectTotalDiags("CPointer unsafe 块与数值复合赋值", unsafe_diags, 0);
}

test "|| 条件只在引入绑定变量时报错：构造器模式通过，绑定模式报错" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const src =
        \\func bothNone(a: ?Int64, b: ?Int64): Bool {
        \\    if ((let None <- a) || (let None <- b)) {
        \\        return false
        \\    }
        \\    return true
        \\}
        \\
        \\func someOrTrue(a: ?Int64): Bool {
        \\    if ((let Some(v) <- a) || true) {
        \\        return false
        \\    }
        \\    return true
        \\}
        \\
        \\func varOrTrue(a: ?Int64): Bool {
        \\    if ((let x <- a) || true) {
        \\        return false
        \\    }
        \\    return true
        \\}
    ;
    const f = try db.addWorkspaceFile("/condition/or_pattern.cj", src, .{});
    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    try expectErrDiagsContaining("|| 条件枚举构造器模式", diags, "由 '||' 连接的条件不能引入 let 模式变量", 2);
    try expectTotalDiags("|| 条件绑定变量", diags, 2);
}

test "RawArray repeat 字面量按元素类型窄化并拒绝越界值" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    // `repeat: 0` / `repeat: -1` 这类需要上下文的字面量按元素类型重新检查
    const ok_src =
        \\package std.core
        \\
        \\func u64Repeat(size: Int64): RawArray<UInt64> {
        \\    RawArray<UInt64>(size, repeat: 0)
        \\}
        \\
        \\func u8Repeat(size: Int64): RawArray<UInt8> {
        \\    RawArray<UInt8>(size, repeat: 0)
        \\}
        \\
        \\func i32Negative(size: Int64): RawArray<Int32> {
        \\    RawArray<Int32>(size, repeat: -1)
        \\}
        \\
        \\func u8Suffix(): RawArray<UInt8> {
        \\    RawArray<UInt8>(2, repeat: 0u8)
        \\}
        \\
        \\func initFnRepeat(): RawArray<UInt64> {
        \\    RawArray<UInt64>(2, { _ => 0 })
        \\}
    ;
    const f_ok = try db.addWorkspaceFile("/rawarray_repeat/ok.cj", ok_src, .{});
    const d_ok = try db.allDiagnostics(gpa, f_ok);
    defer gpa.free(d_ok);
    try expectTotalDiags("RawArray repeat 窄化", d_ok, 0);

    // 越界字面量只报 1 条范围错误，不叠加“表达式类型与期望类型不兼容”
    const overflow_src =
        \\package std.core
        \\
        \\func u8Overflow(size: Int64): RawArray<UInt8> {
        \\    RawArray<UInt8>(size, repeat: 300)
        \\}
    ;
    const f_overflow = try db.addWorkspaceFile("/rawarray_repeat/overflow.cj", overflow_src, .{});
    const d_overflow = try db.allDiagnostics(gpa, f_overflow);
    defer gpa.free(d_overflow);
    try expectErrDiagsContaining("RawArray repeat 越界", d_overflow, "整数字面量超出目标整数类型表示范围", 1);
    try expectTotalDiags("RawArray repeat 越界", d_overflow, 1);

    const negative_src =
        \\package std.core
        \\
        \\func u8Negative(size: Int64): RawArray<UInt8> {
        \\    RawArray<UInt8>(size, repeat: -1)
        \\}
    ;
    const f_negative = try db.addWorkspaceFile("/rawarray_repeat/negative.cj", negative_src, .{});
    const d_negative = try db.allDiagnostics(gpa, f_negative);
    defer gpa.free(d_negative);
    try expectErrDiagsContaining("RawArray repeat 负数", d_negative, "负整数字面量超出目标整数类型表示范围", 1);
    try expectTotalDiags("RawArray repeat 负数", d_negative, 1);

    // 命名 `repeat:` 是按值重复，不能把 Lambda 当初始化函数；初始化函数只能作为第二个位置实参
    const named_fn_src =
        \\package std.core
        \\
        \\func namedInit(size: Int64): RawArray<UInt64> {
        \\    RawArray<UInt64>(size, repeat: { _ => 0 })
        \\}
    ;
    const f_named = try db.addWorkspaceFile("/rawarray_repeat/named_fn.cj", named_fn_src, .{});
    const d_named = try db.allDiagnostics(gpa, f_named);
    defer gpa.free(d_named);
    try expectErrDiagsContaining("RawArray 命名 repeat 不接受初始化函数", d_named, "命名参数 repeat 不接受初始化函数", 1);
    try expectTotalDiags("RawArray 命名 repeat 不接受初始化函数", d_named, 1);
}

test "CPointer 构造器接受 inout 实参与不同元素类型的 CPointer" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    // `CPointer<Float32>(inout _src)`：inout 实参按地址传递，官方只要求实参为 CPointer
    const ok_src =
        \\package demo.cp_inout
        \\
        \\func i32ToF32(num: Int32): Float32 {
        \\    var _src: Int32 = num
        \\    unsafe { CPointer<Float32>(inout _src).read() }
        \\}
        \\
        \\func crossElem(p: CPointer<UInt8>): CPointer<Int64> {
        \\    CPointer<Int64>(p)
        \\}
    ;
    const f_ok = try db.addWorkspaceFile("/cp_inout/ok.cj", ok_src, .{});
    const d_ok = try db.allDiagnostics(gpa, f_ok);
    defer gpa.free(d_ok);
    try expectTotalDiags("CPointer inout 实参", d_ok, 0);

    // 非 inout 的 Int32 值实参仍要求 CPointer 或 CFunc
    const bad_src =
        \\package demo.cp_value
        \\
        \\func fromValue(src: Int32): CPointer<Int32> {
        \\    CPointer<Int32>(src)
        \\}
    ;
    const f_bad = try db.addWorkspaceFile("/cp_inout/bad.cj", bad_src, .{});
    const d_bad = try db.allDiagnostics(gpa, f_bad);
    defer gpa.free(d_bad);
    try expectErrDiagsContaining("CPointer 值实参", d_bad, "CPointer 构造器实参必须是 CPointer 或 CFunc", 1);
    try expectTotalDiags("CPointer 值实参", d_bad, 1);

    // `inout` 操作数必须为 var：let 绑定应报错
    const let_src =
        \\package demo.cp_inout_let
        \\
        \\func fromLet(): CPointer<Int32> {
        \\    let v: Int32 = 1
        \\    CPointer<Int32>(inout v)
        \\}
    ;
    const f_let = try db.addWorkspaceFile("/cp_inout/let.cj", let_src, .{});
    const d_let = try db.allDiagnostics(gpa, f_let);
    defer gpa.free(d_let);
    try expectErrDiagsContaining("inout let 操作数", d_let, "'inout' 只能修饰用 'var' 定义的变量", 1);
    try expectTotalDiags("inout let 操作数", d_let, 1);

    // `inout` 操作数类型必须满足 CType 约束
    const ctype_src =
        \\package demo.cp_inout_ctype
        \\
        \\func fromString(): CPointer<Int64> {
        \\    var s: String = ""
        \\    CPointer<Int64>(inout s)
        \\}
    ;
    const f_ctype = try db.addWorkspaceFile("/cp_inout/ctype.cj", ctype_src, .{});
    const d_ctype = try db.allDiagnostics(gpa, f_ctype);
    defer gpa.free(d_ctype);
    try expectErrDiagsContaining("inout 非 CType 操作数", d_ctype, "'inout' 操作数的类型必须满足 CType 约束", 1);
    try expectTotalDiags("inout 非 CType 操作数", d_ctype, 1);
}

test "CPointer<@C struct> 前向引用按 DefFlags.is_c 回退解析" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    // `foreign` 块先于 `@C struct` 登记：解析 `CPointer<PInfo>` 时该 struct 的声明头尚未构建
    const src =
        \\package demo.cffi_fwd
        \\
        \\foreign {
        \\    func probeFree(info_cp: CPointer<PInfo>): Unit
        \\
        \\    func probeStr(): CPointer<PStr>
        \\}
        \\
        \\@C
        \\struct PInfo {
        \\    var kind: Int32 = 0
        \\}
        \\
        \\@C
        \\struct PStr {
        \\    var buffer: CPointer<UInt8> = CPointer<UInt8>()
        \\}
        \\
        \\func useProbe(p: CPointer<PInfo>): Unit {
        \\    unsafe { probeFree(p) }
        \\}
    ;
    const f = try db.addWorkspaceFile("/cffi_fwd/ok.cj", src, .{});
    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    try expectTotalDiags("@C struct 前向引用", diags, 0);

    // 回退只认 `@C struct`：普通 class 仍不满足 CType 约束
    const bad_src =
        \\package demo.cffi_bad
        \\
        \\foreign {
        \\    func probeBad(c: CPointer<Plain>): Unit
        \\}
        \\
        \\class Plain {
        \\    var kind: Int32 = 0
        \\}
    ;
    const f_bad = try db.addWorkspaceFile("/cffi_fwd/bad.cj", bad_src, .{});
    const d_bad = try db.allDiagnostics(gpa, f_bad);
    defer gpa.free(d_bad);
    try expectErrDiagsContaining("@C struct 前向引用拒绝普通 class", d_bad, "CPointer 的元素类型必须满足 CType", 1);

    // 错误类型实参不再叠加“必须是 CPointer 或 CFunc”
    const err_src =
        \\package demo.cp_err
        \\
        \\func f(): CPointer<Int64> {
        \\    CPointer<Int64>(missingVar)
        \\}
    ;
    const f_err = try db.addWorkspaceFile("/cffi_fwd/err.cj", err_src, .{});
    const d_err = try db.allDiagnostics(gpa, f_err);
    defer gpa.free(d_err);
    try expectTotalDiags("CPointer 错误类型实参", d_err, 1);
}

test "CFunc 类型别名调用等价于 CFunc 构造器" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const ok_src =
        \\package demo.cfunc_alias_ok
        \\
        \\type F = CFunc<(Int64) -> Int64>
        \\
        \\func make(p: CPointer<UInt8>): F {
        \\    F(p)
        \\}
    ;
    const f_ok = try db.addWorkspaceFile("/cfunc_alias/ok.cj", ok_src, .{});
    const d_ok = try db.allDiagnostics(gpa, f_ok);
    defer gpa.free(d_ok);
    try expectTotalDiags("CFunc 别名调用", d_ok, 0);

    const plain_src =
        \\package demo.cfunc_alias_plain
        \\
        \\type G = (Int64) -> Int64
        \\
        \\func make(): G {
        \\    G(1)
        \\}
    ;
    const f_plain = try db.addWorkspaceFile("/cfunc_alias/plain.cj", plain_src, .{});
    const d_plain = try db.allDiagnostics(gpa, f_plain);
    defer gpa.free(d_plain);
    try expectErrDiagsContaining("普通函数类型别名调用", d_plain, "目标类型别名不支持直接调用", 1);
    try expectTotalDiags("普通函数类型别名调用", d_plain, 1);

    const bad_arg_src =
        \\package demo.cfunc_alias_bad_arg
        \\
        \\type F = CFunc<(Int64) -> Int64>
        \\
        \\func make(): F {
        \\    F(1)
        \\}
    ;
    const f_bad_arg = try db.addWorkspaceFile("/cfunc_alias/bad_arg.cj", bad_arg_src, .{});
    const d_bad_arg = try db.allDiagnostics(gpa, f_bad_arg);
    defer gpa.free(d_bad_arg);
    try expectErrDiagsContaining("CFunc 别名非 CPointer 实参", d_bad_arg, "CFunc 构造器实参必须是 CPointer", 1);
    try expectTotalDiags("CFunc 别名非 CPointer 实参", d_bad_arg, 1);

    const arity_src =
        \\package demo.cfunc_alias_arity
        \\
        \\type F = CFunc<(Int64) -> Int64>
        \\
        \\func make(): F {
        \\    F()
        \\}
    ;
    const f_arity = try db.addWorkspaceFile("/cfunc_alias/arity.cj", arity_src, .{});
    const d_arity = try db.allDiagnostics(gpa, f_arity);
    defer gpa.free(d_arity);
    try expectErrDiagsContaining("CFunc 别名实参个数", d_arity, "CFunc 构造器必须恰好提供 1 个 CPointer 实参", 1);
    try expectTotalDiags("CFunc 别名实参个数", d_arity, 1);
}

test "重载函数作为值：当前包优先于 glob 导入，同级多个匹配与无期望类型仍二义" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    _ = try db.addWorkspaceFile("/fnval/one.cj",
        \\package fnval.one
        \\
        \\public func pick(): Int64 {
        \\    1
        \\}
    , .{});
    _ = try db.addWorkspaceFile("/fnval/two.cj",
        \\package fnval.two
        \\
        \\public func pick(): Int64 {
        \\    2
        \\}
    , .{});

    // 当前包函数与 glob 导入同签名时取当前包（scope_level 更高）
    const own_src =
        \\package fnval.own
        \\
        \\import fnval.one.*
        \\
        \\func pick(): Int64 {
        \\    3
        \\}
        \\
        \\func asValue(): () -> Int64 {
        \\    pick
        \\}
    ;
    const f_own = try db.addWorkspaceFile("/fnval/own.cj", own_src, .{});
    const d_own = try db.allDiagnostics(gpa, f_own);
    defer gpa.free(d_own);
    try expectTotalDiags("当前包优先", d_own, 0);

    // 同级（均为 glob 导入）多个匹配仍二义
    const amb_src =
        \\package fnval.amb
        \\
        \\import fnval.one.*
        \\import fnval.two.*
        \\
        \\func asValue(): () -> Int64 {
        \\    pick
        \\}
    ;
    const f_amb = try db.addWorkspaceFile("/fnval/amb.cj", amb_src, .{});
    const d_amb = try db.allDiagnostics(gpa, f_amb);
    defer gpa.free(d_amb);
    try expectErrDiagsContaining("同级重载函数值二义", d_amb, "重载函数作为值使用时存在二义性", 1);
    try expectTotalDiags("同级重载函数值二义", d_amb, 1);

    // 无期望类型时不挑选候选，保持二义
    const none_src =
        \\package fnval.none
        \\
        \\import fnval.one.*
        \\import fnval.two.*
        \\
        \\func asValue(): Int64 {
        \\    let f = pick
        \\    f()
        \\}
    ;
    const f_none = try db.addWorkspaceFile("/fnval/none.cj", none_src, .{});
    const d_none = try db.allDiagnostics(gpa, f_none);
    defer gpa.free(d_none);
    try expectErrDiagsContaining("无期望类型重载函数值二义", d_none, "重载函数作为值使用时存在二义性", 1);
    try expectTotalDiags("无期望类型重载函数值二义", d_none, 1);
}
