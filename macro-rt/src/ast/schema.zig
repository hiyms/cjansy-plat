// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! `StdAstFormat.fbs` 中未被生成代码覆盖的常量：数值枚举与 `ast_kind` 字符串。
//!
//! 表结构、字段名与联合标签由 `macro-rt/src/ast/gen/StdAstFormat.zig`（`zig build gen-ast`
//! 生成）提供；这里只保留 schema 用 `ushort` 表达、生成侧没有对应枚举的数值，以及
//! CST 标签到 `ast_kind` 字符串的映射。

const std = @import("std");
const common = @import("common");

const SyntaxKind = common.SyntaxKind;

/// 仓颉 `TypeKind` 数值，`PrimitiveType.kind` 与 `PrimitiveTypeExpr.kind` 使用。
pub const TypeKind = enum(u16) {
    invalid = 0,
    unit = 1,
    int8 = 2,
    int16 = 3,
    int32 = 4,
    int64 = 5,
    int_native = 6,
    ideal_int = 7,
    uint8 = 8,
    uint16 = 9,
    uint32 = 10,
    uint64 = 11,
    uint_native = 12,
    float16 = 13,
    float32 = 14,
    float64 = 15,
    ideal_float = 16,
    rune = 17,
    nothing = 18,
    boolean = 19,
};

/// `LitConstExpr.literal_const_kind`。
pub const LitConstKind = enum(u16) {
    integer = 0,
    rune_byte = 1,
    float = 2,
    rune = 3,
    string = 4,
    jstring = 5,
    boolean = 6,
    unit = 7,
    none = 8,
};

/// `LitConstExpr.string_kind`。
pub const StringKind = enum(u16) {
    normal = 0,
    jstring = 1,
    multiline = 2,
    multiline_raw = 3,
};

/// CST 标签对应的 `ast_kind` 字符串；没有对应表时返回 `null`。
///
/// `path_expr`、字面量与 `enum_constructor` 这类需要看节点内容才能决定的标签不在此表中，
/// 由各编码器按结构分派。
pub fn astKind(kind: SyntaxKind) ?[]const u8 {
    return switch (kind) {
        .block => "block",
        .wildcard_expr => "wildcard_expr",
        .call_expr => "call_expr",
        .paren_expr => "paren_expr",
        .binary_expr => "binary_expr",
        .unary_expr => "unary_expr",
        .inc_or_dec_expr => "inc_or_dec_expr",
        .assign_expr => "assign_expr",
        .range_expr => "range_expr",
        .is_expr => "is_expr",
        .as_expr => "as_expr",
        .type_conv_expr => "type_conv_expr",
        .if_expr => "if_expr",
        .match_expr => "match_expr",
        .while_expr => "while_expr",
        .do_while_expr => "do_while_expr",
        .for_in_expr => "for_in_expr",
        .let_pattern_destructor => "let_pattern_destructor",
        .try_expr => "try_expr",
        .throw_expr => "throw_expr",
        .return_expr => "return_expr",
        .jump_expr => "jump_expr",
        .lambda_expr => "lambda_expr",
        .trailing_closure_expr => "trailing_closure_expr",
        .spawn_expr => "spawn_expr",
        .synchronized_expr => "synchronized_expr",
        .quote_expr => "quote_expr",
        .macro_expand_expr => "macro_expand_expr",
        .perform_expr => "perform_expr",
        .resume_expr => "resume_expr",
        .tuple_lit => "tuple_lit_expr",
        .array_lit => "array_lit_expr",
        .varray_expr => "array_expr",
        .subscript_expr => "subscript_expr",
        .optional_expr => "optional_expr",

        .class_decl => "class_decl",
        .interface_decl => "interface_decl",
        .struct_decl => "struct_decl",
        .enum_decl => "enum_decl",
        .func_decl => "func_decl",
        .main_decl => "main_decl",
        .macro_decl => "macro_decl",
        .var_decl => "var_decl",
        .prop_decl => "prop_decl",
        .type_alias_decl => "type_alias_decl",
        .extend_decl => "extend_decl",
        .primary_ctor_decl => "primary_ctor_decl",
        .macro_expand_decl => "macro_expand_decl",
        .macro_expand_param => "macro_expand_param",
        .func_param => "func_param",
        .generic_constraint => "generic_constraint",
        .macro_attributes => "macro_invocation",

        .primitive_type => "primitive_type",
        .paren_type => "paren_type",
        .tuple_type => "tuple_type",
        .func_type => "func_type",
        .option_type => "option_type",
        .varray_type => "varray_type",
        .constant_type => "constant_type",
        .this_type => "this_type",

        .wildcard_pattern => "wildcard_pattern",
        .var_pattern => "var_pattern",
        .const_pattern => "const_pattern",
        .tuple_pattern => "tuple_pattern",
        .enum_pattern => "enum_pattern",
        .type_pattern => "type_pattern",
        .except_type_pattern => "except_type_pattern",
        .command_type_pattern => "effect_type_pattern",

        .source_file => "file",
        .annotation => "annotation",
        .class_body => "class_body",
        .struct_body => "struct_body",
        .interface_body => "interface_body",
        .func_param_list => "func_param_list",
        .func_arg => "func_arg",
        .match_case => "match_case",
        .match_case_other => "match_case_other",
        .import_spec => "import_spec",
        .import_content => "import_content",
        .package_header => "package_spec",
        .feature_id => "feature_id",
        .features_set => "features_set",
        .features_directive => "features_directive",
        .type_parameter => "generic_param_decl",
        else => null,
    };
}

test "ast_kind 特殊字符串" {
    try std.testing.expectEqualStrings("effect_type_pattern", astKind(.command_type_pattern).?);
    try std.testing.expectEqualStrings("class_body", astKind(.class_body).?);
    try std.testing.expect(astKind(.kw_func) == null);
}

test "入库的 schema 摘要与 .fbs 内容一致" {
    const digest = @import("gen/schema_digest.zig");

    var expected: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    _ = try std.fmt.hexToBytes(&expected, digest.sha256);

    // `StdAstFormat.fbs` 由 `build.zig` 以匿名导入挂到本模块（路径在模块根之外）。
    var actual: [std.crypto.hash.sha2.Sha256.digest_length]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(@embedFile("StdAstFormat.fbs"), &actual, .{});

    try std.testing.expectEqualSlices(u8, &expected, &actual);
}
