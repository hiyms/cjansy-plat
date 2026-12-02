// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! `std.ast` 的 C ABI 单一来源：`ParseRes`、16 个 `CJ_*` 函数的签名、钩子表布局、
//! 布局版本号与归档里的数据符号。
//!
//! 逐条对应下面两份权威声明，顺序取 `ast_api.h` 的声明顺序：
//!
//! - `cangjie_runtime/stdlib/libs/std/ast/native/ast_api.h`（`extern "C"` 声明）
//! - `cangjie_runtime/stdlib/libs/std/ast/ffi.cj:17-50`（仓颉侧 `foreign` 声明）
//!
//! `ast_api.h` 未声明 `CJ_GetMacroPosition` 与 `CJ_AST_Float64ToCPointer`，这两条按
//! `ffi.cj` 的签名补在 [`entries`] 末尾；`ParseRes` 的字段名取 `ast_api.h` 的 `eMsg`。
//!
//! `macro-shim`（转发层）与 `macro-rt`（worker 侧实现）都从本文件取布局与签名，因此两侧
//! 不存在第二份抄写：转发层的 `comptime` 校验按 [`entries`] 核对每个导出函数，升级 SDK 时
//! 按上面两份文件更新 [`entries`] 即可，漏改会在编译期失败而不是在运行期把函数地址写进
//! 错误的槽位。

const std = @import("std");

/// `ast_api.h` 的 `StdAst::ParseRes`：解析结果节点与错误文本。
///
/// 转发层与 worker 只传递指向它的指针，从不解引用，也不负责释放。
pub const ParseRes = extern struct {
    /// flatbuffers 编码的 `ASTFormat.Node` 或带 4 字节长度头的 token 缓冲区。
    node: ?[*]u8,
    /// 失败文本，NUL 结尾；成功时为 null。
    e_msg: ?[*:0]u8,
};

/// `CJ_AST_Lex` 的签名：源码文本交给 worker 词法分析。
pub const LexFn = *const fn (fptr: ?*anyopaque, code: ?[*:0]const u8, code_len: i64) callconv(.c) ?*ParseRes;

/// `CJ_AST_ParseExpr` 的签名：token 流交给 worker 做表达式片段解析。
pub const ParseExprFn = *const fn (fptr: ?*anyopaque, tokens_bytes: ?[*]const u8, token_counter: ?*i64) callconv(.c) ?*ParseRes;

/// `CJ_AST_ParseDecl` 的签名：token 流交给 worker 做声明片段解析。
pub const ParseDeclFn = *const fn (fptr: ?*anyopaque, tokens_bytes: ?[*]const u8, token_counter: ?*i64) callconv(.c) ?*ParseRes;

/// `CJ_AST_ParsePropMemberDecl` 的签名：属性成员声明解析，作用域为属性访问器体。
pub const ParsePropMemberDeclFn = *const fn (fptr: ?*anyopaque, tokens_bytes: ?[*]const u8) callconv(.c) ?*ParseRes;

/// `CJ_AST_ParsePrimaryConstructor` 的签名：主构造器解析，作用域为类体。
pub const ParsePrimaryConstructorFn = *const fn (fptr: ?*anyopaque, tokens_bytes: ?[*]const u8) callconv(.c) ?*ParseRes;

/// `CJ_AST_ParsePattern` 的签名：token 流交给 worker 做模式片段解析。
pub const ParsePatternFn = *const fn (fptr: ?*anyopaque, tokens_bytes: ?[*]const u8, token_counter: ?*i64) callconv(.c) ?*ParseRes;

/// `CJ_AST_ParseType` 的签名：token 流交给 worker 做类型片段解析。
pub const ParseTypeFn = *const fn (fptr: ?*anyopaque, tokens_bytes: ?[*]const u8, token_counter: ?*i64) callconv(.c) ?*ParseRes;

/// `CJ_AST_ParseTopLevel` 的签名：整份文件解析。
pub const ParseTopLevelFn = *const fn (fptr: ?*anyopaque, tokens_bytes: ?[*]const u8) callconv(.c) ?*ParseRes;

/// `CJ_AST_ParseAnnotationArguments` 的签名：注解实参解析。worker 侧不需要上下文对象。
pub const ParseAnnotationArgumentsFn = *const fn (tokens_bytes: ?[*]const u8) callconv(.c) ?*ParseRes;

/// `CJ_CheckParentContext` 的签名：父宏调用全名链匹配，`report` 决定是否上报失败诊断。
pub const CheckParentContextFn = *const fn (fptr: ?*anyopaque, parent: ?[*]u8, report: bool) callconv(.c) bool;

