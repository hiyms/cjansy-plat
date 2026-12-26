// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 可变变量冗余规则：检测作用域完全可知、未被二次赋值且未通过值类型可变操作修改的 `var`
//! 绑定，并提示可改为 `let`。

const std = @import("std");
const common = @import("common");
const frontend = @import("frontend");
const analysis = @import("analysis");
const api = @import("../api.zig");
const config_mod = @import("../config.zig");
const context_mod = @import("../context.zig");
const directive_mod = @import("../directive.zig");
const flow_mod = @import("../flow.zig");
const registry_mod = @import("../registry.zig");
const session_mod = @import("../session.zig");
const sink_mod = @import("../sink.zig");
const support = @import("support.zig");

const Config = config_mod.Config;
const DefId = analysis.DefId;
const DirectiveStore = directive_mod.DirectiveStore;
const FlowView = context_mod.FlowView;
const LintContext = context_mod.LintContext;
const LintError = api.LintError;
const LocalSymId = analysis.LocalSymId;
const RuleContext = api.RuleContext;
const RuleRegistry = registry_mod.RuleRegistry;
const Sink = sink_mod.Sink;
const TextRange = common.TextRange;

/// 可变变量冗余规则的规则标识。
pub const rule_id = api.RuleId.suspicious_redundant_var.text();

/// 共享平台错误映射入口；实现位于 `support.zig`。
const mapPlatformError = support.mapPlatformError;

/// 待检查的变量符号目标。
const Target = union(enum) {
    local: LocalSymId,
    def: DefId,
};

/// 判断符号引用是否指向目标变量。
fn symbolMatchesTarget(sym: analysis.SymbolRef, target: Target) bool {
    return switch (sym) {
        .local => |id| switch (target) {
            .local => |expected| LocalSymId.eql(id, expected),
            .def => false,
        },
        .def => |id| switch (target) {
            .def => |expected| DefId.eql(id, expected),
            .local => false,
        },
        else => false,
    };
}

/// 判断区间是否等于给定区间。
inline fn rangeEqual(a: TextRange, b: TextRange) bool {
    return a.start == b.start and a.end == b.end;
}

/// 在外层区间内查找与给定区间相等的标识符定位记录。
fn occurrenceAtRange(rd: *const analysis.FileResolveData, tc: *const analysis.ItemTypeckData, range: TextRange, target: Target) bool {
    for (rd.early_occurrences) |occ| {
        if (!rangeEqual(occ.range, range)) continue;
        if (symbolMatchesTarget(occ.target, target)) return true;
    }
    for (tc.late_occurrences) |occ| {
        if (!rangeEqual(occ.range, range)) continue;
        if (symbolMatchesTarget(occ.target, target)) return true;
    }
    return false;
}

/// 返回给定字节区间上的首个段级绑定目标；未登记返回 `null`。
fn occurrenceSymbolAtRange(rd: *const analysis.FileResolveData, tc: *const analysis.ItemTypeckData, range: TextRange) ?analysis.SymbolRef {
    for (rd.early_occurrences) |occ| {
        if (rangeEqual(occ.range, range)) return occ.target;
    }
    for (tc.late_occurrences) |occ| {
        if (rangeEqual(occ.range, range)) return occ.target;
    }
    return null;
}

/// 判断表达式的接收者链是否引用目标变量。
fn exprReferencesTarget(
    expr: *const common.HirExpr,
    item: common.ItemId,
    rd: *const analysis.FileResolveData,
    tc: *const analysis.ItemTypeckData,
    target: Target,
) bool {
    return switch (expr.*) {
        .path => |p| blk: {
            if (p.segments.len == 0) break :blk false;
            const key: common.HirKey = .{ .item = item, .hir = p.id };
            if (rd.early_bindings.get(key)) |sym| {
                if (symbolMatchesTarget(sym, target)) break :blk true;
            }
            if (tc.late_bindings.get(p.id)) |sym| {
                if (symbolMatchesTarget(sym, target)) break :blk true;
            }
            for (p.segments) |seg| {
                if (occurrenceAtRange(rd, tc, seg.name.range, target)) break :blk true;
            }
            break :blk false;
        },
        .field => |f| blk: {
            if (tc.late_bindings.get(f.id)) |sym| {
                if (symbolMatchesTarget(sym, target)) break :blk true;
            }
            if (occurrenceAtRange(rd, tc, f.name.range, target)) break :blk true;
            break :blk exprReferencesTarget(f.base, item, rd, tc, target);
        },
        .index => |ix| exprReferencesTarget(ix.base, item, rd, tc, target),
        .optional => |op| exprReferencesTarget(op.operand, item, rd, tc, target),
        else => false,
    };
}

