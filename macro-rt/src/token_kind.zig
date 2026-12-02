// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! `common.TokenTag` 与 `std.ast.TokenKind` 线格式数值的双向映射。
//!
//! `std.ast` 用 `getTokenID` 把 `TokenKind` 编码成 `u16`，两端收发都使用这个数值。
//! 映射表在这里集中维护，`common` 不引入仓颉的枚举数值。
//!
//! 两套词法单元的切分粒度不同：`common.TokenTag` 在词法阶段只产出单字符标签，
//! `??`、`>>`、`>>=`、`>=` 由语法分析阶段按上下文组合；仓颉的 `TokenKind` 在词法阶段
//! 直接给出 `COALESCING`、`RSHIFT`、`RSHIFT_ASSIGN`、`GE`。这两个方向的换算规则：
//!
//! - 请求方向（Zig 词法单元转线格式）逐标签一一对应，组合由 worker 侧的语法分析完成。
//! - 响应方向（宏体产出的 token 转回 Zig）遇到 Zig 侧没有对应标签的数值时，取文本相同的
//!   首字符标签：`RSHIFT` 与 `RSHIFT_ASSIGN` 取 `greater`，`GE` 取 `greater`，
//!   `COALESCING` 取 `quest`。产物的文本由 `WireToken.value` 完整保留，重新词法分析不依赖
//!   这些标签。`JSTRING_LITERAL`（148）有对应标签 `jstring_literal`，不在此列。

const std = @import("std");
const common = @import("common");

const TokenTag = common.TokenTag;

/// `std.ast.TokenKind` 的线格式数值。
pub const CjKind = u16;

/// `>>`（`RSHIFT`）的线格式数值。
///
/// `common.TokenTag` 没有 `>>` 的组合标签（见模块文档），只有 `greater`；词法钩子在
/// `>>=`+`>` 处按参考实现 `TryCombineDoubleArrow` 产出该数值。
pub const rshift: CjKind = 27;

/// `MULTILINE_RAW_STRING` 的线格式数值：线格式在该数值后额外携带 `delimiter_num`。
pub const multiline_raw_string: CjKind = 150;

