// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 顶层声明项 flow 分析编排：构建 CFG、常量域、定义使用集合、副作用事实、可调用定义与局部引用。

const std = @import("std");
const common = @import("common");
const frontend = @import("frontend");
const analysis = @import("analysis");
const cfg_mod = @import("cfg.zig");
const const_domain_mod = @import("const_domain.zig");
const context_mod = @import("../context.zig");
const def_use_mod = @import("def_use.zig");
const ranges_mod = @import("../ranges.zig");
const side_effect_mod = @import("side_effect.zig");

const DefId = analysis.DefId;
const LocalSymId = analysis.LocalSymId;
const TextRange = common.TextRange;

/// 流分析中可独立判定未使用的可调用定义（含 lambda 与局部函数）。
pub const CallableDef = struct {
    /// 目标声明身份：包级声明、局部函数局部符号或 lambda 的 HIR 节点标识；
    /// lambda 分支不占用 `rd.locals` 下标空间，避免与真实局部符号下标冲突。
    def: union(enum) { def: DefId, local: LocalSymId, lambda: common.HirId },
    name: []const u8,
    range: TextRange,
    name_range: TextRange,
    is_lambda: bool,
    referenced: bool,
    is_exempt: bool,
};

/// 单个顶层声明项的 flow 分析产物集合；所有指针借用自调用方内存池。
pub const FlowArtifacts = struct {
    cfg: ?*const cfg_mod.Cfg = null,
    def_use: ?*const def_use_mod.DefUse = null,
    const_domain: ?*const const_domain_mod.ConstDomainState = null,
    side_effects: ?[]const side_effect_mod.SideEffectFact = null,
    callable_defs: []const CallableDef = &.{},
    local_references: []const analysis.queries.Location = &.{},
};

/// 判断声明是否带有不参与常量/未使用判定的标注（`@Intrinsic`、`@C`、`@CallingConv`、`@FastNative`、`foreign`）
/// 或修饰符（`open`、`abstract`、`override`、`redef`）。
fn annotationsExempt(annotations: []const common.Annotation, modifiers: []const common.Modifier, is_foreign: bool) bool {
    if (is_foreign) return true;
    for (annotations) |ann| {
        if (ann.builtin) |builtin| {
            switch (builtin) {
                .intrinsic, .c, .calling_conv, .fast_native => return true,
                else => {},
            }
        }
    }
    for (modifiers) |modifier| {
        if (modifier == .open or modifier == .abstract or modifier == .override or modifier == .redef) return true;
    }
    return false;
}

/// 判断局部函数是否被使用：存在非声明性质的局部引用即视为已引用。
fn localFunctionReferenced(
    id: LocalSymId,
    rd: *const analysis.FileResolveData,
    tc: *const analysis.ItemTypeckData,
) bool {
    for (rd.early_occurrences) |occ| {
        if (occ.target != .local) continue;
        if (!LocalSymId.eql(occ.target.local, id)) continue;
        if (occ.kind != .decl) return true;
    }
    for (tc.late_occurrences) |occ| {
        if (occ.target != .local) continue;
        if (!LocalSymId.eql(occ.target.local, id)) continue;
        if (occ.kind != .decl) return true;
    }
    return false;
}

/// 把函数声明收集为局部可调用定义候选。
fn appendLocalFunctionCallable(
    alloc: std.mem.Allocator,
    file: common.FileId,
    item: common.ItemId,
    func: *const common.FuncItem,
    rd: *const analysis.FileResolveData,
    tc: *const analysis.ItemTypeckData,
    list: *std.ArrayListUnmanaged(CallableDef),
) std.mem.Allocator.Error!void {
    if (func.body == null) return;
    var local_id: ?LocalSymId = null;
    for (rd.locals, 0..) |local, idx| {
        if (local.decl_key.item != item) continue;
        if (local.decl_key.hir != func.id) continue;
        local_id = .{ .global_item = .{ .file = file, .item = item }, .idx = @intCast(idx) };
        break;
    }
    const id = local_id orelse return;
    const name = switch (func.name) {
        .ident, .operator => |n| n.text,
    };
    const is_exempt = func.type_params.len > 0 or
        annotationsExempt(func.annotations, func.modifiers, false);
    try list.append(alloc, .{
        .def = .{ .local = id },
        .name = name,
        .range = func.range,
        .name_range = switch (func.name) {
            .ident, .operator => |n| n.range,
        },
        .is_lambda = false,
        .referenced = localFunctionReferenced(id, rd, tc),
        .is_exempt = is_exempt,
    });
}

