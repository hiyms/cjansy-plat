// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 表达式节点的编码。

const std = @import("std");
const common = @import("common");
const ctx_mod = @import("ctx.zig");
const schema = @import("schema.zig");
const token = @import("token.zig");
const type_mod = @import("type.zig");
const pattern = @import("pattern.zig");
const decl = @import("decl.zig");
const encode_mod = @import("encode.zig");

const Ctx = ctx_mod.Ctx;
const Sig = ctx_mod.Sig;
const ast = ctx_mod.ast;
const SyntaxKind = common.SyntaxKind;

/// 判定该 CST 节点是否是表达式。
pub fn isExprKind(kind: SyntaxKind) bool {
    return switch (kind) {
        .integer_literal, .float_literal, .rune_literal, .rune_byte_literal, .string_literal, .jstring_literal, .multiline_string, .multiline_raw_string, .bool_literal, .unit_literal, .wildcard_expr, .path_expr, .call_expr, .subscript_expr, .optional_expr, .paren_expr, .tuple_lit, .array_lit, .varray_expr, .binary_expr, .unary_expr, .inc_or_dec_expr, .assign_expr, .range_expr, .is_expr, .as_expr, .type_conv_expr, .if_expr, .match_expr, .while_expr, .do_while_expr, .for_in_expr, .let_pattern_destructor, .try_expr, .throw_expr, .return_expr, .jump_expr, .lambda_expr, .trailing_closure_expr, .spawn_expr, .synchronized_expr, .quote_expr, .macro_expand_expr, .perform_expr, .resume_expr, .block, .unsafe_expr, .if_available_expr => true,
        else => false,
    };
}

/// 根表达式的 `ast_kind`。
pub fn astKindOf(ctx: *Ctx, sig: Sig) ?[]const u8 {
    return switch (sig.node.kind) {
        .integer_literal, .float_literal, .rune_literal, .rune_byte_literal, .string_literal, .jstring_literal, .multiline_string, .multiline_raw_string, .bool_literal, .unit_literal => "lit_const_expr",
        // 含 `?.` 的路径是 `OptionalChainExpr`，其余按段数分派。
        .path_expr => if (hasQuest(sig.node)) "optional_chain_expr" else if (pathSegmentCount(sig.node) > 1) "member_access_expr" else "ref_expr",
        .unsafe_expr => astKindOf(ctx, innerBlock(ctx, sig) orelse return null),
        else => schema.astKind(sig.node.kind),
    };
}