/// `getTokenID` 的完整名称快照，下标即数值。
///
/// 数值 147 同时对应 `STRING_LITERAL` 与 `SINGLE_QUOTED_STRING_LITERAL`，两者由线格式
/// 中的 `isSingleQuote` 区分，快照记录前者。数值 162 是 `getTokenID` 的兜底分支
/// `ILLEGAL`。数值 165 起没有定义。
pub const cj_kind_names: [165][]const u8 = .{
    "DOT",                  "COMMA",         "LPAREN",         "RPAREN",             "LSQUARE",
    "RSQUARE",              "LCURL",         "RCURL",          "EXP",                "MUL",
    "MOD",                  "DIV",           "ADD",            "SUB",                "INCR",
    "DECR",                 "AND",           "OR",             "COALESCING",         "PIPELINE",
    "COMPOSITION",          "NOT",           "BITAND",         "BITOR",              "BITXOR",
    "BITNOT",               "LSHIFT",        "RSHIFT",         "COLON",              "SEMI",
    "ASSIGN",               "ADD_ASSIGN",    "SUB_ASSIGN",     "MUL_ASSIGN",         "EXP_ASSIGN",
    "DIV_ASSIGN",           "MOD_ASSIGN",    "AND_ASSIGN",     "OR_ASSIGN",          "BITAND_ASSIGN",
    "BITOR_ASSIGN",         "BITXOR_ASSIGN", "LSHIFT_ASSIGN",  "RSHIFT_ASSIGN",      "ARROW",
    "BACKARROW",            "DOUBLE_ARROW",  "RANGEOP",        "CLOSEDRANGEOP",      "ELLIPSIS",
    "HASH",                 "AT",            "QUEST",          "LT",                 "GT",
    "LE",                   "GE",            "IS",             "AS",                 "NOTEQ",
    "EQUAL",                "WILDCARD",      "INT8",           "INT16",              "INT32",
    "INT64",                "INTNATIVE",     "UINT8",          "UINT16",             "UINT32",
    "UINT64",               "UINTNATIVE",    "FLOAT16",        "FLOAT32",            "FLOAT64",
    "RUNE",                 "BOOLEAN",       "NOTHING",        "UNIT",               "STRUCT",
    "ENUM",                 "VARRAY",        "THISTYPE",       "PACKAGE",            "IMPORT",
    "CLASS",                "INTERFACE",     "FUNC",           "MACRO",              "QUOTE",
    "DOLLAR",               "LET",           "VAR",            "CONST",              "TYPE",
    "INIT",                 "THIS",          "SUPER",          "IF",                 "ELSE",
    "CASE",                 "TRY",           "CATCH",          "FINALLY",            "FOR",
    "DO",                   "WHILE",         "THROW",          "RETURN",             "CONTINUE",
    "BREAK",                "IN",            "NOT_IN",         "MATCH",              "WHERE",
    "EXTEND",               "WITH",          "PROP",           "STATIC",             "PUBLIC",
    "PRIVATE",              "INTERNAL",      "PROTECTED",      "OVERRIDE",           "REDEF",
    "ABSTRACT",             "SEALED",        "OPEN",           "FOREIGN",            "INOUT",
    "MUT",                  "UNSAFE",        "OPERATOR",       "SPAWN",              "SYNCHRONIZED",
    "UPPERBOUND",           "MAIN",          "IDENTIFIER",     "PACKAGE_IDENTIFIER", "INTEGER_LITERAL",
    "RUNE_BYTE_LITERAL",    "FLOAT_LITERAL", "COMMENT",        "NL",                 "END",
    "SENTINEL",             "RUNE_LITERAL",  "STRING_LITERAL", "JSTRING_LITERAL",    "MULTILINE_STRING",
    "MULTILINE_RAW_STRING", "BOOL_LITERAL",  "UNIT_LITERAL",   "DOLLAR_IDENTIFIER",  "ANNOTATION",
    "AT_EXCL",              "COMMON",        "SPECIFIC",       "PERFORM",            "RESUME",
    "THROWING",             "HANDLE",        "ILLEGAL",        "DOUBLE_COLON",       "FEATURES",
};

/// 一对映射关系。`name` 是 `cj_kind_names[id]` 的冗余记录，测试用它核对两侧一致。
const Pair = struct {
    tag: TokenTag,
    id: CjKind,
    name: []const u8,
};

