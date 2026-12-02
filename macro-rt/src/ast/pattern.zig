// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 模式节点的编码。

const std = @import("std");
const common = @import("common");
const ctx_mod = @import("ctx.zig");
const schema = @import("schema.zig");
const token = @import("token.zig");
const type_mod = @import("type.zig");
const expr = @import("expr.zig");
const decl = @import("decl.zig");
const encode_mod = @import("encode.zig");

const Ctx = ctx_mod.Ctx;
const Sig = ctx_mod.Sig;
const ast = ctx_mod.ast;
const SyntaxKind = common.SyntaxKind;

/// 判定该 CST 节点是否是模式。
pub fn isPatternKind(kind: SyntaxKind) bool {
    return switch (kind) {
        .wildcard_pattern, .var_pattern, .const_pattern, .tuple_pattern, .enum_pattern, .type_pattern, .except_type_pattern, .command_type_pattern => true,
        else => false,
    };
}

/// 根模式的 `ast_kind`。
pub fn astKindOf(ctx: *Ctx, sig: Sig) ?[]const u8 {
    _ = ctx;
    return schema.astKind(sig.node.kind);
}

/// 编码一个模式节点。`ast_kind` 由调用方给出，`AnyPattern` 的标签由联合成员名表达。
pub fn encodePatternOf(ctx: *Ctx, sig: Sig, ast_kind: []const u8) ctx_mod.Error!ast.Pattern {
    const base = try encode_mod.encodeNodeBase(ctx, ast_kind, sig.start, sig.end());
    const variant: ast.AnyPattern = switch (sig.node.kind) {
        .wildcard_pattern => .{ .WILDCARD_PATTERN = try encodeWildcard(ctx, sig) },
        .var_pattern => .{ .VAR_PATTERN = try encodeVar(ctx, sig) },
        .const_pattern => .{ .CONST_PATTERN = try encodeConst(ctx, sig) },
        .tuple_pattern => .{ .TUPLE_PATTERN = try encodeTuple(ctx, sig) },
        .enum_pattern => .{ .ENUM_PATTERN = try encodeEnum(ctx, sig) },
        .type_pattern => .{ .TYPE_PATTERN = try encodeTypePattern(ctx, sig) },
        .except_type_pattern => .{ .EXCEPT_TYPE_PATTERN = (try encodeTypeOr(ctx, sig)).except_type },
        .command_type_pattern => .{ .COMMAND_TYPE_PATTERN = (try encodeTypeOr(ctx, sig)).command_type },
        else => return error.MalformedNode,
    };
    return ctx.builder.writeTable(ast.Pattern, .{ .base = base, .pattern_type = variant });
}

