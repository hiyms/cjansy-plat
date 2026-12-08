// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! JSON-RPC 2.0 消息层，基于内嵌的 ZigJR 1.9.0 子集（见 `vendor/zigjr/PATCHES.md`）。
//!
//! 该层只做类型转发与消息方向判定。解析结果中的字符串与参数或引用传入的文本，
//! 或由传入的 arena 分配，调用方按 arena 生命周期管理；需要独立持有消息时先复制文本。

const std = @import("std");
const zigjr = @import("zigjr");

/// JSON-RPC 请求标识。
pub const RpcId = zigjr.RpcId;
/// 请求消息。
pub const RpcRequest = zigjr.RpcRequest;
/// 单条请求或请求批量。
pub const RpcRequestMessage = zigjr.RpcRequestMessage;
/// 请求解析结果。
pub const RpcRequestResult = zigjr.RpcRequestResult;
/// 响应消息。
pub const RpcResponse = zigjr.RpcResponse;
/// 单条响应或响应批量。
pub const RpcResponseMessage = zigjr.RpcResponseMessage;
/// 响应解析结果。
pub const RpcResponseResult = zigjr.RpcResponseResult;
/// JSON-RPC 与 LSP 预留错误码。
pub const ErrorCode = zigjr.ErrorCode;
/// ZigJR 的错误集合。
pub const JrErrors = zigjr.JrErrors;
/// JSON-RPC 消息序列化。
pub const composer = zigjr.composer;

/// 解析一条请求消息文本。解析失败时返回带有 `_err` 的结果，而不是错误。
pub const parseRequest = zigjr.parseRpcRequest;
/// 解析一条响应消息文本。解析失败时返回带有 `error` 字段的结果，而不是错误。
pub const parseResponse = zigjr.parseRpcResponse;

/// 一条方向未知的消息解析结果。
pub const MessageResult = union(enum) {
    request: RpcRequestResult,
    response: RpcResponseResult,

    /// 释放解析时分配的缓冲区。使用 arena 时可省略，直接释放 arena 即可。
    pub fn deinit(self: *MessageResult) void {
        switch (self.*) {
            .request => |*result| result.deinit(),
            .response => |*result| result.deinit(),
        }
    }

    /// 是否为 JSON-RPC 批量消息。LSP 禁止批量消息。
    pub fn isBatch(self: MessageResult) bool {
        return switch (self) {
            .request => |result| result.isBatch(),
            .response => |result| result.isBatch(),
        };
    }
};

/// 解析一条方向未知的消息。
///
/// 顶层对象含 `method` 字段时按请求解析，否则按响应解析；数组按请求批量解析。
/// 非法 JSON 按请求解析，解析错误记录在结果的 `_err` 字段中。
pub fn parseMessage(arena: std.mem.Allocator, text: []const u8) MessageResult {
    return switch (classify(arena, text)) {
        .request => .{ .request = zigjr.parseRpcRequest(arena, text) },
        .response => .{ .response = zigjr.parseRpcResponse(arena, text) },
    };
}

const Kind = enum { request, response };

/// 判定消息方向：解析顶层 JSON 值，检查是否存在 `method` 字段。
fn classify(arena: std.mem.Allocator, text: []const u8) Kind {
    const root = std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{}) catch return .request;
    return switch (root) {
        .object => |object| if (object.get("method") != null) .request else .response,
        else => .request,
    };
}

/// 返回错误码对应的协议标准说明。
pub fn defaultMessage(code: ErrorCode) []const u8 {
    return switch (code) {
        .None => "Unknown error",
        .ParseError => "Parse error",
        .InvalidRequest => "Invalid Request",
        .MethodNotFound => "Method not found",
        .InvalidParams => "Invalid params",
        .InternalError => "Internal error",
        .ServerError => "Server error",
        .ServerNotInitialized => "Server not initialized",
        .UnknownErrorCode => "Unknown error code",
        .RequestFailed => "Request failed",
        .ServerCancelled => "Server cancelled",
        .ContentModified => "Content modified",
        .RequestCancelled => "Request cancelled",
    };
}

test "解析请求" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const result = parseRequest(arena, "{\"jsonrpc\":\"2.0\",\"id\":7,\"method\":\"textDocument/hover\",\"params\":{\"line\":1}}");
    try std.testing.expect(result.isRequest());
    try std.testing.expect(!result.request_msg.request.hasError());
    try std.testing.expectEqual(@as(i64, 7), result.request_msg.request.id.num);
    try std.testing.expectEqualStrings("textDocument/hover", result.request_msg.request.method);
    try std.testing.expectEqual(@as(i64, 1), result.request_msg.request.objectParams().?.get("line").?.integer);
}