const pairs = [_]Pair{
    .{ .tag = .dot, .id = 0, .name = "DOT" },
    .{ .tag = .comma, .id = 1, .name = "COMMA" },
    .{ .tag = .l_paren, .id = 2, .name = "LPAREN" },
    .{ .tag = .r_paren, .id = 3, .name = "RPAREN" },
    .{ .tag = .l_square, .id = 4, .name = "LSQUARE" },
    .{ .tag = .r_square, .id = 5, .name = "RSQUARE" },
    .{ .tag = .l_curl, .id = 6, .name = "LCURL" },
    .{ .tag = .r_curl, .id = 7, .name = "RCURL" },
    .{ .tag = .exp, .id = 8, .name = "EXP" },
    .{ .tag = .mul, .id = 9, .name = "MUL" },
    .{ .tag = .mod, .id = 10, .name = "MOD" },
    .{ .tag = .div, .id = 11, .name = "DIV" },
    .{ .tag = .add, .id = 12, .name = "ADD" },
    .{ .tag = .sub, .id = 13, .name = "SUB" },
    .{ .tag = .incr, .id = 14, .name = "INCR" },
    .{ .tag = .decr, .id = 15, .name = "DECR" },
    .{ .tag = .logical_and, .id = 16, .name = "AND" },
    .{ .tag = .logical_or, .id = 17, .name = "OR" },
    .{ .tag = .pipeline, .id = 19, .name = "PIPELINE" },
    .{ .tag = .composition, .id = 20, .name = "COMPOSITION" },
    .{ .tag = .not, .id = 21, .name = "NOT" },
    .{ .tag = .bit_and, .id = 22, .name = "BITAND" },
    .{ .tag = .bit_or, .id = 23, .name = "BITOR" },
    .{ .tag = .bit_xor, .id = 24, .name = "BITXOR" },
    .{ .tag = .bit_not, .id = 25, .name = "BITNOT" },
    .{ .tag = .lshift, .id = 26, .name = "LSHIFT" },
    .{ .tag = .colon, .id = 28, .name = "COLON" },
    .{ .tag = .semi, .id = 29, .name = "SEMI" },
    .{ .tag = .assign, .id = 30, .name = "ASSIGN" },
    .{ .tag = .add_assign, .id = 31, .name = "ADD_ASSIGN" },
    .{ .tag = .sub_assign, .id = 32, .name = "SUB_ASSIGN" },
    .{ .tag = .mul_assign, .id = 33, .name = "MUL_ASSIGN" },
    .{ .tag = .exp_assign, .id = 34, .name = "EXP_ASSIGN" },
    .{ .tag = .div_assign, .id = 35, .name = "DIV_ASSIGN" },
    .{ .tag = .mod_assign, .id = 36, .name = "MOD_ASSIGN" },
    .{ .tag = .logical_and_assign, .id = 37, .name = "AND_ASSIGN" },
    .{ .tag = .logical_or_assign, .id = 38, .name = "OR_ASSIGN" },
    .{ .tag = .bit_and_assign, .id = 39, .name = "BITAND_ASSIGN" },
    .{ .tag = .bit_or_assign, .id = 40, .name = "BITOR_ASSIGN" },
    .{ .tag = .bit_xor_assign, .id = 41, .name = "BITXOR_ASSIGN" },
    .{ .tag = .lshift_assign, .id = 42, .name = "LSHIFT_ASSIGN" },
    .{ .tag = .arrow, .id = 44, .name = "ARROW" },
    .{ .tag = .backarrow, .id = 45, .name = "BACKARROW" },
    .{ .tag = .double_arrow, .id = 46, .name = "DOUBLE_ARROW" },
    .{ .tag = .range_op, .id = 47, .name = "RANGEOP" },
    .{ .tag = .closed_range_op, .id = 48, .name = "CLOSEDRANGEOP" },
    .{ .tag = .ellipsis, .id = 49, .name = "ELLIPSIS" },
    .{ .tag = .hash, .id = 50, .name = "HASH" },
    .{ .tag = .at, .id = 51, .name = "AT" },
    .{ .tag = .quest, .id = 52, .name = "QUEST" },
    .{ .tag = .less, .id = 53, .name = "LT" },
    .{ .tag = .greater, .id = 54, .name = "GT" },
    .{ .tag = .less_equal, .id = 55, .name = "LE" },
    .{ .tag = .kw_is, .id = 57, .name = "IS" },
    .{ .tag = .kw_as, .id = 58, .name = "AS" },
    .{ .tag = .not_equal, .id = 59, .name = "NOTEQ" },
    .{ .tag = .equal, .id = 60, .name = "EQUAL" },
    .{ .tag = .wildcard, .id = 61, .name = "WILDCARD" },
    .{ .tag = .kw_int8, .id = 62, .name = "INT8" },
    .{ .tag = .kw_int16, .id = 63, .name = "INT16" },
    .{ .tag = .kw_int32, .id = 64, .name = "INT32" },
    .{ .tag = .kw_int64, .id = 65, .name = "INT64" },
    .{ .tag = .kw_int_native, .id = 66, .name = "INTNATIVE" },
    .{ .tag = .kw_uint8, .id = 67, .name = "UINT8" },
    .{ .tag = .kw_uint16, .id = 68, .name = "UINT16" },
    .{ .tag = .kw_uint32, .id = 69, .name = "UINT32" },
    .{ .tag = .kw_uint64, .id = 70, .name = "UINT64" },
    .{ .tag = .kw_uint_native, .id = 71, .name = "UINTNATIVE" },
    .{ .tag = .kw_float16, .id = 72, .name = "FLOAT16" },
    .{ .tag = .kw_float32, .id = 73, .name = "FLOAT32" },
    .{ .tag = .kw_float64, .id = 74, .name = "FLOAT64" },
    .{ .tag = .kw_rune, .id = 75, .name = "RUNE" },
    .{ .tag = .kw_bool, .id = 76, .name = "BOOLEAN" },
    .{ .tag = .kw_nothing, .id = 77, .name = "NOTHING" },
    .{ .tag = .kw_unit, .id = 78, .name = "UNIT" },
    .{ .tag = .kw_struct, .id = 79, .name = "STRUCT" },
    .{ .tag = .kw_enum, .id = 80, .name = "ENUM" },
    .{ .tag = .kw_varray, .id = 81, .name = "VARRAY" },
    .{ .tag = .kw_this_type, .id = 82, .name = "THISTYPE" },
    .{ .tag = .kw_package, .id = 83, .name = "PACKAGE" },
    .{ .tag = .kw_import, .id = 84, .name = "IMPORT" },
    .{ .tag = .kw_class, .id = 85, .name = "CLASS" },
    .{ .tag = .kw_interface, .id = 86, .name = "INTERFACE" },
    .{ .tag = .kw_func, .id = 87, .name = "FUNC" },
    .{ .tag = .kw_macro, .id = 88, .name = "MACRO" },
    .{ .tag = .kw_quote, .id = 89, .name = "QUOTE" },
    .{ .tag = .dollar, .id = 90, .name = "DOLLAR" },
    .{ .tag = .kw_let, .id = 91, .name = "LET" },
    .{ .tag = .kw_var, .id = 92, .name = "VAR" },
    .{ .tag = .kw_const, .id = 93, .name = "CONST" },
    .{ .tag = .kw_type, .id = 94, .name = "TYPE" },
    .{ .tag = .kw_init, .id = 95, .name = "INIT" },
    .{ .tag = .kw_this, .id = 96, .name = "THIS" },
    .{ .tag = .kw_super, .id = 97, .name = "SUPER" },
    .{ .tag = .kw_if, .id = 98, .name = "IF" },
    .{ .tag = .kw_else, .id = 99, .name = "ELSE" },
    .{ .tag = .kw_case, .id = 100, .name = "CASE" },
    .{ .tag = .kw_try, .id = 101, .name = "TRY" },
    .{ .tag = .kw_catch, .id = 102, .name = "CATCH" },
    .{ .tag = .kw_finally, .id = 103, .name = "FINALLY" },
    .{ .tag = .kw_for, .id = 104, .name = "FOR" },
    .{ .tag = .kw_do, .id = 105, .name = "DO" },
    .{ .tag = .kw_while, .id = 106, .name = "WHILE" },
    .{ .tag = .kw_throw, .id = 107, .name = "THROW" },
    .{ .tag = .kw_return, .id = 108, .name = "RETURN" },
    .{ .tag = .kw_continue, .id = 109, .name = "CONTINUE" },
    .{ .tag = .kw_break, .id = 110, .name = "BREAK" },
    .{ .tag = .kw_in, .id = 111, .name = "IN" },
    .{ .tag = .kw_not_in, .id = 112, .name = "NOT_IN" },
    .{ .tag = .kw_match, .id = 113, .name = "MATCH" },
    .{ .tag = .kw_where, .id = 114, .name = "WHERE" },
    .{ .tag = .kw_extend, .id = 115, .name = "EXTEND" },
    .{ .tag = .kw_with, .id = 116, .name = "WITH" },
    .{ .tag = .kw_prop, .id = 117, .name = "PROP" },
    .{ .tag = .kw_static, .id = 118, .name = "STATIC" },
    .{ .tag = .kw_public, .id = 119, .name = "PUBLIC" },
    .{ .tag = .kw_private, .id = 120, .name = "PRIVATE" },
    .{ .tag = .kw_internal, .id = 121, .name = "INTERNAL" },
    .{ .tag = .kw_protected, .id = 122, .name = "PROTECTED" },
    .{ .tag = .kw_override, .id = 123, .name = "OVERRIDE" },
    .{ .tag = .kw_redef, .id = 124, .name = "REDEF" },
    .{ .tag = .kw_abstract, .id = 125, .name = "ABSTRACT" },
    .{ .tag = .kw_sealed, .id = 126, .name = "SEALED" },
    .{ .tag = .kw_open, .id = 127, .name = "OPEN" },
    .{ .tag = .kw_foreign, .id = 128, .name = "FOREIGN" },
    .{ .tag = .kw_inout, .id = 129, .name = "INOUT" },
    .{ .tag = .kw_mut, .id = 130, .name = "MUT" },
    .{ .tag = .kw_unsafe, .id = 131, .name = "UNSAFE" },
    .{ .tag = .kw_operator, .id = 132, .name = "OPERATOR" },
    .{ .tag = .kw_spawn, .id = 133, .name = "SPAWN" },
    .{ .tag = .kw_synchronized, .id = 134, .name = "SYNCHRONIZED" },
    .{ .tag = .upperbound, .id = 135, .name = "UPPERBOUND" },
    .{ .tag = .kw_main, .id = 136, .name = "MAIN" },
    .{ .tag = .identifier, .id = 137, .name = "IDENTIFIER" },
    .{ .tag = .package_identifier, .id = 138, .name = "PACKAGE_IDENTIFIER" },
    .{ .tag = .integer_literal, .id = 139, .name = "INTEGER_LITERAL" },
    .{ .tag = .rune_byte_literal, .id = 140, .name = "RUNE_BYTE_LITERAL" },
    .{ .tag = .float_literal, .id = 141, .name = "FLOAT_LITERAL" },
    .{ .tag = .comment, .id = 142, .name = "COMMENT" },
    .{ .tag = .nl, .id = 143, .name = "NL" },
    .{ .tag = .end, .id = 144, .name = "END" },
    .{ .tag = .sentinel, .id = 145, .name = "SENTINEL" },
    .{ .tag = .rune_literal, .id = 146, .name = "RUNE_LITERAL" },
    .{ .tag = .string_literal, .id = 147, .name = "STRING_LITERAL" },
    .{ .tag = .jstring_literal, .id = 148, .name = "JSTRING_LITERAL" },
    .{ .tag = .multiline_string, .id = 149, .name = "MULTILINE_STRING" },
    .{ .tag = .multiline_raw_string, .id = 150, .name = "MULTILINE_RAW_STRING" },
    .{ .tag = .bool_literal, .id = 151, .name = "BOOL_LITERAL" },
    .{ .tag = .unit_literal, .id = 152, .name = "UNIT_LITERAL" },
    .{ .tag = .dollar_identifier, .id = 153, .name = "DOLLAR_IDENTIFIER" },
    .{ .tag = .annotation, .id = 154, .name = "ANNOTATION" },
    .{ .tag = .at_excl, .id = 155, .name = "AT_EXCL" },
    .{ .tag = .kw_common, .id = 156, .name = "COMMON" },
    .{ .tag = .kw_specific, .id = 157, .name = "SPECIFIC" },
    .{ .tag = .kw_perform, .id = 158, .name = "PERFORM" },
    .{ .tag = .kw_resume, .id = 159, .name = "RESUME" },
    .{ .tag = .kw_throwing, .id = 160, .name = "THROWING" },
    .{ .tag = .kw_handle, .id = 161, .name = "HANDLE" },
    .{ .tag = .illegal, .id = 162, .name = "ILLEGAL" },
    .{ .tag = .double_colon, .id = 163, .name = "DOUBLE_COLON" },
    .{ .tag = .kw_features, .id = 164, .name = "FEATURES" },
};