/// 判断解析出的符号是否指向非静态 `mut` 方法。
fn isMutMethodSymbol(lint_ctx: *const LintContext, sym: ?analysis.SymbolRef) LintError!bool {
    const resolved = sym orelse return false;
    if (resolved != .def) return false;
    const entry = lint_ctx.getDef(resolved.def) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    return entry.kind == .method and entry.flags.is_mut and !entry.flags.is_static;
}

/// 判断调用表达式是否通过 `mut` 方法或 `inout` 实参修改目标变量。
fn callMutatesTarget(
    lint_ctx: *const LintContext,
    item: common.ItemId,
    rd: *const analysis.FileResolveData,
    tc: *const analysis.ItemTypeckData,
    call: *const common.CallExpr,
    target: Target,
    check_struct_mut: bool,
) LintError!bool {
    for (call.args) |arg| {
        if (!arg.is_inout) continue;
        if (exprReferencesTarget(arg.value, item, rd, tc, target)) return true;
    }
    if (!check_struct_mut) return false;

    switch (call.callee.*) {
        .field => |f| {
            var is_mut_method = try isMutMethodSymbol(lint_ctx, tc.late_bindings.get(f.id));
            if (!is_mut_method) {
                is_mut_method = try isMutMethodSymbol(lint_ctx, occurrenceSymbolAtRange(rd, tc, f.name.range));
            }
            if (!is_mut_method) return false;
            return exprReferencesTarget(f.base, item, rd, tc, target);
        },
        .path => |p| {
            if (p.segments.len < 2) return false;
            const key: common.HirKey = .{ .item = item, .hir = p.id };
            var is_mut_method = try isMutMethodSymbol(lint_ctx, tc.late_bindings.get(p.id));
            if (!is_mut_method) {
                is_mut_method = try isMutMethodSymbol(lint_ctx, occurrenceSymbolAtRange(rd, tc, p.segments[p.segments.len - 1].name.range));
            }
            if (!is_mut_method) {
                is_mut_method = try isMutMethodSymbol(lint_ctx, rd.early_bindings.get(key));
            }
            if (!is_mut_method) return false;
            for (p.segments[0 .. p.segments.len - 1]) |seg| {
                if (occurrenceAtRange(rd, tc, seg.name.range, target)) return true;
            }
            if (p.segments.len == 2) {
                const root_key: common.HirKey = .{ .item = item, .hir = p.id };
                if (rd.early_bindings.get(root_key)) |root_sym| {
                    if (symbolMatchesTarget(root_sym, target)) return true;
                }
            }
            return false;
        },
        else => return false,
    }
}

/// 判断单个顶层项内是否存在修改目标变量可变状态的操作。
fn itemMutatesTarget(
    lint_ctx: *const LintContext,
    file: common.FileId,
    item: common.ItemId,
    li: frontend.LoweredItem,
    target: Target,
    check_struct_mut: bool,
) LintError!bool {
    const rd = lint_ctx.resolve(file) catch |err| return mapPlatformError(err);
    const tc = lint_ctx.typeCheckItem(file, item) catch |err| return mapPlatformError(err);
    for (li.exprs) |expr| {
        switch (expr.*) {
            .call => |*c| {
                if (try callMutatesTarget(lint_ctx, item, rd, tc, c, target, check_struct_mut)) return true;
            },
            .assign => |*asg| {
                if (!check_struct_mut) continue;
                switch (asg.lhs.*) {
                    .path, .field, .index, .optional => {
                        if (exprReferencesTarget(asg.lhs, item, rd, tc, target)) return true;
                    },
                    else => {},
                }
            },
            .inc_dec => |*id| {
                if (!check_struct_mut) continue;
                switch (id.operand.*) {
                    .path, .field, .index, .optional => {
                        if (exprReferencesTarget(id.operand, item, rd, tc, target)) return true;
                    },
                    else => {},
                }
            },
            else => {},
        }
    }
    return false;
}

/// 在给定文件与顶层项中查找包含指定字节位置的顶层项。
fn findItemAtRange(lowered: *const frontend.LoweredFile, range: TextRange) ?common.ItemId {
    for (lowered.lowered_items, 0..) |li, idx| {
        const item_range = li.item.range();
        if (range.start >= item_range.start and range.end <= item_range.end) {
            return common.ItemId.fromIndex(@intCast(idx));
        }
    }
    return null;
}

