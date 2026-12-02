// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 转发层单元测试：把 16 个槽位绑定到记录参数用的探针，逐个调用导出函数，
//! 核对参数原样到达实现、返回值原样回到调用方。
//!
//! 未绑定的槽位会走 `@trap()`，所以测试先完成全部槽位的绑定再调用。槽位本身取自
//! `ffi_abi.entries`：探针按登记的顺序填表，任何一次转发走错槽位都会读到别人的记录。

const std = @import("std");

const shim = @import("root.zig");
const ffi_abi = shim.ffi_abi;

const testing = std.testing;
const Hooks = ffi_abi.Hooks;
const ParseRes = ffi_abi.ParseRes;
const Slot = std.meta.FieldEnum(Hooks);

/// 探针记录的一次调用：调用次数与至多 5 个参数。
///
/// 参数按 64 位位模式保存，与具体签名无关；测试再按各自签名的参数类型解读。
const Recording = struct {
    /// 该槽位被调用的次数。
    calls: u32 = 0,
    /// 按参数顺序保存的位模式，未使用的尾部保持 0。
    args: [5]u64 = @splat(0),
};

/// 各槽位的探针记录，下标即 [`Slot`] 的枚举值。
var recordings: [ffi_abi.entries.len]Recording = @splat(.{});

/// 取指定槽位的探针记录。
fn recording(comptime slot: Slot) *Recording {
    return &recordings[@backingInt(slot)];
}

/// 记录一次探针调用。
///
/// `args` 按参数顺序给出位模式，长度不超过 [`Recording.args`] 的长度。
fn record(slot: Slot, args: []const u64) void {
    const captured = &recordings[@backingInt(slot)];
    captured.calls += 1;
    for (args, 0..) |arg, index| captured.args[index] = arg;
}

/// `CJ_AST_Lex` 的探针：记录参数，返回哨兵指针。
fn probeLex(fptr: ?*anyopaque, code: ?[*:0]const u8, code_len: i64) callconv(.c) ?*ParseRes {
    record(.lex, &.{ @intFromPtr(fptr), @intFromPtr(code), @bitCast(code_len) });
    return @ptrFromInt(0x1010);
}

/// 换绑到 `lex` 槽位的第二个探针，用来证明每次调用都重新读钩子表。
fn probeLexRebound(fptr: ?*anyopaque, code: ?[*:0]const u8, code_len: i64) callconv(.c) ?*ParseRes {
    record(.lex, &.{ @intFromPtr(fptr), @intFromPtr(code), @bitCast(code_len) });
    return @ptrFromInt(0x1018);
}

/// `CJ_AST_ParseExpr` 的探针。
fn probeParseExpr(fptr: ?*anyopaque, tokens_bytes: ?[*]const u8, token_counter: ?*i64) callconv(.c) ?*ParseRes {
    record(.parse_expr, &.{ @intFromPtr(fptr), @intFromPtr(tokens_bytes), @intFromPtr(token_counter) });
    return @ptrFromInt(0x1020);
}

/// `CJ_AST_ParseDecl` 的探针。
fn probeParseDecl(fptr: ?*anyopaque, tokens_bytes: ?[*]const u8, token_counter: ?*i64) callconv(.c) ?*ParseRes {
    record(.parse_decl, &.{ @intFromPtr(fptr), @intFromPtr(tokens_bytes), @intFromPtr(token_counter) });
    return @ptrFromInt(0x1030);
}

/// `CJ_AST_ParsePropMemberDecl` 的探针。
fn probeParsePropMemberDecl(fptr: ?*anyopaque, tokens_bytes: ?[*]const u8) callconv(.c) ?*ParseRes {
    record(.parse_prop_member_decl, &.{ @intFromPtr(fptr), @intFromPtr(tokens_bytes) });
    return @ptrFromInt(0x1040);
}

