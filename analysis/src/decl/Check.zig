// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 单文件声明级检查入口（`declCheck`）。
//!
//! 只依赖单文件 HIR、模块配置与特性集，整合修饰符规则（`Rules.zig`）、声明形态规则
//! （`Shape.zig`）与内置注解校验（`Annotation.zig`），并递归检查函数体内的局部声明。
//! 结果按文件版本缓存在 `FileQueryState.decl_diagnostics`（内存分配于 `ast_hir_arena`）。

const std = @import("std");
const common = @import("common");
const builtin_annos = @import("../builtin/Annotations.zig");
const rules = @import("Rules.zig");
const shape = @import("Shape.zig");
const anno_check = @import("Annotation.zig");
const emitter = @import("../diag/Emitter.zig");

const DeclScope = rules.DeclScope;
const Target = builtin_annos.Target;

/// `declCheck` 所需的只读环境配置。
pub const Options = struct {
    /// 已启用的特性集合，用于识别内置注解。
    features: common.features.FeatureSet = .{},
    /// 当前模块根名称；非空时校验 `package` 声明首段一致性。
    module_name: ?[]const u8 = null,
    /// 同文件局部类型别名表；由 `checkFile` 内部填充。
    aliases: std.StringHashMapUnmanaged(*const common.HirType) = .{},
    /// 当前文件是否为宏展开合成产物；为 `true` 时跳过依赖作用域的修饰符报错与告警。
    is_macro_expansion: bool = false,
    /// 可选的 `@When` 活跃判定回调；`null` 时全部项按活跃处理。
    item_active: ?*const fn (ctx: ?*anyopaque, item: *const common.HirItem) bool = null,
    /// `item_active` 回调的上下文指针。
    item_active_ctx: ?*anyopaque = null,
    /// 已被宏展开产物整体替换的顶层宏调用项指针集合；命中时跳过 `wrapped` 原文。
    macro_replaced: ?*const std.AutoHashMapUnmanaged(*const common.HirItem, void) = null,
};

/// 判定 HIR 项在当前 `@When` 条件下是否活跃。
inline fn itemIsActive(opts: Options, item: *const common.HirItem) bool {
    const f = opts.item_active orelse return true;
    return f(opts.item_active_ctx, item);
}

/// 过滤出活跃成员列表；供类型成员重定义检查使用。
fn filterActiveMembers(alloc: std.mem.Allocator, opts: Options, members: []const common.HirItem) std.mem.Allocator.Error![]const common.HirItem {
    if (opts.item_active == null) return members;
    var out: std.ArrayListUnmanaged(common.HirItem) = .empty;
    for (members) |m| {
        if (!itemIsActive(opts, &m)) continue;
        try out.append(alloc, m);
    }
    return out.toOwnedSlice(alloc);
}

/// 从顶层项中收集同文件类型别名目标，供 `main` 返回类型形态检查解析别名。
fn collectLocalAliases(alloc: std.mem.Allocator, items: []const common.HirItem) std.mem.Allocator.Error!std.StringHashMapUnmanaged(*const common.HirType) {
    var map: std.StringHashMapUnmanaged(*const common.HirType) = .empty;
    for (items) |*item| {
        const inner = switch (item.*) {
            .macro_expand => |me| me.wrapped orelse continue,
            else => item,
        };
        switch (inner.*) {
            .type_alias => |ta| try map.put(alloc, ta.name.text, ta.target),
            else => {},
        }
    }
    return map;
}

/// 对单个文件的 `HirFile` 执行完整的声明级检查。
///
/// 指针内存约定：返回切片及其内部诊断文本均分配在 `alloc` 中，由调用方所属内存池统一释放。
pub fn checkFile(
    alloc: std.mem.Allocator,
    file: common.FileId,
    hir_file: *const common.HirFile,
    opts: Options,
) std.mem.Allocator.Error![]const common.Diagnostic {
    var out: std.ArrayListUnmanaged(common.Diagnostic) = .empty;
    errdefer out.deinit(alloc);

    // 1. 包声明头与模块名一致性
    if (!opts.is_macro_expansion) {
        try shape.checkPackageHeaderModule(alloc, &out, file, hir_file.package, opts.module_name);
    }

    // 2. 导入声明注解校验
    for (hir_file.imports) |imp| {
        try anno_check.checkAnnotations(alloc, &out, file, imp.annotations, .import_decl, opts.features);
    }

    // 3. 顶层声明项递归检查
    const aliases = try collectLocalAliases(alloc, hir_file.items);
    var file_opts = opts;
    file_opts.aliases = aliases;
    for (hir_file.items) |*item| {
        if (!itemIsActive(file_opts, item)) continue;
        try checkItem(alloc, &out, file, item, .top_level, file_opts);
    }

    return out.toOwnedSlice(alloc);
}