/// 对包级变量引用所在项逐一检查是否存在修改操作。
fn referencesMutateTarget(
    lint_ctx: *const LintContext,
    refs: []const analysis.ReferenceUse,
    target: Target,
    check_struct_mut: bool,
) LintError!bool {
    for (refs) |ref| {
        if (!check_struct_mut and ref.kind != .read and ref.kind != .call) continue;
        const lowered = lint_ctx.lower(ref.file) catch |err| return mapPlatformError(err);
        const item = findItemAtRange(lowered, ref.range) orelse continue;
        if (item.index() >= lowered.lowered_items.len) continue;
        const li = lowered.lowered_items[item.index()];
        if (try itemMutatesTarget(lint_ctx, ref.file, item, li, target, check_struct_mut)) return true;
    }
    return false;
}

/// 判断类型是否不确定，无法据此判定 struct 可变行为。
fn isUnknownType(lint_ctx: *const LintContext, ty: analysis.TypeId) bool {
    return switch (lint_ctx.db.types.get(ty)) {
        .err, .quest, .type_param, .class_this => true,
        else => false,
    };
}

/// 判断类型是否属于需要额外扫描值类型可变操作的类型（struct 或 VArray）。
fn needsValueMutationScan(lint_ctx: *const LintContext, ty: analysis.TypeId) bool {
    const data = lint_ctx.db.types.get(ty);
    if (data == .varray) return true;
    if (data != .nominal) return false;
    if (lint_ctx.db.types.known.array_struct) |array_def| {
        if (DefId.eql(data.nominal.def, array_def)) return false;
    }
    if (lint_ctx.db.types.known.string_struct) |string_def| {
        if (DefId.eql(data.nominal.def, string_def)) return false;
    }
    const entry = lint_ctx.getDef(data.nominal.def) catch return false;
    return entry.kind == .struct_;
}

/// 判断声明是否处于作用域完全可知的可见性范围。
fn visibilityFullyKnown(entry: *const analysis.DefEntry) bool {
    return entry.effective_vis == .private or entry.effective_vis == .internal;
}

/// 判断引用集合中是否存在不允许改为 `let` 的赋值写。
fn hasDisqualifyingWrites(refs: []const analysis.ReferenceUse, init_present: bool) bool {
    var plain_writes: usize = 0;
    for (refs) |ref| {
        switch (ref.kind) {
            .read_write => return true,
            .write => plain_writes += 1,
            else => {},
        }
    }
    const allowed_plain = if (init_present) @as(usize, 0) else @as(usize, 1);
    return plain_writes > allowed_plain;
}

/// 推导局部变量的有效类型；显式注解与类型检查节点类型均不可用时返回 `null`。
fn localType(
    lint_ctx: *const LintContext,
    file: common.FileId,
    item: common.ItemId,
    binding: *const common.Binding,
    facts: *const flow_mod.LocalFacts,
) ?analysis.TypeId {
    if (facts.symbol.annotated_ty) |ty| return ty;
    const tc = lint_ctx.typeCheckItem(facts.id.global_item.file, facts.id.global_item.item) catch return null;
    if (tc.typeOf(facts.symbol.decl_key.hir)) |ty| {
        if (!isUnknownType(lint_ctx, ty)) return ty;
    }
    if (binding.ty) |ann| {
        const rd = lint_ctx.resolve(file) catch return null;
        if (rd.resolved_types.get(.{ .item = item, .hir = ann.id() })) |ty| return ty;
    }
    if (binding.init) |init| {
        if (tc.typeOf(init.id())) |ty| {
            if (!isUnknownType(lint_ctx, ty)) return ty;
        }
    }
    return null;
}

/// 读取变量的可见类型；包级变量通过 `varTypeOf` 获取，失败返回 `null`。
fn defType(lint_ctx: *const LintContext, def_id: DefId) ?analysis.TypeId {
    const ty = lint_ctx.db.varTypeOf(def_id) catch return null;
    if (isUnknownType(lint_ctx, ty)) return null;
    return ty;
}