/// `TokenTag` 的枚举成员数量。
const tag_count = @typeInfo(TokenTag).@"enum".field_names.len;

/// 按 `@backingInt(TokenTag)` 下标索引的线格式数值表。
const tag_to_cj: [tag_count]CjKind = blk: {
    var table: [tag_count]CjKind = undefined;
    for (&table) |*slot| slot.* = 0;
    for (pairs) |p| table[@backingInt(p.tag)] = p.id;
    break :blk table;
};

/// 按线格式数值下标索引的 Zig 词法标签表；`null` 表示该数值没有一一对应的标签。
const cj_to_tag: [cj_kind_names.len]?TokenTag = blk: {
    var table: [cj_kind_names.len]?TokenTag = undefined;
    for (&table) |*slot| slot.* = null;
    for (pairs) |p| table[p.id] = p.tag;
    break :blk table;
};

/// 把 Zig 词法标签换算成线格式数值。
pub inline fn toCj(tag: TokenTag) CjKind {
    return tag_to_cj[@backingInt(tag)];
}

/// 把线格式数值换算成 Zig 词法标签；数值没有定义时返回 `null`。
///
/// 见模块文档：`RSHIFT`、`RSHIFT_ASSIGN`、`GE` 返回 `greater`，`COALESCING` 返回 `quest`。
pub fn fromCj(id: CjKind) ?TokenTag {
    return switch (id) {
        18 => .quest,
        // `RSHIFT`、`RSHIFT_ASSIGN`、`GE` 在 `common.TokenTag` 里都只有 `greater`。
        rshift, 43, 56 => .greater,
        else => if (id < cj_to_tag.len) cj_to_tag[id] else null,
    };
}

