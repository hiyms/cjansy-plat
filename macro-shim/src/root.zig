// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! `libcangjie-std-astFFI.a` 转发层，见 `macro-rt/DESIGN.md` 第四节。
//!
//! 宏包由 `cjc` 链接时在内置库目录里查找同名归档，本模块构建的归档覆盖它：归档里的
//! 16 个 `CJ_*` 符号各是一次 C ABI 薄转发，真正的实现在 worker 进程里，地址由 worker
//! 在 `dlopen` 之后写入 [`macro_shim_hooks`]。
//!
//! 槽位顺序、函数签名与布局版本号只有一份定义，在 [`ffi_abi`]（`src/ffi_abi.zig`）里；
//! 本模块按该登记生成钩子表、核对每个导出函数的签名，转发体则按槽位字段名取实现地址。
//!
//! 归档不依赖 libc、不引用任何外部符号、不做分配：一次转发只是一次函数指针调用，
//! 未绑定的槽位调用 `unbound_*` 系列实现的 `@trap()`，那只能是装配错误。

/// `std.ast` 的 C ABI 单一来源：钩子表布局、16 个函数签名与数据符号。
pub const ffi_abi = @import("ffi_abi.zig");

/// 未绑定槽位的占位实现对应的函数名：字段 `parse_expr` 对应 `unbound_parse_expr`。
fn unboundName(comptime field: []const u8) []const u8 {
    return "unbound_" ++ field;
}

/// 用 `unbound_*` 占位实现填满钩子表的所有槽位。
///
/// 字段名到占位实现名的映射由 [`ffi_abi.entries`] 给出，因此漏写或改名都会在编译期
/// 因 `@field` 找不到声明而失败。
fn unboundTable() ffi_abi.Hooks {
    var table: ffi_abi.Hooks = undefined;
    inline for (ffi_abi.entries, 0..) |_, index| {
        const field = comptime ffi_abi.entries[index].field;
        @field(table, field) = &@field(@This(), unboundName(field));
    }
    return table;
}

/// 未绑定槽位的占位实现：装配错误才会走到，直接陷入以便定位。
fn unbound_lex(fptr: ?*anyopaque, code: ?[*:0]const u8, code_len: i64) callconv(.c) ?*ffi_abi.ParseRes {
    _ = fptr;
    _ = code;
    _ = code_len;
    @trap();
}

/// 未绑定槽位的占位实现，见 [`unbound_lex`]。
fn unbound_parse_expr(fptr: ?*anyopaque, tokens_bytes: ?[*]const u8, token_counter: ?*i64) callconv(.c) ?*ffi_abi.ParseRes {
    _ = fptr;
    _ = tokens_bytes;
    _ = token_counter;
    @trap();
}

/// 未绑定槽位的占位实现，见 [`unbound_lex`]。
fn unbound_parse_decl(fptr: ?*anyopaque, tokens_bytes: ?[*]const u8, token_counter: ?*i64) callconv(.c) ?*ffi_abi.ParseRes {
    _ = fptr;
    _ = tokens_bytes;
    _ = token_counter;
    @trap();
}

/// 未绑定槽位的占位实现，见 [`unbound_lex`]。
fn unbound_parse_prop_member_decl(fptr: ?*anyopaque, tokens_bytes: ?[*]const u8) callconv(.c) ?*ffi_abi.ParseRes {
    _ = fptr;
    _ = tokens_bytes;
    @trap();
}

/// 未绑定槽位的占位实现，见 [`unbound_lex`]。
fn unbound_parse_primary_constructor(fptr: ?*anyopaque, tokens_bytes: ?[*]const u8) callconv(.c) ?*ffi_abi.ParseRes {
    _ = fptr;
    _ = tokens_bytes;
    @trap();
}

/// 未绑定槽位的占位实现，见 [`unbound_lex`]。
fn unbound_parse_pattern(fptr: ?*anyopaque, tokens_bytes: ?[*]const u8, token_counter: ?*i64) callconv(.c) ?*ffi_abi.ParseRes {
    _ = fptr;
    _ = tokens_bytes;
    _ = token_counter;
    @trap();
}

