// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 仓颉符号编码使用的全部字面前缀、长度常量与运算符编码表。

const std = @import("std");

/// 符号整体的起始前缀，其后是嵌套声明标记。
pub const cangjie_prefix = "_C";
/// 嵌套声明标记。
pub const nested_prefix = "N";
/// 嵌套声明与类型体的结束标记。
pub const suffix = "E";
/// 全局变量初始化函数前缀。
pub const global_variable_init_prefix = "GV";
/// 包级初始化函数前缀。
pub const global_package_init_prefix = "GP";
/// 文件级初始化函数前缀。
pub const global_file_init_prefix = "GF";
/// 默认参数初始化函数前缀。
pub const func_para_init_prefix = "PI";
/// 属性访问器编码后缀。
pub const prop_get_suffix = "pg";
/// 属性赋值器编码后缀。
pub const prop_set_suffix = "ps";
/// C 函数类型前缀。
pub const cfunc_prefix = "FC";
/// 普通函数类型前缀。
pub const general_func_prefix = "F0";
/// 私有声明所在文件的标识前缀。
pub const file_id_prefix = "U";
/// 结构体类型前缀。
pub const type_struct_prefix = "R";
/// 类与接口类型前缀。
pub const type_class_prefix = "C";
/// 枚举类型前缀。
pub const type_enum_prefix = "N";
/// 原始数组类型前缀。
pub const type_array_prefix = "A";
/// 函数参数列表前缀。
pub const func_param_type_prefix = "H";
/// 无参数函数或函数类型的空参数占位前缀。
pub const void_ty_suffix = "v";
/// 作用域内序号前缀。
pub const count_prefix = "K";
/// lambda 前缀。
pub const lambda_prefix = "L";
/// 扩展声明前缀。
pub const extend_prefix = "X";
/// 用户 `main` 函数的编码名。
pub const user_main_mangled_name = "user.main";
/// 类型参数声明前缀。
pub const generic_prefix = "I";
/// 匿名变量前缀。
pub const anonymous_variable_prefix = "0";
/// 名字压缩引用前缀。
pub const compressed_prefix = "Y";
/// 指针类型前缀。
pub const pointer_prefix = "P";
/// 变长数组类型前缀。
pub const varray_prefix = "V";
/// 元组类型前缀。
pub const tuple_prefix = "T";
/// 类型参数引用前缀。
pub const generic_type_prefix = "G";
/// 标识符前置的 `@` 标记。
pub const at_prefix = "@";
/// 数据类型模态前缀。
pub const type_mode_prefix = "Q";
/// `this` 模态前缀。
pub const this_mode_prefix = "W";
/// 模块分割符。
pub const dollar_prefix = "$";
/// 文件标识与包装函数的结束字符。
pub const mangle_end: u8 = '$';
/// 通配符与数字编码的结束标记。
pub const wildcard_prefix = "_";

/// 原始类型编码字符集合。
pub const primitive_prefix_set = "nucbfdasilqhtjmrDv";

/// 编译期生成的函数包装后缀。
pub const wrapped_function_suffix_info = "<compiler generated>";
/// C 函数包装后缀。
pub const cfunction_wrapper_suffix = "$real";
/// 内部函数（lambda）路径标记。
pub const inner_function_prefix = "$lambda.";
/// 包装函数前缀。
pub const wrapped_function_prefix = "_CV";
/// 仓颉源文件扩展名。
pub const source_extension = ".cj";

/// 文件名去扩展名后允许直接使用名字的最大长度。
pub const file_name_stem_max = 12;
/// 文件哈希编码长度。
pub const file_hash_len = 13;
/// 两字符前缀（如 `_C`、`CN`）、特殊名字（运算符、属性访问器、`std` 包短名）与 `Dh` 的统一长度。
pub const special_name_len = 2;

/// 运算符与两字符编码的一条对应关系。
pub const OperatorEntry = struct {
    /// 运算符符号。
    symbol: []const u8,
    /// 编码后的两字符。
    code: []const u8,
};

/// 全部运算符与两字符编码的成对表，与编译器 `MangleUtils::OPERATOR_TYPE_MANGLE` 逐条对应。
pub const operator_entries = [_]OperatorEntry{
    .{ .symbol = "[]", .code = "ix" },
    .{ .symbol = "!", .code = "nt" },
    .{ .symbol = "-", .code = "ng" },
    .{ .symbol = "**", .code = "pw" },
    .{ .symbol = "*", .code = "ml" },
    .{ .symbol = "/", .code = "dv" },
    .{ .symbol = "%", .code = "rm" },
    .{ .symbol = "+", .code = "pl" },
    .{ .symbol = "<<", .code = "ls" },
    .{ .symbol = ">>", .code = "rs" },
    .{ .symbol = "<", .code = "lt" },
    .{ .symbol = ">", .code = "gt" },
    .{ .symbol = "<=", .code = "le" },
    .{ .symbol = ">=", .code = "ge" },
    .{ .symbol = "==", .code = "eq" },
    .{ .symbol = "!=", .code = "ne" },
    .{ .symbol = "&", .code = "an" },
    .{ .symbol = "^", .code = "eo" },
    .{ .symbol = "|", .code = "or" },
    .{ .symbol = "()", .code = "cl" },
};

/// 取运算符对应的两字符编码；不在表内返回 `null`。
///
/// 返回值借用编译期常量表，调用方不得释放。
pub fn operatorCode(symbol: []const u8) ?[]const u8 {
    for (&operator_entries) |*entry| {
        if (std.mem.eql(u8, entry.symbol, symbol)) return entry.code;
    }
    return null;
}

/// 取两字符编码对应的运算符符号；不在表内返回 `null`。
///
/// 返回值借用编译期常量表，调用方不得释放。
pub fn operatorSymbol(code: []const u8) ?[]const u8 {
    if (code.len != special_name_len) return null;
    for (&operator_entries) |*entry| {
        if (std.mem.eql(u8, entry.code, code)) return entry.symbol;
    }
    return null;
}

/// 判断两字符编码是否属于运算符编码表。
pub fn isOperatorCode(code: []const u8) bool {
    return operatorSymbol(code) != null;
}

/// 名字压缩使用的 base62 字符表，数字在前、大写字母居中、小写字母在后。
pub const mangling_number_chars = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz";
/// 文件哈希使用的 base62 字符表，数字在前、小写字母居中、大写字母在后。
pub const file_hash_chars = "0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ";

/// 输入长度不足的错误描述。
pub const message_length_exceeded = "exceed the input string length";

test "运算符成对表双向可查且编码互不重复" {
    for (&operator_entries) |*entry| {
        try std.testing.expectEqualStrings(entry.code, operatorCode(entry.symbol).?);
        try std.testing.expectEqualStrings(entry.symbol, operatorSymbol(entry.code).?);
        try std.testing.expect(isOperatorCode(entry.code));
    }
    try std.testing.expectEqual(@as(?[]const u8, null), operatorCode("???"));
    try std.testing.expectEqual(@as(?[]const u8, null), operatorSymbol("zz"));
    try std.testing.expect(!isOperatorCode("zz"));
}