/// 递归检查单个 `HirItem` 及其成员与函数体内的局部声明。
fn checkItem(
    alloc: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(common.Diagnostic),
    file: common.FileId,
    item: *const common.HirItem,
    scope: DeclScope,
    opts: Options,
) std.mem.Allocator.Error!void {
    if (!itemIsActive(opts, item)) return;
    switch (item.*) {
        .class => |*c| {
            try rules.checkModifiers(alloc, out, file, c.range, .class, scope, c.modifiers, null, opts.is_macro_expansion);
            try anno_check.checkAnnotations(alloc, out, file, c.annotations, .class_decl, opts.features);
            try shape.checkGenericWhere(alloc, out, file, c.type_params, c.where_clause);
            const body_scope: DeclScope = if (shape.hasModifier(c.modifiers, .abstract)) .abstract_class_body else .class_body;
            const active_members = try filterActiveMembers(alloc, opts, c.members);
            try shape.checkTypeMembersShape(alloc, out, file, c.name.text, active_members);
            for (active_members) |*m| try checkItem(alloc, out, file, m, body_scope, opts);
        },
        .interface => |*i| {
            try rules.checkModifiers(alloc, out, file, i.range, .interface, scope, i.modifiers, null, opts.is_macro_expansion);
            try anno_check.checkAnnotations(alloc, out, file, i.annotations, .interface_decl, opts.features);
            try shape.checkGenericWhere(alloc, out, file, i.type_params, i.where_clause);
            const active_members = try filterActiveMembers(alloc, opts, i.members);
            for (active_members) |*m| try checkItem(alloc, out, file, m, .interface_body, opts);
        },
        .struct_ => |*s| {
            try rules.checkModifiers(alloc, out, file, s.range, .struct_, scope, s.modifiers, null, opts.is_macro_expansion);
            try anno_check.checkAnnotations(alloc, out, file, s.annotations, .struct_decl, opts.features);
            try shape.checkGenericWhere(alloc, out, file, s.type_params, s.where_clause);
            const active_members = try filterActiveMembers(alloc, opts, s.members);
            try shape.checkTypeMembersShape(alloc, out, file, s.name.text, active_members);
            for (active_members) |*m| try checkItem(alloc, out, file, m, .struct_body, opts);
        },
        .enum_ => |*e| {
            try rules.checkModifiers(alloc, out, file, e.range, .enum_, scope, e.modifiers, null, opts.is_macro_expansion);
            try anno_check.checkAnnotations(alloc, out, file, e.annotations, .enum_decl, opts.features);
            try shape.checkGenericWhere(alloc, out, file, e.type_params, e.where_clause);
            try shape.checkEnumVariantsShape(alloc, out, file, e.variants);
            const active_members = try filterActiveMembers(alloc, opts, e.members);
            try shape.checkEnumMemberNames(alloc, out, file, e.variants, active_members);
            for (e.variants) |v| {
                if (v == .constructor) {
                    try anno_check.checkAnnotations(alloc, out, file, v.constructor.annotations, .enum_constructor, opts.features);
                }
            }
            for (active_members) |*m| try checkItem(alloc, out, file, m, .enum_body, opts);
        },
        .extend_ => |*ex| {
            try rules.checkModifiers(alloc, out, file, ex.range, .extend_, scope, ex.modifiers, null, opts.is_macro_expansion);
            try anno_check.checkAnnotations(alloc, out, file, ex.annotations, .extend_decl, opts.features);
            const active_members = try filterActiveMembers(alloc, opts, ex.members);
            for (active_members) |*m| try checkItem(alloc, out, file, m, .extend_body, opts);
        },
        .type_alias => |*ta| {
            try rules.checkModifiers(alloc, out, file, ta.range, .type_alias, scope, ta.modifiers, null, opts.is_macro_expansion);
            try anno_check.checkAnnotations(alloc, out, file, ta.annotations, .type_alias, opts.features);
        },
        .func => |*f| {
            try rules.checkModifiers(alloc, out, file, f.range, .func, scope, f.modifiers, null, opts.is_macro_expansion);
            const target: Target = switch (scope) {
                .top_level => .global_func,
                .local_block => .local_func,
                .foreign_body => .foreign_func,
                else => .member_func,
            };
            try anno_check.checkAnnotations(alloc, out, file, f.annotations, target, opts.features);
            try shape.checkFuncShape(alloc, out, file, f, scope);
            try checkParams(alloc, out, file, f.params, .func_param, opts);
            if (f.body) |body| {
                try checkBlock(alloc, out, file, body, opts);
            }
        },
        .main => |*m| {
            try rules.checkModifiers(alloc, out, file, m.range, .main_func, scope, m.modifiers, null, opts.is_macro_expansion);
            try anno_check.checkAnnotations(alloc, out, file, m.annotations, .main_func, opts.features);
            try shape.checkMainShape(alloc, out, file, m, &opts.aliases);
            try checkParams(alloc, out, file, m.params, .func_param, opts);
            try checkBlock(alloc, out, file, m.body, opts);
        },
        .macro_ => |*mc| {
            try rules.checkModifiers(alloc, out, file, mc.range, .macro_decl, scope, mc.modifiers, null, opts.is_macro_expansion);
            try anno_check.checkAnnotations(alloc, out, file, mc.annotations, .macro_def, opts.features);
            try checkParams(alloc, out, file, mc.params, .func_param, opts);
            try checkExpr(alloc, out, file, mc.body, opts);
        },
        .prop => |*p| {
            try rules.checkModifiers(alloc, out, file, p.range, .prop, scope, p.modifiers, null, opts.is_macro_expansion);
            try anno_check.checkAnnotations(alloc, out, file, p.annotations, .member_prop, opts.features);
            try shape.checkPropShape(alloc, out, file, p, scope);
            for (p.accessors) |acc| {
                try checkBlock(alloc, out, file, acc.body, opts);
            }
        },
        .init => |*ini| {
            try rules.checkModifiers(alloc, out, file, ini.range, .ctor, scope, ini.modifiers, null, opts.is_macro_expansion);
            try anno_check.checkAnnotations(alloc, out, file, ini.annotations, .ctor, opts.features);
            try checkParams(alloc, out, file, ini.params, .func_param, opts);
            try checkBlock(alloc, out, file, ini.body, opts);
        },
        .primary_ctor => |*pc| {
            try rules.checkModifiers(alloc, out, file, pc.range, .primary_ctor, scope, pc.modifiers, null, opts.is_macro_expansion);
            try anno_check.checkAnnotations(alloc, out, file, pc.annotations, .ctor, opts.features);
            try checkParams(alloc, out, file, pc.params, .primary_ctor_param, opts);
            try checkBlock(alloc, out, file, pc.body, opts);
        },
        .finalizer => |*fin| {
            try rules.checkModifiers(alloc, out, file, fin.range, .finalizer, scope, fin.modifiers, null, opts.is_macro_expansion);
            try checkBlock(alloc, out, file, fin.body, opts);
        },
        .binding => |*b| {
            try rules.checkModifiers(alloc, out, file, b.range, .variable, scope, b.modifiers, b.kind, opts.is_macro_expansion);
            const target: Target = switch (scope) {
                .top_level => .global_var,
                .local_block => .local_var,
                else => .member_var,
            };
            try anno_check.checkAnnotations(alloc, out, file, b.annotations, target, opts.features);
            try shape.checkBindingShape(alloc, out, file, b, scope);
            if (b.init) |init_expr| {
                try checkExpr(alloc, out, file, init_expr, opts);
            }
        },
        .foreign => |*fg| {
            try rules.checkModifiers(alloc, out, file, fg.range, .foreign, scope, fg.modifiers, null, opts.is_macro_expansion);
            const target: Target = if (fg.is_block) .foreign_block else .foreign_func;
            try anno_check.checkAnnotations(alloc, out, file, fg.annotations, target, opts.features);
            for (fg.members) |*m| try checkItem(alloc, out, file, m, .foreign_body, opts);
        },
        .macro_expand => |*me| {
            if (opts.macro_replaced) |set| {
                if (set.contains(item)) return;
            }
            if (me.wrapped) |w| {
                try checkItem(alloc, out, file, w, scope, opts);
            }
        },
    }
}