/// 未绑定槽位的占位实现，见 [`unbound_lex`]。
fn unbound_parse_type(fptr: ?*anyopaque, tokens_bytes: ?[*]const u8, token_counter: ?*i64) callconv(.c) ?*ffi_abi.ParseRes {
    _ = fptr;
    _ = tokens_bytes;
    _ = token_counter;
    @trap();
}

/// 未绑定槽位的占位实现，见 [`unbound_lex`]。
fn unbound_parse_top_level(fptr: ?*anyopaque, tokens_bytes: ?[*]const u8) callconv(.c) ?*ffi_abi.ParseRes {
    _ = fptr;
    _ = tokens_bytes;
    @trap();
}

/// 未绑定槽位的占位实现，见 [`unbound_lex`]。
fn unbound_parse_annotation_arguments(tokens_bytes: ?[*]const u8) callconv(.c) ?*ffi_abi.ParseRes {
    _ = tokens_bytes;
    @trap();
}

/// 未绑定槽位的占位实现，见 [`unbound_lex`]。
fn unbound_check_parent_context(fptr: ?*anyopaque, parent: ?[*]u8, report: bool) callconv(.c) bool {
    _ = fptr;
    _ = parent;
    _ = report;
    @trap();
}

/// 未绑定槽位的占位实现，见 [`unbound_lex`]。
fn unbound_set_item_info(fptr: ?*anyopaque, key: ?[*]u8, value: ?*anyopaque, value_type: u8) callconv(.c) void {
    _ = fptr;
    _ = key;
    _ = value;
    _ = value_type;
    @trap();
}

/// 未绑定槽位的占位实现，见 [`unbound_lex`]。
fn unbound_get_child_messages(fptr: ?*anyopaque, children: ?[*]u8) callconv(.c) ?*?*?*anyopaque {
    _ = fptr;
    _ = children;
    @trap();
}

/// 未绑定槽位的占位实现，见 [`unbound_lex`]。
fn unbound_check_add_space(tokens_bytes: ?[*]const u8, space_flag: ?*bool) callconv(.c) void {
    _ = tokens_bytes;
    _ = space_flag;
    @trap();
}

/// 未绑定槽位的占位实现，见 [`unbound_lex`]。
fn unbound_diag_report(
    fptr: ?*anyopaque,
    level: ?*const i32,
    tokens_bytes: ?[*]const u8,
    message: ?[*:0]const u8,
    hint: ?[*:0]const u8,
) callconv(.c) u8 {
    _ = fptr;
    _ = level;
    _ = tokens_bytes;
    _ = message;
    _ = hint;
    @trap();
}

/// 未绑定槽位的占位实现，见 [`unbound_lex`]。
fn unbound_get_macro_position(fptr: ?*anyopaque, file_id: ?*u32, line: ?*i32, column: ?*i32) callconv(.c) void {
    _ = fptr;
    _ = file_id;
    _ = line;
    _ = column;
    @trap();
}

/// 未绑定槽位的占位实现，见 [`unbound_lex`]。
fn unbound_float64_to_c_pointer(num: f64) callconv(.c) ?[*:0]const u8 {
    _ = num;
    @trap();
}

/// 钩子表实例，worker 在 `dlopen` 成功后写入 16 个槽位。
pub export var macro_shim_hooks: ffi_abi.Hooks = unboundTable();

/// [`ffi_abi.shim_abi_version`] 的符号形式，供 worker 从宏包里读出并校验。
pub export const macro_shim_abi_version: u32 = ffi_abi.shim_abi_version;

/// 转发到 `macro_shim_hooks.lex`，签名见 [`ffi_abi.LexFn`]（`ast_api.h` 的 `CJ_AST_Lex`）。
pub export fn CJ_AST_Lex(fptr: ?*anyopaque, code: ?[*:0]const u8, code_len: i64) callconv(.c) ?*ffi_abi.ParseRes {
    return @call(.auto, ffi_abi.hook("lex", &macro_shim_hooks), .{ fptr, code, code_len });
}