/// 在声明区间内查找 `var` 关键字区间；未找到返回 `null`。
fn findVarKeywordRange(lint_ctx: *const LintContext, file: common.FileId, decl_range: TextRange) ?TextRange {
    const tokens = lint_ctx.tokens(file) catch return null;
    for (tokens) |tok| {
        if (tok.tag != .kw_var) continue;
        if (tok.span.start < decl_range.start or tok.span.end > decl_range.end) continue;
        return .{ .start = tok.span.start, .end = tok.span.end };
    }
    return null;
}

/// 发射一条可变变量冗余诊断，诊断区间定位到 `var` 关键字。
fn emitRedundantVar(
    ctx: *RuleContext,
    var_range: TextRange,
    name: []const u8,
) LintError!void {
    const message = std.fmt.allocPrint(
        ctx.alloc,
        "variable '{s}' can be declared with 'let'",
        .{name},
    ) catch return error.OutOfMemory;
    defer ctx.alloc.free(message);
    try ctx.emit(.{
        .rule_id = rule_id,
        .file = ctx.file,
        .range = var_range,
        .message = message,
    });
}

/// 检查单条局部 `var` 绑定语句（含解构模式全部名字）是否可改为 `let`。
fn checkLocalBinding(
    ctx: *RuleContext,
    lint_ctx: *const LintContext,
    when_ctx: *const analysis.platform.Context,
    item: common.ItemId,
    li: frontend.LoweredItem,
    binding: *const common.Binding,
    def_use: *const flow_mod.DefUse,
) LintError!void {
    if (binding.kind != .var_) return;
    if (!(analysis.platform.isBindingActive(when_ctx.*, binding) catch |err| return mapPlatformError(err))) return;
    for (binding.modifiers) |modifier| {
        if (modifier == .late) return;
    }
    const init_present = binding.init != null;
    var matched: usize = 0;
    var first_name: []const u8 = "";
    var first_range: TextRange = .zero;
    const pattern_range = binding.pattern.range();
    for (def_use.locals) |*facts| {
        if (!facts.is_mut or facts.is_param or facts.kind == .local_func) continue;
        if (facts.name_range.start < pattern_range.start or facts.name_range.end > pattern_range.end) continue;
        matched += 1;
        if (matched == 1) {
            first_name = facts.name;
            first_range = facts.name_range;
        }
        const refs = lint_ctx.referencesWithKindTo(ctx.alloc, .{ .local = facts.id }, false) catch |err| return mapPlatformError(err);
        defer ctx.alloc.free(refs);
        if (hasDisqualifyingWrites(refs, init_present)) return;
        const ty = localType(lint_ctx, ctx.file, item, binding, facts) orelse return;
        const value_mutation_scan = needsValueMutationScan(lint_ctx, ty);
        const target: Target = .{ .local = facts.id };
        if (try itemMutatesTarget(lint_ctx, ctx.file, item, li, target, value_mutation_scan)) return;
    }
    if (matched == 0) return;
    const var_range = findVarKeywordRange(lint_ctx, ctx.file, binding.range) orelse return;
    const display = common.nameView(first_name, first_range, ctx.source_text, false).display;
    try emitRedundantVar(ctx, var_range, display);
}

/// 检查当前顶层项中归属于该项的包级 `var` 声明是否可改为 `let`。
fn checkItemDefs(
    ctx: *RuleContext,
    lint_ctx: *const LintContext,
    ps: *const analysis.PackageState,
    item: common.ItemId,
    rd: *const analysis.FileResolveData,
) LintError!void {
    const file_defs = ps.file_defs.get(ctx.file) orelse &.{};
    for (file_defs) |def_id| {
        const entry = lint_ctx.getDef(def_id) catch continue;
        if (entry.kind != .variable and entry.kind != .field) continue;
        if (!entry.flags.is_mut) continue;
        const origin = entry.origin orelse continue;
        if (!common.FileId.eql(origin.fileId(), ctx.file)) continue;
        if (origin.itemId() != item) continue;
        if (!visibilityFullyKnown(entry)) continue;

        const refs = lint_ctx.referencesWithKindTo(ctx.alloc, .{ .def = def_id }, false) catch |err| return mapPlatformError(err);
        defer ctx.alloc.free(refs);
        if (hasDisqualifyingWrites(refs, true)) continue;

        const info = rd.def_source_infos.get(def_id) orelse continue;
        const var_range = findVarKeywordRange(lint_ctx, ctx.file, info.decl_range) orelse continue;
        const ty = defType(lint_ctx, def_id) orelse continue;
        const value_mutation_scan = needsValueMutationScan(lint_ctx, ty);
        const target: Target = .{ .def = def_id };
        if (try referencesMutateTarget(lint_ctx, refs, target, value_mutation_scan)) continue;

        const name = lint_ctx.db.strings.get(entry.name);
        try emitRedundantVar(ctx, var_range, name);
    }
}

