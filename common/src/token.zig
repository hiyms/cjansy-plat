// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 仓颉源码的词法单元标签。
//!
//! 标签对应 cangjie_compiler 中 `include/cangjie/Lex/Tokens.inc` 定义的词法单元。
//!
//! 以下标签在词法分析阶段不直接产出，交由语法分析阶段按上下文或相邻标签处理：
//! - `??`、`>>`、`>>=`、`>=` 与嵌套可空类型后缀或泛型参数列表的 `>` 重叠，词法阶段仅产出
//!   单个字符标签（`quest`、`greater`、`assign`）。
//! - `unit_literal`（`()`）在词法阶段产出 `l_paren` 与 `r_paren`。
//! - `annotation`（`@abc`）在词法阶段产出 `at` / `at_excl` 与后续标识符。
//! - `sentinel` 仅作解析器内部占位。
//!
//! 含 `${...}` 插值的单行与多行字符串在词法阶段整体分别产出 `string_literal` 与 `multiline_string`。
//! `J"..."` 整体产出 `jstring_literal`，与编译器 `ScanStringOrJString` 的 `!isJString` 一致，
//! 不对 `${...}` 做插值。

const std = @import("std");
const Span = @import("common.zig").Span;

/// 词法单元标签。
pub const TokenTag = enum {
    /// `.`
    dot,
    /// `,`
    comma,
    /// `(`
    l_paren,
    /// `)`
    r_paren,
    /// `[`
    l_square,
    /// `]`
    r_square,
    /// `{`
    l_curl,
    /// `}`
    r_curl,
    /// `**`
    exp,
    /// `*`
    mul,
    /// `%`
    mod,
    /// `/`
    div,
    /// `+`
    add,
    /// `-`
    sub,
    /// `++`
    incr,
    /// `--`
    decr,
    /// `&&`
    logical_and,
    /// `||`
    logical_or,
    /// `|>`
    pipeline,
    /// `~>`
    composition,
    /// `!`
    not,
    /// `&`
    bit_and,
    /// `|`
    bit_or,
    /// `^`
    bit_xor,
    /// `~`
    bit_not,
    /// `<<`
    lshift,
    /// `:`
    colon,
    /// `;`
    semi,
    /// `=`
    assign,
    /// `+=`
    add_assign,
    /// `-=`
    sub_assign,
    /// `*=`
    mul_assign,
    /// `**=`
    exp_assign,
    /// `/=`
    div_assign,
    /// `%=`
    mod_assign,
    /// `&&=`
    logical_and_assign,
    /// `||=`
    logical_or_assign,
    /// `&=`
    bit_and_assign,
    /// `|=`
    bit_or_assign,
    /// `^=`
    bit_xor_assign,
    /// `<<=`
    lshift_assign,
    /// `->`
    arrow,
    /// `<-`
    backarrow,
    /// `=>`
    double_arrow,
    /// `..`
    range_op,
    /// `..=`
    closed_range_op,
    /// `...`
    ellipsis,
    /// `#`
    hash,
    /// `@`
    at,
    /// `?`
    quest,
    /// `<`
    less,
    /// `>`
    greater,
    /// `<=`
    less_equal,
    /// `is`
    kw_is,
    /// `as`
    kw_as,
    /// `!=`
    not_equal,
    /// `==`
    equal,
    /// `_`
    wildcard,

    /// `Int8`
    kw_int8,
    /// `Int16`
    kw_int16,
    /// `Int32`
    kw_int32,
    /// `Int64`
    kw_int64,
    /// `IntNative`
    kw_int_native,
    /// `UInt8`
    kw_uint8,
    /// `UInt16`
    kw_uint16,
    /// `UInt32`
    kw_uint32,
    /// `UInt64`
    kw_uint64,
    /// `UIntNative`
    kw_uint_native,
    /// `Float16`
    kw_float16,
    /// `Float32`
    kw_float32,
    /// `Float64`
    kw_float64,
    /// `Rune`
    kw_rune,
    /// `Bool`
    kw_bool,
    /// `Nothing`
    kw_nothing,
    /// `Unit`
    kw_unit,
    /// `struct`
    kw_struct,
    /// `enum`
    kw_enum,
    /// `VArray`
    kw_varray,
    /// `This`
    kw_this_type,
    /// `package`
    kw_package,
    /// `import`
    kw_import,
    /// `class`
    kw_class,
    /// `interface`
    kw_interface,
    /// `func`
    kw_func,
    /// `macro`
    kw_macro,
    /// `quote`
    kw_quote,
    /// `$`
    dollar,
    /// `let`
    kw_let,
    /// `var`
    kw_var,
    /// `const`
    kw_const,
    /// `type`
    kw_type,
    /// `init`
    kw_init,
    /// `this`
    kw_this,
    /// `super`
    kw_super,
    /// `if`
    kw_if,
    /// `else`
    kw_else,
    /// `case`
    kw_case,
    /// `try`
    kw_try,
    /// `catch`
    kw_catch,
    /// `finally`
    kw_finally,
    /// `for`
    kw_for,
    /// `do`
    kw_do,
    /// `while`
    kw_while,
    /// `throw`
    kw_throw,
    /// `return`
    kw_return,
    /// `continue`
    kw_continue,
    /// `break`
    kw_break,
    /// `in`
    kw_in,
    /// `!in`
    kw_not_in,
    /// `match`
    kw_match,
    /// `where`
    kw_where,
    /// `extend`
    kw_extend,
    /// `with`
    kw_with,
    /// `prop`
    kw_prop,
    /// `static`
    kw_static,
    /// `public`
    kw_public,
    /// `private`
    kw_private,
    /// `internal`
    kw_internal,
    /// `protected`
    kw_protected,
    /// `override`
    kw_override,
    /// `redef`
    kw_redef,
    /// `abstract`
    kw_abstract,
    /// `sealed`
    kw_sealed,
    /// `open`
    kw_open,
    /// `foreign`
    kw_foreign,
    /// `inout`
    kw_inout,
    /// `mut`
    kw_mut,
    /// `unsafe`
    kw_unsafe,
    /// `operator`
    kw_operator,
    /// `spawn`
    kw_spawn,
    /// `synchronized`
    kw_synchronized,
    /// `<:`
    upperbound,
    /// `main`
    kw_main,
    /// 标识符
    identifier,
    /// 反引号包名标识符
    package_identifier,
    /// 整数字面量
    integer_literal,
    /// `b'x'`
    rune_byte_literal,
    /// 浮点数字面量
    float_literal,
    /// 注释
    comment,
    /// 换行
    nl,
    /// 文件结束
    end,
    /// 占位
    sentinel,
    /// 字符字面量
    rune_literal,
    /// 单行字符串字面量（含插值时词法阶段保持整体）
    string_literal,
    /// JSON 字符串字面量 `J"..."`（源码全文含 `J` 前缀与引号）
    jstring_literal,
    /// 多行字符串字面量（含插值时词法阶段保持整体）
    multiline_string,
    /// 多行原始字符串字面量
    multiline_raw_string,
    /// `true` `false`
    bool_literal,
    /// `()`
    unit_literal,
    /// `$name`
    dollar_identifier,
    /// `@abc`
    annotation,
    /// `@!`
    at_excl,
    /// `common`
    kw_common,
    /// `specific`
    kw_specific,
    /// `perform`
    kw_perform,
    /// `resume`
    kw_resume,
    /// `throwing`
    kw_throwing,
    /// `handle`
    kw_handle,
    /// 非法词法单元
    illegal,
    /// `::`
    double_colon,
    /// `features`
    kw_features,

    /// 判定该标签是否为上下文关键字（`public`、`open` 等可在标识符位置复用的软关键字）。
    ///
    /// 集合与编译器 `Lexer.cpp` 的 `GetContextualKeyword` 一致；`with` 不是上下文关键字，
    /// 不能出现在标识符位置。`perform`、`handle`、`resume`、`throwing` 是否为上下文关键字
    /// 取决于是否启用 `hw/effect:1.0`：启用时它们是关键字，不能出现在标识符位置；
    /// 禁用时词法阶段就将它们产出为 `identifier`，不会得到这些标签。
    pub inline fn isContextKeyword(self: TokenTag) bool {
        return switch (self) {
            .kw_public,
            .kw_private,
            .kw_protected,
            .kw_internal,
            .kw_override,
            .kw_redef,
            .kw_abstract,
            .kw_sealed,
            .kw_open,
            .kw_common,
            .kw_specific,
            .kw_features,
            => true,
            else => false,
        };
    }

    /// 判定该标签是否可作为标识符使用（普通标识符与上下文关键字）。
    pub inline fn isIdentLike(self: TokenTag) bool {
        return self == .identifier or self.isContextKeyword();
    }

    /// 判定该标签是否可作为包名段使用（标识符、上下文关键字与反引号包名）。
    pub inline fn isPackageIdentLike(self: TokenTag) bool {
        return self.isIdentLike() or self == .package_identifier;
    }

    /// 判定该标签是否为内建基础类型关键字（不含 `This` 与 `VArray`）。
    pub inline fn isPrimitiveType(self: TokenTag) bool {
        return switch (self) {
            .kw_int8,
            .kw_int16,
            .kw_int32,
            .kw_int64,
            .kw_int_native,
            .kw_uint8,
            .kw_uint16,
            .kw_uint32,
            .kw_uint64,
            .kw_uint_native,
            .kw_float16,
            .kw_float32,
            .kw_float64,
            .kw_rune,
            .kw_bool,
            .kw_nothing,
            .kw_unit,
            => true,
            else => false,
        };
    }

    /// 判定该标签是否为数值或字符类型转换关键字（`Int8`..`Float64` 及 `Rune`）。
    pub inline fn isNumericOrRuneType(self: TokenTag) bool {
        return switch (self) {
            .kw_int8,
            .kw_int16,
            .kw_int32,
            .kw_int64,
            .kw_int_native,
            .kw_uint8,
            .kw_uint16,
            .kw_uint32,
            .kw_uint64,
            .kw_uint_native,
            .kw_float16,
            .kw_float32,
            .kw_float64,
            .kw_rune,
            => true,
            else => false,
        };
    }
};