test "解析通知" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const result = parseRequest(arena, "{\"jsonrpc\":\"2.0\",\"method\":\"initialized\",\"params\":{}}");
    try std.testing.expect(result.isRequest());
    try std.testing.expect(result.request_msg.request.id.isNotification());
    try std.testing.expectEqualStrings("initialized", result.request_msg.request.method);
}

test "请求校验失败保留错误" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const wrong_version = parseRequest(arena, "{\"jsonrpc\":\"1.0\",\"id\":1,\"method\":\"m\"}");
    try std.testing.expect(wrong_version.request_msg.request.hasError());
    try std.testing.expectEqual(ErrorCode.InvalidRequest, wrong_version.request_msg.request.err().code);

    const bad_params = parseRequest(arena, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"m\",\"params\":3}");
    try std.testing.expect(bad_params.request_msg.request.hasError());
    try std.testing.expectEqual(ErrorCode.InvalidParams, bad_params.request_msg.request.err().code);

    const empty_method = parseRequest(arena, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"\"}");
    try std.testing.expect(empty_method.request_msg.request.hasError());
    try std.testing.expectEqual(ErrorCode.InvalidRequest, empty_method.request_msg.request.err().code);
}

test "解析成功响应与空结果" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const with_result = parseResponse(arena, "{\"jsonrpc\":\"2.0\",\"id\":\"abc\",\"result\":{\"ok\":true}}");
    try std.testing.expect(with_result.isResponse());
    try std.testing.expect(!with_result.response_msg.response.hasErr());
    try std.testing.expectEqualStrings("abc", with_result.response_msg.response.id.str);
    try std.testing.expectEqual(true, with_result.response_msg.response.result.object.get("ok").?.bool);

    const null_result = parseResponse(arena, "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":null}");
    try std.testing.expect(!null_result.response_msg.response.hasErr());
    try std.testing.expect(null_result.response_msg.response.result == .null);
}

test "解析错误响应" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const result = parseResponse(arena, "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32601,\"message\":\"Method not found\",\"data\":[1,2]}}");
    try std.testing.expect(result.isResponse());
    const response = result.response_msg.response;
    try std.testing.expect(response.hasErr());
    try std.testing.expect(response.id.isNull());
    try std.testing.expectEqual(@as(i32, -32601), response.err().code);
    try std.testing.expectEqualStrings("Method not found", response.err().message);
    try std.testing.expectEqual(@as(usize, 2), response.err().data.?.array.items.len);
}

test "判定消息方向" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const request = parseMessage(arena, "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"m\"}");
    try std.testing.expect(std.meta.activeTag(request) == .request);

    const response = parseMessage(arena, "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":null}");
    try std.testing.expect(std.meta.activeTag(response) == .response);

    const batch = parseMessage(arena, "[{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"m\"}]");
    try std.testing.expect(batch.isBatch());
}

test "序列化请求与响应" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var buffer: [512]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try composer.writeRequestJson("textDocument/hover", "{\"line\":1}", .{ .num = 3 }, &writer);
    try std.testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"method\":\"textDocument/hover\",\"params\":{\"line\":1},\"id\":3}",
        writer.buffered(),
    );

    buffer = undefined;
    writer = std.Io.Writer.fixed(&buffer);
    try composer.writeResponseJson(.{ .str = "a\"b" }, "\"ok\"", &writer);
    try std.testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"result\":\"ok\",\"id\":\"a\\\"b\"}",
        writer.buffered(),
    );

    const parsed = parseResponse(arena, writer.buffered());
    try std.testing.expectEqualStrings("a\"b", parsed.response_msg.response.id.str);
}

test "序列化错误响应与错误码" {
    var buffer: [512]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try composer.writeErrorResponseJson(.{ .null = {} }, .RequestCancelled, "", &writer);
    try std.testing.expectEqualStrings(
        "{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32800,\"message\":\"RequestCancelled\"}}",
        writer.buffered(),
    );
    try std.testing.expectEqualStrings("Request cancelled", defaultMessage(.RequestCancelled));
    try std.testing.expectEqual(@as(i32, -32002), @backingInt(ErrorCode.ServerNotInitialized));
}
