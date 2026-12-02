// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 声明、注解、修饰符、泛型与函数签名的编码。

const std = @import("std");
const common = @import("common");
const ctx_mod = @import("ctx.zig");
const schema = @import("schema.zig");
const token = @import("token.zig");
const type_mod = @import("type.zig");
const pattern = @import("pattern.zig");
const expr = @import("expr.zig");
const encode_mod = @import("encode.zig");

const Ctx = ctx_mod.Ctx;
const Sig = ctx_mod.Sig;
const ast = ctx_mod.ast;
const SyntaxKind = common.SyntaxKind;

/// 判定该 CST 节点是否是声明。
pub fn isDeclKind(kind: SyntaxKind) bool {
    return switch (kind) {
        .class_decl, .interface_decl, .struct_decl, .enum_decl, .enum_constructor, .func_decl, .main_decl, .macro_decl, .var_decl, .prop_decl, .prop_getter, .prop_setter, .type_alias_decl, .extend_decl, .primary_ctor_decl, .init_decl, .finalizer_decl, .foreign_decl, .macro_expand_decl, .macro_expand_param, .func_param => true,
        else => false,
    };
}

/// 根声明的 `ast_kind`。
pub fn astKindOf(ctx: *Ctx, sig: Sig) ?[]const u8 {
    _ = ctx;
    return switch (sig.node.kind) {
        .enum_constructor => "var_decl",
        .init_decl, .finalizer_decl, .foreign_decl => "func_decl",
        .prop_getter, .prop_setter => "func_decl",
        else => schema.astKind(sig.node.kind),
    };
}