pub const Token = struct {
    tag: TokenTag,
    span: Span,
};

/// 词法单元在 `std.ast` 里的文本表示。
pub const Value = struct {
    /// 字面量去掉了定界符的正文；其余标签是原样文本。
    text: []const u8,
    /// 字面量是否用单引号包裹（`'x'`、`b'x'` 与原始字符串的 `#'x'#`），对应编译器的 `isSingleQuote`。
    is_single_quote: bool = false,
    /// 原始字符串前缀 `#` 的个数，非原始字符串为 1。
    delimiter_num: u16 = 1,
};

/// 按仓颉 `Token` 的约定从源码中切出 `value`：字面量去掉引号与前缀，其余标签取原样文本。
///
/// 仓颉侧 `tokenToString` 会把定界符补回来，因此这里存正文；存原文会得到双重引号。
pub fn value(source: []const u8, tok: Token) Value {
    const start: usize = tok.span.start;
    const end: usize = @min(@as(usize, tok.span.end), source.len);
    if (start >= end or end > source.len) return .{ .text = "" };
    const text = source[start..end];
    switch (tok.tag) {
        .string_literal => {
            return .{ .text = stripDelimiters(text), .is_single_quote = text[0] == '\'' };
        },
        // `J"..."` 的定界符是 `J"` 与 `"`（编译器 `ScanStringOrJString` 的 `offset = 2`），
        // 且 J 字符串只用双引号，`isSingleQuote` 恒为假。
        .jstring_literal => {
            if (text.len < 3) return .{ .text = "" };
            return .{ .text = text[2 .. text.len - 1] };
        },
        .multiline_string => {
            // 三引号包裹，值去掉首尾三个引号与紧随的一个换行符。
            if (text.len < 6) return .{ .text = "", .is_single_quote = text[0] == '\'' };
            var body = text[3 .. text.len - 3];
            if (std.mem.startsWith(u8, body, "\r\n")) {
                body = body[2..];
            } else if (std.mem.startsWith(u8, body, "\n")) {
                body = body[1..];
            }
            return .{ .text = body, .is_single_quote = text[0] == '\'' };
        },
        .rune_literal => {
            if (text.len < 3) return .{ .text = text };
            return .{ .text = stripDelimiters(text[1..]), .is_single_quote = text[1] == '\'' };
        },
        // 字节字面量只有 `b'x'` 一种写法，与编译器 `ScanByteUInt8` 一致：值保留完整文本，
        // 定界符固定为单引号，因此 `isSingleQuote` 恒为真。
        .rune_byte_literal => return .{ .text = text, .is_single_quote = true },
        .multiline_raw_string => {
            var hashes: usize = 0;
            while (hashes < text.len and text[hashes] == '#') hashes += 1;
            if (hashes + 1 >= text.len) return .{ .text = text };
            const quote = text[hashes];
            const inner = text[hashes + 1 ..];
            const body = if (inner.len >= 2) inner[0 .. inner.len - 1] else inner;
            const trimmed = if (body.len >= hashes) body[0 .. body.len - hashes] else body;
            // 源码里的 `#` 个数没有上限，超出线格式与 `Value` 的 `u16` 表示范围时直接中止，
            // 不做静默截断（截断会让宏侧重建出错误的定界符长度）。
            const delimiter_num = std.math.cast(u16, hashes) orelse
                @panic("multiline raw string delimiter count exceeds u16");
            return .{
                .text = trimmed,
                .is_single_quote = quote == '\'',
                .delimiter_num = delimiter_num,
            };
        },
        // 换行符的值与源码一致：`\n` 或 `\r\n`，否则 CRLF 源码里值长度与 span 不符。
        .nl => return .{ .text = if (std.mem.eql(u8, text, "\r\n")) "\r\n" else "\n" },
        else => return .{ .text = text },
    }
}