/// 转发到 `macro_shim_hooks.parse_expr`，签名见 [`ffi_abi.ParseExprFn`]。
pub export fn CJ_AST_ParseExpr(fptr: ?*anyopaque, tokens_bytes: ?[*]const u8, token_counter: ?*i64) callconv(.c) ?*ffi_abi.ParseRes {
    return @call(.auto, ffi_abi.hook("parse_expr", &macro_shim_hooks), .{ fptr, tokens_bytes, token_counter });
}

/// 转发到 `macro_shim_hooks.parse_decl`，签名见 [`ffi_abi.ParseDeclFn`]。
pub export fn CJ_AST_ParseDecl(fptr: ?*anyopaque, tokens_bytes: ?[*]const u8, token_counter: ?*i64) callconv(.c) ?*ffi_abi.ParseRes {
    return @call(.auto, ffi_abi.hook("parse_decl", &macro_shim_hooks), .{ fptr, tokens_bytes, token_counter });
}

/// 转发到 `macro_shim_hooks.parse_prop_member_decl`，签名见 [`ffi_abi.ParsePropMemberDeclFn`]。
pub export fn CJ_AST_ParsePropMemberDecl(fptr: ?*anyopaque, tokens_bytes: ?[*]const u8) callconv(.c) ?*ffi_abi.ParseRes {
    return @call(.auto, ffi_abi.hook("parse_prop_member_decl", &macro_shim_hooks), .{ fptr, tokens_bytes });
}

/// 转发到 `macro_shim_hooks.parse_primary_constructor`，签名见 [`ffi_abi.ParsePrimaryConstructorFn`]。
pub export fn CJ_AST_ParsePrimaryConstructor(fptr: ?*anyopaque, tokens_bytes: ?[*]const u8) callconv(.c) ?*ffi_abi.ParseRes {
    return @call(.auto, ffi_abi.hook("parse_primary_constructor", &macro_shim_hooks), .{ fptr, tokens_bytes });
}

/// 转发到 `macro_shim_hooks.parse_pattern`，签名见 [`ffi_abi.ParsePatternFn`]。
pub export fn CJ_AST_ParsePattern(fptr: ?*anyopaque, tokens_bytes: ?[*]const u8, token_counter: ?*i64) callconv(.c) ?*ffi_abi.ParseRes {
    return @call(.auto, ffi_abi.hook("parse_pattern", &macro_shim_hooks), .{ fptr, tokens_bytes, token_counter });
}

/// 转发到 `macro_shim_hooks.parse_type`，签名见 [`ffi_abi.ParseTypeFn`]。
pub export fn CJ_AST_ParseType(fptr: ?*anyopaque, tokens_bytes: ?[*]const u8, token_counter: ?*i64) callconv(.c) ?*ffi_abi.ParseRes {
    return @call(.auto, ffi_abi.hook("parse_type", &macro_shim_hooks), .{ fptr, tokens_bytes, token_counter });
}

/// 转发到 `macro_shim_hooks.parse_top_level`，签名见 [`ffi_abi.ParseTopLevelFn`]。
pub export fn CJ_AST_ParseTopLevel(fptr: ?*anyopaque, tokens_bytes: ?[*]const u8) callconv(.c) ?*ffi_abi.ParseRes {
    return @call(.auto, ffi_abi.hook("parse_top_level", &macro_shim_hooks), .{ fptr, tokens_bytes });
}

/// 转发到 `macro_shim_hooks.parse_annotation_arguments`，签名见 [`ffi_abi.ParseAnnotationArgumentsFn`]。
pub export fn CJ_AST_ParseAnnotationArguments(tokens_bytes: ?[*]const u8) callconv(.c) ?*ffi_abi.ParseRes {
    return @call(.auto, ffi_abi.hook("parse_annotation_arguments", &macro_shim_hooks), .{tokens_bytes});
}