/// 线格式数值对应的名称；未定义时返回 `null`。
pub fn cjKindName(id: CjKind) ?[]const u8 {
    if (id >= cj_kind_names.len) return null;
    return cj_kind_names[id];
}

test "映射表覆盖全部 TokenTag 且数值唯一" {
    const tag_names = @typeInfo(TokenTag).@"enum".field_names;
    var seen = std.mem.zeroes([256]bool);
    var tag_seen = std.mem.zeroes([tag_names.len]bool);

    for (pairs) |p| {
        const field_index = @backingInt(p.tag);
        try std.testing.expect(!tag_seen[field_index]);
        tag_seen[field_index] = true;

        try std.testing.expect(p.id < 256);
        try std.testing.expect(!seen[p.id]);
        seen[p.id] = true;
    }

    for (tag_seen, tag_names) |covered, name| {
        if (!covered) {
            std.debug.print("未映射的 TokenTag: {s}\n", .{name});
            return error.MissingMapping;
        }
    }
}

test "映射表名称与 CJ 名称快照一致" {
    for (pairs) |p| {
        try std.testing.expectEqualStrings(p.name, cj_kind_names[p.id]);
    }
    try std.testing.expectEqual(@as(usize, 165), cj_kind_names.len);
    try std.testing.expectEqualStrings("ILLEGAL", cj_kind_names[162]);
    try std.testing.expectEqualStrings("FEATURES", cj_kind_names[164]);
}

test "双向换算往返" {
    inline for (@typeInfo(TokenTag).@"enum".field_values) |value| {
        const tag: TokenTag = @fromBackingInt(value);
        try std.testing.expectEqual(tag, fromCj(toCj(tag)).?);
    }
}

test "CJ 独有数值的换算" {
    try std.testing.expectEqual(TokenTag.greater, fromCj(rshift).?);
    try std.testing.expectEqual(TokenTag.greater, fromCj(43).?);
    try std.testing.expectEqual(TokenTag.greater, fromCj(56).?);
    try std.testing.expectEqual(TokenTag.quest, fromCj(18).?);
    // `JSTRING_LITERAL`（148）有对应标签，不再折叠为 `string_literal`
    try std.testing.expectEqual(TokenTag.jstring_literal, fromCj(148).?);
    try std.testing.expectEqual(@as(CjKind, 148), toCj(.jstring_literal));
    try std.testing.expect(fromCj(165) == null);
    try std.testing.expectEqual(TokenTag.kw_features, fromCj(164).?);
}