/// 去掉首尾各一个字节的定界符。
fn stripDelimiters(text: []const u8) []const u8 {
    if (text.len < 2) return text;
    return text[1 .. text.len - 1];
}

test "Token 只承载标签与区间" {
    const token: Token = .{ .tag = .kw_func, .span = .{ .start = 3, .end = 7 } };
    try std.testing.expectEqual(TokenTag.kw_func, token.tag);
    try std.testing.expectEqual(@as(u32, 3), token.span.start);
    try std.testing.expectEqual(@as(u32, 7), token.span.end);
}

test "换行符的 value 与源码一致（LF 与 CRLF）" {
    const crlf_source = "a\r\nb";
    const crlf: Token = .{ .tag = .nl, .span = .{ .start = 1, .end = 3 } };
    try std.testing.expectEqualStrings("\r\n", value(crlf_source, crlf).text);

    const lf_source = "a\nb";
    const lf: Token = .{ .tag = .nl, .span = .{ .start = 1, .end = 2 } };
    try std.testing.expectEqualStrings("\n", value(lf_source, lf).text);
}

test "J 字符串的 value 去掉 J 前缀与引号且不用单引号定界符" {
    const source = "J\"a${b}c\"";
    const tok: Token = .{ .tag = .jstring_literal, .span = .{ .start = 0, .end = @intCast(source.len) } };
    const v = value(source, tok);
    try std.testing.expectEqualStrings("a${b}c", v.text);
    try std.testing.expect(!v.is_single_quote);
}