/// 编码一个模式节点，`ast_kind` 取该 CST 标签的默认名称。
pub fn encodePattern(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Pattern {
    const ast_kind = astKindOf(ctx, sig) orelse return error.MalformedNode;
    return encodePatternOf(ctx, sig, ast_kind);
}

fn encodeWildcard(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.WildcardPattern {
    const base = try encode_mod.encodeNodeBase(ctx, "wildcard_pattern", sig.start, sig.end());
    return ctx.builder.writeTable(ast.WildcardPattern, .{ .base = base });
}

fn encodeVar(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.VarPattern {
    const ident = ctx.findSig(sig.node, sig.start, .identifier) orelse return error.MalformedNode;
    const var_decl = try decl.encodeVarDeclTable(ctx, ident, .{});
    const base = try encode_mod.encodeNodeBase(ctx, "var_pattern", sig.start, sig.end());
    return ctx.builder.writeTable(ast.VarPattern, .{ .base = base, .var_decl = var_decl });
}

/// 编码常量模式。
///
/// `case -1` 的负号是 `const_pattern` 内的 `sub` 叶子。参考实现走 `ParseNegativeLiteral`
/// （`ParsePattern.cpp` 的 `ParseConstPattern` → `ParseLitConst`），把字面量的 `rawString`
/// 拼成 `-1`、节点位置取字面量本身（不含负号）。读端用 `literal` 文本重建字面量
/// （`parse_expr.cj` 的 `createLitConstExpr`），因此负号必须写进字面量文本。
fn encodeConst(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.ConstPattern {
    const literal = expr.firstExprSig(ctx, sig) orelse return error.MalformedNode;
    const negative = ctx.findSig(sig.node, sig.start, .sub);
    const inner = if (negative != null) try encodeNegativeLiteral(ctx, literal) else try expr.encodeExpr(ctx, literal);
    const base = try encode_mod.encodeNodeBase(ctx, "const_pattern", sig.start, sig.end());
    return ctx.builder.writeTable(ast.ConstPattern, .{ .base = base, .literal = inner });
}

/// 把 `-<字面量>` 编码为一个带负号的 `lit_const_expr`。
fn encodeNegativeLiteral(ctx: *Ctx, literal: Sig) ctx_mod.Error!ast.Expr {
    const kind = exprLiteralKind(literal.node.kind) orelse return error.MalformedNode;
    const text = try ctx.nodeText(literal.node, literal.start);
    const value = try std.mem.concat(ctx.gpa, u8, &.{ "-", token.literalContent(literal.node.kind, text) });
    defer ctx.gpa.free(value);
    const base = try encode_mod.encodeNodeBase(ctx, "lit_const_expr", literal.start, literal.end());
    const lit = try ctx.builder.writeTable(ast.LitConstExpr, .{
        .base = base,
        .literal = value,
        .literal_const_kind = @backingInt(kind),
    });
    return ctx.builder.writeTable(ast.Expr, .{ .base = base, .expr_type = .{ .LIT_CONST_EXPR = lit } });
}

/// 带负号的字面量种类；只有数值类字面量可以带负号。
fn exprLiteralKind(kind: SyntaxKind) ?schema.LitConstKind {
    return switch (kind) {
        .integer_literal => .integer,
        .float_literal => .float,
        .rune_byte_literal => .rune_byte,
        else => null,
    };
}

fn encodeTuple(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.TuplePattern {
    const l_paren = ctx.findSig(sig.node, sig.start, .l_paren);
    const r_paren = ctx.findSig(sig.node, sig.start, .r_paren);

    var patterns: std.ArrayListUnmanaged(ast.Pattern) = .empty;
    defer patterns.deinit(ctx.gpa);
    var commas: std.ArrayListUnmanaged(ast.Position) = .empty;
    defer commas.deinit(ctx.gpa);

    var pending_comma: ?ast.Position = null;
    var cursor = sig.start;
    for (sig.node.children()) |child| {
        if (child.kind == .comma) {
            pending_comma = try ctx.pos(cursor);
        } else if (isPatternKind(child.kind)) {
            try patterns.append(ctx.gpa, try encodePattern(ctx, .{ .node = child, .start = cursor, .index = 0 }));
            if (pending_comma) |p| {
                try commas.append(ctx.gpa, p);
                pending_comma = null;
            }
        }
        cursor += child.text_len;
    }

    const items = try ctx_mod.takeList(ctx, ast.Pattern, &patterns);
    defer if (items) |slice| ctx.gpa.free(slice);
    const comma_items = try ctx_mod.takeList(ctx, ast.Position, &commas);
    defer if (comma_items) |slice| ctx.gpa.free(slice);

    const base = try encode_mod.encodeNodeBase(ctx, "tuple_pattern", sig.start, sig.end());
    return ctx.builder.writeTable(ast.TuplePattern, .{
        .base = base,
        .left_paren_pos = if (l_paren) |p| try ctx.pos(p.start) else null,
        .patterns = items,
        .right_paren_pos = if (r_paren) |p| try ctx.pos(p.start) else null,
        .comma_pos_vec = comma_items,
    });
}

fn encodeEnum(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.EnumPattern {
    const ref = ctx.findSig(sig.node, sig.start, .path_expr) orelse return error.MalformedNode;
    const l_paren = ctx.findSig(sig.node, sig.start, .l_paren);
    const r_paren = ctx.findSig(sig.node, sig.start, .r_paren);

    var patterns: std.ArrayListUnmanaged(ast.Pattern) = .empty;
    defer patterns.deinit(ctx.gpa);
    var commas: std.ArrayListUnmanaged(ast.Position) = .empty;
    defer commas.deinit(ctx.gpa);

    var pending_comma: ?ast.Position = null;
    var cursor = sig.start;
    for (sig.node.children()) |child| {
        if (child.kind == .comma) {
            pending_comma = try ctx.pos(cursor);
        } else if (isPatternKind(child.kind)) {
            try patterns.append(ctx.gpa, try encodePattern(ctx, .{ .node = child, .start = cursor, .index = 0 }));
            if (pending_comma) |p| {
                try commas.append(ctx.gpa, p);
                pending_comma = null;
            }
        }
        cursor += child.text_len;
    }

    const ref_expr = try expr.encodeExpr(ctx, ref);
    const items = try ctx_mod.takeList(ctx, ast.Pattern, &patterns);
    defer if (items) |slice| ctx.gpa.free(slice);
    const comma_items = try ctx_mod.takeList(ctx, ast.Position, &commas);
    defer if (comma_items) |slice| ctx.gpa.free(slice);

    const base = try encode_mod.encodeNodeBase(ctx, "enum_pattern", sig.start, sig.end());
    return ctx.builder.writeTable(ast.EnumPattern, .{
        .base = base,
        .ref = ref_expr,
        .left_paren_pos = if (l_paren) |p| try ctx.pos(p.start) else null,
        .patterns = items,
        .right_paren_pos = if (r_paren) |p| try ctx.pos(p.start) else null,
        .comma_pos_vec = comma_items,
    });
}

fn encodeTypePattern(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.TypePattern {
    const inner = firstPatternSig(ctx, sig) orelse return error.MalformedNode;
    const colon = ctx.findSig(sig.node, sig.start, .colon);
    const type_sig = type_mod.firstTypeSig(ctx, sig) orelse return error.MalformedNode;
    const pattern = try encodePattern(ctx, inner);
    const ty = try type_mod.encodeType(ctx, type_sig);
    const base = try encode_mod.encodeNodeBase(ctx, "type_pattern", sig.start, sig.end());
    return ctx.builder.writeTable(ast.TypePattern, .{
        .base = base,
        .pattern = pattern,
        .colon_pos = if (colon) |p| try ctx.pos(p.start) else null,
        .type = ty,
    });
}

const TypeOrTables = union(enum) {
    except_type: ast.ExceptTypePattern,
    command_type: ast.CommandTypePattern,
};

/// `except_type_pattern` 与 `command_type_pattern` 字段相同，只差 `ast_kind` 与表类型。
fn encodeTypeOr(ctx: *Ctx, sig: Sig) ctx_mod.Error!TypeOrTables {
    const is_command = sig.node.kind == .command_type_pattern;
    const ast_kind = if (is_command) "effect_type_pattern" else "except_type_pattern";
    const subject = try clauseSubjectPattern(ctx, sig);
    const colon = ctx.findSig(sig.node, sig.start, .colon);

    var types: std.ArrayListUnmanaged(ast.Type) = .empty;
    defer types.deinit(ctx.gpa);
    var bars: std.ArrayListUnmanaged(ast.Position) = .empty;
    defer bars.deinit(ctx.gpa);

    var subject_start: ?u32 = null;
    var cursor = sig.start;
    for (sig.node.children()) |child| {
        if (child.kind == .bit_or) {
            try bars.append(ctx.gpa, try ctx.pos(cursor));
        } else if (type_mod.isTypeKind(child.kind)) {
            try types.append(ctx.gpa, try type_mod.encodeType(ctx, .{ .node = child, .start = cursor, .index = 0 }));
        } else if (subject_start == null and (child.kind == .identifier or child.kind == .wildcard)) {
            subject_start = cursor;
        }
        cursor += child.text_len;
    }
    if (types.items.len == 0) return error.MalformedNode;

    const pattern = subject;
    const base = try encode_mod.encodeNodeBase(ctx, ast_kind, sig.start, sig.end());
    const type_items = try ctx_mod.takeList(ctx, ast.Type, &types);
    defer if (type_items) |slice| ctx.gpa.free(slice);
    const bar_items = try ctx_mod.takeList(ctx, ast.Position, &bars);
    defer if (bar_items) |slice| ctx.gpa.free(slice);

    const pattern_pos = try ctx.pos(subject_start orelse sig.start);
    const colon_pos = if (colon) |p| try ctx.pos(p.start) else null;
    if (is_command) {
        return .{ .command_type = try ctx.builder.writeTable(ast.CommandTypePattern, .{
            .base = base,
            .pattern = pattern,
            .pattern_pos = pattern_pos,
            .colon_pos = colon_pos,
            .types = type_items,
            .bit_or_pos_vec = bar_items,
        }) };
    }
    return .{ .except_type = try ctx.builder.writeTable(ast.ExceptTypePattern, .{
        .base = base,
        .pattern = pattern,
        .pattern_pos = pattern_pos,
        .colon_pos = colon_pos,
        .types = type_items,
        .bit_or_pos_vec = bar_items,
    }) };
}

/// `catch (e: E)` / `handle (e: E)` 的主体模式。
///
/// 前端把主体标识符直接放在 clause 模式节点下（`parser/pattern.zig` 的
/// `parseTypedClausePattern`），而参考实现把它包成一个 `VarPattern`（`ParseAtom.cpp` 的
/// `ParseExceptTypePattern` / `ParseCommandTypePattern`），读端要求 `pattern` 非空
/// （`parse_pattern.cj` 的 `generatePatternAST`）。因此缺少嵌套模式节点时在这里补一层。
fn clauseSubjectPattern(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Pattern {
    if (firstPatternSig(ctx, sig)) |inner| return encodePattern(ctx, inner);
    if (ctx.findSig(sig.node, sig.start, .identifier)) |ident| {
        const var_decl = try decl.encodeVarDeclTable(ctx, ident, .{});
        const base = try encode_mod.encodeNodeBase(ctx, "var_pattern", ident.start, ident.end());
        const var_pattern = try ctx.builder.writeTable(ast.VarPattern, .{ .base = base, .var_decl = var_decl });
        return ctx.builder.writeTable(ast.Pattern, .{ .base = base, .pattern_type = .{ .VAR_PATTERN = var_pattern } });
    }
    if (ctx.findSig(sig.node, sig.start, .wildcard)) |wildcard| {
        const base = try encode_mod.encodeNodeBase(ctx, "wildcard_pattern", wildcard.start, wildcard.end());
        const table = try ctx.builder.writeTable(ast.WildcardPattern, .{ .base = base });
        return ctx.builder.writeTable(ast.Pattern, .{ .base = base, .pattern_type = .{ .WILDCARD_PATTERN = table } });
    }
    return error.MalformedNode;
}

fn firstPatternSig(ctx: *Ctx, sig: Sig) ?Sig {
    _ = ctx;
    return ctx_mod.firstSig(sig, isPatternKind);
}