/// `CJ_AST_ParsePrimaryConstructor` 的探针。
fn probeParsePrimaryConstructor(fptr: ?*anyopaque, tokens_bytes: ?[*]const u8) callconv(.c) ?*ParseRes {
    record(.parse_primary_constructor, &.{ @intFromPtr(fptr), @intFromPtr(tokens_bytes) });
    return @ptrFromInt(0x1050);
}

/// `CJ_AST_ParsePattern` 的探针。
fn probeParsePattern(fptr: ?*anyopaque, tokens_bytes: ?[*]const u8, token_counter: ?*i64) callconv(.c) ?*ParseRes {
    record(.parse_pattern, &.{ @intFromPtr(fptr), @intFromPtr(tokens_bytes), @intFromPtr(token_counter) });
    return @ptrFromInt(0x1060);
}

/// `CJ_AST_ParseType` 的探针。
fn probeParseType(fptr: ?*anyopaque, tokens_bytes: ?[*]const u8, token_counter: ?*i64) callconv(.c) ?*ParseRes {
    record(.parse_type, &.{ @intFromPtr(fptr), @intFromPtr(tokens_bytes), @intFromPtr(token_counter) });
    return @ptrFromInt(0x1070);
}

/// `CJ_AST_ParseTopLevel` 的探针。
fn probeParseTopLevel(fptr: ?*anyopaque, tokens_bytes: ?[*]const u8) callconv(.c) ?*ParseRes {
    record(.parse_top_level, &.{ @intFromPtr(fptr), @intFromPtr(tokens_bytes) });
    return @ptrFromInt(0x1080);
}

/// `CJ_AST_ParseAnnotationArguments` 的探针。
fn probeParseAnnotationArguments(tokens_bytes: ?[*]const u8) callconv(.c) ?*ParseRes {
    record(.parse_annotation_arguments, &.{@intFromPtr(tokens_bytes)});
    return @ptrFromInt(0x1090);
}

/// `CJ_CheckParentContext` 的探针：记录参数并回传 `report`，用来核对布尔值的两个方向都原样到达。
fn probeCheckParentContext(fptr: ?*anyopaque, parent: ?[*]u8, report: bool) callconv(.c) bool {
    record(.check_parent_context, &.{ @intFromPtr(fptr), @intFromPtr(parent), @intFromBool(report) });
    return report;
}

/// `CJ_SetItemInfo` 的探针。
fn probeSetItemInfo(fptr: ?*anyopaque, key: ?[*]u8, value: ?*anyopaque, value_type: u8) callconv(.c) void {
    record(.set_item_info, &.{ @intFromPtr(fptr), @intFromPtr(key), @intFromPtr(value), @as(u64, value_type) });
}

/// `CJ_GetChildMessages` 的探针。
fn probeGetChildMessages(fptr: ?*anyopaque, children: ?[*]u8) callconv(.c) ?*?*?*anyopaque {
    record(.get_child_messages, &.{ @intFromPtr(fptr), @intFromPtr(children) });
    return @ptrFromInt(0x10a0);
}

/// `CJ_CheckAddSpace` 的探针：通过调用方的指针写回判定结果，证明指针被原样转发。
fn probeCheckAddSpace(tokens_bytes: ?[*]const u8, space_flag: ?*bool) callconv(.c) void {
    record(.check_add_space, &.{ @intFromPtr(tokens_bytes), @intFromPtr(space_flag) });
    if (space_flag) |flag| flag.* = true;
}

/// `CJ_AST_DiagReport` 的探针。
fn probeDiagReport(
    fptr: ?*anyopaque,
    level: ?*const i32,
    tokens_bytes: ?[*]const u8,
    message: ?[*:0]const u8,
    hint: ?[*:0]const u8,
) callconv(.c) u8 {
    record(.diag_report, &.{
        @intFromPtr(fptr),
        @intFromPtr(level),
        @intFromPtr(tokens_bytes),
        @intFromPtr(message),
        @intFromPtr(hint),
    });
    return 0x11;
}