/// flow 阶段回调：检测局部与包级 `var` 声明是否可改为 `let`。
pub fn onFlowRedundantVar(
    ctx: *RuleContext,
    _: *anyopaque,
    view: *const FlowView,
) LintError!void {
    const lint_ctx = ctx.lint_ctx orelse return;
    const item = ctx.item orelse return;
    const lowered = lint_ctx.lower(ctx.file) catch |err| return mapPlatformError(err);
    if (item.index() >= lowered.lowered_items.len) return error.InvalidRuleState;
    const li = lowered.lowered_items[item.index()];
    const when_ctx: analysis.platform.Context = .{
        .db = lint_ctx.db,
        .file = ctx.file,
        .arena = ctx.alloc,
    };
    const active = analysis.platform.isItemActive(when_ctx, li.item) catch |err| return mapPlatformError(err);
    if (!active) return;

    const rd = lint_ctx.resolve(ctx.file) catch |err| return mapPlatformError(err);
    const ps = lint_ctx.packageState(rd.pkg_id) catch |err| return mapPlatformError(err);

    if (view.def_use) |def_use| {
        for (li.nodes) |node| switch (node) {
            .stmt => |stmt| {
                if (stmt.* != .binding) continue;
                try checkLocalBinding(ctx, lint_ctx, &when_ctx, item, li, &stmt.binding, def_use);
            },
            else => {},
        };
    }
    try checkItemDefs(ctx, lint_ctx, ps, item, rd);
}

/// 共享测试用诊断发射器状态；实现位于 `support.zig`。
const TestSink = support.TestSink;

/// 对文件全部顶层项运行 `onFlowRedundantVar` 的测试辅助。
fn runVarRule(db: *analysis.Database, file: common.FileId, source: []const u8, state: *TestSink) LintError!void {
    const lowered = db.lower(file) catch |err| return mapPlatformError(err);
    var sink = state.sink();
    var marker: u8 = 0;
    const lint_ctx: LintContext = .{
        .db = db,
        .alloc = state.arena.allocator(),
        .config = &state.config,
        .rules = &state.registry,
        .directives = &state.directives,
        .sink = &sink,
    };
    for (0..lowered.lowered_items.len) |idx| {
        const item = common.ItemId.fromIndex(@intCast(idx));
        const view_opt = lint_ctx.flowView(file, item) catch |err| return mapPlatformError(err);
        const view = view_opt orelse continue;
        var rc: RuleContext = .{
            .alloc = state.arena.allocator(),
            .lint_ctx = &lint_ctx,
            .sink = &sink,
            .config = &state.config,
            .rules = &state.registry,
            .rule_id = rule_id,
            .phase = .flow,
            .file = file,
            .version = 0,
            .item = item,
            .source_text = source,
            .state = @ptrCast(&marker),
        };
        try onFlowRedundantVar(&rc, &marker, view);
    }
}

test "opencj::suspicious_redundant_var 报告未二次赋值的局部 var" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func f(): Int64 {
        \\    var a = 1
        \\    var b = 2
        \\    b = 3
        \\    var c = 4
        \\    c += 1
        \\    return a + b + c
        \\}
    ;
    const file = try db.addWorkspaceFile("/var/redundant.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runVarRule(&db, file, src, &state);
    try std.testing.expectEqual(@as(usize, 1), state.out.items.len);
    try std.testing.expectEqualStrings(rule_id, state.out.items[0].id.?);
    try std.testing.expectEqualStrings("variable 'a' can be declared with 'let'", state.out.items[0].message);
    const a_var = std.mem.indexOf(u8, src, "var a").?;
    try std.testing.expectEqual(common.TextRange{ .start = @intCast(a_var), .end = @intCast(a_var + 3) }, state.out.items[0].range);
}

test "opencj::suspicious_redundant_var 对 struct mut 方法调用保持 var" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\struct Counter {
        \\    var value: Int64 = 0
        \\    mut func bump(): Unit {
        \\        value += 1
        \\    }
        \\}
        \\func f(): Unit {
        \\    var used = Counter()
        \\    used.bump()
        \\    var idle = Counter()
        \\}
    ;
    const file = try db.addWorkspaceFile("/var/struct_mut.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runVarRule(&db, file, src, &state);
    try std.testing.expectEqual(@as(usize, 1), state.out.items.len);
    try std.testing.expectEqualStrings("variable 'idle' can be declared with 'let'", state.out.items[0].message);
}