/// 转发到 `macro_shim_hooks.check_parent_context`，签名见 [`ffi_abi.CheckParentContextFn`]。
pub export fn CJ_CheckParentContext(fptr: ?*anyopaque, parent: ?[*]u8, report: bool) callconv(.c) bool {
    return @call(.auto, ffi_abi.hook("check_parent_context", &macro_shim_hooks), .{ fptr, parent, report });
}

/// 转发到 `macro_shim_hooks.set_item_info`，签名见 [`ffi_abi.SetItemInfoFn`]。
pub export fn CJ_SetItemInfo(fptr: ?*anyopaque, key: ?[*]u8, value: ?*anyopaque, value_type: u8) callconv(.c) void {
    @call(.auto, ffi_abi.hook("set_item_info", &macro_shim_hooks), .{ fptr, key, value, value_type });
}

/// 转发到 `macro_shim_hooks.get_child_messages`，签名见 [`ffi_abi.GetChildMessagesFn`]。
pub export fn CJ_GetChildMessages(fptr: ?*anyopaque, children: ?[*]u8) callconv(.c) ?*?*?*anyopaque {
    return @call(.auto, ffi_abi.hook("get_child_messages", &macro_shim_hooks), .{ fptr, children });
}

/// 转发到 `macro_shim_hooks.check_add_space`，签名见 [`ffi_abi.CheckAddSpaceFn`]。
pub export fn CJ_CheckAddSpace(tokens_bytes: ?[*]const u8, space_flag: ?*bool) callconv(.c) void {
    @call(.auto, ffi_abi.hook("check_add_space", &macro_shim_hooks), .{ tokens_bytes, space_flag });
}

/// 转发到 `macro_shim_hooks.diag_report`，签名见 [`ffi_abi.DiagReportFn`]。
pub export fn CJ_AST_DiagReport(
    fptr: ?*anyopaque,
    level: ?*const i32,
    tokens_bytes: ?[*]const u8,
    message: ?[*:0]const u8,
    hint: ?[*:0]const u8,
) callconv(.c) u8 {
    return @call(.auto, ffi_abi.hook("diag_report", &macro_shim_hooks), .{ fptr, level, tokens_bytes, message, hint });
}

/// 转发到 `macro_shim_hooks.get_macro_position`，签名见 [`ffi_abi.GetMacroPositionFn`]。
pub export fn CJ_GetMacroPosition(fptr: ?*anyopaque, file_id: ?*u32, line: ?*i32, column: ?*i32) callconv(.c) void {
    @call(.auto, ffi_abi.hook("get_macro_position", &macro_shim_hooks), .{ fptr, file_id, line, column });
}

/// 转发到 `macro_shim_hooks.float64_to_c_pointer`，签名见 [`ffi_abi.Float64ToCPointerFn`]。
pub export fn CJ_AST_Float64ToCPointer(num: f64) callconv(.c) ?[*:0]const u8 {
    return @call(.auto, ffi_abi.hook("float64_to_c_pointer", &macro_shim_hooks), .{num});
}

comptime {
    // 导出符号集合与签名以 `ffi_abi.entries` 为准：漏写导出函数、签名漂移或漏写数据符号
    // 都在这里失败；多写或少写的符号还会由 `check_archive` 对归档做集合断言。
    for (ffi_abi.entries) |entry| {
        if (!@hasDecl(@This(), entry.symbol)) @compileError("缺少导出函数 " ++ entry.symbol);
        if (@TypeOf(@field(@This(), entry.symbol)) != @typeInfo(entry.Fn).pointer.child) {
            @compileError("导出函数 " ++ entry.symbol ++ " 的签名与 ffi_abi.entries 登记的不一致");
        }
    }
    for (ffi_abi.data_symbols) |name| {
        if (!@hasDecl(@This(), name)) @compileError("缺少导出符号 " ++ name);
    }
}

test {
    _ = ffi_abi;
    _ = @import("tests.zig");
}