/// 编码一个表达式节点。
pub fn encodeExpr(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Expr {
    return switch (sig.node.kind) {
        .integer_literal, .float_literal, .rune_literal, .rune_byte_literal, .string_literal, .jstring_literal, .multiline_string, .multiline_raw_string, .bool_literal, .unit_literal => encodeLiteral(ctx, sig),
        .wildcard_expr => encodeWildcard(ctx, sig),
        .path_expr => encodePath(ctx, sig),
        .call_expr => encodeCall(ctx, sig),
        .subscript_expr => encodeSubscript(ctx, sig),
        .optional_expr => encodeOptional(ctx, sig),
        .paren_expr => encodeParen(ctx, sig),
        .tuple_lit => encodeExprList(ctx, sig, .tuple_lit),
        .array_lit => encodeExprList(ctx, sig, .array_lit),
        .varray_expr => encodeVArrayExpr(ctx, sig),
        .binary_expr => encodeBinary(ctx, sig),
        .unary_expr => encodeUnary(ctx, sig),
        .inc_or_dec_expr => encodeIncDec(ctx, sig),
        .assign_expr => encodeAssign(ctx, sig),
        .range_expr => encodeRange(ctx, sig),
        .is_expr => encodeIsAs(ctx, sig, .is_expr),
        .as_expr => encodeIsAs(ctx, sig, .as_expr),
        .type_conv_expr => encodeTypeConv(ctx, sig),
        .if_expr => encodeIf(ctx, sig),
        .match_expr => encodeMatch(ctx, sig),
        .while_expr => encodeWhile(ctx, sig),
        .do_while_expr => encodeDoWhile(ctx, sig),
        .for_in_expr => encodeForIn(ctx, sig),
        .let_pattern_destructor => encodeLetDestructor(ctx, sig),
        .try_expr => encodeTry(ctx, sig),
        .throw_expr => encodeThrow(ctx, sig),
        .return_expr => encodeReturn(ctx, sig),
        .jump_expr => encodeJump(ctx, sig),
        .lambda_expr => encodeLambda(ctx, sig),
        .trailing_closure_expr => encodeTrailingClosure(ctx, sig),
        .spawn_expr => encodeSpawn(ctx, sig),
        .synchronized_expr => encodeSynchronized(ctx, sig),
        .quote_expr => encodeQuote(ctx, sig),
        .macro_expand_expr => encodeMacroExpand(ctx, sig),
        .perform_expr => encodePerform(ctx, sig),
        .resume_expr => encodeResume(ctx, sig),
        .block => encodeBlock(ctx, sig),
        .unsafe_expr => encodeUnsafeBlock(ctx, sig),
        else => error.MalformedNode,
    };
}

/// 组装 `Expr` 表：`NodeBase` + `AnyExpr` 联合。
fn makeExpr(ctx: *Ctx, ast_kind: []const u8, sig: Sig, variant: ast.AnyExpr) ctx_mod.Error!ast.Expr {
    const base = try encode_mod.encodeNodeBase(ctx, ast_kind, sig.start, sig.end());
    return ctx.builder.writeTable(ast.Expr, .{ .base = base, .expr_type = variant });
}

fn encodeLiteral(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Expr {
    const text = try ctx.nodeText(sig.node, sig.start);
    const info = literalInfo(sig.node.kind, text) orelse return error.MalformedNode;
    const base = try encode_mod.encodeNodeBase(ctx, "lit_const_expr", sig.start, sig.end());
    const lit = try ctx.builder.writeTable(ast.LitConstExpr, .{
        .base = base,
        .literal = token.literalContent(sig.node.kind, text),
        .literal_const_kind = @backingInt(info.kind),
        .delimiter_num = info.delimiter,
        .string_kind = @backingInt(info.string_kind),
        .is_single_quote = info.single_quote,
    });
    return ctx.builder.writeTable(ast.Expr, .{ .base = base, .expr_type = .{ .LIT_CONST_EXPR = lit } });
}

const LiteralInfo = struct {
    kind: schema.LitConstKind,
    string_kind: schema.StringKind = .normal,
    delimiter: u16 = 0,
    single_quote: bool = false,
};

fn literalInfo(kind: SyntaxKind, text: []const u8) ?LiteralInfo {
    return switch (kind) {
        .integer_literal => .{ .kind = .integer },
        .float_literal => .{ .kind = .float },
        .rune_literal => .{ .kind = .rune },
        .rune_byte_literal => .{ .kind = .rune_byte },
        .bool_literal => .{ .kind = .boolean },
        .unit_literal => .{ .kind = .unit },
        // 单引号定界符对全部字符串类字面量都要写：读端用它把 `lit_const_expr` 还原成
        // `SINGLE_QUOTED_STRING_LITERAL`（`parse_expr.cj` 的 `createLitConstExpr`）。
        .string_literal => .{ .kind = .string, .single_quote = token.isSingleQuote(kind, text) },
        // `J"..."` 的 `literal_const_kind` 仍是 `string`，靠 `string_kind = jstring` 还原成
        // `JSTRING_LITERAL`（`token_kind.cj` 的 `STRING_KIND_TO_TOKEN_KIND`）。
        .jstring_literal => .{ .kind = .string, .string_kind = .jstring },
        .multiline_string => .{ .kind = .string, .string_kind = .multiline, .single_quote = token.isSingleQuote(kind, text) },
        .multiline_raw_string => .{ .kind = .string, .string_kind = .multiline_raw, .delimiter = @intCast(token.delimiterCount(text)), .single_quote = token.isSingleQuote(kind, text) },
        else => null,
    };
}

fn encodeWildcard(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Expr {
    const base = try encode_mod.encodeNodeBase(ctx, "wildcard_expr", sig.start, sig.end());
    const wildcard = try ctx.builder.writeTable(ast.WildcardExpr, .{ .base = base });
    return ctx.builder.writeTable(ast.Expr, .{ .base = base, .expr_type = .{ .WILDCARD_EXPR = wildcard } });
}

/// 编码 `path_expr`。
///
/// 路径按段顺序从左到右组装：首段是 `ref_expr`，后续段逐层包成 `member_access_expr`。
/// 段与段之间出现 `?`（`a?.b`）时，先把当前结果包成 `optional_expr`，全部段组装完后再
/// 把整条链包成 `optional_chain_expr`，与参考实现一致（`ParseExpr.cpp` 的
/// `ParseQuestSuffixExpr` 与 `ParseBaseExpr` 末尾的包装）。
fn encodePath(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Expr {
    var result: ?ast.Expr = null;
    var index: usize = 0;
    var cursor = sig.start;
    for (sig.node.children()) |child| {
        const child_start = cursor;
        cursor += child.text_len;
        if (child.kind == .quest) {
            const quest_pos = try ctx.pos(child_start);
            const inner = result orelse continue;
            const inner_base = try encode_mod.encodeNodeBase(ctx, "optional_expr", sig.start, child_start);
            const optional = try ctx.builder.writeTable(ast.OptionalExpr, .{
                .base = inner_base,
                .baseExpr = inner,
                .quest_pos = quest_pos,
            });
            result = try ctx.builder.writeTable(ast.Expr, .{ .base = inner_base, .expr_type = .{ .OPTIONAL_EXPR = optional } });
            continue;
        }
        if (child.kind != .path_segment) continue;

        const segment: Sig = .{ .node = child, .start = child_start, .index = 0 };
        const ident = ctx.findSig(segment.node, segment.start, .identifier);
        const args_sig = ctx.findSig(segment.node, segment.start, .type_argument_list);
        const args = if (args_sig) |list| try type_mod.encodeTypeArgumentList(ctx, list) else type_mod.TypeArguments{};
        defer args.deinit(ctx);

        if (index == 0) {
            const head = pathHead(ctx, segment) orelse return error.MalformedNode;
            const reference = try token.encodeReference(ctx, .{ .node = head.node, .start = head.start, .index = 0 });
            const base = try encode_mod.encodeNodeBase(ctx, "ref_expr", segment.start, segment.end());
            const ref = try ctx.builder.writeTable(ast.RefExpr, .{
                .base = base,
                .ref = reference,
                .left_angle_pos = args.left,
                .type_arguments = args.items,
                .right_angle_pos = args.right,
                .is_this = head.is_this,
                .is_super = head.is_super,
            });
            result = try ctx.builder.writeTable(ast.Expr, .{ .base = base, .expr_type = .{ .REF_EXPR = ref } });
            index += 1;
            continue;
        }

        const field = ident orelse return error.MalformedNode;
        const base_expr = result orelse return error.MalformedNode;
        const dot = findTokenBefore(ctx, sig.node, sig.start, segment.start, .dot);
        const base = try encode_mod.encodeNodeBase(ctx, "member_access_expr", sig.start, segment.end());
        const access = try ctx.builder.writeTable(ast.MemberAccess, .{
            .base = base,
            .base_expr = base_expr,
            .dot_pos = dot,
            .field = field.node.tokenText() orelse return error.MalformedNode,
            .field_pos = try ctx.pos(field.start),
            .left_angle_pos = args.left,
            .type_arguments = args.items,
            .right_angle_pos = args.right,
        });
        result = try ctx.builder.writeTable(ast.Expr, .{ .base = base, .expr_type = .{ .MEMBER_ACCESS = access } });
        index += 1;
    }
    const chain = result orelse return error.MalformedNode;
    if (!hasQuest(sig.node)) return chain;

    const base = try encode_mod.encodeNodeBase(ctx, "optional_chain_expr", sig.start, sig.end());
    const optional_chain = try ctx.builder.writeTable(ast.OptionalChainExpr, .{ .base = base, .expr = chain });
    return ctx.builder.writeTable(ast.Expr, .{ .base = base, .expr_type = .{ .OPTIONAL_CHAIN_EXPR = optional_chain } });
}

/// 判定路径节点内是否出现了 `?`（`a?.b` 的 `?.`）。
fn hasQuest(node: *const common.GreenNode) bool {
    for (node.children()) |child| {
        if (child.kind == .quest) return true;
    }
    return false;
}

fn encodeCall(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Expr {
    const callee = firstExprSig(ctx, sig) orelse return error.MalformedNode;
    const l_paren = ctx.findSig(sig.node, sig.start, .l_paren);
    const r_paren = ctx.findSig(sig.node, sig.start, .r_paren);

    var collected: std.ArrayListUnmanaged(ctx_mod.ListItem) = .empty;
    defer collected.deinit(ctx.gpa);
    try ctx.collectListItems(sig.node, sig.start, isFuncArgKind, null, &collected);

    var args: std.ArrayListUnmanaged(ast.FuncArg) = .empty;
    defer args.deinit(ctx.gpa);
    for (collected.items) |item| {
        try args.append(ctx.gpa, try encodeFuncArg(ctx, item.sig, item.comma));
    }

    const callee_expr = try encodeExpr(ctx, callee);
    const arg_items = try ctx_mod.takeList(ctx, ast.FuncArg, &args);
    defer if (arg_items) |slice| ctx.gpa.free(slice);

    const base = try encode_mod.encodeNodeBase(ctx, "call_expr", sig.start, sig.end());
    const call = try ctx.builder.writeTable(ast.CallExpr, .{
        .base = base,
        .base_func = callee_expr,
        .left_paren_pos = if (l_paren) |p| try ctx.pos(p.start) else null,
        .args = arg_items,
        .right_paren_pos = if (r_paren) |p| try ctx.pos(p.start) else null,
    });
    return ctx.builder.writeTable(ast.Expr, .{ .base = base, .expr_type = .{ .CALL_EXPR = call } });
}

/// 编码实参；`comma` 是紧随其后的逗号位置。
pub fn encodeFuncArg(ctx: *Ctx, sig: Sig, comma: ?ast.Position) ctx_mod.Error!ast.FuncArg {
    const ident = ctx.findSig(sig.node, sig.start, .identifier);
    const colon = ctx.findSig(sig.node, sig.start, .colon);
    const value = firstExprSig(ctx, sig) orelse return error.MalformedNode;
    const is_named = ident != null and colon != null;
    const with_inout = ctx.findSig(sig.node, sig.start, .kw_inout) != null;

    const value_expr = try encodeExpr(ctx, value);
    const base = try encode_mod.encodeNodeBase(ctx, "func_arg", sig.start, sig.end());
    return ctx.builder.writeTable(ast.FuncArg, .{
        .base = base,
        .name = if (is_named) ident.?.node.tokenText() orelse return error.MalformedNode else null,
        .name_pos = if (is_named) try ctx.pos(ident.?.start) else null,
        .colon_pos = if (is_named) try ctx.pos(colon.?.start) else null,
        .expr = value_expr,
        .comma_pos = comma,
        .withInout = with_inout,
    });
}

fn encodeSubscript(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Expr {
    const base_expr = firstExprSig(ctx, sig) orelse return error.MalformedNode;
    const l = ctx.findSig(sig.node, sig.start, .l_paren) orelse ctx.findSig(sig.node, sig.start, .l_square);
    const r = ctx.findSig(sig.node, sig.start, .r_paren) orelse ctx.findSig(sig.node, sig.start, .r_square);

    var indices: std.ArrayListUnmanaged(ast.Expr) = .empty;
    defer indices.deinit(ctx.gpa);
    var seen_base = false;
    var cursor = sig.start;
    for (sig.node.children()) |child| {
        if (isExprKind(child.kind)) {
            if (seen_base) {
                try indices.append(ctx.gpa, try encodeExpr(ctx, .{ .node = child, .start = cursor, .index = 0 }));
            } else {
                seen_base = true;
            }
        }
        cursor += child.text_len;
    }

    const base_value = try encodeExpr(ctx, base_expr);
    const index_items = try ctx_mod.takeList(ctx, ast.Expr, &indices);
    defer if (index_items) |slice| ctx.gpa.free(slice);

    const base = try encode_mod.encodeNodeBase(ctx, "subscript_expr", sig.start, sig.end());
    const subscript = try ctx.builder.writeTable(ast.SubscriptExpr, .{
        .base = base,
        .base_expr = base_value,
        .left_square_pos = if (l) |p| try ctx.pos(p.start) else null,
        .index_exprs = index_items,
        .right_square_pos = if (r) |p| try ctx.pos(p.start) else null,
    });
    return ctx.builder.writeTable(ast.Expr, .{ .base = base, .expr_type = .{ .SUBSCRIPT_EXPR = subscript } });
}

fn encodeOptional(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Expr {
    const value = firstExprSig(ctx, sig) orelse return error.MalformedNode;
    const quest = ctx.findSig(sig.node, sig.start, .quest);
    const inner = try encodeExpr(ctx, value);
    const base = try encode_mod.encodeNodeBase(ctx, "optional_expr", sig.start, sig.end());
    const optional = try ctx.builder.writeTable(ast.OptionalExpr, .{
        .base = base,
        .baseExpr = inner,
        .quest_pos = if (quest) |p| try ctx.pos(p.start) else null,
    });
    return ctx.builder.writeTable(ast.Expr, .{ .base = base, .expr_type = .{ .OPTIONAL_EXPR = optional } });
}

fn encodeParen(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Expr {
    const value = firstExprSig(ctx, sig) orelse return error.MalformedNode;
    const l = ctx.findSig(sig.node, sig.start, .l_paren);
    const r = ctx.findSig(sig.node, sig.start, .r_paren);
    const inner = try encodeExpr(ctx, value);
    const base = try encode_mod.encodeNodeBase(ctx, "paren_expr", sig.start, sig.end());
    const paren = try ctx.builder.writeTable(ast.ParenExpr, .{
        .base = base,
        .left_paren_pos = if (l) |p| try ctx.pos(p.start) else null,
        .expr = inner,
        .right_paren_pos = if (r) |p| try ctx.pos(p.start) else null,
    });
    return ctx.builder.writeTable(ast.Expr, .{ .base = base, .expr_type = .{ .PAREN_EXPR = paren } });
}

/// `tuple_lit` 与 `array_lit`：元素、逗号位置与左右定界符。
fn encodeExprList(ctx: *Ctx, sig: Sig, comptime which: enum { tuple_lit, array_lit }) ctx_mod.Error!ast.Expr {
    const left: SyntaxKind = if (which == .tuple_lit) .l_paren else .l_square;
    const right: SyntaxKind = if (which == .tuple_lit) .r_paren else .r_square;
    const ast_kind: []const u8 = if (which == .tuple_lit) "tuple_lit_expr" else "array_lit_expr";
    const l = ctx.findSig(sig.node, sig.start, left);
    const r = ctx.findSig(sig.node, sig.start, right);

    var items: std.ArrayListUnmanaged(ast.Expr) = .empty;
    defer items.deinit(ctx.gpa);
    var commas: std.ArrayListUnmanaged(ast.Position) = .empty;
    defer commas.deinit(ctx.gpa);
    var pending: ?ast.Position = null;
    var cursor = sig.start;
    for (sig.node.children()) |child| {
        if (child.kind == .comma) {
            pending = try ctx.pos(cursor);
        } else if (isExprKind(child.kind)) {
            try items.append(ctx.gpa, try encodeExpr(ctx, .{ .node = child, .start = cursor, .index = 0 }));
            if (pending) |p| {
                try commas.append(ctx.gpa, p);
                pending = null;
            }
        }
        cursor += child.text_len;
    }

    const item_list = try ctx_mod.takeList(ctx, ast.Expr, &items);
    defer if (item_list) |slice| ctx.gpa.free(slice);
    const comma_list = try ctx_mod.takeList(ctx, ast.Position, &commas);
    defer if (comma_list) |slice| ctx.gpa.free(slice);

    const base = try encode_mod.encodeNodeBase(ctx, ast_kind, sig.start, sig.end());
    if (which == .tuple_lit) {
        const lit = try ctx.builder.writeTable(ast.TupleLit, .{
            .base = base,
            .left_paren_pos = if (l) |p| try ctx.pos(p.start) else null,
            .children = item_list,
            .comma_pos_vec = comma_list,
            .right_paren_pos = if (r) |p| try ctx.pos(p.start) else null,
        });
        return ctx.builder.writeTable(ast.Expr, .{ .base = base, .expr_type = .{ .TUPLE_LIT = lit } });
    }
    const lit = try ctx.builder.writeTable(ast.ArrayLit, .{
        .base = base,
        .left_curl_pos = if (l) |p| try ctx.pos(p.start) else null,
        .children = item_list,
        .comma_pos_vec = comma_list,
        .right_curl_pos = if (r) |p| try ctx.pos(p.start) else null,
    });
    return ctx.builder.writeTable(ast.Expr, .{ .base = base, .expr_type = .{ .ARRAY_LIT = lit } });
}

fn encodeVArrayExpr(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Expr {
    const type_sig = type_mod.firstTypeSig(ctx, sig) orelse return error.MalformedNode;
    const l = ctx.findSig(sig.node, sig.start, .l_paren);
    const r = ctx.findSig(sig.node, sig.start, .r_paren);
    var collected: std.ArrayListUnmanaged(ctx_mod.ListItem) = .empty;
    defer collected.deinit(ctx.gpa);
    try ctx.collectListItems(sig.node, sig.start, isFuncArgKind, null, &collected);

    var args: std.ArrayListUnmanaged(ast.FuncArg) = .empty;
    defer args.deinit(ctx.gpa);
    for (collected.items) |item| {
        try args.append(ctx.gpa, try encodeFuncArg(ctx, item.sig, item.comma));
    }

    const ty = try type_mod.encodeType(ctx, type_sig);
    const arg_items = try ctx_mod.takeList(ctx, ast.FuncArg, &args);
    defer if (arg_items) |slice| ctx.gpa.free(slice);

    const base = try encode_mod.encodeNodeBase(ctx, "array_expr", sig.start, sig.end());
    const array = try ctx.builder.writeTable(ast.ArrayExpr, .{
        .base = base,
        .type = ty,
        .leftParenPos = if (l) |p| try ctx.pos(p.start) else null,
        .args = arg_items,
        .rightParenPos = if (r) |p| try ctx.pos(p.start) else null,
    });
    return ctx.builder.writeTable(ast.Expr, .{ .base = base, .expr_type = .{ .ARRAY_EXPR = array } });
}

fn encodeBinary(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Expr {
    var lhs: ?Sig = null;
    var rhs: ?Sig = null;
    var op: ?Sig = null;
    var cursor = sig.start;
    for (sig.node.children()) |child| {
        const child_sig: Sig = .{ .node = child, .start = cursor, .index = 0 };
        if (isExprKind(child.kind)) {
            if (lhs == null) lhs = child_sig else rhs = child_sig;
        } else if (!ctx_mod.isTrivia(child.kind) and child.kind != .newline) {
            if (token.isTokenKind(child.kind)) op = child_sig;
        }
        cursor += child.text_len;
    }
    if (lhs == null or rhs == null or op == null) return error.MalformedNode;

    const left = try encodeExpr(ctx, lhs.?);
    const right = try encodeExpr(ctx, rhs.?);
    const base = try encode_mod.encodeNodeBase(ctx, "binary_expr", sig.start, sig.end());
    const binary = try ctx.builder.writeTable(ast.BinaryExpr, .{
        .base = base,
        .left_expr = left,
        .right_expr = right,
        .operator_kind = try token.cjKind(op.?.node.kind),
        .operator_pos = try ctx.pos(op.?.start),
    });
    return ctx.builder.writeTable(ast.Expr, .{ .base = base, .expr_type = .{ .BINARY_EXPR = binary } });
}

fn encodeUnary(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Expr {
    var inner: ?Sig = null;
    var op: ?Sig = null;
    var cursor = sig.start;
    for (sig.node.children()) |child| {
        const child_sig: Sig = .{ .node = child, .start = cursor, .index = 0 };
        if (isExprKind(child.kind)) inner = child_sig else if (token.isTokenKind(child.kind)) op = child_sig;
        cursor += child.text_len;
    }
    if (inner == null or op == null) return error.MalformedNode;

    const value = try encodeExpr(ctx, inner.?);
    const base = try encode_mod.encodeNodeBase(ctx, "unary_expr", sig.start, sig.end());
    const unary = try ctx.builder.writeTable(ast.UnaryExpr, .{
        .base = base,
        .expr = value,
        .operator_kind = try token.cjKind(op.?.node.kind),
        .operator_pos = try ctx.pos(op.?.start),
    });
    return ctx.builder.writeTable(ast.Expr, .{ .base = base, .expr_type = .{ .UNARY_EXPR = unary } });
}

fn encodeIncDec(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Expr {
    var inner: ?Sig = null;
    var op: ?Sig = null;
    var cursor = sig.start;
    for (sig.node.children()) |child| {
        const child_sig: Sig = .{ .node = child, .start = cursor, .index = 0 };
        if (isExprKind(child.kind)) inner = child_sig else if (child.kind == .incr or child.kind == .decr) op = child_sig;
        cursor += child.text_len;
    }
    if (inner == null or op == null) return error.MalformedNode;

    const value = try encodeExpr(ctx, inner.?);
    const base = try encode_mod.encodeNodeBase(ctx, "inc_or_dec_expr", sig.start, sig.end());
    const inc = try ctx.builder.writeTable(ast.IncOrDecExpr, .{
        .base = base,
        .operator_kind = try token.cjKind(op.?.node.kind),
        .operator_pos = try ctx.pos(op.?.start),
        .expr = value,
    });
    return ctx.builder.writeTable(ast.Expr, .{ .base = base, .expr_type = .{ .INC_OR_DEC_EXPR = inc } });
}

fn encodeAssign(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Expr {
    var lhs: ?Sig = null;
    var rhs: ?Sig = null;
    var op: ?Sig = null;
    var cursor = sig.start;
    for (sig.node.children()) |child| {
        const child_sig: Sig = .{ .node = child, .start = cursor, .index = 0 };
        if (isExprKind(child.kind)) {
            if (lhs == null) lhs = child_sig else rhs = child_sig;
        } else if (child.kind == .assign or child.kind == .add_assign or child.kind == .sub_assign or child.kind == .mul_assign or child.kind == .div_assign or child.kind == .mod_assign or child.kind == .exp_assign or child.kind == .logical_and_assign or child.kind == .logical_or_assign or child.kind == .bit_and_assign or child.kind == .bit_or_assign or child.kind == .bit_xor_assign or child.kind == .lshift_assign or child.kind == .rshift_assign) {
            op = child_sig;
        }
        cursor += child.text_len;
    }
    if (lhs == null or rhs == null or op == null) return error.MalformedNode;

    const left = try encodeExpr(ctx, lhs.?);
    const right = try encodeExpr(ctx, rhs.?);
    const base = try encode_mod.encodeNodeBase(ctx, "assign_expr", sig.start, sig.end());
    const assign = try ctx.builder.writeTable(ast.AssignExpr, .{
        .base = base,
        .left_value = left,
        .assign_op = try token.cjKind(op.?.node.kind),
        .assign_pos = try ctx.pos(op.?.start),
        .right_expr = right,
    });
    return ctx.builder.writeTable(ast.Expr, .{ .base = base, .expr_type = .{ .ASSIGN_EXPR = assign } });
}

fn encodeRange(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Expr {
    var exprs: [3]?Sig = .{ null, null, null };
    var index: usize = 0;
    var range_pos: ?ast.Position = null;
    var colon_pos: ?ast.Position = null;
    var is_closed = false;
    var cursor = sig.start;
    for (sig.node.children()) |child| {
        if (child.kind == .range_op or child.kind == .closed_range_op) {
            range_pos = try ctx.pos(cursor);
            is_closed = child.kind == .closed_range_op;
        } else if (child.kind == .colon) {
            colon_pos = try ctx.pos(cursor);
        } else if (isExprKind(child.kind)) {
            if (index < 3) exprs[index] = .{ .node = child, .start = cursor, .index = 0 };
            index += 1;
        }
        cursor += child.text_len;
    }

    const start_expr = if (exprs[0]) |e| try encodeExpr(ctx, e) else null;
    const stop_expr = if (exprs[1]) |e| try encodeExpr(ctx, e) else null;
    const step_expr = if (exprs[2]) |e| try encodeExpr(ctx, e) else null;
    const base = try encode_mod.encodeNodeBase(ctx, "range_expr", sig.start, sig.end());
    const range = try ctx.builder.writeTable(ast.RangeExpr, .{
        .base = base,
        .start_expr = start_expr,
        .range_pos = range_pos,
        .stop_expr = stop_expr,
        .colon_pos = colon_pos,
        .step_expr = step_expr,
        .is_closed = is_closed,
    });
    return ctx.builder.writeTable(ast.Expr, .{ .base = base, .expr_type = .{ .RANGE_EXPR = range } });
}

fn encodeIsAs(ctx: *Ctx, sig: Sig, comptime which: enum { is_expr, as_expr }) ctx_mod.Error!ast.Expr {
    const value = firstExprSig(ctx, sig) orelse return error.MalformedNode;
    const type_sig = type_mod.firstTypeSig(ctx, sig) orelse return error.MalformedNode;
    const keyword = ctx.findSig(sig.node, sig.start, if (which == .is_expr) .kw_is else .kw_as);
    const ast_kind = if (which == .is_expr) "is_expr" else "as_expr";

    const value_expr = try encodeExpr(ctx, value);
    const ty = try type_mod.encodeType(ctx, type_sig);
    const keyword_pos = if (keyword) |p| try ctx.pos(p.start) else null;
    const base = try encode_mod.encodeNodeBase(ctx, ast_kind, sig.start, sig.end());
    if (which == .is_expr) {
        const is = try ctx.builder.writeTable(ast.IsExpr, .{
            .base = base,
            .expr = value_expr,
            .is_type = ty,
            .is_pos = keyword_pos,
        });
        return ctx.builder.writeTable(ast.Expr, .{ .base = base, .expr_type = .{ .IS_EXPR = is } });
    }
    const as = try ctx.builder.writeTable(ast.AsExpr, .{
        .base = base,
        .expr = value_expr,
        .as_type = ty,
        .as_pos = keyword_pos,
    });
    return ctx.builder.writeTable(ast.Expr, .{ .base = base, .expr_type = .{ .AS_EXPR = as } });
}

fn encodeTypeConv(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Expr {
    const type_sig = type_mod.firstTypeSig(ctx, sig) orelse return error.MalformedNode;
    const l = ctx.findSig(sig.node, sig.start, .l_paren);
    const r = ctx.findSig(sig.node, sig.start, .r_paren);
    var value: ?Sig = null;
    var cursor = sig.start;
    for (sig.node.children()) |child| {
        if (isExprKind(child.kind)) {
            value = .{ .node = child, .start = cursor, .index = 0 };
            break;
        }
        cursor += child.text_len;
    }
    if (value == null) return error.MalformedNode;

    const ty = try type_mod.encodeType(ctx, type_sig);
    const inner = try encodeExpr(ctx, value.?);
    const base = try encode_mod.encodeNodeBase(ctx, "type_conv_expr", sig.start, sig.end());
    const conv = try ctx.builder.writeTable(ast.TypeConvExpr, .{
        .base = base,
        .type = ty,
        .left_paren_pos = if (l) |p| try ctx.pos(p.start) else null,
        .expr = inner,
        .right_paren_pos = if (r) |p| try ctx.pos(p.start) else null,
    });
    return ctx.builder.writeTable(ast.Expr, .{ .base = base, .expr_type = .{ .TYPE_CONV_EXPR = conv } });
}

/// 编码 `if` 表达式。
///
/// `else` 后面可能是普通 `block`，也可能是嵌套的 `if_expr`（`else if …`）。参考实现在
/// 两种情形下都置 `hasElse`，并把 `ifExpr->isElseIf` 置为是否跟着 `if`（`ParseAtom.cpp`
/// 的 `ParseElse`）；读端按 `has_else` + `else_body` 还原，`else_body` 就是那个嵌套的
/// `if_expr`（`parse_expr.cj` 的 `createIfExpr`）。
fn encodeIf(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Expr {
    const if_pos = ctx.findSig(sig.node, sig.start, .kw_if);
    const l = ctx.findSig(sig.node, sig.start, .l_paren);
    const r = ctx.findSig(sig.node, sig.start, .r_paren);
    var cond: ?Sig = null;
    var body: ?Sig = null;
    var else_body: ?Sig = null;
    var else_pos: ?ast.Position = null;
    var is_else_if = false;
    var seen_else = false;
    var cursor = sig.start;
    for (sig.node.children()) |child| {
        const child_sig: Sig = .{ .node = child, .start = cursor, .index = 0 };
        if (child.kind == .kw_else) {
            seen_else = true;
            else_pos = try ctx.pos(cursor);
        } else if (isExprKind(child.kind)) {
            if (!seen_else) {
                if (child.kind == .block) {
                    if (body == null) body = child_sig;
                } else if (cond == null) {
                    cond = child_sig;
                }
            } else if (else_body == null) {
                // `else { … }` 是 `block`，`else if …` 是嵌套的 `if_expr`。
                else_body = child_sig;
                is_else_if = child.kind == .if_expr;
            }
        }
        cursor += child.text_len;
    }
    if (cond == null or body == null) return error.MalformedNode;

    const cond_expr = try encodeExpr(ctx, cond.?);
    const body_block = try encodeBlockTable(ctx, body.?);
    const else_expr = if (else_body) |e| try encodeExpr(ctx, e) else null;
    const base = try encode_mod.encodeNodeBase(ctx, "if_expr", sig.start, sig.end());
    const if_expr = try ctx.builder.writeTable(ast.IfExpr, .{
        .base = base,
        .if_pos = if (if_pos) |p| try ctx.pos(p.start) else null,
        .cond_expr = cond_expr,
        .body = body_block,
        .has_else = else_expr != null,
        .else_pos = else_pos,
        .else_body = else_expr,
        .isElseIf = is_else_if,
        .left_paren_pos = if (l) |p| try ctx.pos(p.start) else null,
        .right_paren_pos = if (r) |p| try ctx.pos(p.start) else null,
    });
    return ctx.builder.writeTable(ast.Expr, .{ .base = base, .expr_type = .{ .IF_EXPR = if_expr } });
}

fn encodeMatch(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Expr {
    const l = ctx.findSig(sig.node, sig.start, .l_paren);
    const r = ctx.findSig(sig.node, sig.start, .r_paren);
    const l_curl = ctx.findSig(sig.node, sig.start, .l_curl);
    const r_curl = ctx.findSig(sig.node, sig.start, .r_curl);

    var selector: ?Sig = null;
    var cases: std.ArrayListUnmanaged(ast.MatchCase) = .empty;
    defer cases.deinit(ctx.gpa);
    var others: std.ArrayListUnmanaged(ast.MatchCaseOther) = .empty;
    defer others.deinit(ctx.gpa);

    var cursor = sig.start;
    var before_body = true;
    for (sig.node.children()) |child| {
        if (child.kind == .l_curl) before_body = false;
        if (child.kind == .match_case) {
            try cases.append(ctx.gpa, try encodeMatchCase(ctx, .{ .node = child, .start = cursor, .index = 0 }));
        } else if (child.kind == .match_case_other) {
            try others.append(ctx.gpa, try encodeMatchCaseOther(ctx, .{ .node = child, .start = cursor, .index = 0 }));
        } else if (before_body and isExprKind(child.kind) and selector == null and child.kind != .match_expr) {
            selector = .{ .node = child, .start = cursor, .index = 0 };
        }
        cursor += child.text_len;
    }

    const selector_expr = if (selector) |s| try encodeExpr(ctx, s) else null;
    const case_items = try ctx_mod.takeList(ctx, ast.MatchCase, &cases);
    defer if (case_items) |slice| ctx.gpa.free(slice);
    const other_items = try ctx_mod.takeList(ctx, ast.MatchCaseOther, &others);
    defer if (other_items) |slice| ctx.gpa.free(slice);

    const base = try encode_mod.encodeNodeBase(ctx, "match_expr", sig.start, sig.end());
    const match = try ctx.builder.writeTable(ast.MatchExpr, .{
        .base = base,
        .match_mode = selector_expr != null,
        .left_paren_pos = if (selector_expr != null and l != null) try ctx.pos(l.?.start) else null,
        .selector = selector_expr,
        .right_paren_pos = if (selector_expr != null and r != null) try ctx.pos(r.?.start) else null,
        .left_curl_pos = if (l_curl) |p| try ctx.pos(p.start) else null,
        .match_cases = case_items,
        .match_case_others = other_items,
        .right_curl_pos = if (r_curl) |p| try ctx.pos(p.start) else null,
    });
    return ctx.builder.writeTable(ast.Expr, .{ .base = base, .expr_type = .{ .MATCH_EXPR = match } });
}

fn encodeMatchCase(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.MatchCase {
    var patterns: std.ArrayListUnmanaged(ast.Pattern) = .empty;
    defer patterns.deinit(ctx.gpa);
    var bars: std.ArrayListUnmanaged(ast.Position) = .empty;
    defer bars.deinit(ctx.gpa);
    var guard: ?ast.Expr = null;
    var body: ?Sig = null;
    var arrow: ?ast.Position = null;
    var if_pos: ?ast.Position = null;
    var cursor = sig.start;
    for (sig.node.children()) |child| {
        const child_sig: Sig = .{ .node = child, .start = cursor, .index = 0 };
        if (pattern.isPatternKind(child.kind)) {
            try patterns.append(ctx.gpa, try pattern.encodePattern(ctx, child_sig));
        } else if (child.kind == .bit_or) {
            try bars.append(ctx.gpa, try ctx.pos(cursor));
        } else if (child.kind == .pattern_guard) {
            if (firstExprSig(ctx, child_sig)) |e| guard = try encodeExpr(ctx, e);
            if_pos = try ctx.pos(cursor);
        } else if (child.kind == .double_arrow) {
            arrow = try ctx.pos(cursor);
        } else if (child.kind == .stmt_list) {
            body = child_sig;
        }
        cursor += child.text_len;
    }
    if (patterns.items.len == 0 or body == null) return error.MalformedNode;

    const body_block = try encodeBlockTable(ctx, body.?);
    const pattern_items = try ctx_mod.takeList(ctx, ast.Pattern, &patterns);
    defer if (pattern_items) |slice| ctx.gpa.free(slice);
    const bar_items = try ctx_mod.takeList(ctx, ast.Position, &bars);
    defer if (bar_items) |slice| ctx.gpa.free(slice);

    const base = try encode_mod.encodeNodeBase(ctx, "match_case", sig.start, sig.end());
    return ctx.builder.writeTable(ast.MatchCase, .{
        .base = base,
        .patterns = pattern_items,
        .patternguard = guard,
        .if_pos = if_pos,
        .arrow_pos = arrow,
        .expr_or_decls = body_block,
        .bit_or_pos_vec = bar_items,
    });
}

fn encodeMatchCaseOther(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.MatchCaseOther {
    var selector: ?Sig = null;
    var body: ?Sig = null;
    var arrow: ?ast.Position = null;
    var cursor = sig.start;
    for (sig.node.children()) |child| {
        if (child.kind == .double_arrow) {
            arrow = try ctx.pos(cursor);
        } else if (child.kind == .stmt_list) {
            body = .{ .node = child, .start = cursor, .index = 0 };
        } else if (isExprKind(child.kind) and selector == null) {
            selector = .{ .node = child, .start = cursor, .index = 0 };
        }
        cursor += child.text_len;
    }
    if (selector == null or body == null) return error.MalformedNode;

    const selector_expr = try encodeExpr(ctx, selector.?);
    const body_block = try encodeBlockTable(ctx, body.?);
    const base = try encode_mod.encodeNodeBase(ctx, "match_case_other", sig.start, sig.end());
    return ctx.builder.writeTable(ast.MatchCaseOther, .{
        .base = base,
        .match_expr = selector_expr,
        .arrow_pos = arrow,
        .expr_or_decls = body_block,
    });
}

fn encodeWhile(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Expr {
    const while_pos = ctx.findSig(sig.node, sig.start, .kw_while);
    const l = ctx.findSig(sig.node, sig.start, .l_paren);
    const r = ctx.findSig(sig.node, sig.start, .r_paren);
    var cond: ?Sig = null;
    var body: ?Sig = null;
    var cursor = sig.start;
    for (sig.node.children()) |child| {
        if (child.kind == .block) body = .{ .node = child, .start = cursor, .index = 0 } else if (isExprKind(child.kind) and cond == null) cond = .{ .node = child, .start = cursor, .index = 0 };
        cursor += child.text_len;
    }
    if (cond == null or body == null) return error.MalformedNode;

    const cond_expr = try encodeExpr(ctx, cond.?);
    const body_block = try encodeBlockTable(ctx, body.?);
    const base = try encode_mod.encodeNodeBase(ctx, "while_expr", sig.start, sig.end());
    const while_expr = try ctx.builder.writeTable(ast.WhileExpr, .{
        .base = base,
        .while_pos = if (while_pos) |p| try ctx.pos(p.start) else null,
        .left_paren_pos = if (l) |p| try ctx.pos(p.start) else null,
        .cond_expr = cond_expr,
        .right_paren_pos = if (r) |p| try ctx.pos(p.start) else null,
        .body = body_block,
    });
    return ctx.builder.writeTable(ast.Expr, .{ .base = base, .expr_type = .{ .WHILE_EXPR = while_expr } });
}

fn encodeDoWhile(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Expr {
    const do_pos = ctx.findSig(sig.node, sig.start, .kw_do);
    const while_pos = ctx.findSig(sig.node, sig.start, .kw_while);
    const l = ctx.findSig(sig.node, sig.start, .l_paren);
    const r = ctx.findSig(sig.node, sig.start, .r_paren);
    var cond: ?Sig = null;
    var body: ?Sig = null;
    var seen_while = false;
    var cursor = sig.start;
    for (sig.node.children()) |child| {
        if (child.kind == .kw_while) seen_while = true;
        if (child.kind == .block) body = .{ .node = child, .start = cursor, .index = 0 } else if (seen_while and isExprKind(child.kind) and cond == null) cond = .{ .node = child, .start = cursor, .index = 0 };
        cursor += child.text_len;
    }
    if (cond == null or body == null) return error.MalformedNode;

    const cond_expr = try encodeExpr(ctx, cond.?);
    const body_block = try encodeBlockTable(ctx, body.?);
    const base = try encode_mod.encodeNodeBase(ctx, "do_while_expr", sig.start, sig.end());
    const do_while = try ctx.builder.writeTable(ast.DoWhileExpr, .{
        .base = base,
        .do_pos = if (do_pos) |p| try ctx.pos(p.start) else null,
        .body = body_block,
        .while_pos = if (while_pos) |p| try ctx.pos(p.start) else null,
        .left_paren_pos = if (l) |p| try ctx.pos(p.start) else null,
        .cond_expr = cond_expr,
        .right_paren_pos = if (r) |p| try ctx.pos(p.start) else null,
    });
    return ctx.builder.writeTable(ast.Expr, .{ .base = base, .expr_type = .{ .DO_WHILE_EXPR = do_while } });
}

fn encodeForIn(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Expr {
    const l = ctx.findSig(sig.node, sig.start, .l_paren);
    const r = ctx.findSig(sig.node, sig.start, .r_paren);
    const in_pos = ctx.findSig(sig.node, sig.start, .kw_in);
    var pat: ?Sig = null;
    var iter: ?Sig = null;
    var body: ?Sig = null;
    var guard: ?ast.Expr = null;
    var if_pos: ?ast.Position = null;
    var seen_in = false;
    var cursor = sig.start;
    for (sig.node.children()) |child| {
        const child_sig: Sig = .{ .node = child, .start = cursor, .index = 0 };
        if (child.kind == .kw_in) {
            seen_in = true;
        } else if (child.kind == .pattern_guard) {
            if_pos = try ctx.pos(cursor);
            if (firstExprSig(ctx, child_sig)) |e| guard = try encodeExpr(ctx, e);
        } else if (child.kind == .block) {
            body = child_sig;
        } else if (pattern.isPatternKind(child.kind)) {
            pat = child_sig;
        } else if (seen_in and isExprKind(child.kind) and iter == null) {
            iter = child_sig;
        }
        cursor += child.text_len;
    }
    if (pat == null or iter == null or body == null) return error.MalformedNode;

    const pattern_node = try pattern.encodePattern(ctx, pat.?);
    const iter_expr = try encodeExpr(ctx, iter.?);
    const body_block = try encodeBlockTable(ctx, body.?);
    const base = try encode_mod.encodeNodeBase(ctx, "for_in_expr", sig.start, sig.end());
    const for_in = try ctx.builder.writeTable(ast.ForInExpr, .{
        .base = base,
        .left_paren_pos = if (l) |p| try ctx.pos(p.start) else null,
        .pattern = pattern_node,
        .in_pos = if (in_pos) |p| try ctx.pos(p.start) else null,
        .in_expr = iter_expr,
        .right_paren_pos = if (r) |p| try ctx.pos(p.start) else null,
        .if_pos = if_pos,
        .pattern_guard = guard,
        .body = body_block,
    });
    return ctx.builder.writeTable(ast.Expr, .{ .base = base, .expr_type = .{ .FOR_IN_EXPR = for_in } });
}

fn encodeLetDestructor(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Expr {
    var patterns: std.ArrayListUnmanaged(ast.Pattern) = .empty;
    defer patterns.deinit(ctx.gpa);
    var bars: std.ArrayListUnmanaged(ast.Position) = .empty;
    defer bars.deinit(ctx.gpa);
    var init: ?Sig = null;
    var backarrow: ?ast.Position = null;
    var seen_backarrow = false;
    var cursor = sig.start;
    for (sig.node.children()) |child| {
        if (child.kind == .backarrow) {
            backarrow = try ctx.pos(cursor);
            seen_backarrow = true;
        } else if (child.kind == .bit_or) {
            try bars.append(ctx.gpa, try ctx.pos(cursor));
        } else if (pattern.isPatternKind(child.kind)) {
            try patterns.append(ctx.gpa, try pattern.encodePattern(ctx, .{ .node = child, .start = cursor, .index = 0 }));
        } else if (seen_backarrow and isExprKind(child.kind) and init == null) {
            init = .{ .node = child, .start = cursor, .index = 0 };
        }
        cursor += child.text_len;
    }
    if (patterns.items.len == 0 or init == null) return error.MalformedNode;

    const init_expr = try encodeExpr(ctx, init.?);
    const pattern_items = try ctx_mod.takeList(ctx, ast.Pattern, &patterns);
    defer if (pattern_items) |slice| ctx.gpa.free(slice);
    const bar_items = try ctx_mod.takeList(ctx, ast.Position, &bars);
    defer if (bar_items) |slice| ctx.gpa.free(slice);

    const base = try encode_mod.encodeNodeBase(ctx, "let_pattern_destructor", sig.start, sig.end());
    const destructor = try ctx.builder.writeTable(ast.LetPatternDestructor, .{
        .base = base,
        .patterns = pattern_items,
        .bit_or_pos_vec = bar_items,
        .backarrow_pos = backarrow,
        .initializer = init_expr,
    });
    return ctx.builder.writeTable(ast.Expr, .{ .base = base, .expr_type = .{ .LET_PATTERN_DESTRUCTOR = destructor } });
}

/// 编码 `try` 表达式：资源子句、`catch` 子句、`handle` 子句与 `finally` 子句。
///
/// 参考实现把资源声明写成 `VarDecl` 列表（`ExprSerialization.cpp` 的 `SerializeTryExpr`），
/// 并把 `handle` 子句写成 `Handler{handlerPos, commandPattern, block}`；读端逐字段还原
/// （`parse_expr.cj` 的 `createTryExpr` 与 `exprs.cj` 的 `TryExpr.toTokens`）。
fn encodeTry(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Expr {
    var try_block: ?Sig = null;
    var finally_block: ?Sig = null;
    var finally_pos: ?ast.Position = null;
    var resource_lparen: ?ast.Position = null;
    var resource_rparen: ?ast.Position = null;
    var resources: std.ArrayListUnmanaged(ast.VarDecl) = .empty;
    defer resources.deinit(ctx.gpa);
    var resource_commas: std.ArrayListUnmanaged(ast.Position) = .empty;
    defer resource_commas.deinit(ctx.gpa);
    var handlers: std.ArrayListUnmanaged(ast.Handler) = .empty;
    defer handlers.deinit(ctx.gpa);
    var catch_blocks: std.ArrayListUnmanaged(ast.Block) = .empty;
    defer catch_blocks.deinit(ctx.gpa);
    var catch_patterns: std.ArrayListUnmanaged(ast.Pattern) = .empty;
    defer catch_patterns.deinit(ctx.gpa);
    var catch_pos: std.ArrayListUnmanaged(ast.Position) = .empty;
    defer catch_pos.deinit(ctx.gpa);
    var catch_lparen: std.ArrayListUnmanaged(ast.Position) = .empty;
    defer catch_lparen.deinit(ctx.gpa);
    var catch_rparen: std.ArrayListUnmanaged(ast.Position) = .empty;
    defer catch_rparen.deinit(ctx.gpa);

    var collected: std.ArrayListUnmanaged(ctx_mod.ListItem) = .empty;
    defer collected.deinit(ctx.gpa);
    try ctx.collectListItems(sig.node, sig.start, isResourceSpecKind, null, &collected);
    for (collected.items) |item| {
        try resources.append(ctx.gpa, try decl.encodeResourceVarDecl(ctx, item.sig));
        if (item.comma) |comma| try resource_commas.append(ctx.gpa, comma);
    }

    var cursor = sig.start;
    for (sig.node.children()) |child| {
        const child_sig: Sig = .{ .node = child, .start = cursor, .index = 0 };
        if (child.kind == .l_paren) {
            // `try` 节点下的括号属于资源子句；`catch` / `handle` 的括号嵌在各自子节点里。
            if (resource_lparen == null) resource_lparen = try ctx.pos(cursor);
        } else if (child.kind == .r_paren) {
            if (resource_rparen == null) resource_rparen = try ctx.pos(cursor);
        } else if (child.kind == .finally_clause) {
            var c = cursor;
            for (child.children()) |sub| {
                if (sub.kind == .kw_finally) finally_pos = try ctx.pos(c);
                if (sub.kind == .block) finally_block = .{ .node = sub, .start = c, .index = 0 };
                c += sub.text_len;
            }
        } else if (child.kind == .catch_clause) {
            var c = cursor;
            for (child.children()) |sub| {
                const sub_sig: Sig = .{ .node = sub, .start = c, .index = 0 };
                if (sub.kind == .kw_catch) {
                    try catch_pos.append(ctx.gpa, try ctx.pos(c));
                } else if (sub.kind == .l_paren) {
                    try catch_lparen.append(ctx.gpa, try ctx.pos(c));
                } else if (sub.kind == .r_paren) {
                    try catch_rparen.append(ctx.gpa, try ctx.pos(c));
                } else if (sub.kind == .block) {
                    try catch_blocks.append(ctx.gpa, try encodeBlockTable(ctx, sub_sig));
                } else if (pattern.isPatternKind(sub.kind)) {
                    try catch_patterns.append(ctx.gpa, try pattern.encodePattern(ctx, sub_sig));
                }
                c += sub.text_len;
            }
        } else if (child.kind == .handle_clause) {
            try handlers.append(ctx.gpa, try encodeHandler(ctx, child_sig));
        } else if (child.kind == .block and try_block == null) {
            try_block = child_sig;
        }
        cursor += child.text_len;
    }
    if (try_block == null) return error.MalformedNode;

    const try_body = try encodeBlockTable(ctx, try_block.?);
    const finally_body = if (finally_block) |fb_sig| try encodeBlockTable(ctx, fb_sig) else null;
    const resource_items = try ctx_mod.takeList(ctx, ast.VarDecl, &resources);
    defer if (resource_items) |slice| ctx.gpa.free(slice);
    const resource_comma_items = try ctx_mod.takeList(ctx, ast.Position, &resource_commas);
    defer if (resource_comma_items) |slice| ctx.gpa.free(slice);
    const handler_items = try ctx_mod.takeList(ctx, ast.Handler, &handlers);
    defer if (handler_items) |slice| ctx.gpa.free(slice);
    const block_items = try ctx_mod.takeList(ctx, ast.Block, &catch_blocks);
    defer if (block_items) |slice| ctx.gpa.free(slice);
    const pattern_items = try ctx_mod.takeList(ctx, ast.Pattern, &catch_patterns);
    defer if (pattern_items) |slice| ctx.gpa.free(slice);
    const catch_pos_items = try ctx_mod.takeList(ctx, ast.Position, &catch_pos);
    defer if (catch_pos_items) |slice| ctx.gpa.free(slice);
    const lparen_items = try ctx_mod.takeList(ctx, ast.Position, &catch_lparen);
    defer if (lparen_items) |slice| ctx.gpa.free(slice);
    const rparen_items = try ctx_mod.takeList(ctx, ast.Position, &catch_rparen);
    defer if (rparen_items) |slice| ctx.gpa.free(slice);

    const base = try encode_mod.encodeNodeBase(ctx, "try_expr", sig.start, sig.end());
    const try_expr = try ctx.builder.writeTable(ast.TryExpr, .{
        .base = base,
        .resource_spec = resource_items,
        .is_resource_spec = resource_items != null,
        .try_block = try_body,
        .catch_blocks = block_items,
        .catch_patterns = pattern_items,
        .finally_pos = finally_pos,
        .finally_block = finally_body,
        .resource_spec_lparen_pos = resource_lparen,
        .resource_spec_rparen_pos = resource_rparen,
        .resource_spec_comma_pos_vec = resource_comma_items,
        .catch_pos_vec = catch_pos_items,
        .catch_left_paren_pos_vec = lparen_items,
        .catch_right_paren_pos_vec = rparen_items,
        .handlers = handler_items,
    });
    return ctx.builder.writeTable(ast.Expr, .{ .base = base, .expr_type = .{ .TRY_EXPR = try_expr } });
}

/// 编码 `handle (pattern) block`。
///
/// `handler_pos` 是 `handle` 关键字位置，`command_pattern` 是括号内的模式，`handle_block`
/// 是处理块；读端（`parse_expr.cj` 的 `createTryExpr`）逐字段还原。
fn encodeHandler(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Handler {
    var handler_pos: ?ast.Position = null;
    var command: ?Sig = null;
    var block: ?Sig = null;
    var cursor = sig.start;
    for (sig.node.children()) |child| {
        const child_sig: Sig = .{ .node = child, .start = cursor, .index = 0 };
        if (child.kind == .kw_handle) {
            handler_pos = try ctx.pos(cursor);
        } else if (pattern.isPatternKind(child.kind)) {
            command = child_sig;
        } else if (child.kind == .block) {
            block = child_sig;
        }
        cursor += child.text_len;
    }
    const block_sig = block orelse return error.MalformedNode;
    return ctx.builder.writeTable(ast.Handler, .{
        .handler_pos = handler_pos,
        .command_pattern = if (command) |c| try pattern.encodePattern(ctx, c) else null,
        .handle_block = try encodeBlockTable(ctx, block_sig),
    });
}

fn encodeThrow(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Expr {
    const value = firstExprSig(ctx, sig) orelse return error.MalformedNode;
    const inner = try encodeExpr(ctx, value);
    const base = try encode_mod.encodeNodeBase(ctx, "throw_expr", sig.start, sig.end());
    const throw = try ctx.builder.writeTable(ast.ThrowExpr, .{ .base = base, .expr = inner });
    return ctx.builder.writeTable(ast.Expr, .{ .base = base, .expr_type = .{ .THROW_EXPR = throw } });
}

fn encodeReturn(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Expr {
    const value = firstExprSig(ctx, sig);
    const kw = ctx.findSig(sig.node, sig.start, .kw_return);
    const inner = if (value) |v| try encodeExpr(ctx, v) else null;
    const base = try encode_mod.encodeNodeBase(ctx, "return_expr", sig.start, sig.end());
    const ret = try ctx.builder.writeTable(ast.ReturnExpr, .{
        .base = base,
        .return_pos = if (kw) |p| try ctx.pos(p.start) else null,
        .expr = inner,
    });
    return ctx.builder.writeTable(ast.Expr, .{ .base = base, .expr_type = .{ .RETURN_EXPR = ret } });
}

fn encodeJump(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Expr {
    const is_break = ctx.findSig(sig.node, sig.start, .kw_break) != null;
    const base = try encode_mod.encodeNodeBase(ctx, "jump_expr", sig.start, sig.end());
    const jump = try ctx.builder.writeTable(ast.JumpExpr, .{ .base = base, .is_break = is_break });
    return ctx.builder.writeTable(ast.Expr, .{ .base = base, .expr_type = .{ .JUMP_EXPR = jump } });
}

fn encodeLambda(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Expr {
    const params = ctx.findSig(sig.node, sig.start, .func_param_list);
    const arrow = ctx.findSig(sig.node, sig.start, .double_arrow);
    const body = ctx.findSig(sig.node, sig.start, .block);
    const ret_type = ctx.findSig(sig.node, sig.start, .ret_type);
    const func_body = try decl.encodeFuncBody(ctx, sig, params, arrow, ret_type, body, null);
    const base = try encode_mod.encodeNodeBase(ctx, "lambda_expr", sig.start, sig.end());
    const lambda = try ctx.builder.writeTable(ast.LambdaExpr, .{ .base = base, .body = func_body });
    return ctx.builder.writeTable(ast.Expr, .{ .base = base, .expr_type = .{ .LAMBDA_EXPR = lambda } });
}

fn encodeTrailingClosure(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Expr {
    var value: ?Sig = null;
    var lambda: ?Sig = null;
    var cursor = sig.start;
    for (sig.node.children()) |child| {
        const child_sig: Sig = .{ .node = child, .start = cursor, .index = 0 };
        if (child.kind == .lambda_expr) {
            lambda = child_sig;
        } else if (isExprKind(child.kind) and value == null) {
            value = child_sig;
        }
        cursor += child.text_len;
    }
    if (value == null or lambda == null) return error.MalformedNode;
    const l_lambda = ctx.findSig(lambda.?.node, lambda.?.start, .l_curl);
    const r_lambda = ctx.findSig(lambda.?.node, lambda.?.start, .r_curl);

    const call_expr = try encodeExpr(ctx, value.?);
    const lambda_sig = lambda.?;
    const lambda_table = try ctx.builder.writeTable(ast.LambdaExpr, .{
        .base = try encode_mod.encodeNodeBase(ctx, "lambda_expr", lambda_sig.start, lambda_sig.end()),
        .body = try decl.encodeFuncBody(ctx, lambda_sig, null, null, null, null, null),
    });
    const base = try encode_mod.encodeNodeBase(ctx, "trailing_closure_expr", sig.start, sig.end());
    const closure = try ctx.builder.writeTable(ast.TrailingClosureExpr, .{
        .base = base,
        .left_lambda = if (l_lambda) |p| try ctx.pos(p.start) else null,
        .expr = call_expr,
        .lambda = lambda_table,
        .right_lambda = if (r_lambda) |p| try ctx.pos(p.start) else null,
    });
    return ctx.builder.writeTable(ast.Expr, .{ .base = base, .expr_type = .{ .TRAILING_CLOSURE_EXPR = closure } });
}

fn encodeSpawn(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Expr {
    const spawn_pos = ctx.findSig(sig.node, sig.start, .kw_spawn);
    const l = ctx.findSig(sig.node, sig.start, .l_paren);
    const r = ctx.findSig(sig.node, sig.start, .r_paren);
    var task: ?Sig = null;
    var arg: ?Sig = null;
    var cursor = sig.start;
    for (sig.node.children()) |child| {
        if (child.kind == .lambda_expr) {
            task = .{ .node = child, .start = cursor, .index = 0 };
        } else if (isExprKind(child.kind) and arg == null) {
            // `spawn (ctx) { ... }`：`lambda_expr` 是任务体，括号内的表达式是线程上下文实参。
            arg = .{ .node = child, .start = cursor, .index = 0 };
        }
        cursor += child.text_len;
    }
    if (task == null) return error.MalformedNode;

    const task_expr = try encodeExpr(ctx, task.?);
    const arg_expr = if (arg) |a| try encodeExpr(ctx, a) else null;
    const base = try encode_mod.encodeNodeBase(ctx, "spawn_expr", sig.start, sig.end());
    const spawn = try ctx.builder.writeTable(ast.SpawnExpr, .{
        .base = base,
        .spawn_pos = if (spawn_pos) |p| try ctx.pos(p.start) else null,
        .task_expr = task_expr,
        .has_arg = arg_expr != null,
        .spawn_arg_expr = arg_expr,
        .left_paren_pos = if (l) |p| try ctx.pos(p.start) else null,
        .right_paren_pos = if (r) |p| try ctx.pos(p.start) else null,
    });
    return ctx.builder.writeTable(ast.Expr, .{ .base = base, .expr_type = .{ .SPAWN_EXPR = spawn } });
}

fn encodeSynchronized(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Expr {
    const sync_pos = ctx.findSig(sig.node, sig.start, .kw_synchronized);
    const l = ctx.findSig(sig.node, sig.start, .l_paren);
    const r = ctx.findSig(sig.node, sig.start, .r_paren);
    var mutex: ?Sig = null;
    var body: ?Sig = null;
    var cursor = sig.start;
    for (sig.node.children()) |child| {
        if (child.kind == .block) body = .{ .node = child, .start = cursor, .index = 0 } else if (isExprKind(child.kind) and mutex == null) mutex = .{ .node = child, .start = cursor, .index = 0 };
        cursor += child.text_len;
    }
    if (mutex == null or body == null) return error.MalformedNode;

    const mutex_expr = try encodeExpr(ctx, mutex.?);
    const body_block = try encodeBlockTable(ctx, body.?);
    const base = try encode_mod.encodeNodeBase(ctx, "synchronized_expr", sig.start, sig.end());
    const sync = try ctx.builder.writeTable(ast.SynchronizedExpr, .{
        .base = base,
        .sync_pos = if (sync_pos) |p| try ctx.pos(p.start) else null,
        .left_paren_pos = if (l) |p| try ctx.pos(p.start) else null,
        .mutex_expr = mutex_expr,
        .right_paren_pos = if (r) |p| try ctx.pos(p.start) else null,
        .body = body_block,
    });
    return ctx.builder.writeTable(ast.Expr, .{ .base = base, .expr_type = .{ .SYNCHRONIZED_EXPR = sync } });
}

fn encodeQuote(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Expr {
    const l = ctx.findSig(sig.node, sig.start, .l_paren);
    const r = ctx.findSig(sig.node, sig.start, .r_paren);
    var items: std.ArrayListUnmanaged(ast.Expr) = .empty;
    defer items.deinit(ctx.gpa);
    var cursor = sig.start;
    for (sig.node.children()) |child| {
        const child_sig: Sig = .{ .node = child, .start = cursor, .index = 0 };
        switch (child.kind) {
            // `quote` 内不做语法分析的一段词法单元，编码为 `token_part` 表达式。
            .token_part => {
                if (try encodeTokenPartExpr(ctx, child_sig)) |part| try items.append(ctx.gpa, part);
            },
            // `$name` / `$(expr)` 插值：内部的 `block` 就是插入的表达式。
            .quote_interpolation => {
                if (try encodeInterpolation(ctx, child_sig)) |expr| try items.append(ctx.gpa, expr);
            },
            else => if (isExprKind(child.kind)) try items.append(ctx.gpa, try encodeExpr(ctx, child_sig)),
        }
        cursor += child.text_len;
    }

    const item_list = try ctx_mod.takeList(ctx, ast.Expr, &items);
    defer if (item_list) |slice| ctx.gpa.free(slice);

    const base = try encode_mod.encodeNodeBase(ctx, "quote_expr", sig.start, sig.end());
    const quote = try ctx.builder.writeTable(ast.QuoteExpr, .{
        .base = base,
        .left_paren_pos = if (l) |p| try ctx.pos(p.start) else null,
        .exprs = item_list,
        .right_paren_pos = if (r) |p| try ctx.pos(p.start) else null,
    });
    return ctx.builder.writeTable(ast.Expr, .{ .base = base, .expr_type = .{ .QUOTE_EXPR = quote } });
}

/// 编码 `quote` 的插值：`$(expr)` 取内部表达式，`$name` 生成 `ref_expr`。
fn encodeInterpolation(ctx: *Ctx, sig: Sig) ctx_mod.Error!?ast.Expr {
    var cursor = sig.start;
    for (sig.node.children()) |child| {
        if (isExprKind(child.kind)) {
            return try encodeExpr(ctx, .{ .node = child, .start = cursor, .index = 0 });
        }
        if (child.kind == .dollar_identifier) {
            return try encodeDollarIdentifier(ctx, .{ .node = child, .start = cursor, .index = 0 });
        }
        cursor += child.text_len;
    }
    return null;
}

/// 把 `$name` 编码为引用表达式。
///
/// 参考实现把 `quote` 内的 `$name` 编码为 `RefExpr{isQuoteDollar = true}`：`identifier`
/// 去掉前导 `$`、位置仍是 `$`（读端据此拼回 `DOLLAR_IDENTIFIER`），而节点 `begin`
/// 的列号加一（`ParseQuote.cpp` 的 `ParseQuoteDollarInterpolation`）。
fn encodeDollarIdentifier(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Expr {
    const raw = sig.node.tokenText() orelse return error.MalformedNode;
    const name = if (raw.len > 0 and raw[0] == '$') raw[1..] else raw;
    const reference = try ctx.builder.writeTable(ast.Reference, .{
        .identifier = name,
        .identifier_pos = try ctx.pos(sig.start),
    });
    const base = try encode_mod.encodeNodeBase(ctx, "ref_expr", sig.start + 1, sig.end());
    const ref = try ctx.builder.writeTable(ast.RefExpr, .{ .base = base, .ref = reference, .is_quote_dollar = true });
    return ctx.builder.writeTable(ast.Expr, .{ .base = base, .expr_type = .{ .REF_EXPR = ref } });
}

/// 把 `quote` 内的一段原始词法单元编码为 `token_part` 表达式；没有 token 时返回 `null`。
fn encodeTokenPartExpr(ctx: *Ctx, sig: Sig) ctx_mod.Error!?ast.Expr {
    var toks: std.ArrayListUnmanaged(Sig) = .empty;
    defer toks.deinit(ctx.gpa);
    try token.collectLeafSigs(ctx, sig, &toks);
    if (toks.items.len == 0) return null;

    const tokens = try token.encodeTokenVector(ctx, toks.items);
    defer if (tokens) |items| ctx.gpa.free(items);

    const base = try encode_mod.encodeNodeBase(ctx, "token_part", sig.start, sig.end());
    const part = try ctx.builder.writeTable(ast.TokenPart, .{ .tokens = tokens });
    return try ctx.builder.writeTable(ast.Expr, .{ .base = base, .expr_type = .{ .TOKEN_PART = part } });
}

fn encodeMacroExpand(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Expr {
    const at = ctx.findSig(sig.node, sig.start, .at) orelse ctx.findSig(sig.node, sig.start, .at_excl) orelse return error.MalformedNode;
    var path = try decl.collectMacroPath(ctx, sig);
    defer path.deinit(ctx.gpa);
    const invocation = try decl.encodeMacroInvocation(ctx, sig, at, path, null);
    const base = try encode_mod.encodeNodeBase(ctx, "macro_expand_expr", sig.start, sig.end());
    const expand = try ctx.builder.writeTable(ast.MacroExpandExpr, .{ .base = base, .invocation = invocation });
    return ctx.builder.writeTable(ast.Expr, .{ .base = base, .expr_type = .{ .MACRO_EXPAND_EXPR = expand } });
}

fn encodePerform(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Expr {
    const value = firstExprSig(ctx, sig) orelse return error.MalformedNode;
    const inner = try encodeExpr(ctx, value);
    const base = try encode_mod.encodeNodeBase(ctx, "perform_expr", sig.start, sig.end());
    const perform = try ctx.builder.writeTable(ast.PerformExpr, .{ .base = base, .expr = inner });
    return ctx.builder.writeTable(ast.Expr, .{ .base = base, .expr_type = .{ .PERFORM_EXPR = perform } });
}

fn encodeResume(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Expr {
    var with_expr: ?Sig = null;
    var throwing_expr: ?Sig = null;
    var with_pos: ?ast.Position = null;
    var throwing_pos: ?ast.Position = null;
    var mode: enum { none, with, throwing } = .none;
    var cursor = sig.start;
    for (sig.node.children()) |child| {
        if (child.kind == .kw_with) {
            mode = .with;
            with_pos = try ctx.pos(cursor);
        } else if (child.kind == .kw_throwing) {
            mode = .throwing;
            throwing_pos = try ctx.pos(cursor);
        } else if (isExprKind(child.kind)) {
            const child_sig: Sig = .{ .node = child, .start = cursor, .index = 0 };
            switch (mode) {
                .none => {},
                .with => with_expr = child_sig,
                .throwing => throwing_expr = child_sig,
            }
        }
        cursor += child.text_len;
    }
    const with_encoded = if (with_expr) |e| try encodeExpr(ctx, e) else null;
    const throwing_encoded = if (throwing_expr) |e| try encodeExpr(ctx, e) else null;
    const base = try encode_mod.encodeNodeBase(ctx, "resume_expr", sig.start, sig.end());
    const resume_expr = try ctx.builder.writeTable(ast.ResumeExpr, .{
        .base = base,
        .with_pos = if (with_encoded != null) with_pos else null,
        .with_expr = with_encoded,
        .throwing_pos = if (throwing_encoded != null) throwing_pos else null,
        .throwing_expr = throwing_encoded,
    });
    return ctx.builder.writeTable(ast.Expr, .{ .base = base, .expr_type = .{ .RESUME_EXPR = resume_expr } });
}

/// 编码 `Block` 表本身（`FuncBody`、`IfExpr`、`WhileExpr` 等字段的类型就是 `Block`）。
pub fn encodeBlockTable(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Block {
    return encodeBlockTableWith(ctx, sig, sig, null);
}

/// 编码 `Block` 表，并把 `unsafe` 关键字位置写进 `unsafe_pos`。
///
/// `outer` 提供 `NodeBase` 的区间，`inner` 提供花括号位置与块体。`unsafe { … }` 的
/// 两种节点区间不同：参考实现把块的 `begin` 挪到 `unsafe` 关键字（`ParseAtom.cpp` 的
/// `ParseUnsafeBlock`），花括号与块体仍是内层 `block` 的。
fn encodeBlockTableWith(ctx: *Ctx, outer: Sig, inner: Sig, unsafe_pos: ?ast.Position) ctx_mod.Error!ast.Block {
    const l_curl = ctx.findSig(inner.node, inner.start, .l_curl);
    const r_curl = ctx.findSig(inner.node, inner.start, .r_curl);

    var body: std.ArrayListUnmanaged(ast.Node) = .empty;
    defer body.deinit(ctx.gpa);
    try appendBlockNodes(ctx, inner.node, inner.start, &body);

    const body_nodes = try ctx_mod.takeList(ctx, ast.Node, &body);
    defer if (body_nodes) |slice| ctx.gpa.free(slice);

    const base = try encode_mod.encodeNodeBase(ctx, "block", outer.start, outer.end());
    return ctx.builder.writeTable(ast.Block, .{
        .base = base,
        .left_curl_pos = if (l_curl) |p| try ctx.pos(p.start) else null,
        .body = body_nodes,
        .right_curl_pos = if (r_curl) |p| try ctx.pos(p.start) else null,
        .is_unsafe = unsafe_pos != null,
        .unsafe_pos = unsafe_pos,
    });
}

/// 编码块表达式：在 [`encodeBlockTable`] 外包一层 `Expr` 联合，供 `Expr` 类型的字段使用。
pub fn encodeBlock(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Expr {
    const block = try encodeBlockTable(ctx, sig);
    const base = try encode_mod.encodeNodeBase(ctx, "block", sig.start, sig.end());
    return ctx.builder.writeTable(ast.Expr, .{ .base = base, .expr_type = .{ .BLOCK = block } });
}

/// 编码 `unsafe { … }`。
///
/// 参考实现里 `unsafe` 块就是一个带 `Attribute::UNSAFE` 的 `Block`：`begin` 改成
/// `unsafe` 关键字位置、`unsafePos` 指向该关键字（`ParseAtom.cpp` 的 `ParseUnsafeBlock`），
/// 读端据此补回 `unsafe` 关键字（`parse_expr.cj` 的 `generateBlock`）。
fn encodeUnsafeBlock(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Expr {
    const inner = innerBlock(ctx, sig) orelse return error.MalformedNode;
    const keyword = ctx.findSig(sig.node, sig.start, .kw_unsafe) orelse return error.MalformedNode;
    const block = try encodeBlockTableWith(ctx, sig, inner, try ctx.pos(keyword.start));
    const base = try encode_mod.encodeNodeBase(ctx, "block", sig.start, sig.end());
    return ctx.builder.writeTable(ast.Expr, .{ .base = base, .expr_type = .{ .BLOCK = block } });
}

fn appendBlockNodes(ctx: *Ctx, node: *const common.GreenNode, start: u32, out: *std.ArrayListUnmanaged(ast.Node)) ctx_mod.Error!void {
    var cursor = start;
    for (node.children()) |child| {
        if (child.kind == .stmt_list) {
            try appendBlockNodes(ctx, child, cursor, out);
        } else if (child.kind == .expression_statement) {
            if (firstExprSig(ctx, .{ .node = child, .start = cursor, .index = 0 })) |e| {
                try out.append(ctx.gpa, try encode_mod.encodeNodeOfSig(ctx, e));
            }
        } else if (encode_mod.isDeclKind(child.kind) or isExprKind(child.kind)) {
            try out.append(ctx.gpa, try encode_mod.encodeNodeOfSig(ctx, .{ .node = child, .start = cursor, .index = 0 }));
        }
        cursor += child.text_len;
    }
}

/// 首个非平凡表达式子节点。
pub fn firstExprSig(ctx: *Ctx, sig: Sig) ?Sig {
    _ = ctx;
    return ctx_mod.firstSig(sig, isExprKind);
}

/// 判定是否是函数的实参节点。
fn isFuncArgKind(kind: SyntaxKind) bool {
    return kind == .func_arg;
}

/// 判定是否是 `try (…)` 的资源声明节点。
fn isResourceSpecKind(kind: SyntaxKind) bool {
    return kind == .resource_spec;
}

const PathHead = struct {
    node: *const common.GreenNode,
    start: u32,
    is_this: bool = false,
    is_super: bool = false,
};

/// 取路径首段的头 token：标识符、`this` 或 `super`。
fn pathHead(ctx: *Ctx, sig: Sig) ?PathHead {
    var cursor = sig.start;
    for (sig.node.children()) |child| {
        switch (child.kind) {
            .identifier => return .{ .node = child, .start = cursor },
            .kw_this => return .{ .node = child, .start = cursor, .is_this = true },
            .kw_super => return .{ .node = child, .start = cursor, .is_super = true },
            else => {},
        }
        cursor += child.text_len;
    }
    _ = ctx;
    return null;
}

fn pathSegmentCount(node: *const common.GreenNode) usize {
    var n: usize = 0;
    for (node.children()) |child| {
        if (child.kind == .path_segment) n += 1;
    }
    return n;
}

fn findTokenBefore(ctx: *Ctx, node: *const common.GreenNode, start: u32, target: u32, kind: SyntaxKind) ?ast.Position {
    var cursor = start;
    for (node.children()) |child| {
        if (child.kind == kind and cursor < target) return ctx.pos(cursor) catch null;
        cursor += child.text_len;
    }
    return null;
}

fn innerBlock(ctx: *Ctx, sig: Sig) ?Sig {
    var cursor = sig.start;
    for (sig.node.children()) |child| {
        if (child.kind == .block) return .{ .node = child, .start = cursor, .index = 0 };
        cursor += child.text_len;
    }
    _ = ctx;
    return null;
}