test "字节字面量保留完整文本并标记单引号定界符" {
    const source = "b'x'";
    const tok: Token = .{ .tag = .rune_byte_literal, .span = .{ .start = 0, .end = 4 } };
    const v = value(source, tok);
    try std.testing.expectEqualStrings("b'x'", v.text);
    try std.testing.expect(v.is_single_quote);
}

test "原始字符串定界符个数超过 u8 范围时完整保留" {
    var buf: [1024]u8 = undefined;
    const hashes = 300;
    @memset(buf[0..hashes], '#');
    buf[hashes] = '"';
    buf[hashes + 1] = 'x';
    buf[hashes + 2] = '"';
    @memset(buf[hashes + 3 .. hashes * 2 + 3], '#');
    const source = buf[0 .. hashes * 2 + 3];
    const tok: Token = .{ .tag = .multiline_raw_string, .span = .{ .start = 0, .end = @intCast(source.len) } };
    const v = value(source, tok);
    try std.testing.expectEqualStrings("x", v.text);
    try std.testing.expectEqual(@as(u16, hashes), v.delimiter_num);
}

test "上下文关键字与标识符位置判定" {
    try std.testing.expect(TokenTag.kw_public.isContextKeyword());
    try std.testing.expect(TokenTag.kw_open.isContextKeyword());
    try std.testing.expect(TokenTag.kw_common.isContextKeyword());
    try std.testing.expect(TokenTag.kw_specific.isContextKeyword());
    try std.testing.expect(TokenTag.kw_features.isContextKeyword());
    try std.testing.expect(!TokenTag.kw_class.isContextKeyword());
    // 编译器 `GetContextualKeyword` 不含 `with`、`throwing`、`handle`。
    try std.testing.expect(!TokenTag.kw_with.isContextKeyword());
    try std.testing.expect(!TokenTag.kw_throwing.isContextKeyword());
    try std.testing.expect(!TokenTag.kw_handle.isContextKeyword());
    try std.testing.expect(TokenTag.identifier.isIdentLike());
    try std.testing.expect(TokenTag.kw_common.isIdentLike());
    try std.testing.expect(!TokenTag.kw_handle.isIdentLike());
    try std.testing.expect(!TokenTag.kw_class.isIdentLike());
    try std.testing.expect(TokenTag.package_identifier.isPackageIdentLike());
    try std.testing.expect(TokenTag.kw_redef.isPackageIdentLike());
    try std.testing.expect(!TokenTag.kw_class.isPackageIdentLike());
}

test "内建类型关键字判定" {
    try std.testing.expect(TokenTag.kw_int64.isPrimitiveType());
    try std.testing.expect(TokenTag.kw_unit.isPrimitiveType());
    try std.testing.expect(!TokenTag.kw_this_type.isPrimitiveType());
    try std.testing.expect(!TokenTag.kw_varray.isPrimitiveType());
    try std.testing.expect(TokenTag.kw_float32.isNumericOrRuneType());
    try std.testing.expect(TokenTag.kw_rune.isNumericOrRuneType());
    try std.testing.expect(!TokenTag.kw_bool.isNumericOrRuneType());
    try std.testing.expect(!TokenTag.kw_nothing.isNumericOrRuneType());
}