/// `CJ_SetItemInfo` 的签名：子宏通过 `setItem` 发送消息，`value` 的解释由 `value_type` 决定。
pub const SetItemInfoFn = *const fn (fptr: ?*anyopaque, key: ?[*]u8, value: ?*anyopaque, value_type: u8) callconv(.c) void;

/// `CJ_GetChildMessages` 的签名：取子宏消息表，返回以空指针结尾的三层指针数组。
pub const GetChildMessagesFn = *const fn (fptr: ?*anyopaque, children: ?[*]u8) callconv(.c) ?*?*?*anyopaque;

/// `CJ_CheckAddSpace` 的签名：判定相邻 token 之间是否需要补空格，结果写回 `space_flag`。
pub const CheckAddSpaceFn = *const fn (tokens_bytes: ?[*]const u8, space_flag: ?*bool) callconv(.c) void;

/// `CJ_AST_DiagReport` 的签名：宏体上报诊断，返回诊断是否被接受。
pub const DiagReportFn = *const fn (
    fptr: ?*anyopaque,
    level: ?*const i32,
    tokens_bytes: ?[*]const u8,
    message: ?[*:0]const u8,
    hint: ?[*:0]const u8,
) callconv(.c) u8;

/// `CJ_GetMacroPosition` 的签名：回写宏调用起点。`ast_api.h` 未声明它，签名取自 `ffi.cj`。
pub const GetMacroPositionFn = *const fn (fptr: ?*anyopaque, file_id: ?*u32, line: ?*i32, column: ?*i32) callconv(.c) void;

/// `CJ_AST_Float64ToCPointer` 的签名：`Float64` 字面量文本格式化。
///
/// `ast_api.h` 未声明它也签名取自 `ffi.cj`，返回值是 C 字符串。
pub const Float64ToCPointerFn = *const fn (num: f64) callconv(.c) ?[*:0]const u8;

/// ABI 的一条登记：归档里的 C 符号、钩子表字段名与函数指针类型。
pub const Entry = struct {
    /// 归档里导出的 C 符号，也是 `macro-shim` 的导出函数名。
    symbol: []const u8,
    /// 钩子表 [`Hooks`] 的字段名。
    field: []const u8,
    /// 函数指针类型，带 `callconv(.c)`。
    Fn: type,
};

/// 钩子表的槽位顺序表：既是 ABI 版本 1 的槽位定义，也是归档必须导出的 `CJ_*` 符号集合。
///
/// 顺序与 `ast_api.h` 的声明顺序一致，末尾两条按 `ffi.cj` 补足到 16 项。字段名是
/// [`Hooks`] 的字段名，`macro-rt` 的 `hooks.bound()` 按同一组名字填表。
pub const entries = [_]Entry{
    .{ .symbol = "CJ_AST_Lex", .field = "lex", .Fn = LexFn },
    .{ .symbol = "CJ_AST_ParseExpr", .field = "parse_expr", .Fn = ParseExprFn },
    .{ .symbol = "CJ_AST_ParseDecl", .field = "parse_decl", .Fn = ParseDeclFn },
    .{ .symbol = "CJ_AST_ParsePropMemberDecl", .field = "parse_prop_member_decl", .Fn = ParsePropMemberDeclFn },
    .{ .symbol = "CJ_AST_ParsePrimaryConstructor", .field = "parse_primary_constructor", .Fn = ParsePrimaryConstructorFn },
    .{ .symbol = "CJ_AST_ParsePattern", .field = "parse_pattern", .Fn = ParsePatternFn },
    .{ .symbol = "CJ_AST_ParseType", .field = "parse_type", .Fn = ParseTypeFn },
    .{ .symbol = "CJ_AST_ParseTopLevel", .field = "parse_top_level", .Fn = ParseTopLevelFn },
    .{ .symbol = "CJ_AST_ParseAnnotationArguments", .field = "parse_annotation_arguments", .Fn = ParseAnnotationArgumentsFn },
    .{ .symbol = "CJ_CheckParentContext", .field = "check_parent_context", .Fn = CheckParentContextFn },
    .{ .symbol = "CJ_SetItemInfo", .field = "set_item_info", .Fn = SetItemInfoFn },
    .{ .symbol = "CJ_GetChildMessages", .field = "get_child_messages", .Fn = GetChildMessagesFn },
    .{ .symbol = "CJ_CheckAddSpace", .field = "check_add_space", .Fn = CheckAddSpaceFn },
    .{ .symbol = "CJ_AST_DiagReport", .field = "diag_report", .Fn = DiagReportFn },
    .{ .symbol = "CJ_GetMacroPosition", .field = "get_macro_position", .Fn = GetMacroPositionFn },
    .{ .symbol = "CJ_AST_Float64ToCPointer", .field = "float64_to_c_pointer", .Fn = Float64ToCPointerFn },
};

