// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! `Token`、`Reference` 与 `TokenPart` 的编码。
//!
//! CST 叶子标签与 `std.ast.TokenKind` 不是同一套枚举：CST 把 `??`、`>>`、`>>=`、`>=`
//! 记成单个标签，词法单元标签则拆成单字符。这里先按 `common.syntax.toSyntaxKind` 的
//! 反向表还原 `TokenTag`，再换算成线格式数值。

const std = @import("std");
const common = @import("common");
const token_kind = @import("../token_kind.zig");
const ctx_mod = @import("ctx.zig");

const Ctx = ctx_mod.Ctx;
const Sig = ctx_mod.Sig;
const ast = ctx_mod.ast;
const SyntaxKind = common.SyntaxKind;

const kind_count = @typeInfo(SyntaxKind).@"enum".field_names.len;

/// CST 叶子标签到 `TokenTag` 的反向表；组合运算符与纯 CST 标签为 `null`。
const kind_to_tag: [kind_count]?common.TokenTag = blk: {
    var table: [kind_count]?common.TokenTag = undefined;
    for (&table) |*slot| slot.* = null;
    for (@typeInfo(common.TokenTag).@"enum".field_values) |value| {
        const tag: common.TokenTag = @fromBackingInt(value);
        if (common.syntax.toSyntaxKind(tag)) |kind| table[@backingInt(kind)] = tag;
    }
    break :blk table;
};

/// CST 叶子标签对应的线格式 `TokenKind` 数值。
pub fn cjKind(kind: SyntaxKind) ctx_mod.Error!u16 {
    return switch (kind) {
        .coalescing => 18,
        .rshift => 27,
        .rshift_assign => 43,
        .greater_equal => 56,
        else => blk: {
            const tag = kind_to_tag[@as(usize, @intCast(@backingInt(kind)))] orelse return error.MalformedNode;
            break :blk token_kind.toCj(tag);
        },
    };
}

/// `ILLEGAL` 的线格式数值。
///
/// 读端用 `getTokenKind` 把 `FuncDecl.op_kind` 换成运算符记号，数值 `0` 对应 `DOT`，
/// 因此「不是运算符重载函数」必须写 `ILLEGAL` 而不是留空（参考实现写的是
/// `funcDecl->op` 的默认值 `TokenKind::ILLEGAL`，见 `NodeSerialization.cpp`）。
pub const illegal_kind: u16 = 162;

/// 判定该 CST 叶子标签是否可以作为 token 编码。
pub fn isTokenKind(kind: SyntaxKind) bool {
    if (ctx_mod.isTrivia(kind)) return false;
    return switch (kind) {
        .coalescing, .rshift, .rshift_assign, .greater_equal => true,
        .string_content, .error_node => false,
        else => kind_to_tag[@as(usize, @intCast(@backingInt(kind)))] != null,
    };
}