/// `CJ_GetMacroPosition` 的探针：通过调用方的指针写回宏调用起点。
fn probeGetMacroPosition(fptr: ?*anyopaque, file_id: ?*u32, line: ?*i32, column: ?*i32) callconv(.c) void {
    record(.get_macro_position, &.{
        @intFromPtr(fptr),
        @intFromPtr(file_id),
        @intFromPtr(line),
        @intFromPtr(column),
    });
    if (file_id) |value| value.* = 0x2a;
    if (line) |value| value.* = -7;
    if (column) |value| value.* = 13;
}

/// `CJ_AST_Float64ToCPointer` 的探针：记录 `Float64` 的位模式，核对浮点参数按位传递。
fn probeFloat64ToCPointer(num: f64) callconv(.c) ?[*:0]const u8 {
    record(.float64_to_c_pointer, &.{@bitCast(num)});
    return @ptrFromInt(0x10b0);
}

/// 测试绑定表：槽位与探针实现，顺序与 [`ffi_abi.entries`] 一致。
const binding_table = .{
    .{ Slot.lex, &probeLex },
    .{ Slot.parse_expr, &probeParseExpr },
    .{ Slot.parse_decl, &probeParseDecl },
    .{ Slot.parse_prop_member_decl, &probeParsePropMemberDecl },
    .{ Slot.parse_primary_constructor, &probeParsePrimaryConstructor },
    .{ Slot.parse_pattern, &probeParsePattern },
    .{ Slot.parse_type, &probeParseType },
    .{ Slot.parse_top_level, &probeParseTopLevel },
    .{ Slot.parse_annotation_arguments, &probeParseAnnotationArguments },
    .{ Slot.check_parent_context, &probeCheckParentContext },
    .{ Slot.set_item_info, &probeSetItemInfo },
    .{ Slot.get_child_messages, &probeGetChildMessages },
    .{ Slot.check_add_space, &probeCheckAddSpace },
    .{ Slot.diag_report, &probeDiagReport },
    .{ Slot.get_macro_position, &probeGetMacroPosition },
    .{ Slot.float64_to_c_pointer, &probeFloat64ToCPointer },
};

/// 把单个槽位绑定到探针实现。
fn bind(comptime slot: Slot, impl: @FieldType(Hooks, @tagName(slot))) void {
    @field(shim.macro_shim_hooks, @tagName(slot)) = impl;
}

/// 按 [`binding_table`] 绑定全部槽位，使调用不会走到未绑定的 `@trap()`。
fn bindAll() void {
    comptime {
        if (binding_table.len != ffi_abi.entries.len) @compileError("绑定表必须覆盖全部槽位");
        for (binding_table, 0..) |entry, index| {
            if (@backingInt(entry[0]) != index) @compileError("绑定表的顺序必须与 ffi_abi.entries 一致");
            if (@TypeOf(entry[1]) != ffi_abi.entries[index].Fn) {
                @compileError("探针 " ++ @tagName(entry[0]) ++ " 的签名与 ffi_abi.entries 登记的不一致");
            }
        }
    }
    inline for (binding_table) |entry| bind(entry[0], entry[1]);
}