/// 收集当前项内全部 lambda 与局部函数的可调用定义。
fn collectCallableDefs(
    alloc: std.mem.Allocator,
    db: *analysis.Database,
    file: common.FileId,
    item: common.ItemId,
    lowered_item: frontend.LoweredItem,
    rd: *const analysis.FileResolveData,
    tc: *const analysis.ItemTypeckData,
) analysis.PlatformError![]const CallableDef {
    const tokens = try context_mod.tokensOf(db, file);
    var list: std.ArrayListUnmanaged(CallableDef) = .empty;
    errdefer list.deinit(alloc);
    var inactive: std.ArrayListUnmanaged(TextRange) = .empty;
    defer inactive.deinit(alloc);
    const when_ctx: analysis.platform.Context = .{
        .db = db,
        .file = file,
        .arena = alloc,
    };
    try analysis.platform.collectInactiveRanges(when_ctx, alloc, lowered_item, &inactive);
    var statement_exprs: std.AutoHashMapUnmanaged(usize, void) = .empty;
    defer statement_exprs.deinit(alloc);
    for (lowered_item.nodes) |node| switch (node) {
        .stmt => |stmt_ptr| if (stmt_ptr.* == .expr) {
            if (rangeInInactive(node.range(), inactive.items)) continue;
            try statement_exprs.put(alloc, @intFromPtr(stmt_ptr.expr.value), {});
        },
        else => {},
    };

    for (lowered_item.nodes) |node| {
        if (rangeInInactive(node.range(), inactive.items)) continue;
        switch (node) {
            .expr => |expr_ptr| if (expr_ptr.* == .lambda) {
                const lambda = &expr_ptr.lambda;
                const prefix = ranges_mod.lambdaPrefixRange(tokens, lambda);
                try list.append(alloc, .{
                    .def = .{ .lambda = lambda.id },
                    .name = "$lambda",
                    .range = prefix,
                    .name_range = prefix,
                    .is_lambda = true,
                    .referenced = !statement_exprs.contains(@intFromPtr(expr_ptr)),
                    .is_exempt = annotationsExempt(lambda.annotations, &.{}, false),
                });
            },
            .item => |item_ptr| if (item_ptr.* == .func) {
                try appendLocalFunctionCallable(alloc, file, item, &item_ptr.func, rd, tc, &list);
            },
            .stmt => |stmt_ptr| if (stmt_ptr.* == .item) switch (stmt_ptr.item) {
                .func => |*func| try appendLocalFunctionCallable(alloc, file, item, func, rd, tc, &list),
                else => {},
            },
            else => {},
        }
    }

    std.mem.sort(CallableDef, list.items, {}, callableDefLessThan);
    return list.toOwnedSlice(alloc);
}

/// 判断区间是否完整落在非活跃 `@When` 区间内。
fn rangeInInactive(range: TextRange, ranges: []const TextRange) bool {
    for (ranges) |outer| {
        if (outer.start <= range.start and range.end <= outer.end) return true;
    }
    return false;
}

/// 可调用定义按声明起点与名称区间排序。
fn callableDefLessThan(_: void, a: CallableDef, b: CallableDef) bool {
    if (a.range.start != b.range.start) return a.range.start < b.range.start;
    if (a.range.end != b.range.end) return a.range.end < b.range.end;
    return a.is_lambda and !b.is_lambda;
}

/// 收集项内局部符号引用位置并按位置排序去重。
fn collectLocalReferences(
    alloc: std.mem.Allocator,
    file: common.FileId,
    item: common.ItemId,
    rd: *const analysis.FileResolveData,
    tc: *const analysis.ItemTypeckData,
) std.mem.Allocator.Error![]const analysis.queries.Location {
    var list: std.ArrayListUnmanaged(analysis.queries.Location) = .empty;
    errdefer list.deinit(alloc);
    for (rd.early_occurrences) |occ| {
        if (occ.target != .local) continue;
        if (!common.FileId.eql(occ.target.local.global_item.file, file)) continue;
        if (occ.target.local.global_item.item != item) continue;
        try list.append(alloc, .{ .file = file, .range = occ.range });
    }
    for (tc.late_occurrences) |occ| {
        if (occ.target != .local) continue;
        if (!common.FileId.eql(occ.target.local.global_item.file, file)) continue;
        if (occ.target.local.global_item.item != item) continue;
        try list.append(alloc, .{ .file = file, .range = occ.range });
    }
    std.mem.sort(analysis.queries.Location, list.items, {}, analysis.queries.Location.lessThan);
    var write: usize = 0;
    for (list.items) |loc| {
        if (write > 0) {
            const prev = list.items[write - 1];
            if (prev.range.start == loc.range.start and prev.range.end == loc.range.end and
                common.FileId.eql(prev.file, loc.file)) continue;
        }
        list.items[write] = loc;
        write += 1;
    }
    list.shrinkRetainingCapacity(write);
    return list.toOwnedSlice(alloc);
}