/// 编码一个声明节点。
pub fn encodeDecl(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Decl {
    return switch (sig.node.kind) {
        .var_decl => encodeVarDecl(ctx, sig),
        .enum_constructor => encodeEnumConstructor(ctx, sig),
        .func_decl => encodeFuncDecl(ctx, sig, .func_decl),
        .main_decl => encodeFuncDecl(ctx, sig, .main_decl),
        .init_decl => encodeFuncDecl(ctx, sig, .func_decl),
        .finalizer_decl => encodeFuncDecl(ctx, sig, .func_decl),
        .foreign_decl => encodeFuncDecl(ctx, sig, .func_decl),
        .macro_decl => encodeFuncDecl(ctx, sig, .macro_decl),
        .prop_getter, .prop_setter => encodeFuncDecl(ctx, sig, .func_decl),
        .class_decl => encodeNominal(ctx, sig, .class_decl),
        .interface_decl => encodeNominal(ctx, sig, .interface_decl),
        .struct_decl => encodeNominal(ctx, sig, .struct_decl),
        .enum_decl => encodeEnum(ctx, sig),
        .extend_decl => encodeExtend(ctx, sig),
        .type_alias_decl => encodeTypeAlias(ctx, sig),
        .primary_ctor_decl => encodePrimaryCtor(ctx, sig),
        .prop_decl => encodeProp(ctx, sig),
        .macro_expand_decl => encodeMacroExpandDecl(ctx, sig),
        .func_param => encodeFuncParamDecl(ctx, sig),
        .macro_expand_param => encodeMacroExpandParamDecl(ctx, sig),
        else => error.MalformedNode,
    };
}

/// 组装 `Decl` 表：`DeclBase` + `AnyDecl` 联合。
fn wrap(ctx: *Ctx, ast_kind: []const u8, sig: Sig, variant: ast.AnyDecl) ctx_mod.Error!ast.Decl {
    const base = try encodeDeclBase(ctx, ast_kind, sig);
    return ctx.builder.writeTable(ast.Decl, .{ .base = base, .decl_type = variant });
}

/// 编码 `DeclBase`。
pub fn encodeDeclBase(ctx: *Ctx, ast_kind: []const u8, sig: Sig) ctx_mod.Error!ast.DeclBase {
    return encodeDeclBaseWith(ctx, ast_kind, sig, .{});
}

/// `DeclBase.identifier` 的取值覆盖。
pub const IdentOverride = struct {
    /// 名字所在的 CST 叶子；`null` 表示沿用 `sig` 下首个 `identifier` 子节点。
    sig: ?Sig = null,
    /// 写入 `DeclBase.identifier` 的文本；`null` 表示取 `sig.node` 的原文。
    /// 运算符重载函数用它写 `[]`、`()` 这类由两个叶子拼成的名字。
    text: ?[]const u8 = null,
};

/// 编码 `DeclBase`；`ident` 不为空时用它代替从 `sig` 直接查找的标识符，
/// 用于 `let x = ...` 这类标识符嵌在模式里的声明与运算符重载函数。
pub fn encodeDeclBaseWith(ctx: *Ctx, ast_kind: []const u8, sig: Sig, ident: IdentOverride) ctx_mod.Error!ast.DeclBase {
    const node_base = try encode_mod.encodeNodeBase(ctx, ast_kind, sig.start, sig.end());
    const ident_sig = ident.sig orelse ctx.findSig(sig.node, sig.start, .identifier);
    const ident_text = ident.text orelse if (ident_sig) |id| id.node.tokenText() orelse return error.MalformedNode else null;
    const keyword = firstKeywordSig(ctx, sig);

    var annotations: std.ArrayListUnmanaged(ast.Annotation) = .empty;
    defer annotations.deinit(ctx.gpa);
    var modifiers: std.ArrayListUnmanaged(ast.Modifier) = .empty;
    defer modifiers.deinit(ctx.gpa);
    var cursor = sig.start;
    for (sig.node.children()) |child| {
        const child_sig: Sig = .{ .node = child, .start = cursor, .index = 0 };
        if (child.kind == .annotation) {
            try annotations.append(ctx.gpa, try encodeAnnotation(ctx, child_sig));
        } else if (isModifierKind(child.kind)) {
            try modifiers.append(ctx.gpa, try encodeModifier(ctx, child_sig));
        }
        cursor += child.text_len;
    }
    const generic = ctx.findSig(sig.node, sig.start, .type_parameter_list);

    const annotation_items = try ctx_mod.takeList(ctx, ast.Annotation, &annotations);
    defer if (annotation_items) |slice| ctx.gpa.free(slice);
    const modifier_items = try ctx_mod.takeList(ctx, ast.Modifier, &modifiers);
    defer if (modifier_items) |slice| ctx.gpa.free(slice);
    const where = ctx.findSig(sig.node, sig.start, .where_clause);
    const generic_table = if (generic) |g| try encodeGeneric(ctx, g, where) else null;

    return ctx.builder.writeTable(ast.DeclBase, .{
        .base = node_base,
        .identifier = ident_text,
        .identifier_pos = if (ident_sig) |id| try ctx.pos(id.start) else null,
        .keyword_pos = if (keyword) |kw| try ctx.pos(kw.start) else null,
        .annotations = annotation_items,
        .modifiers = modifier_items,
        .generic = generic_table,
        .isConst = ctx.findSig(sig.node, sig.start, .kw_const) != null,
    });
}

fn isModifierKind(kind: SyntaxKind) bool {
    return switch (kind) {
        .kw_public, .kw_private, .kw_protected, .kw_internal, .kw_static, .kw_open, .kw_abstract, .kw_sealed, .kw_override, .kw_redef, .kw_foreign, .kw_mut, .kw_unsafe, .kw_operator => true,
        else => false,
    };
}

/// 编码修饰符：`NodeBase` + `TokenKind` + 是否显式书写。
fn encodeModifier(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Modifier {
    const base = try encode_mod.encodeNodeBase(ctx, "modifier", sig.start, sig.end());
    return ctx.builder.writeTable(ast.Modifier, .{
        .base = base,
        .kind = try token.cjKind(sig.node.kind),
        .is_explicit = true,
    });
}

/// 编码枚举构造器。
///
/// 参考实现里带载荷的构造器是 `FuncDecl`：解码端 `createConstructor` 从 `func_body` 的
/// `param_list` 里逐个取 `FuncParam.base.type` 作为载荷类型；不带载荷的是 `VarDecl`。
fn encodeEnumConstructor(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Decl {
    const l = ctx.findSig(sig.node, sig.start, .l_paren);
    if (l == null) return encodeVarDecl(ctx, sig);
    const r = ctx.findSig(sig.node, sig.start, .r_paren);

    var collected: std.ArrayListUnmanaged(ctx_mod.ListItem) = .empty;
    defer collected.deinit(ctx.gpa);
    try ctx.collectListItems(sig.node, sig.start, type_mod.isTypeKind, null, &collected);

    const ident = ctx.findSig(sig.node, sig.start, .identifier) orelse return error.MalformedNode;
    var params: std.ArrayListUnmanaged(ast.FuncParam) = .empty;
    defer params.deinit(ctx.gpa);
    for (collected.items) |item| {
        const param_base = try encode_mod.encodeNodeBase(ctx, "func_param", item.sig.start, item.sig.end());
        // 载荷参数只有类型没有名字；解码端只读 `FuncParam.base.type`，标识符沿用构造器名。
        const var_decl = try encodeVarDeclTable(ctx, ident, .{ .type_sig = item.sig });
        try params.append(ctx.gpa, try ctx.builder.writeTable(ast.FuncParam, .{
            .nodeBase = param_base,
            .base = var_decl,
            .comma_pos = item.comma,
        }));
    }
    const param_items = try ctx_mod.takeList(ctx, ast.FuncParam, &params);
    defer if (param_items) |slice| ctx.gpa.free(slice);

    const list_base = try encode_mod.encodeNodeBase(ctx, "func_param_list", sig.start, sig.end());
    const param_list = try ctx.builder.writeTable(ast.FuncParamList, .{
        .base = list_base,
        .left_paren_pos = if (l) |p| try ctx.pos(p.start) else null,
        .params = param_items,
        .right_paren_pos = if (r) |p| try ctx.pos(p.start) else null,
    });
    const body_base = try encode_mod.encodeNodeBase(ctx, "func_body", sig.start, sig.end());
    const func_body = try ctx.builder.writeTable(ast.FuncBody, .{
        .base = body_base,
        .param_list = param_list,
        .has_body = false,
    });
    const base = try encodeDeclBase(ctx, "func_decl", sig);
    const decl = try ctx.builder.writeTable(ast.FuncDecl, .{
        .base = base,
        .left_paren_pos = if (l) |p| try ctx.pos(p.start) else null,
        .right_paren_pos = if (r) |p| try ctx.pos(p.start) else null,
        .func_body = func_body,
        .isEnumConstruct = true,
        .op_kind = token.illegal_kind,
    });
    return ctx.builder.writeTable(ast.Decl, .{ .base = base, .decl_type = .{ .FUNC_DECL = decl } });
}

fn encodeVarDecl(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Decl {
    const is_var = ctx.findSig(sig.node, sig.start, .kw_var) != null;
    const is_enum_construct = sig.node.kind == .enum_constructor;
    const colon = ctx.findSig(sig.node, sig.start, .colon);
    const assign = ctx.findSig(sig.node, sig.start, .assign);
    const type_sig = type_mod.firstTypeSig(ctx, sig);
    const init = expr.firstExprSig(ctx, sig);
    // `let x = ...` 的标识符在子模式里；`let (a, b) = ...` 这类多模式绑定走 `var_with_pattern_decl`。
    const binding = bindingSig(ctx, sig);

    if (!binding.simple) {
        const base = try encodeDeclBaseWith(ctx, "var_with_pattern_decl", sig, .{ .sig = binding.ident });
        const pat = if (binding.pattern) |p| try pattern.encodePattern(ctx, p) else null;
        const ty = if (type_sig) |t| try type_mod.encodeType(ctx, t) else null;
        const initializer = if (init) |i| try expr.encodeExpr(ctx, i) else null;
        const decl = try ctx.builder.writeTable(ast.VarWithPatternDecl, .{
            .base = base,
            .type = ty,
            .colon_pos = if (colon) |p| try ctx.pos(p.start) else null,
            .initializer = initializer,
            .pattern = pat,
            .assign_pos = if (assign) |p| try ctx.pos(p.start) else null,
            .is_var = is_var,
        });
        return ctx.builder.writeTable(ast.Decl, .{ .base = base, .decl_type = .{ .VAR_WITH_PATTERN_DECL = decl } });
    }

    const base = try encodeDeclBaseWith(ctx, "var_decl", sig, .{ .sig = binding.ident });
    const ty = if (type_sig) |t| try type_mod.encodeType(ctx, t) else null;
    const initializer = if (init) |i| try expr.encodeExpr(ctx, i) else null;
    const decl = try ctx.builder.writeTable(ast.VarDecl, .{
        .base = base,
        .type = ty,
        .colon_pos = if (colon) |p| try ctx.pos(p.start) else null,
        .initializer = initializer,
        .assign_pos = if (assign) |p| try ctx.pos(p.start) else null,
        .is_var = is_var,
        .isEnumConstruct = is_enum_construct,
        .emptyKeyword = is_enum_construct,
    });
    return ctx.builder.writeTable(ast.Decl, .{ .base = base, .decl_type = .{ .VAR_DECL = decl } });
}

const Binding = struct {
    /// 绑定模式只有一个名字（标识符或 `_`）。
    simple: bool = true,
    /// `DeclBase.identifier` 的取值。
    ident: ?Sig = null,
    /// 复杂模式对应的模式节点。
    pattern: ?Sig = null,
};

/// 取变量声明的绑定：单名绑定返回名字 token，其余返回模式。
fn bindingSig(ctx: *Ctx, sig: Sig) Binding {
    var cursor = sig.start;
    for (sig.node.children()) |child| {
        if (pattern.isPatternKind(child.kind)) {
            const child_sig: Sig = .{ .node = child, .start = cursor, .index = 0 };
            var inner_cursor = child_sig.start;
            for (child.children()) |inner| {
                if (inner.kind == .identifier or inner.kind == .wildcard) {
                    return .{ .ident = .{ .node = inner, .start = inner_cursor, .index = 0 } };
                }
                inner_cursor += inner.text_len;
            }
            return .{ .simple = false, .pattern = child_sig };
        }
        cursor += child.text_len;
    }
    _ = ctx;
    return .{};
}

/// `VarDecl` 的可选字段。
pub const VarDeclParts = struct {
    /// 声明类型；主构造器成员参数与普通 `var` 声明都需要它。
    type_sig: ?Sig = null,
    /// 类型前冒号的位置。
    colon: ?Sig = null,
    /// 关键字位置（`var` / `let`）。
    keyword: ?Sig = null,
    /// 关键词是否为 `var`（否则为 `let`）。
    is_var: bool = false,
    /// 不写关键词：形参的关键词由 `FuncParam.has_let_or_var` 表达。
    empty_keyword: bool = true,
    /// 初始化表达式。
    initializer: ?Sig = null,
    /// 赋值号位置。
    assign: ?Sig = null,
};

/// 编码 `VarDecl` 表本身（`FuncParam.base` 等字段的类型就是 `VarDecl`）。
pub fn encodeVarDeclTable(ctx: *Ctx, ident: Sig, parts: VarDeclParts) ctx_mod.Error!ast.VarDecl {
    const name = ident.node.tokenText() orelse return error.MalformedNode;
    const node_base = try encode_mod.encodeNodeBase(ctx, "var_decl", ident.start, ident.end());
    const decl_base = try ctx.builder.writeTable(ast.DeclBase, .{
        .base = node_base,
        .identifier = name,
        .identifier_pos = try ctx.pos(ident.start),
        .keyword_pos = if (parts.keyword) |k| try ctx.pos(k.start) else null,
    });
    // `parts.type_sig` 已经是类型节点本身，直接编码，不再往下找一层。
    const ty = if (parts.type_sig) |t| try type_mod.encodeType(ctx, t) else null;
    const initializer = if (parts.initializer) |init| try expr.encodeExpr(ctx, init) else null;
    return ctx.builder.writeTable(ast.VarDecl, .{
        .base = decl_base,
        .type = ty,
        .colon_pos = if (parts.colon) |c| try ctx.pos(c.start) else null,
        .initializer = initializer,
        .assign_pos = if (parts.assign) |a| try ctx.pos(a.start) else null,
        .is_var = parts.is_var,
        .emptyKeyword = parts.empty_keyword,
    });
}

/// 编码 `try (…)` 中的一个资源声明。
///
/// 资源声明与参考实现的 `VarDecl` 一样没有 `let` / `var` 关键字：参考实现给
/// `isResourceVar` 的声明置 `emptyKeyword`（`NodeSerialization.cpp` 的 `SerializeVarDecl`），
/// 读端据此在 `toTokens` 里省略关键词（`parse_decl.cj` 的 `createVarDeclNode`）。
pub fn encodeResourceVarDecl(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.VarDecl {
    const ident = ctx.findSig(sig.node, sig.start, .identifier) orelse return error.MalformedNode;
    return encodeVarDeclTable(ctx, ident, .{
        .type_sig = type_mod.firstTypeSig(ctx, sig),
        .colon = ctx.findSig(sig.node, sig.start, .colon),
        .initializer = expr.firstExprSig(ctx, sig),
        .assign = ctx.findSig(sig.node, sig.start, .assign),
    });
}

/// 编码变量声明：在 [`encodeVarDeclTable`] 外包一层 `Decl` 联合。
pub fn encodePatternVarDecl(ctx: *Ctx, ident: Sig) ctx_mod.Error!ast.Decl {
    const decl = try encodeVarDeclTable(ctx, ident, .{});
    const base = try encodeDeclBase(ctx, "var_decl", ident);
    return ctx.builder.writeTable(ast.Decl, .{ .base = base, .decl_type = .{ .VAR_DECL = decl } });
}

fn encodeFuncDecl(ctx: *Ctx, sig: Sig, comptime which: enum { func_decl, main_decl, macro_decl }) ctx_mod.Error!ast.Decl {
    const params = ctx.findSig(sig.node, sig.start, .func_param_list);
    const arrow = ctx.findSig(sig.node, sig.start, .double_arrow);
    const ret_type = ctx.findSig(sig.node, sig.start, .ret_type);
    const body = ctx.findSig(sig.node, sig.start, .block);
    const generic = ctx.findSig(sig.node, sig.start, .type_parameter_list);
    const func_body = try encodeFuncBody(ctx, sig, params, arrow, ret_type, body, generic);
    const ast_kind = switch (which) {
        .func_decl => "func_decl",
        .main_decl => "main_decl",
        .macro_decl => "macro_decl",
    };
    const l_paren = if (params) |p| ctx.findSig(p.node, p.start, .l_paren) else null;
    const r_paren = if (params) |p| ctx.findSig(p.node, p.start, .r_paren) else null;
    // `operator func +` / `[]` / `()` 的运算符是独立叶子，名字与 `op_kind` 都由它给出。
    const operator = try findOperator(ctx, sig);
    const ident: IdentOverride = if (operator) |op| .{ .sig = .{ .node = op.node, .start = op.start, .index = 0 }, .text = op.text } else .{};
    const base = try encodeDeclBaseWith(ctx, ast_kind, sig, ident);

    switch (which) {
        .func_decl => {
            const decl = try ctx.builder.writeTable(ast.FuncDecl, .{
                .base = base,
                .left_paren_pos = if (l_paren) |p| try ctx.pos(p.start) else null,
                .right_paren_pos = if (r_paren) |p| try ctx.pos(p.start) else null,
                .func_body = func_body,
                .is_setter = sig.node.kind == .prop_setter,
                .is_getter = sig.node.kind == .prop_getter,
                .op_kind = if (operator) |op| op.kind else token.illegal_kind,
            });
            return ctx.builder.writeTable(ast.Decl, .{ .base = base, .decl_type = .{ .FUNC_DECL = decl } });
        },
        .main_decl => {
            const decl = try ctx.builder.writeTable(ast.MainDecl, .{ .base = base, .func_body = func_body });
            return ctx.builder.writeTable(ast.Decl, .{ .base = base, .decl_type = .{ .MAIN_DECL = decl } });
        },
        .macro_decl => {
            const decl = try ctx.builder.writeTable(ast.MacroDecl, .{
                .base = base,
                .leftParenPos = if (l_paren) |p| try ctx.pos(p.start) else null,
                .rightParenPos = if (r_paren) |p| try ctx.pos(p.start) else null,
                .func_body = func_body,
            });
            return ctx.builder.writeTable(ast.Decl, .{ .base = base, .decl_type = .{ .MACRO_DECL = decl } });
        },
    }
}

/// 运算符重载函数的运算符。
const Operator = struct {
    /// 运算符第一个叶子，作为 `DeclBase.identifier_pos`。
    node: *const common.GreenNode,
    /// 运算符起始字节偏移。
    start: u32,
    /// 运算符源码文本：`+`、`[]`、`()` 等。
    text: []const u8,
    /// 运算符的 `std.ast.TokenKind` 线格式数值。
    kind: u16,
};

/// 取 `operator func` 的运算符。
///
/// 运算符是 `kw_func` 之后的第一个非平凡叶子，`[]` 与 `()` 由相邻的两个叶子组成。
/// 参考实现的 `SkipAndReturnOverloadingOperator`（`ParseDecl.cpp`）把 `[]` / `()` 合成一个
/// 记号，`funcDecl->op` 取开括号的种类；普通函数返回 `null`。
fn findOperator(ctx: *Ctx, sig: Sig) ctx_mod.Error!?Operator {
    if (ctx.findSig(sig.node, sig.start, .kw_operator) == null) return null;
    const children = sig.node.children();
    var cursor = sig.start;
    var index: usize = 0;
    while (index < children.len and children[index].kind != .kw_func) : (index += 1) {
        cursor += children[index].text_len;
    }
    if (index == children.len) return null;
    cursor += children[index].text_len;
    index += 1;

    while (index < children.len) : (index += 1) {
        const child = children[index];
        if (ctx_mod.isTrivia(child.kind)) {
            cursor += child.text_len;
            continue;
        }
        // 普通函数：`func` 之后是名字。
        if (child.kind == .identifier or !token.isTokenKind(child.kind)) return null;
        const start = cursor;
        cursor += child.text_len;
        index += 1;
        // `[]` / `()`：相邻两个叶子，种类取开括号。
        if (child.kind == .l_square or child.kind == .l_paren) {
            while (index < children.len and ctx_mod.isTrivia(children[index].kind)) : (index += 1) {
                cursor += children[index].text_len;
            }
            if (index == children.len) return null;
            cursor += children[index].text_len;
        }
        return .{ .node = child, .start = start, .text = try ctx.textSlice(start, cursor), .kind = try token.cjKind(child.kind) };
    }
    return null;
}

/// 编码 `FuncBody`；`generic` 为 `null` 时沿用 `sig` 自身的类型形参列表。
pub fn encodeFuncBody(ctx: *Ctx, sig: Sig, params: ?Sig, arrow: ?Sig, ret_type: ?Sig, body: ?Sig, generic: ?Sig) ctx_mod.Error!ast.FuncBody {
    // `{ => ... }` 这类零形参 lambda 没有形参列表节点；仓颉侧 `generateFuncParams` 要求
    // `FuncBody.param_list` 非空，因此始终写入一张（可能没有括号位置的）空列表。
    const param_list = if (params) |p| try encodeFuncParamList(ctx, p) else try encodeEmptyFuncParamList(ctx, sig);
    const colon = ctx.findSig(sig.node, sig.start, .colon);
    const generic_sig = generic orelse ctx.findSig(sig.node, sig.start, .type_parameter_list);

    const ret = if (ret_type) |r| if (type_mod.firstTypeSig(ctx, r)) |t| try type_mod.encodeType(ctx, t) else null else null;
    const body_block = if (body) |blk| try expr.encodeBlockTable(ctx, blk) else null;
    const where = ctx.findSig(sig.node, sig.start, .where_clause);
    const generic_table = if (generic_sig) |g| try encodeGeneric(ctx, g, where) else null;
    const base = try encode_mod.encodeNodeBase(ctx, "func_body", sig.start, sig.end());
    return ctx.builder.writeTable(ast.FuncBody, .{
        .base = base,
        .param_list = param_list,
        .arrow_pos = if (arrow) |p| try ctx.pos(p.start) else null,
        .colon_pos = if (colon) |p| try ctx.pos(p.start) else null,
        .ret_type = ret,
        .has_body = body_block != null,
        .body = body_block,
        .generic = generic_table,
    });
}

fn encodeFuncParamList(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.FuncParamList {
    const l = ctx.findSig(sig.node, sig.start, .l_paren);
    const r = ctx.findSig(sig.node, sig.start, .r_paren);
    var collected: std.ArrayListUnmanaged(ctx_mod.ListItem) = .empty;
    defer collected.deinit(ctx.gpa);
    try ctx.collectListItems(sig.node, sig.start, isFuncParamKind, null, &collected);

    var params: std.ArrayListUnmanaged(ast.FuncParam) = .empty;
    defer params.deinit(ctx.gpa);
    for (collected.items) |item| {
        try params.append(ctx.gpa, try encodeFuncParam(ctx, item.sig, item.comma));
    }
    const param_items = try ctx_mod.takeList(ctx, ast.FuncParam, &params);
    defer if (param_items) |slice| ctx.gpa.free(slice);

    const base = try encode_mod.encodeNodeBase(ctx, "func_param_list", sig.start, sig.end());
    return ctx.builder.writeTable(ast.FuncParamList, .{
        .base = base,
        .left_paren_pos = if (l) |p| try ctx.pos(p.start) else null,
        .params = param_items,
        .right_paren_pos = if (r) |p| try ctx.pos(p.start) else null,
    });
}

/// 没有形参列表节点的函数体（零形参 lambda）写入的空形参表，位置取函数体节点起点。
fn encodeEmptyFuncParamList(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.FuncParamList {
    const base = try encode_mod.encodeNodeBase(ctx, "func_param_list", sig.start, sig.start);
    return ctx.builder.writeTable(ast.FuncParamList, .{ .base = base });
}

/// 编码单个形参；`comma` 是紧随其后的逗号位置。
pub fn encodeFuncParam(ctx: *Ctx, sig: Sig, comma: ?ast.Position) ctx_mod.Error!ast.FuncParam {
    // 形参名可以是 `_`（CST 里是 `wildcard` 而不是 `identifier`）。
    const ident = ctx.findSig(sig.node, sig.start, .identifier) orelse
        ctx.findSig(sig.node, sig.start, .wildcard) orelse return error.MalformedNode;
    const colon = ctx.findSig(sig.node, sig.start, .colon);
    const type_sig = type_mod.firstTypeSig(ctx, sig);
    const kw_var = ctx.findSig(sig.node, sig.start, .kw_var);
    const kw_let = ctx.findSig(sig.node, sig.start, .kw_let);
    const bang = ctx.findSig(sig.node, sig.start, .not);
    const has_let_or_var = kw_var != null or kw_let != null;

    const var_decl = try encodeVarDeclTable(ctx, ident, .{
        .type_sig = type_sig,
        .colon = colon,
        .keyword = kw_var orelse kw_let,
        .is_var = kw_var != null,
    });
    const assignment = if (expr.firstExprSig(ctx, sig)) |v| try expr.encodeExpr(ctx, v) else null;
    const base = try encode_mod.encodeNodeBase(ctx, "func_param", sig.start, sig.end());
    return ctx.builder.writeTable(ast.FuncParam, .{
        .nodeBase = base,
        .base = var_decl,
        .colon_pos = if (colon) |p| try ctx.pos(p.start) else null,
        .assignment = assignment,
        .comma_pos = comma,
        .is_named_param = true,
        .is_member_param = has_let_or_var,
        .not_mark_pos = if (bang) |p| try ctx.pos(p.start) else null,
        .has_let_or_var = has_let_or_var,
    });
}

fn encodeFuncParamDecl(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Decl {
    const param = try encodeFuncParam(ctx, sig, null);
    const base = try encodeDeclBase(ctx, "func_param", sig);
    return ctx.builder.writeTable(ast.Decl, .{ .base = base, .decl_type = .{ .FUNC_PARAM = param } });
}

fn encodeMacroExpandParamDecl(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Decl {
    const at = ctx.findSig(sig.node, sig.start, .at) orelse ctx.findSig(sig.node, sig.start, .at_excl);
    const base_param = try encodeFuncParam(ctx, sig, null);
    const invocation: ?ast.MacroInvocation = if (at) |at_sig| blk: {
        var path = try collectMacroPath(ctx, sig);
        defer path.deinit(ctx.gpa);
        break :blk try encodeMacroInvocation(ctx, sig, at_sig, path, findNestedDeclSig(ctx, sig));
    } else null;
    const base = try encodeDeclBase(ctx, "macro_expand_param", sig);
    const variant = try ctx.builder.writeTable(ast.MacroExpandParam, .{ .base = base_param, .invocation = invocation });
    return ctx.builder.writeTable(ast.Decl, .{ .base = base, .decl_type = .{ .MACRO_EXPAND_PARAM = variant } });
}

/// 宏调用节点下被修饰的声明子节点；带括号的调用没有该子节点，返回 `null`。
fn findNestedDeclSig(ctx: *Ctx, sig: Sig) ?Sig {
    _ = ctx;
    var cursor = sig.start;
    for (sig.node.children()) |child| {
        const child_sig: Sig = .{ .node = child, .start = cursor, .index = 0 };
        cursor += child.text_len;
        if (isDeclKind(child.kind)) return child_sig;
    }
    return null;
}

fn encodeMacroExpandDecl(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Decl {
    const at = ctx.findSig(sig.node, sig.start, .at) orelse ctx.findSig(sig.node, sig.start, .at_excl) orelse return error.MalformedNode;
    var path = try collectMacroPath(ctx, sig);
    defer path.deinit(ctx.gpa);
    const input_decl = findNestedDeclSig(ctx, sig);
    const invocation = try encodeMacroInvocation(ctx, sig, at, path, input_decl);
    const base = try encodeDeclBase(ctx, "macro_expand_decl", sig);
    const variant = try ctx.builder.writeTable(ast.MacroExpandDecl, .{ .base = base, .invocation = invocation });
    return ctx.builder.writeTable(ast.Decl, .{ .base = base, .decl_type = .{ .MACRO_EXPAND_DECL = variant } });
}

fn encodeNominal(ctx: *Ctx, sig: Sig, comptime which: enum { class_decl, interface_decl, struct_decl }) ctx_mod.Error!ast.Decl {
    const body_kind: SyntaxKind = switch (which) {
        .class_decl => .class_body,
        .interface_decl => .interface_body,
        .struct_decl => .struct_body,
    };
    const body = ctx.findSig(sig.node, sig.start, body_kind) orelse return error.MalformedNode;
    const upper = ctx.findSig(sig.node, sig.start, .upperbound);
    var supers: std.ArrayListUnmanaged(ast.Type) = .empty;
    defer supers.deinit(ctx.gpa);
    // `<:` 之后的类型是上界列表，`&` 与逗号都记在前一个类型上。
    var collected: std.ArrayListUnmanaged(ctx_mod.ListItem) = .empty;
    defer collected.deinit(ctx.gpa);
    try ctx.collectListItems(sig.node, sig.start, type_mod.isTypeKind, .upperbound, &collected);
    for (collected.items) |item| {
        try supers.append(ctx.gpa, try type_mod.encodeTypeOpt(ctx, item.sig, .{ .comma = item.comma, .bit_and = item.bit_and }));
    }
    const ast_kind = switch (which) {
        .class_decl => "class_decl",
        .interface_decl => "interface_decl",
        .struct_decl => "struct_decl",
    };
    const body_ast_kind: []const u8 = switch (which) {
        .class_decl => "class_body",
        .interface_decl => "interface_body",
        .struct_decl => "struct_body",
    };
    const super_items = try ctx_mod.takeList(ctx, ast.Type, &supers);
    defer if (super_items) |slice| ctx.gpa.free(slice);
    const upper_pos = if (upper) |p| try ctx.pos(p.start) else null;
    const base = try encodeDeclBase(ctx, ast_kind, sig);
    const own_body = try encodeBody(ctx, body, body_ast_kind);

    switch (which) {
        .class_decl => {
            const decl = try ctx.builder.writeTable(ast.ClassDecl, .{
                .base = base,
                .upper_bound_pos = upper_pos,
                .super_types = super_items,
                .body = own_body.class,
            });
            return ctx.builder.writeTable(ast.Decl, .{ .base = base, .decl_type = .{ .CLASS_DECL = decl } });
        },
        .interface_decl => {
            const decl = try ctx.builder.writeTable(ast.InterfaceDecl, .{
                .base = base,
                .upper_bound_pos = upper_pos,
                .super_types = super_items,
                .body = own_body.interface,
            });
            return ctx.builder.writeTable(ast.Decl, .{ .base = base, .decl_type = .{ .INTERFACE_DECL = decl } });
        },
        .struct_decl => {
            const generic = ctx.findSig(sig.node, sig.start, .type_parameter_list);
            const where = ctx.findSig(sig.node, sig.start, .where_clause);
            const generic_table = if (generic) |g| try encodeGeneric(ctx, g, where) else null;
            const decl = try ctx.builder.writeTable(ast.StructDecl, .{
                .base = base,
                .body = own_body.struct_body,
                .upper_bound_pos = upper_pos,
                .super_types = super_items,
                .generic = generic_table,
            });
            return ctx.builder.writeTable(ast.Decl, .{ .base = base, .decl_type = .{ .STRUCT_DECL = decl } });
        },
    }
}

/// `class_body` / `interface_body` / `struct_body` 三张表字段相同，按 `which` 选择类型。
fn encodeBody(ctx: *Ctx, sig: Sig, ast_kind: []const u8) ctx_mod.Error!union(enum) {
    class: ast.ClassBody,
    interface: ast.InterfaceBody,
    struct_body: ast.StructBody,
} {
    const l = ctx.findSig(sig.node, sig.start, .l_curl);
    const r = ctx.findSig(sig.node, sig.start, .r_curl);
    var decls: std.ArrayListUnmanaged(ast.Decl) = .empty;
    defer decls.deinit(ctx.gpa);
    var cursor = sig.start;
    for (sig.node.children()) |child| {
        if (isDeclKind(child.kind)) {
            try decls.append(ctx.gpa, try encodeDecl(ctx, .{ .node = child, .start = cursor, .index = 0 }));
        }
        cursor += child.text_len;
    }
    const decl_items = try ctx_mod.takeList(ctx, ast.Decl, &decls);
    defer if (decl_items) |slice| ctx.gpa.free(slice);
    const base = try encode_mod.encodeNodeBase(ctx, ast_kind, sig.start, sig.end());
    const left = if (l) |p| try ctx.pos(p.start) else null;
    const right = if (r) |p| try ctx.pos(p.start) else null;

    if (std.mem.eql(u8, ast_kind, "class_body")) {
        return .{ .class = try ctx.builder.writeTable(ast.ClassBody, .{
            .base = base,
            .left_curl_pos = left,
            .decls = decl_items,
            .right_curl_pos = right,
        }) };
    }
    if (std.mem.eql(u8, ast_kind, "interface_body")) {
        return .{ .interface = try ctx.builder.writeTable(ast.InterfaceBody, .{
            .base = base,
            .left_curl_pos = left,
            .decls = decl_items,
            .right_curl_pos = right,
        }) };
    }
    return .{ .struct_body = try ctx.builder.writeTable(ast.StructBody, .{
        .base = base,
        .left_curl_pos = left,
        .decls = decl_items,
        .right_curl_pos = right,
    }) };
}

fn encodeEnum(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Decl {
    const body = ctx.findSig(sig.node, sig.start, .enum_body) orelse return error.MalformedNode;
    const l = ctx.findSig(body.node, body.start, .l_curl);
    const r = ctx.findSig(body.node, body.start, .r_curl);
    const upper = ctx.findSig(sig.node, sig.start, .upperbound);
    const ellipsis = ctx.findSig(body.node, body.start, .ellipsis);
    var constructors: std.ArrayListUnmanaged(ast.Decl) = .empty;
    defer constructors.deinit(ctx.gpa);
    var members: std.ArrayListUnmanaged(ast.Decl) = .empty;
    defer members.deinit(ctx.gpa);
    var bars: std.ArrayListUnmanaged(ast.Position) = .empty;
    defer bars.deinit(ctx.gpa);
    var cursor = body.start;
    for (body.node.children()) |child| {
        if (child.kind == .bit_or) {
            try bars.append(ctx.gpa, try ctx.pos(cursor));
        } else if (child.kind == .enum_constructor) {
            try constructors.append(ctx.gpa, try encodeDecl(ctx, .{ .node = child, .start = cursor, .index = 0 }));
        } else if (isDeclKind(child.kind)) {
            try members.append(ctx.gpa, try encodeDecl(ctx, .{ .node = child, .start = cursor, .index = 0 }));
        }
        cursor += child.text_len;
    }
    const has_arguments = constructors.items.len > 0;
    // `<:` 之后的父接口列表，`&` 记在前一个类型上（`parse_decl.cj` 的 `createEnumDecl`）。
    var supers: std.ArrayListUnmanaged(ast.Type) = .empty;
    defer supers.deinit(ctx.gpa);
    var collected: std.ArrayListUnmanaged(ctx_mod.ListItem) = .empty;
    defer collected.deinit(ctx.gpa);
    try ctx.collectListItems(sig.node, sig.start, type_mod.isTypeKind, .upperbound, &collected);
    for (collected.items) |item| {
        try supers.append(ctx.gpa, try type_mod.encodeTypeOpt(ctx, item.sig, .{ .comma = item.comma, .bit_and = item.bit_and }));
    }
    const constructor_items = try ctx_mod.takeList(ctx, ast.Decl, &constructors);
    defer if (constructor_items) |slice| ctx.gpa.free(slice);
    const member_items = try ctx_mod.takeList(ctx, ast.Decl, &members);
    defer if (member_items) |slice| ctx.gpa.free(slice);
    const bar_items = try ctx_mod.takeList(ctx, ast.Position, &bars);
    defer if (bar_items) |slice| ctx.gpa.free(slice);
    const super_items = try ctx_mod.takeList(ctx, ast.Type, &supers);
    defer if (super_items) |slice| ctx.gpa.free(slice);

    const base = try encodeDeclBase(ctx, "enum_decl", sig);
    const decl = try ctx.builder.writeTable(ast.EnumDecl, .{
        .base = base,
        .has_arguments = has_arguments,
        .left_curl_pos = if (l) |p| try ctx.pos(p.start) else null,
        .constructors = constructor_items,
        .bit_or_pos_vec = bar_items,
        .members = member_items,
        .right_curl_pos = if (r) |p| try ctx.pos(p.start) else null,
        .upper_bound_pos = if (upper) |p| try ctx.pos(p.start) else null,
        .super_interface_types = super_items,
        .hasEllipsis = ellipsis != null,
        .ellipsis_pos = if (ellipsis) |p| try ctx.pos(p.start) else null,
    });
    return ctx.builder.writeTable(ast.Decl, .{ .base = base, .decl_type = .{ .ENUM_DECL = decl } });
}

fn encodeExtend(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Decl {
    const l = ctx.findSig(sig.node, sig.start, .l_curl);
    const r = ctx.findSig(sig.node, sig.start, .r_curl);
    const where = ctx.findSig(sig.node, sig.start, .kw_where);
    const upper = ctx.findSig(sig.node, sig.start, .upperbound);
    var extended: ?Sig = null;
    var interfaces: std.ArrayListUnmanaged(ast.Type) = .empty;
    defer interfaces.deinit(ctx.gpa);
    var members: std.ArrayListUnmanaged(ast.Decl) = .empty;
    defer members.deinit(ctx.gpa);
    var seen_upper = false;
    var cursor = sig.start;
    for (sig.node.children()) |child| {
        const child_sig: Sig = .{ .node = child, .start = cursor, .index = 0 };
        if (child.kind == .upperbound) {
            seen_upper = true;
        } else if (type_mod.isTypeKind(child.kind) and !seen_upper and extended == null) {
            extended = child_sig;
        } else if (isDeclKind(child.kind)) {
            try members.append(ctx.gpa, try encodeDecl(ctx, child_sig));
        }
        cursor += child.text_len;
    }
    if (extended == null) return error.MalformedNode;

    // `<:` 之后的接口列表，`&` 记在前一个类型上（`parse_decl.cj` 的 `createExtendDecl`）。
    var collected: std.ArrayListUnmanaged(ctx_mod.ListItem) = .empty;
    defer collected.deinit(ctx.gpa);
    try ctx.collectListItems(sig.node, sig.start, type_mod.isTypeKind, .upperbound, &collected);
    for (collected.items) |item| {
        try interfaces.append(ctx.gpa, try type_mod.encodeTypeOpt(ctx, item.sig, .{ .comma = item.comma, .bit_and = item.bit_and }));
    }

    const extended_type = try type_mod.encodeType(ctx, extended.?);
    const interface_items = try ctx_mod.takeList(ctx, ast.Type, &interfaces);
    defer if (interface_items) |slice| ctx.gpa.free(slice);
    const member_items = try ctx_mod.takeList(ctx, ast.Decl, &members);
    defer if (member_items) |slice| ctx.gpa.free(slice);

    const base = try encodeDeclBase(ctx, "extend_decl", sig);
    const decl = try ctx.builder.writeTable(ast.ExtendDecl, .{
        .base = base,
        .extended_type = extended_type,
        .upper_bound_pos = if (upper) |p| try ctx.pos(p.start) else null,
        .interfaces = interface_items,
        .where_pos = if (where) |p| try ctx.pos(p.start) else null,
        .left_curl_pos = if (l) |p| try ctx.pos(p.start) else null,
        .members = member_items,
        .right_curl_pos = if (r) |p| try ctx.pos(p.start) else null,
    });
    return ctx.builder.writeTable(ast.Decl, .{ .base = base, .decl_type = .{ .EXTEND_DECL = decl } });
}

fn encodeTypeAlias(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Decl {
    const assign = ctx.findSig(sig.node, sig.start, .assign);
    const target = type_mod.firstTypeSig(ctx, sig) orelse return error.MalformedNode;
    const target_type = try type_mod.encodeType(ctx, target);
    const base = try encodeDeclBase(ctx, "type_alias_decl", sig);
    const decl = try ctx.builder.writeTable(ast.TypeAliasDecl, .{
        .base = base,
        .assign_pos = if (assign) |p| try ctx.pos(p.start) else null,
        .type = target_type,
    });
    return ctx.builder.writeTable(ast.Decl, .{ .base = base, .decl_type = .{ .TYPE_ALIAS_DECL = decl } });
}

fn encodePrimaryCtor(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Decl {
    const params = ctx.findSig(sig.node, sig.start, .func_param_list);
    const body = ctx.findSig(sig.node, sig.start, .block);
    const func_body = try encodeFuncBody(ctx, sig, params, null, null, body, null);
    const base = try encodeDeclBase(ctx, "primary_ctor_decl", sig);
    const decl = try ctx.builder.writeTable(ast.PrimaryCtorDecl, .{ .base = base, .func_body = func_body });
    return ctx.builder.writeTable(ast.Decl, .{ .base = base, .decl_type = .{ .PRIMARY_CTOR_DECL = decl } });
}

fn encodeProp(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Decl {
    const l = ctx.findSig(sig.node, sig.start, .l_curl);
    const r = ctx.findSig(sig.node, sig.start, .r_curl);
    const var_decl = try encodeVarDeclTable(ctx, ctx.findSig(sig.node, sig.start, .identifier) orelse return error.MalformedNode, .{});
    var getters: std.ArrayListUnmanaged(ast.FuncDecl) = .empty;
    defer getters.deinit(ctx.gpa);
    var setters: std.ArrayListUnmanaged(ast.FuncDecl) = .empty;
    defer setters.deinit(ctx.gpa);
    var cursor = sig.start;
    for (sig.node.children()) |child| {
        const child_sig: Sig = .{ .node = child, .start = cursor, .index = 0 };
        if (child.kind == .prop_getter) {
            try getters.append(ctx.gpa, try encodeFuncDeclValue(ctx, child_sig));
        } else if (child.kind == .prop_setter) {
            try setters.append(ctx.gpa, try encodeFuncDeclValue(ctx, child_sig));
        }
        cursor += child.text_len;
    }
    const getter_items = try ctx_mod.takeList(ctx, ast.FuncDecl, &getters);
    defer if (getter_items) |slice| ctx.gpa.free(slice);
    const setter_items = try ctx_mod.takeList(ctx, ast.FuncDecl, &setters);
    defer if (setter_items) |slice| ctx.gpa.free(slice);

    const base = try encodeDeclBase(ctx, "prop_decl", sig);
    const decl = try ctx.builder.writeTable(ast.PropDecl, .{
        .base = var_decl,
        .left_curl_pos = if (l) |p| try ctx.pos(p.start) else null,
        .getters = getter_items,
        .setters = setter_items,
        .right_curl_pos = if (r) |p| try ctx.pos(p.start) else null,
    });
    return ctx.builder.writeTable(ast.Decl, .{ .base = base, .decl_type = .{ .PROP_DECL = decl } });
}

/// 编码属性访问器：`FuncDecl` 表本身（`PropDecl.getters` 的元素类型）。
fn encodeFuncDeclValue(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.FuncDecl {
    const params = ctx.findSig(sig.node, sig.start, .func_param_list);
    const arrow = ctx.findSig(sig.node, sig.start, .double_arrow);
    const ret_type = ctx.findSig(sig.node, sig.start, .ret_type);
    const body = ctx.findSig(sig.node, sig.start, .block);
    const generic = ctx.findSig(sig.node, sig.start, .type_parameter_list);
    const func_body = try encodeFuncBody(ctx, sig, params, arrow, ret_type, body, generic);
    const l_paren = if (params) |p| ctx.findSig(p.node, p.start, .l_paren) else null;
    const r_paren = if (params) |p| ctx.findSig(p.node, p.start, .r_paren) else null;
    const base = try encodeDeclBase(ctx, "func_decl", sig);
    return ctx.builder.writeTable(ast.FuncDecl, .{
        .base = base,
        .left_paren_pos = if (l_paren) |p| try ctx.pos(p.start) else null,
        .right_paren_pos = if (r_paren) |p| try ctx.pos(p.start) else null,
        .func_body = func_body,
        .is_setter = sig.node.kind == .prop_setter,
        .is_getter = sig.node.kind == .prop_getter,
        .op_kind = token.illegal_kind,
    });
}

/// 编码 `Generic`：尖括号内的类型形参表与 `where` 子句的约束列表。
///
/// `sig` 是 `type_parameter_list`，约束来自与之并列的 `where_clause`：参考实现把两者都
/// 写进 `FuncBody.generic` / `DeclBase.generic` 的 `genericConstraints`（`NodeSerialization.cpp`
/// 的 `SerializeGeneric`），读端逐条还原（`parse_decl.cj` 的 `generateGenericInfo`）。
fn encodeGeneric(ctx: *Ctx, sig: Sig, where: ?Sig) ctx_mod.Error!ast.Generic {
    const l = ctx.findSig(sig.node, sig.start, .less);
    const r = ctx.findSig(sig.node, sig.start, .greater);
    var collected: std.ArrayListUnmanaged(ctx_mod.ListItem) = .empty;
    defer collected.deinit(ctx.gpa);
    try ctx.collectListItems(sig.node, sig.start, isTypeParameterKind, null, &collected);

    var params: std.ArrayListUnmanaged(ast.GenericParamDecl) = .empty;
    defer params.deinit(ctx.gpa);
    for (collected.items) |item| {
        try params.append(ctx.gpa, try encodeGenericParam(ctx, item.sig, item.comma));
    }
    var constraints: std.ArrayListUnmanaged(ast.GenericConstraint) = .empty;
    defer constraints.deinit(ctx.gpa);
    if (where) |clause| try encodeGenericConstraints(ctx, clause, &constraints);

    const param_items = try ctx_mod.takeList(ctx, ast.GenericParamDecl, &params);
    defer if (param_items) |slice| ctx.gpa.free(slice);
    const constraint_items = try ctx_mod.takeList(ctx, ast.GenericConstraint, &constraints);
    defer if (constraint_items) |slice| ctx.gpa.free(slice);

    return ctx.builder.writeTable(ast.Generic, .{
        .left_angle_pos = if (l) |p| try ctx.pos(p.start) else null,
        .type_parameters = param_items,
        .right_angle_pos = if (r) |p| try ctx.pos(p.start) else null,
        .generic_constraints = constraint_items,
    });
}

/// 编码 `where` 子句里的全部泛型约束。
///
/// 只有第一条约束带 `where` 关键字位置（`ParseGenericConstraints` 里的 `wherePos`），
/// 分隔逗号记在前一条约束上（同函数的 `ret.back()->commaPos`）。
fn encodeGenericConstraints(ctx: *Ctx, clause: Sig, out: *std.ArrayListUnmanaged(ast.GenericConstraint)) ctx_mod.Error!void {
    var collected: std.ArrayListUnmanaged(ctx_mod.ListItem) = .empty;
    defer collected.deinit(ctx.gpa);
    try ctx.collectListItems(clause.node, clause.start, isGenericConstraintKind, null, &collected);
    for (collected.items, 0..) |item, index| {
        const where_pos = if (index == 0) blk: {
            const keyword = ctx.findSig(clause.node, clause.start, .kw_where) orelse break :blk null;
            break :blk try ctx.pos(keyword.start);
        } else null;
        try out.append(ctx.gpa, try encodeGenericConstraint(ctx, item.sig, where_pos, item.comma));
    }
}

fn encodeGenericParam(ctx: *Ctx, sig: Sig, comma: ?ast.Position) ctx_mod.Error!ast.GenericParamDecl {
    const base = try encodeDeclBase(ctx, "generic_param_decl", sig);
    return ctx.builder.writeTable(ast.GenericParamDecl, .{ .base = base, .comma_pos = comma });
}

fn encodeGenericConstraint(ctx: *Ctx, sig: Sig, where_pos: ?ast.Position, comma: ?ast.Position) ctx_mod.Error!ast.GenericConstraint {
    const operator = ctx.findSig(sig.node, sig.start, .upperbound);
    var subject: ?Sig = null;
    var bound_sigs: std.ArrayListUnmanaged(Sig) = .empty;
    defer bound_sigs.deinit(ctx.gpa);
    var bars: std.ArrayListUnmanaged(ast.Position) = .empty;
    defer bars.deinit(ctx.gpa);
    var seen_operator = false;
    var cursor = sig.start;
    for (sig.node.children()) |child| {
        const child_sig: Sig = .{ .node = child, .start = cursor, .index = 0 };
        if (child.kind == .upperbound) {
            seen_operator = true;
        } else if (child.kind == .bit_and) {
            try bars.append(ctx.gpa, try ctx.pos(cursor));
        } else if (type_mod.isTypeKind(child.kind)) {
            if (!seen_operator and subject == null) {
                subject = child_sig;
            } else {
                try bound_sigs.append(ctx.gpa, child_sig);
            }
        }
        cursor += child.text_len;
    }
    if (subject == null) return error.MalformedNode;

    // `&` 记在前一个上界类型上（参考实现的 `type->bitAndPos`），同时填独立的
    // `bit_and_pos_vec`：读端两条路径都读（`GenericConstraint.toTokens`）。
    var bounds: std.ArrayListUnmanaged(ast.Type) = .empty;
    defer bounds.deinit(ctx.gpa);
    for (bound_sigs.items, 0..) |bound, index| {
        const bit_and = if (index < bars.items.len) bars.items[index] else null;
        try bounds.append(ctx.gpa, try type_mod.encodeTypeOpt(ctx, bound, .{ .bit_and = bit_and }));
    }

    const subject_type = try type_mod.encodeRefType(ctx, subject.?);
    const bound_items = try ctx_mod.takeList(ctx, ast.Type, &bounds);
    defer if (bound_items) |slice| ctx.gpa.free(slice);
    const bar_items = try ctx_mod.takeList(ctx, ast.Position, &bars);
    defer if (bar_items) |slice| ctx.gpa.free(slice);

    const base = try encode_mod.encodeNodeBase(ctx, "generic_constraint", sig.start, sig.end());
    return ctx.builder.writeTable(ast.GenericConstraint, .{
        .base = base,
        .where_pos = where_pos,
        .type = subject_type,
        .operator_pos = if (operator) |p| try ctx.pos(p.start) else null,
        .upper_bound = bound_items,
        .bit_and_pos_vec = bar_items,
        .comma_pos = comma,
    });
}

/// 编码注解。
///
/// 方括号内的内容按注解名称区分：`@Attribute[...]` 的属性写入 `attrs`（字符串），其它注解的
/// 实参写入 `args`；`@When[...]` 的条件表达式同时写入 `condExpr`。
pub fn encodeAnnotation(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Annotation {
    const at = ctx.findSig(sig.node, sig.start, .at) orelse ctx.findSig(sig.node, sig.start, .at_excl);
    const ident = ctx.findSig(sig.node, sig.start, .identifier);
    const input = ctx.findSig(sig.node, sig.start, .macro_input);
    const ident_text = if (ident) |id| id.node.tokenText() orelse return error.MalformedNode else "";
    const collect_attrs = std.mem.eql(u8, ident_text, "Attribute");
    const collect_cond = std.mem.eql(u8, ident_text, "When");

    var args: std.ArrayListUnmanaged(ast.FuncArg) = .empty;
    defer args.deinit(ctx.gpa);
    var attrs: std.ArrayListUnmanaged([]const u8) = .empty;
    defer attrs.deinit(ctx.gpa);
    var leaves: std.ArrayListUnmanaged(Sig) = .empty;
    defer leaves.deinit(ctx.gpa);
    var left_square: ?ast.Position = null;
    var right_square: ?ast.Position = null;
    var cond_expr: ?ast.Expr = null;
    var collected: std.ArrayListUnmanaged(ctx_mod.ListItem) = .empty;
    defer collected.deinit(ctx.gpa);
    try ctx.collectListItems(sig.node, sig.start, isFuncArgKind, null, &collected);

    for (collected.items) |item| {
        if (collect_attrs) {
            leaves.clearRetainingCapacity();
            try token.collectLeafSigs(ctx, item.sig, &leaves);
            for (leaves.items) |leaf| {
                try attrs.append(ctx.gpa, try ctx.nodeText(leaf.node, leaf.start));
            }
        } else {
            try args.append(ctx.gpa, try expr.encodeFuncArg(ctx, item.sig, item.comma));
            if (collect_cond and cond_expr == null) {
                const value = expr.firstExprSig(ctx, item.sig) orelse return error.MalformedNode;
                cond_expr = try expr.encodeExpr(ctx, value);
            }
        }
    }

    var cursor = sig.start;
    for (sig.node.children()) |child| {
        if (child.kind == .l_square) {
            left_square = try ctx.pos(cursor);
        } else if (child.kind == .r_square) {
            right_square = try ctx.pos(cursor);
        }
        cursor += child.text_len;
    }
    if (input) |list| {
        var input_collected: std.ArrayListUnmanaged(ctx_mod.ListItem) = .empty;
        defer input_collected.deinit(ctx.gpa);
        try ctx.collectListItems(list.node, list.start, expr.isExprKind, null, &input_collected);
        for (input_collected.items) |item| {
            try args.append(ctx.gpa, try expr.encodeFuncArg(ctx, item.sig, item.comma));
        }
    }

    const arg_items = try ctx_mod.takeList(ctx, ast.FuncArg, &args);
    defer if (arg_items) |slice| ctx.gpa.free(slice);
    const attr_items = try ctx_mod.takeList(ctx, []const u8, &attrs);
    defer if (attr_items) |slice| ctx.gpa.free(slice);

    const base = try encode_mod.encodeNodeBase(ctx, "annotation", sig.start, sig.end());
    return ctx.builder.writeTable(ast.Annotation, .{
        .base = base,
        .identPos = if (ident) |id| try ctx.pos(id.start) else null,
        .identifier = if (ident != null) ident_text else null,
        .args = arg_items,
        .attrs = attr_items,
        .condExpr = cond_expr,
        .left_square_pos = left_square,
        .right_square_pos = right_square,
        .is_compile_time_visible = if (at) |a| a.node.kind == .at_excl else false,
    });
}

/// 编码 `MacroInvocation`。
///
/// `path` 是 `@`/`@!` 之后的点分宏名；`input_decl` 是注解式调用所修饰的声明（不带括号的
/// `@M decl` 形式），带括号的调用传 `null`，输入词法单元取 `macro_input` 子节点。
pub fn encodeMacroInvocation(ctx: *Ctx, sig: Sig, at: Sig, path: MacroPath, input_decl: ?Sig) ctx_mod.Error!ast.MacroInvocation {
    if (path.segments.len == 0) return error.MalformedNode;
    const attrs_node = ctx.findSig(sig.node, sig.start, .macro_attributes);
    const input = ctx.findSig(sig.node, sig.start, .macro_input);
    const full_name = try path.fullName(ctx);
    defer ctx.gpa.free(full_name);

    var attrs: std.ArrayListUnmanaged(ast.Token) = .empty;
    defer attrs.deinit(ctx.gpa);
    var args: std.ArrayListUnmanaged(ast.Token) = .empty;
    defer args.deinit(ctx.gpa);
    var left_square: ?ast.Position = null;
    var right_square: ?ast.Position = null;
    var left_paren: ?ast.Position = null;
    var right_paren: ?ast.Position = null;

    if (attrs_node) |list| {
        var cursor = list.start;
        for (list.node.children()) |child| {
            if (child.kind == .l_square) {
                left_square = try ctx.pos(cursor);
            } else if (child.kind == .r_square) {
                right_square = try ctx.pos(cursor);
            } else if (!ctx_mod.isTrivia(child.kind) and child.kind != .comma) {
                try attrs.append(ctx.gpa, try token.encodeToken(ctx, .{ .node = child, .start = cursor, .index = 0 }));
            }
            cursor += child.text_len;
        }
    }
    if (input) |list| {
        var cursor = list.start;
        for (list.node.children()) |child| {
            if (child.kind == .l_paren) {
                left_paren = try ctx.pos(cursor);
            } else if (child.kind == .r_paren) {
                right_paren = try ctx.pos(cursor);
            } else if (!ctx_mod.isTrivia(child.kind)) {
                try args.append(ctx.gpa, try token.encodeToken(ctx, .{ .node = child, .start = cursor, .index = 0 }));
            }
            cursor += child.text_len;
        }
    }

    // 不带括号的注解式调用：参考实现把被修饰声明的全部词法单元作为 `args`，并把该声明本身
    // 写入 `decl`；仓颉侧据此还原 `macroInputDecl`。
    var input_args: std.ArrayListUnmanaged(Sig) = .empty;
    defer input_args.deinit(ctx.gpa);
    const encoded_decl: ?ast.Decl = if (input_decl) |decl_sig| blk: {
        try token.collectLeafSigs(ctx, decl_sig, &input_args);
        for (input_args.items) |item| {
            try args.append(ctx.gpa, try token.encodeToken(ctx, item));
        }
        break :blk try encodeDecl(ctx, decl_sig);
    } else null;

    const attr_items = try ctx_mod.takeList(ctx, ast.Token, &attrs);
    defer if (attr_items) |slice| ctx.gpa.free(slice);
    const arg_items = try ctx_mod.takeList(ctx, ast.Token, &args);
    defer if (arg_items) |slice| ctx.gpa.free(slice);
    const last_segment = path.last();

    return ctx.builder.writeTable(ast.MacroInvocation, .{
        .fullName = full_name,
        .identifier = if (last_segment) |id| id.node.tokenText() orelse return error.MalformedNode else null,
        .identifierPos = if (last_segment) |id| try ctx.pos(id.start) else null,
        .leftSquarePos = left_square,
        .rightSquarePos = right_square,
        .leftParenPos = left_paren,
        .rightParenPos = right_paren,
        .atPos = try ctx.pos(at.start),
        .attrs = attr_items,
        .args = arg_items,
        .decl = encoded_decl,
        .hasParenthesis = input != null,
        .is_compile_time_visible = at.node.kind == .at_excl,
    });
}

/// `@`/`@!` 之后的点分宏名：各段标识符与段间点号，按源码顺序排列。
pub const MacroPath = struct {
    /// 各段标识符。
    segments: []const Sig,
    /// 段间点号，数量为 `segments.len - 1`。
    dots: []const Sig,

    /// 最后一段标识符。
    pub fn last(self: MacroPath) ?Sig {
        return if (self.segments.len == 0) null else self.segments[self.segments.len - 1];
    }

    /// 用 `.` 拼接的全名；返回值由 `ctx.gpa` 分配，调用方负责释放。
    pub fn fullName(self: MacroPath, ctx: *Ctx) ctx_mod.Error![]u8 {
        var out: std.ArrayListUnmanaged(u8) = .empty;
        errdefer out.deinit(ctx.gpa);
        for (self.segments, 0..) |segment, index| {
            if (index != 0) try out.append(ctx.gpa, '.');
            try out.appendSlice(ctx.gpa, segment.node.tokenText() orelse return error.MalformedNode);
        }
        return out.toOwnedSlice(ctx.gpa);
    }

    /// 释放各段切片。
    pub fn deinit(self: *MacroPath, gpa: std.mem.Allocator) void {
        gpa.free(self.segments);
        gpa.free(self.dots);
        self.* = undefined;
    }
};

/// 从宏调用节点取出点分宏名。
///
/// 注解式调用的宏名以 `identifier` 与 `dot` 叶子直接排列在 `@`/`@!` 之后；也接受
/// `path_expr` 子节点的形式，其内部由 `path_segment` 与 `dot` 组成。
pub fn collectMacroPath(ctx: *Ctx, sig: Sig) ctx_mod.Error!MacroPath {
    var segments: std.ArrayListUnmanaged(Sig) = .empty;
    errdefer segments.deinit(ctx.gpa);
    var dots: std.ArrayListUnmanaged(Sig) = .empty;
    errdefer dots.deinit(ctx.gpa);

    var cursor = sig.start;
    var started = false;
    for (sig.node.children()) |child| {
        const child_sig: Sig = .{ .node = child, .start = cursor, .index = 0 };
        cursor += child.text_len;
        if (child.kind == .at or child.kind == .at_excl) {
            started = true;
            continue;
        }
        if (!started) continue;
        if (ctx_mod.isTrivia(child.kind)) continue;
        if (child.kind == .identifier) {
            try segments.append(ctx.gpa, child_sig);
            continue;
        }
        if (child.kind == .dot) {
            try dots.append(ctx.gpa, child_sig);
            continue;
        }
        if (child.kind == .path_expr) {
            try collectPathExpr(ctx, child_sig, &segments, &dots);
            continue;
        }
        break;
    }

    return .{
        .segments = try segments.toOwnedSlice(ctx.gpa),
        .dots = try dots.toOwnedSlice(ctx.gpa),
    };
}

/// 展开 `path_expr` 子节点中的 `path_segment` 与 `dot`。
fn collectPathExpr(
    ctx: *Ctx,
    sig: Sig,
    segments: *std.ArrayListUnmanaged(Sig),
    dots: *std.ArrayListUnmanaged(Sig),
) ctx_mod.Error!void {
    var cursor = sig.start;
    for (sig.node.children()) |child| {
        const child_sig: Sig = .{ .node = child, .start = cursor, .index = 0 };
        cursor += child.text_len;
        if (ctx_mod.isTrivia(child.kind)) continue;
        if (child.kind == .path_segment) {
            const id = ctx.findSig(child, cursor - child.text_len, .identifier) orelse return error.MalformedNode;
            try segments.append(ctx.gpa, id);
        } else if (child.kind == .dot) {
            try dots.append(ctx.gpa, child_sig);
        }
    }
}

fn firstKeywordSig(ctx: *Ctx, sig: Sig) ?Sig {
    _ = ctx;
    return ctx_mod.firstSig(sig, isDeclKeyword);
}

fn isDeclKeyword(kind: SyntaxKind) bool {
    return switch (kind) {
        .kw_class, .kw_interface, .kw_struct, .kw_enum, .kw_func, .kw_macro, .kw_var, .kw_let, .kw_const, .kw_type, .kw_extend, .kw_init, .kw_prop, .kw_main, .kw_foreign, .kw_operator => true,
        else => false,
    };
}

fn isFuncArgKind(kind: SyntaxKind) bool {
    return kind == .func_arg;
}

/// 判定是否是函数的形参节点。
fn isFuncParamKind(kind: SyntaxKind) bool {
    return kind == .func_param;
}

/// 判定是否是泛型形参。
fn isTypeParameterKind(kind: SyntaxKind) bool {
    return kind == .type_parameter;
}

/// 判定是否是 `where` 子句里的一条泛型约束。
fn isGenericConstraintKind(kind: SyntaxKind) bool {
    return kind == .generic_constraint;
}