/// 检查形参列表中的每个形参修饰符、注解与默认值表达式内嵌局部声明。
fn checkParams(
    alloc: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(common.Diagnostic),
    file: common.FileId,
    params: []const common.Param,
    param_scope: DeclScope,
    opts: Options,
) std.mem.Allocator.Error!void {
    for (params) |param_node| {
        if (param_node == .macro_call) {
            // `@!Hide` 在参数位置被解析为编译期注解宏调用，检查其是否修饰非成员形参。
            var cur: *const common.Param = &param_node;
            var is_hide = false;
            var inner_member = false;
            while (cur.* == .macro_call) {
                const pm = cur.macro_call;
                if (pm.call.path.len > 0) {
                    const nm = pm.call.path[pm.call.path.len - 1].text;
                    if (std.mem.eql(u8, nm, "Hide") or std.mem.eql(u8, nm, "!Hide")) is_hide = true;
                }
                for (pm.annotations) |anno| {
                    if (anno.path.len == 0) continue;
                    const rn = anno.path[anno.path.len - 1].text;
                    const an = if (rn.len > 0 and rn[0] == '!') rn[1..] else rn;
                    if (std.mem.eql(u8, an, "Hide")) is_hide = true;
                }
                const inner = pm.param orelse break;
                cur = inner;
            }
            if (cur.* == .param) {
                const hp = cur.param;
                inner_member = param_scope == .primary_ctor_param and hp.binding != null and hp.modifiers.len > 0;
            }
            if (is_hide and !inner_member) {
                try emitter.emit(out, alloc, file, param_node.range(), .typeck, .sema_hide_at_func_param);
            }
            continue;
        }
        const p = param_node.param;
        const effective_scope: DeclScope = if (param_scope == .primary_ctor_param and p.binding != null)
            .primary_ctor_param
        else
            .func_param;
        try rules.checkModifiers(alloc, out, file, p.range, .param, effective_scope, p.modifiers, null, opts.is_macro_expansion);
        try anno_check.checkAnnotations(alloc, out, file, p.annotations, .param, opts.features);
        // `@!Hide` 不能修饰普通函数形参；仅主构造器带绑定和成员修饰符的成员形参合法。
        for (p.annotations) |anno| {
            if (anno.path.len == 0) continue;
            const raw_name = anno.path[anno.path.len - 1].text;
            const anno_name = if (raw_name.len > 0 and raw_name[0] == '!') raw_name[1..] else raw_name;
            if (!std.mem.eql(u8, anno_name, "Hide")) continue;
            const is_member_param = param_scope == .primary_ctor_param and p.binding != null and p.modifiers.len > 0;
            if (!is_member_param) {
                try emitter.emit(out, alloc, file, p.range, .typeck, .sema_hide_at_func_param);
            }
            break;
        }
        if (p.default_value) |dv| {
            try checkExpr(alloc, out, file, dv, opts);
        }
    }
}