test "导出符号与 ffi_abi.entries 一一对应" {
    // `ffi_abi.Entry` 带 `type` 字段，只能以 comptime 值取出符号名。
    const symbols = comptime blk: {
        var out: [ffi_abi.entries.len][]const u8 = undefined;
        for (ffi_abi.entries, 0..) |entry, index| out[index] = entry.symbol;
        break :blk out;
    };

    // 导出集合恰好是 entries 的符号集：多写一个或少写一个都在这里失败。
    var matched: usize = 0;
    for (std.meta.declarations(shim)) |decl| {
        if (!std.mem.startsWith(u8, decl, "CJ_")) continue;
        matched += 1;
        var known = false;
        for (symbols) |symbol| {
            if (std.mem.eql(u8, symbol, decl)) known = true;
        }
        try testing.expect(known);
    }
    try testing.expectEqual(symbols.len, matched);

    // 签名按类型值比较，`expectEqual` 不接受类型，因此放在 `comptime` 里。
    comptime {
        for (ffi_abi.entries) |entry| {
            if (!@hasDecl(shim, entry.symbol)) @compileError("缺少导出函数 " ++ entry.symbol);
            if (@TypeOf(@field(shim, entry.symbol)) != @typeInfo(entry.Fn).pointer.child) {
                @compileError("导出函数 " ++ entry.symbol ++ " 的签名与 ffi_abi.entries 登记的不一致");
            }
        }
    }
}