/// 编码一个 token 叶子。
///
/// `value` 与 `is_single_quote` 按参考实现 `Lexer` 的 `Token` 约定填写：字节字面量
/// （`b'x'`）的 `value` 是完整文本且不设 `is_single_quote`（`Lexer.cpp` 的 `ScanByteUInt8`），
/// 含定界符的字符串类字面量（`STRING_LITERAL`、`JSTRING_LITERAL`、`MULTILINE_STRING`、
/// `MULTILINE_RAW_STRING`、`RUNE_LITERAL`）按定界符是否单引号设置该标记（`Lexer.cpp` 的
/// `IsSingleQuote`）；`J"..."` 的定界符固定是双引号，因此恒为假。
pub fn encodeToken(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Token {
    const node = sig.node;
    const text = node.tokenText() orelse return error.MalformedNode;
    const kind = try cjKind(node.kind);

    return ctx.builder.writeTable(ast.Token, .{
        .kind = kind,
        .value = literalContent(node.kind, text),
        .pos = try ctx.pos(sig.start),
        .delimiter_num = if (node.kind == .multiline_raw_string) delimiterCount(text) else 0,
        .is_single_quote = isSingleQuote(node.kind, text),
    });
}

/// 字面量的定界符是否为单引号；不含定界符的 token 返回 `false`。
pub fn isSingleQuote(kind: SyntaxKind, text: []const u8) bool {
    return switch (kind) {
        // 定界符位于首字节。
        .string_literal, .multiline_string => text.len > 0 and text[0] == '\'',
        // `###"…"###`：定界符紧跟开头的 `#`。
        .multiline_raw_string => blk: {
            const hashes = delimiterCount(text);
            break :blk (hashes < text.len and text[hashes] == '\'');
        },
        // `r'x'`：定界符位于 `r` 之后。
        .rune_literal => text.len > 1 and text[1] == '\'',
        else => false,
    };
}

/// 多行原始字符串开头的 `#` 数量。
pub fn delimiterCount(text: []const u8) u32 {
    var n: u32 = 0;
    while (n < text.len and text[n] == '#') n += 1;
    return n;
}

/// 字面量内容：与仓颉 `Token.value` 的约定一致。
///
/// 字节字面量保留完整文本（参考实现 `Lexer.cpp` 的 `ScanByteUInt8` 把 `value` 拼成
/// `b'…'`），其余带定界符的字面量去掉引号与定界符。`J"..."` 去掉开头的 `J"` 与结尾的
/// `"`，读端 `tokens.cj` 的 `tokenToString` 会补回 `J` 前缀。
pub fn literalContent(kind: SyntaxKind, text: []const u8) []const u8 {
    return switch (kind) {
        .string_literal => if (text.len >= 2) text[1 .. text.len - 1] else text,
        .jstring_literal => if (text.len >= 3) text[2 .. text.len - 1] else text,
        .multiline_string => blk: {
            if (text.len < 6) break :blk "";
            var body = text[3 .. text.len - 3];
            if (std.mem.startsWith(u8, body, "\r\n")) {
                body = body[2..];
            } else if (std.mem.startsWith(u8, body, "\n")) {
                body = body[1..];
            }
            break :blk body;
        },
        .rune_literal => if (text.len >= 4) text[2 .. text.len - 1] else text,
        .multiline_raw_string => blk: {
            const hashes = delimiterCount(text);
            if (hashes + 2 > text.len) break :blk text;
            const inner = text[hashes + 1 ..];
            if (inner.len < hashes + 1) break :blk inner;
            break :blk inner[0 .. inner.len - 1 - hashes];
        },
        else => text,
    };
}

/// 编码 token 向量；空切片返回 `null`（字段不写入）。返回值由 `ctx.gpa` 分配，调用方用完释放。
pub fn encodeTokenVector(ctx: *Ctx, sigs: []const Sig) ctx_mod.Error!?[]ast.Token {
    if (sigs.len == 0) return null;
    const tokens = try ctx.gpa.alloc(ast.Token, sigs.len);
    errdefer ctx.gpa.free(tokens);
    for (sigs, 0..) |sig, i| tokens[i] = try encodeToken(ctx, sig);
    return tokens;
}

/// 编码 `Reference`：标识符原文与位置。
pub fn encodeReference(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Reference {
    const text = sig.node.tokenText() orelse return error.MalformedNode;
    return ctx.builder.writeTable(ast.Reference, .{
        .identifier = text,
        .identifier_pos = try ctx.pos(sig.start),
    });
}

/// 编码 `TokenPart`：一串 token。
pub fn encodeTokenPart(ctx: *Ctx, sigs: []const Sig) ctx_mod.Error!ast.TokenPart {
    const tokens = try encodeTokenVector(ctx, sigs);
    defer if (tokens) |items| ctx.gpa.free(items);
    return ctx.builder.writeTable(ast.TokenPart, .{
        .tokens = tokens,
    });
}

/// 递归收集子树中的全部词法单元叶子，跳过空白、注释与错误节点，按源码顺序追加到 `out`。
pub fn collectLeafSigs(ctx: *Ctx, sig: Sig, out: *std.ArrayListUnmanaged(Sig)) ctx_mod.Error!void {
    const children = sig.node.children();
    if (children.len == 0) {
        if (isTokenKind(sig.node.kind)) try out.append(ctx.gpa, sig);
        return;
    }
    var cursor = sig.start;
    for (children) |child| {
        try collectLeafSigs(ctx, .{ .node = child, .start = cursor, .index = 0 }, out);
        cursor += child.text_len;
    }
}

test "CST 叶子标签换算" {
    try std.testing.expectEqual(@as(u16, 137), try cjKind(.identifier));
    try std.testing.expectEqual(@as(u16, 12), try cjKind(.add));
    try std.testing.expectEqual(@as(u16, 18), try cjKind(.coalescing));
    try std.testing.expectEqual(@as(u16, 27), try cjKind(.rshift));
    try std.testing.expectEqual(@as(u16, 43), try cjKind(.rshift_assign));
    try std.testing.expectEqual(@as(u16, 56), try cjKind(.greater_equal));
    try std.testing.expectEqual(@as(u16, 144), try cjKind(.eof));
    try std.testing.expectError(error.MalformedNode, cjKind(.source_file));
    try std.testing.expect(!isTokenKind(.whitespace));
    try std.testing.expect(!isTokenKind(.doc_comment));
    try std.testing.expect(isTokenKind(.kw_func));
    // `FuncDecl.op_kind` 的默认值必须真的是 `ILLEGAL`：读端 `getTokenKind` 按下标取名字。
    try std.testing.expectEqualStrings("ILLEGAL", token_kind.cj_kind_names[illegal_kind]);
    try std.testing.expectEqual(@as(u16, 162), illegal_kind);
}

test "多行原始字符串的分隔符数量" {
    try std.testing.expectEqual(@as(u32, 0), delimiterCount("\"\"\"x\"\"\""));
    try std.testing.expectEqual(@as(u32, 3), delimiterCount("###\"\"\"x\"\"\"###"));
}

test "字面量内容去掉引号与定界符" {
    try std.testing.expectEqualStrings("abc", literalContent(.string_literal, "\"abc\""));
    try std.testing.expectEqualStrings("abc", literalContent(.string_literal, "'abc'"));
    try std.testing.expectEqualStrings("x", literalContent(.jstring_literal, "J\"x\""));
    try std.testing.expectEqualStrings("x", literalContent(.rune_literal, "r'x'"));
    // 字节字面量的 `value` 是完整文本 `b'x'`。
    try std.testing.expectEqualStrings("b'x'", literalContent(.rune_byte_literal, "b'x'"));
    try std.testing.expectEqualStrings("line\nbody\n", literalContent(.multiline_string, "\"\"\"\nline\nbody\n\"\"\""));
    try std.testing.expectEqualStrings("raw", literalContent(.multiline_raw_string, "###\"raw\"###"));
    try std.testing.expectEqualStrings("42", literalContent(.integer_literal, "42"));
}

test "字符串类字面量的单引号定界符判定" {
    try std.testing.expect(isSingleQuote(.string_literal, "'a'"));
    try std.testing.expect(!isSingleQuote(.string_literal, "\"a\""));
    // `J"..."` 只能用双引号，`isSingleQuote` 恒为假。
    try std.testing.expect(!isSingleQuote(.jstring_literal, "J\"a\""));
    try std.testing.expect(isSingleQuote(.multiline_string, "'''\na\n'''"));
    try std.testing.expect(!isSingleQuote(.multiline_string, "\"\"\"\na\n\"\"\""));
    try std.testing.expect(isSingleQuote(.multiline_raw_string, "##'a'##"));
    try std.testing.expect(!isSingleQuote(.multiline_raw_string, "##\"a\"##"));
    try std.testing.expect(isSingleQuote(.rune_literal, "r'a'"));
    try std.testing.expect(!isSingleQuote(.rune_literal, "r\"a\""));
    // 字节字面量不设该标记；整数等非字符串类字面量同样为假。
    try std.testing.expect(!isSingleQuote(.rune_byte_literal, "b'a'"));
    try std.testing.expect(!isSingleQuote(.integer_literal, "42"));
}