/// 递归检查语句块中的局部声明与表达式。
fn checkBlock(
    alloc: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(common.Diagnostic),
    file: common.FileId,
    block: *const common.BlockExpr,
    opts: Options,
) std.mem.Allocator.Error!void {
    for (block.stmts) |*stmt| {
        switch (stmt.*) {
            .binding => |*b| {
                try rules.checkModifiers(alloc, out, file, b.range, .variable, .local_block, b.modifiers, b.kind, opts.is_macro_expansion);
                try anno_check.checkAnnotations(alloc, out, file, b.annotations, .local_var, opts.features);
                try shape.checkBindingShape(alloc, out, file, b, .local_block);
                if (b.init) |init_expr| {
                    try checkExpr(alloc, out, file, init_expr, opts);
                }
            },
            .expr => |e| try checkExpr(alloc, out, file, e.value, opts),
            .item => |*sub| try checkItem(alloc, out, file, sub, .local_block, opts),
        }
    }
}

/// 递归检查表达式内部嵌套的语句块与 Lambda 注解。
fn checkExpr(
    alloc: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(common.Diagnostic),
    file: common.FileId,
    expr: *const common.HirExpr,
    opts: Options,
) std.mem.Allocator.Error!void {
    switch (expr.*) {
        .block => |*b| try checkBlock(alloc, out, file, b, opts),
        .if_expr => |*ie| {
            try checkBlock(alloc, out, file, ie.then_branch, opts);
            if (ie.else_branch) |eb| try checkExpr(alloc, out, file, eb, opts);
        },
        .while_expr => |*we| try checkBlock(alloc, out, file, we.body, opts),
        .do_while_expr => |*dw| {
            try checkBlock(alloc, out, file, dw.body, opts);
            try checkExpr(alloc, out, file, dw.condition, opts);
        },
        .for_in_expr => |*fi| {
            try checkExpr(alloc, out, file, fi.iterable, opts);
            if (fi.guard) |g| try checkExpr(alloc, out, file, g, opts);
            try checkBlock(alloc, out, file, fi.body, opts);
        },
        .match_expr => |*me| {
            if (me.selector) |sc| try checkExpr(alloc, out, file, sc, opts);
            for (me.cases) |mc| {
                switch (mc) {
                    .pattern => |pc| {
                        if (pc.guard) |g| try checkExpr(alloc, out, file, g, opts);
                        try checkBlock(alloc, out, file, pc.body, opts);
                    },
                    .expr => |ec| {
                        try checkExpr(alloc, out, file, ec.value, opts);
                        try checkBlock(alloc, out, file, ec.body, opts);
                    },
                }
            }
        },
        .try_expr => |*te| {
            try checkBlock(alloc, out, file, te.body, opts);
            for (te.clauses) |cl| {
                switch (cl) {
                    .catch_ => |c| try checkBlock(alloc, out, file, c.body, opts),
                    .handle => |h| try checkBlock(alloc, out, file, h.body, opts),
                }
            }
            if (te.finally) |fb| try checkBlock(alloc, out, file, fb, opts);
        },
        .lambda => |*lam| {
            try anno_check.checkAnnotations(alloc, out, file, lam.annotations, .lambda, opts.features);
            try checkBlock(alloc, out, file, lam.body, opts);
        },
        .unsafe => |*ue| try checkBlock(alloc, out, file, ue.body, opts),
        .synchronized => |*sy| {
            try checkExpr(alloc, out, file, sy.mutex, opts);
            try checkBlock(alloc, out, file, sy.body, opts);
        },
        .spawn => |*sp| {
            if (sp.context) |ctx| try checkExpr(alloc, out, file, ctx, opts);
            try checkExpr(alloc, out, file, sp.task, opts);
        },
        .call => |*c| {
            try checkExpr(alloc, out, file, c.callee, opts);
            for (c.args) |a| try checkExpr(alloc, out, file, a.value, opts);
            if (c.trailing_lambda) |tc| try checkExpr(alloc, out, file, tc, opts);
        },
        .binary => |*b| {
            try checkExpr(alloc, out, file, b.lhs, opts);
            try checkExpr(alloc, out, file, b.rhs, opts);
        },
        .unary => |*u| try checkExpr(alloc, out, file, u.operand, opts),
        .return_expr => |*r| {
            if (r.value) |v| try checkExpr(alloc, out, file, v, opts);
        },
        else => {},
    }
}