test "转发层把参数与返回值原样交给绑定的实现" {
    bindAll();

    // 上下文对象指针：所有带 fptr 参数的槽位都使用它，核对指针原样转发。
    const fptr: *anyopaque = @ptrFromInt(0x2000);
    const tokens: [*]const u8 = @ptrFromInt(0x3000);
    const mutable: [*]u8 = @ptrFromInt(0x4000);
    var counter: i64 = 0;
    const level: i32 = 2;

    // CJ_AST_Lex：fptr、code、codeLen 三个参数与返回值。
    const code: [*:0]const u8 = "let a = 1";
    try testing.expectEqual(@as(?*ParseRes, @ptrFromInt(0x1010)), shim.CJ_AST_Lex(fptr, code, -9));
    try testing.expectEqual(@as(u32, 1), recording(.lex).calls);
    try testing.expectEqual(@intFromPtr(fptr), recording(.lex).args[0]);
    try testing.expectEqual(@intFromPtr(code), recording(.lex).args[1]);
    try testing.expectEqual(@as(u64, @bitCast(@as(i64, -9))), recording(.lex).args[2]);

    // 换绑之后同一次调用转发到新实现，证明取用的是宏包里的钩子表实例而不是固定路径。
    bind(Slot.lex, &probeLexRebound);
    try testing.expectEqual(@as(?*ParseRes, @ptrFromInt(0x1018)), shim.CJ_AST_Lex(fptr, code, 0));
    try testing.expectEqual(@as(u32, 2), recording(.lex).calls);

    // CJ_AST_ParseExpr：token 流与已消费 token 计数器。
    try testing.expectEqual(@as(?*ParseRes, @ptrFromInt(0x1020)), shim.CJ_AST_ParseExpr(fptr, tokens, &counter));
    try testing.expectEqual(@as(u32, 1), recording(.parse_expr).calls);
    try testing.expectEqual(@intFromPtr(fptr), recording(.parse_expr).args[0]);
    try testing.expectEqual(@intFromPtr(tokens), recording(.parse_expr).args[1]);
    try testing.expectEqual(@intFromPtr(&counter), recording(.parse_expr).args[2]);

    // CJ_AST_ParseDecl：同上。
    try testing.expectEqual(@as(?*ParseRes, @ptrFromInt(0x1030)), shim.CJ_AST_ParseDecl(fptr, tokens, &counter));
    try testing.expectEqual(@as(u32, 1), recording(.parse_decl).calls);
    try testing.expectEqual(@intFromPtr(fptr), recording(.parse_decl).args[0]);
    try testing.expectEqual(@intFromPtr(tokens), recording(.parse_decl).args[1]);
    try testing.expectEqual(@intFromPtr(&counter), recording(.parse_decl).args[2]);

    // CJ_AST_ParsePropMemberDecl：只有 fptr 与 token 流。
    try testing.expectEqual(@as(?*ParseRes, @ptrFromInt(0x1040)), shim.CJ_AST_ParsePropMemberDecl(fptr, tokens));
    try testing.expectEqual(@as(u32, 1), recording(.parse_prop_member_decl).calls);
    try testing.expectEqual(@intFromPtr(fptr), recording(.parse_prop_member_decl).args[0]);
    try testing.expectEqual(@intFromPtr(tokens), recording(.parse_prop_member_decl).args[1]);

    // CJ_AST_ParsePrimaryConstructor：同上。
    try testing.expectEqual(@as(?*ParseRes, @ptrFromInt(0x1050)), shim.CJ_AST_ParsePrimaryConstructor(fptr, tokens));
    try testing.expectEqual(@as(u32, 1), recording(.parse_primary_constructor).calls);
    try testing.expectEqual(@intFromPtr(fptr), recording(.parse_primary_constructor).args[0]);
    try testing.expectEqual(@intFromPtr(tokens), recording(.parse_primary_constructor).args[1]);

    // CJ_AST_ParsePattern：token 流与已消费 token 计数器。
    try testing.expectEqual(@as(?*ParseRes, @ptrFromInt(0x1060)), shim.CJ_AST_ParsePattern(fptr, tokens, &counter));
    try testing.expectEqual(@as(u32, 1), recording(.parse_pattern).calls);
    try testing.expectEqual(@intFromPtr(fptr), recording(.parse_pattern).args[0]);
    try testing.expectEqual(@intFromPtr(tokens), recording(.parse_pattern).args[1]);
    try testing.expectEqual(@intFromPtr(&counter), recording(.parse_pattern).args[2]);

    // CJ_AST_ParseType：同上。
    try testing.expectEqual(@as(?*ParseRes, @ptrFromInt(0x1070)), shim.CJ_AST_ParseType(fptr, tokens, &counter));
    try testing.expectEqual(@as(u32, 1), recording(.parse_type).calls);
    try testing.expectEqual(@intFromPtr(fptr), recording(.parse_type).args[0]);
    try testing.expectEqual(@intFromPtr(tokens), recording(.parse_type).args[1]);
    try testing.expectEqual(@intFromPtr(&counter), recording(.parse_type).args[2]);

    // CJ_AST_ParseTopLevel：只有 fptr 与 token 流。
    try testing.expectEqual(@as(?*ParseRes, @ptrFromInt(0x1080)), shim.CJ_AST_ParseTopLevel(fptr, tokens));
    try testing.expectEqual(@as(u32, 1), recording(.parse_top_level).calls);
    try testing.expectEqual(@intFromPtr(fptr), recording(.parse_top_level).args[0]);
    try testing.expectEqual(@intFromPtr(tokens), recording(.parse_top_level).args[1]);

    // CJ_AST_ParseAnnotationArguments：唯一没有 fptr 参数的解析入口。
    try testing.expectEqual(@as(?*ParseRes, @ptrFromInt(0x1090)), shim.CJ_AST_ParseAnnotationArguments(tokens));
    try testing.expectEqual(@as(u32, 1), recording(.parse_annotation_arguments).calls);
    try testing.expectEqual(@intFromPtr(tokens), recording(.parse_annotation_arguments).args[0]);

    // CJ_CheckParentContext：布尔入参与布尔返回值两个方向都原样转发。
    try testing.expectEqual(true, shim.CJ_CheckParentContext(fptr, mutable, true));
    try testing.expectEqual(false, shim.CJ_CheckParentContext(fptr, mutable, false));
    try testing.expectEqual(@as(u32, 2), recording(.check_parent_context).calls);
    try testing.expectEqual(@intFromPtr(fptr), recording(.check_parent_context).args[0]);
    try testing.expectEqual(@intFromPtr(mutable), recording(.check_parent_context).args[1]);
    try testing.expectEqual(@as(u64, 0), recording(.check_parent_context).args[2]);

    // CJ_SetItemInfo：键、值与类型码三个参数，无返回值。
    shim.CJ_SetItemInfo(fptr, mutable, &counter, 3);
    try testing.expectEqual(@as(u32, 1), recording(.set_item_info).calls);
    try testing.expectEqual(@intFromPtr(fptr), recording(.set_item_info).args[0]);
    try testing.expectEqual(@intFromPtr(mutable), recording(.set_item_info).args[1]);
    try testing.expectEqual(@intFromPtr(&counter), recording(.set_item_info).args[2]);
    try testing.expectEqual(@as(u64, 3), recording(.set_item_info).args[3]);

    // CJ_GetChildMessages：返回三层指针数组的首地址。
    try testing.expectEqual(@as(?*?*?*anyopaque, @ptrFromInt(0x10a0)), shim.CJ_GetChildMessages(fptr, mutable));
    try testing.expectEqual(@as(u32, 1), recording(.get_child_messages).calls);
    try testing.expectEqual(@intFromPtr(fptr), recording(.get_child_messages).args[0]);
    try testing.expectEqual(@intFromPtr(mutable), recording(.get_child_messages).args[1]);

    // CJ_CheckAddSpace：写回结果落在调用方的变量上。
    var space_flag = false;
    shim.CJ_CheckAddSpace(tokens, &space_flag);
    try testing.expectEqual(true, space_flag);
    try testing.expectEqual(@as(u32, 1), recording(.check_add_space).calls);
    try testing.expectEqual(@intFromPtr(tokens), recording(.check_add_space).args[0]);
    try testing.expectEqual(@intFromPtr(&space_flag), recording(.check_add_space).args[1]);

    // CJ_AST_DiagReport：五个参数与 `uint8_t` 返回值。
    const message: [*:0]const u8 = "boom";
    const hint: [*:0]const u8 = "try again";
    try testing.expectEqual(@as(u8, 0x11), shim.CJ_AST_DiagReport(fptr, &level, tokens, message, hint));
    try testing.expectEqual(@as(u32, 1), recording(.diag_report).calls);
    try testing.expectEqual(@intFromPtr(fptr), recording(.diag_report).args[0]);
    try testing.expectEqual(@intFromPtr(&level), recording(.diag_report).args[1]);
    try testing.expectEqual(@intFromPtr(tokens), recording(.diag_report).args[2]);
    try testing.expectEqual(@intFromPtr(message), recording(.diag_report).args[3]);
    try testing.expectEqual(@intFromPtr(hint), recording(.diag_report).args[4]);

    // CJ_GetMacroPosition：三个出参指针都落在调用方的变量上。
    var position_file_id: u32 = 0;
    var position_line: i32 = 0;
    var position_column: i32 = 0;
    shim.CJ_GetMacroPosition(fptr, &position_file_id, &position_line, &position_column);
    try testing.expectEqual(@as(u32, 0x2a), position_file_id);
    try testing.expectEqual(@as(i32, -7), position_line);
    try testing.expectEqual(@as(i32, 13), position_column);
    try testing.expectEqual(@as(u32, 1), recording(.get_macro_position).calls);
    try testing.expectEqual(@intFromPtr(fptr), recording(.get_macro_position).args[0]);
    try testing.expectEqual(@intFromPtr(&position_file_id), recording(.get_macro_position).args[1]);
    try testing.expectEqual(@intFromPtr(&position_line), recording(.get_macro_position).args[2]);
    try testing.expectEqual(@intFromPtr(&position_column), recording(.get_macro_position).args[3]);

    // CJ_AST_Float64ToCPointer：浮点参数按位传递，返回值是 C 字符串指针。
    try testing.expectEqual(@as(?[*:0]const u8, @ptrFromInt(0x10b0)), shim.CJ_AST_Float64ToCPointer(1.25));
    try testing.expectEqual(@as(u32, 1), recording(.float64_to_c_pointer).calls);
    try testing.expectEqual(@as(u64, @bitCast(@as(f64, 1.25))), recording(.float64_to_c_pointer).args[0]);
}