test "opencj::suspicious_redundant_var quickfix 将 var 替换为 let" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    var session = session_mod.Session.init(gpa, &db, .{});
    defer session.deinit();
    session.attach();
    const src =
        \\func f(): Int64 {
        \\    var value = 1
        \\    return value
        \\}
        \\main(): Int64 { f() }
    ;
    const file = try db.addWorkspaceFile("/var/fix.cj", src, .{});
    const diags = try db.allDiagnostics(gpa, file);
    defer gpa.free(diags);
    var target: ?common.Diagnostic = null;
    for (diags) |diag| {
        const id = diag.id orelse continue;
        if (std.mem.eql(u8, id, rule_id)) {
            target = diag;
            break;
        }
    }
    try std.testing.expect(target != null);
    const fixes = try db.quickFix(gpa, target.?);
    defer {
        for (fixes) |fix| {
            gpa.free(fix.description);
            for (fix.edits) |edit| gpa.free(edit.new_text);
            gpa.free(fix.edits);
        }
        gpa.free(fixes);
    }
    try std.testing.expectEqual(@as(usize, 1), fixes.len);
    try std.testing.expectEqualStrings("change 'var' to 'let'", fixes[0].description);
    try std.testing.expectEqual(@as(usize, 1), fixes[0].edits.len);
    const edit = fixes[0].edits[0];
    try std.testing.expectEqualStrings("var", src[edit.range.start..edit.range.end]);
    try std.testing.expectEqualStrings("let", edit.new_text);
}

test "opencj::suspicious_redundant_var 处理嵌套绑定与无初始化成员写" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\class Box {
        \\    private var value: Int64
        \\    func setup(): Unit {
        \\        value = 0
        \\    }
        \\}
        \\func f(): Int64 {
        \\    var outer = {
        \\        var inner = 1
        \\        inner = 2
        \\        inner
        \\    }()
        \\    return outer
        \\}
    ;
    const file = try db.addWorkspaceFile("/var/nested.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runVarRule(&db, file, src, &state);
    try std.testing.expectEqual(@as(usize, 1), state.out.items.len);
    try std.testing.expectEqualStrings("variable 'outer' can be declared with 'let'", state.out.items[0].message);
}

test "opencj::suspicious_redundant_var 检查成员字段的 struct mut 方法调用" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\struct Counter {
        \\    var value: Int64 = 0
        \\    mut func bump(): Unit {
        \\        value += 1
        \\    }
        \\}
        \\class Holder {
        \\    private var counter: Counter = Counter()
        \\    private var idle: Counter = Counter()
        \\    func use(): Unit {
        \\        this.counter.bump()
        \\    }
        \\}
    ;
    const file = try db.addWorkspaceFile("/var/field_mut.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runVarRule(&db, file, src, &state);
    try std.testing.expectEqual(@as(usize, 1), state.out.items.len);
    try std.testing.expectEqualStrings("variable 'idle' can be declared with 'let'", state.out.items[0].message);
}

test "opencj::suspicious_redundant_var 对解构绑定与 struct 字段赋值保持 var" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\struct Point {
        \\    var x: Int64 = 0
        \\}
        \\func f(): Int64 {
        \\    var (a, b) = (1, 2)
        \\    b = 3
        \\    var p = Point()
        \\    p.x = 1
        \\    a + b + p.x
        \\}
        \\main(): Int64 { f() }
    ;
    const file = try db.addWorkspaceFile("/var/pattern_field.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runVarRule(&db, file, src, &state);
    try std.testing.expectEqual(@as(usize, 0), state.out.items.len);
}

test "opencj::suspicious_redundant_var 跳过 public var 与二次初始化之外的写" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\public class Box {
        \\    public var shared: Int64 = 1
        \\    private var privateValue: Int64 = 2
        \\}
        \\public var top: Int64 = 3
    ;
    const file = try db.addWorkspaceFile("/var/visibility.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runVarRule(&db, file, src, &state);
    try std.testing.expectEqual(@as(usize, 1), state.out.items.len);
    try std.testing.expectEqualStrings("variable 'privateValue' can be declared with 'let'", state.out.items[0].message);
}