/// 测试辅助：解析并降低源码后直接运行 `checkFile`，返回诊断切片。
fn runDeclCheckForTest(alloc: std.mem.Allocator, src: []const u8, opts: Options) ![]const common.Diagnostic {
    const frontend = @import("frontend");
    var tokens: std.ArrayListUnmanaged(common.Token) = .empty;
    defer tokens.deinit(alloc);
    var lex = try frontend.lexer.Lexer.new(src);
    while (true) {
        const tok = try lex.gen();
        try tokens.append(alloc, tok);
        if (tok.tag == .end) break;
    }
    var parser = frontend.parser.Parser.new(alloc, src, tokens.items);
    defer parser.deinit();
    try parser.parse();
    const green = try frontend.treeBuild(alloc, alloc, src, parser.events.items);
    const st: common.SyntaxTree = .{ .file = .{ .index = 0, .generation = 0 }, .version = 0, .tree = green };
    const lowered = try frontend.lowerFile(alloc, alloc, st, null);
    return checkFile(alloc, st.file, &lowered.hir_file, opts);
}

/// 测试辅助：判定诊断列表中是否存在指定稳定 `id`。
fn hasDiagId(diags: []const common.Diagnostic, id_name: []const u8) bool {
    for (diags) |d| {
        if (d.id) |id| {
            if (std.mem.eql(u8, id, id_name)) return true;
        }
    }
    return false;
}