/// 构建单个顶层声明项的完整 flow 产物。
///
/// 指针内存约定：返回产物与全部切片分配于 `alloc`，调用者随所属内存池统一释放。
pub fn build(
    alloc: std.mem.Allocator,
    db: *analysis.Database,
    file: common.FileId,
    item: common.ItemId,
    lowered_item: frontend.LoweredItem,
    rd: *const analysis.FileResolveData,
    tc: *const analysis.ItemTypeckData,
    evaluator: const_domain_mod.ExprEvaluator,
) analysis.PlatformError!FlowArtifacts {
    // 源码读取失败必须向上返回，不能以空串继续依赖源码区间的副作用与运算符定位分析。
    const source_text = try db.fileContent(file);
    const cfg = try cfg_mod.build(alloc, db, file, item, lowered_item, tc);
    const domain = try const_domain_mod.analyze(alloc, db, file, item, cfg, rd, tc, evaluator);
    const side_effects = try side_effect_mod.analyze(alloc, db, file, item, lowered_item, rd, tc, cfg, source_text);
    const def_use = try def_use_mod.build(alloc, db, file, item, lowered_item, rd, tc, cfg, domain, side_effects);
    const callable_defs = try collectCallableDefs(alloc, db, file, item, lowered_item, rd, tc);
    const local_references = try collectLocalReferences(alloc, file, item, rd, tc);
    return .{
        .cfg = cfg,
        .def_use = def_use,
        .const_domain = domain,
        .side_effects = side_effects,
        .callable_defs = callable_defs,
        .local_references = local_references,
    };
}

/// 测试用空求值回调，不返回任何精确常量。
const NullEvalBridge = struct {
    /// 不提供表达式常量求值。
    fn eval(
        _: *anyopaque,
        _: *const common.HirExpr,
        _: ?analysis.PrimKind,
        _: *const const_domain_mod.ConstEnv,
    ) std.mem.Allocator.Error!?analysis.const_value.ConstValue {
        return null;
    }
};

/// 在失败分配器下收集可调用定义与局部引用并释放结果，用于校验分配失败路径不泄漏。
fn collectAllocFailure(alloc: std.mem.Allocator) !void {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func f(): Int64 {
        \\    let x = 1
        \\    let lam = { y: Int64 => y + x }
        \\    lam(2)
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/collect_alloc.cj", src, .{});
    const item = common.ItemId.fromIndex(0);
    const lowered = try db.lower(file);
    const rd = try db.resolve(file);
    const tc = try db.typeCheckItem(.{ .file = file, .item = item });
    const callables = try collectCallableDefs(alloc, &db, file, item, lowered.lowered_items[0], rd, tc);
    defer if (callables.len > 0) alloc.free(callables);
    const refs = try collectLocalReferences(alloc, file, item, rd, tc);
    defer if (refs.len > 0) alloc.free(refs);
}

test "collectCallableDefs 与 collectLocalReferences 在任意分配失败点不泄漏" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, collectAllocFailure, .{});
}

test "collectCallableDefs lambda 使用 lambda HIR 标识而非局部符号下标" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func f(): Int64 {
        \\    let y = 1
        \\    let lam = { x: Int64 => x + y }
        \\    lam(2)
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/lambda_identity.cj", src, .{});
    const item = common.ItemId.fromIndex(0);
    const lowered = try db.lower(file);
    const rd = try db.resolve(file);
    const tc = try db.typeCheckItem(.{ .file = file, .item = item });
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const callables = try collectCallableDefs(arena.allocator(), &db, file, item, lowered.lowered_items[0], rd, tc);
    var saw_lambda = false;
    for (callables) |callable| {
        if (!callable.is_lambda) continue;
        saw_lambda = true;
        switch (callable.def) {
            .lambda => {},
            .local, .def => return error.TestUnexpectedResult,
        }
    }
    try std.testing.expect(saw_lambda);
}

test "flow.build 在源码不可读取时返回错误而不是以空串继续" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src = "func f(): Int64 { 1 }\n";
    const file = try db.addWorkspaceFile("/flow/source_error.cj", src, .{});
    const item = common.ItemId.fromIndex(0);
    const lowered = try db.lower(file);
    const rd = try db.resolve(file);
    const tc = try db.typeCheckItem(.{ .file = file, .item = item });
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var dummy: u8 = 0;
    const evaluator = const_domain_mod.ExprEvaluator{ .ctx = &dummy, .evalExpr = NullEvalBridge.eval };
    const missing = common.FileId{ .index = 999, .generation = 0 };
    const result = build(arena.allocator(), &db, missing, item, lowered.lowered_items[0], rd, tc, evaluator);
    if (result) |_| return error.TestUnexpectedResult else |_| {}
}