/// 转发钩子表：16 个 `CJ_*` 函数的实现地址，由 worker 在 `dlopen` 之后写入。
///
/// 由 [`entries`] 生成：字段顺序即 ABI 版本 1 的槽位顺序，字段类型是类型擦除的函数指针。
/// 每份宏包里各有一份实例，因此绑定按 `(worker, 宏包)` 组合进行，不跨库共享。
pub const Hooks = hooksType();

/// 按 [`entries`] 生成钩子表类型：字段名取 `field`，字段类型是 `*const anyopaque`。
///
/// 字段类型有意擦除：转发层按 [`hook`] 取回登记的函数指针类型，架构无关的布局只由
/// [`entries`] 的顺序与字段名决定。
fn hooksType() type {
    var names: [entries.len][:0]const u8 = undefined;
    var types: [entries.len]type = undefined;
    for (entries, 0..) |entry, index| {
        names[index] = entry.field[0..entry.field.len :0];
        types[index] = *const anyopaque;
    }
    return @Struct(.@"extern", null, &names, &types, &@splat(.{}));
}

/// 钩子表布局版本：worker 用它校验宏包是由本仓库构建的归档链接出来的。
///
/// 槽位顺序、函数签名或字段含义变化时必须递增。
pub const shim_abi_version: u32 = 1;

/// 归档中必须出现的非函数符号：钩子表实例与 ABI 版本号。
pub const data_symbols = [_][]const u8{ "macro_shim_hooks", "macro_shim_abi_version" };

/// 按字段名查槽位下标，即该字段在 [`entries`] 中的位置。
///
/// 未知字段名在编译期报错，避免调用方写出 `entries` 里不存在的槽位。
pub fn slotIndex(comptime field: []const u8) usize {
    return comptime blk: {
        for (entries, 0..) |entry, index| {
            if (std.mem.eql(u8, entry.field, field)) break :blk index;
        }
        @compileError("ffi_abi.entries 里没有字段 " ++ field);
    };
}

/// 取出钩子表 `table` 中 `field` 槽位的实现地址，类型是 [`entries`] 里登记的函数指针类型。
///
/// 调用方必须用 `@call` 调用返回值：这样实参与返回值都按登记的签名检查，写错的转发函数
/// 在编译期失败，而不是在运行期按错误的签名调用。
pub fn hook(comptime field: []const u8, table: *const Hooks) entries[slotIndex(field)].Fn {
    const slot = comptime entries[slotIndex(field)].field;
    return @ptrCast(@field(table.*, slot));
}

test "entries 收录 16 个互不相同的 CJ_ 符号" {
    try std.testing.expectEqual(@as(usize, 16), entries.len);
    // `Entry` 带 `type` 字段，只能以 comptime 值参与循环。
    inline for (entries, 0..) |_, index| {
        const entry = comptime entries[index];
        try std.testing.expect(std.mem.startsWith(u8, entry.symbol, "CJ_"));
        try std.testing.expect(entry.field.len != 0);
        inline for (0..index) |earlier| {
            const previous = comptime entries[earlier];
            try std.testing.expect(!std.mem.eql(u8, previous.symbol, entry.symbol));
            try std.testing.expect(!std.mem.eql(u8, previous.field, entry.field));
        }
    }
}

test "钩子表布局与 entries 一致" {
    const field_names = comptime std.meta.fieldNames(Hooks);
    try std.testing.expectEqual(entries.len, field_names.len);
    inline for (field_names, 0..) |name, index| {
        try std.testing.expectEqualStrings(entries[index].field, name);
    }
    try std.testing.expectEqual(entries.len * @sizeOf(*const anyopaque), @sizeOf(Hooks));
    comptime {
        for (@typeInfo(Hooks).@"struct".field_types) |field_type| {
            if (field_type != *const anyopaque) @compileError("钩子表字段必须是类型擦除的函数指针");
        }
    }
}

test "slotIndex 按字段名回映槽位" {
    inline for (entries, 0..) |_, index| {
        try std.testing.expectEqual(index, slotIndex(comptime entries[index].field));
    }
}

test "data_symbols 与条目内容" {
    try std.testing.expectEqual(@as(usize, 2), data_symbols.len);
    try std.testing.expectEqualStrings("macro_shim_hooks", data_symbols[0]);
    try std.testing.expectEqualStrings("macro_shim_abi_version", data_symbols[1]);
    try std.testing.expectEqual(@as(u32, 1), shim_abi_version);
}