test "declCheck 修饰符允许、冲突、冗余、重复与 const 耦合规则" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    // 正例：合法的修饰符组合（含局部 const func、unsafe func 与 unsafe main）
    const ok_src =
        \\public sealed abstract class Base {
        \\    public open func f(): Unit {}
        \\    public static const X: Int64 = 1
        \\}
        \\unsafe main(): Unit {
        \\    const func cf(): Int64 { 1 }
        \\    unsafe func uf(): Unit {}
        \\}
        \\
    ;
    const ok_diags = try runDeclCheckForTest(alloc, ok_src, .{});
    // 冗余修饰符告警由 lint 规则 `opencj::style_redundant_modifier` 承担，`declCheck` 不发射该诊断
    for (ok_diags) |d| {
        try std.testing.expect(d.severity != .err);
    }
    try std.testing.expect(!hasDiagId(ok_diags, "parse_redundant_modifier"));

    // 反例：非法修饰符、冲突修饰符、重复修饰符与 const 成员缺少 static
    const bad_src =
        \\public public class Dup {}
        \\private sealed class Conflict {}
        \\interface I { protected func f(): Unit }
        \\class C {
        \\    const X: Int64 = 1
        \\    static open func bad(): Unit {}
        \\}
        \\func g(): Unit {
        \\    public let y: Int64 = 1
        \\}
        \\
    ;
    const bad_diags = try runDeclCheckForTest(alloc, bad_src, .{});
    try std.testing.expect(hasDiagId(bad_diags, "parse_duplicate_modifier"));
    try std.testing.expect(hasDiagId(bad_diags, "parse_modifier_conflict"));
    try std.testing.expect(hasDiagId(bad_diags, "parse_unexpected_modifier"));
    try std.testing.expect(hasDiagId(bad_diags, "parse_expected_static_for_const_member_var"));
}

test "declCheck 声明形态与内置注解 schema 规则" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();

    const bad_src =
        \\package wrong.pkg
        \\let top_uninit: Int64
        \\func no_body(): Unit
        \\func bad_params(a!: Int64 = 1, b: Int64): Unit {}
        \\main(x: Int64): String { "bad" }
        \\class C {
        \\    C(let x: Int64) {}
        \\    C(let y: Int64) {}
        \\    static init(a: Int64) {}
        \\    prop p: Int64 { get() { 1 } get() { 2 } }
        \\    prop q: Int64 {}
        \\}
        \\enum E { | A | A }
        \\@Deprecated[unknown: "x"]
        \\@Deprecated["ok"]
        \\@CallingConv[UNKNOWN]
        \\func annotated(): Unit {}
        \\
    ;
    const diags = try runDeclCheckForTest(alloc, bad_src, .{ .module_name = "expected" });
    try std.testing.expect(!hasDiagId(diags, "sema_package_header_module_mismatch"));
    try std.testing.expect(hasDiagId(diags, "sema_toplevel_var_uninitialized"));
    try std.testing.expect(hasDiagId(diags, "sema_missing_func_body"));
    try std.testing.expect(hasDiagId(diags, "sema_unnamed_before_named"));
    try std.testing.expect(hasDiagId(diags, "sema_main_param_type"));
    try std.testing.expect(hasDiagId(diags, "sema_main_return_type"));
    try std.testing.expect(hasDiagId(diags, "sema_multiple_primary_ctor"));
    try std.testing.expect(hasDiagId(diags, "sema_static_init_param"));
    try std.testing.expect(hasDiagId(diags, "sema_duplicated_accessor"));
    try std.testing.expect(hasDiagId(diags, "sema_property_must_have_accessors"));
    try std.testing.expect(hasDiagId(diags, "sema_duplicated_enum_ctor"));
    try std.testing.expect(hasDiagId(diags, "sema_annotation_arg"));
    try std.testing.expect(hasDiagId(diags, "sema_duplicated_annotation"));
    try std.testing.expect(hasDiagId(diags, "sema_annotation_calling_conv"));
}
