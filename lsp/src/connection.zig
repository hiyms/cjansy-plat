// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 基于字节流的 JSON-RPC 消息通道。
//!
//! 通道把 Base Protocol 帧与 ZigJR 的 JSON-RPC 解析、序列化组合在一起。读写复用调用方
//! 提供的 `std.Io.Reader` 与 `std.Io.Writer`，因此同一份代码可以接宿主进程的标准输入
//! 输出，也可以接 wasm 宿主提供的缓冲区。

const std = @import("std");
const Io = std.Io;
const json = std.json;
const jsonrpc = @import("jsonrpc.zig");
const base_protocol = @import("base_protocol.zig");

/// JSON-RPC 消息通道。
pub const Connection = struct {
    allocator: std.mem.Allocator,
    reader: *Io.Reader,
    writer: *Io.Writer,
    decoder: base_protocol.Decoder,
    next_id: i64 = 1,

    /// 读取消息时可能出现的错误。
    pub const ReadError = base_protocol.ReadError || error{
        OutOfMemory,
        /// 收到 JSON-RPC 批量消息。LSP 禁止批量消息。
        BatchNotSupported,
    };
    /// 写出消息时可能出现的错误。
    pub const WriteError = Io.Writer.Error || error{
        OutOfMemory,
        /// 通知没有 id，不能发送成功响应。
        InvalidResponseId,
    };

    /// 构造通道。`allocator` 用于帧缓冲区与序列化缓冲区。
    pub fn init(allocator: std.mem.Allocator, reader: *Io.Reader, writer: *Io.Writer) Connection {
        return .{
            .allocator = allocator,
            .reader = reader,
            .writer = writer,
            .decoder = .init(allocator),
        };
    }

    /// 读取下一条消息。
    ///
    /// 流在帧边界处正常结束时返回 `null`。消息文本会复制到 `arena`，解析结果的字符串与
    /// 参数引用该副本，调用方释放 arena 即可回收；每次读取使用独立的 arena 可以避免不同
    /// 消息的生命周期互相牵连。JSON 结构错误不会作为错误返回，而是记录在解析结果的
    /// `_err`/`error` 字段中，便于按 JSON-RPC 约定回送错误响应。
    pub fn read(self: *Connection, arena: std.mem.Allocator) ReadError!?jsonrpc.MessageResult {
        const content = (try self.decoder.next(self.reader)) orelse return null;
        defer self.allocator.free(content);
        const text = try arena.dupe(u8, content);
        var result = jsonrpc.parseMessage(arena, text);
        if (result.isBatch()) {
            result.deinit();
            return error.BatchNotSupported;
        }
        return result;
    }

    /// 直接写出一条 JSON-RPC 消息文本，不校验其结构。
    pub fn writeJson(self: *Connection, text: []const u8) WriteError!void {
        try base_protocol.writeFrame(self.writer, text);
    }

    /// 分配下一个请求 id。id 从 `1` 开始递增，达到 `i64` 上限后回到 `1`。
    pub fn allocateId(self: *Connection) jsonrpc.RpcId {
        const id = self.next_id;
        self.next_id = if (id == std.math.maxInt(i64)) 1 else id + 1;
        return .{ .num = id };
    }

    /// 发送请求并返回分配到的 id。
    pub fn sendRequest(self: *Connection, method: []const u8, params: ?json.Value) WriteError!jsonrpc.RpcId {
        const id = self.allocateId();
        try self.writeRequestJson(id, method, params);
        return id;
    }

    /// 发送通知。
    pub fn sendNotification(self: *Connection, method: []const u8, params: ?json.Value) WriteError!void {
        try self.writeRequestJson(.{ .none = {} }, method, params);
    }

    /// 发送成功响应。`id` 必须是整数或字符串。
    pub fn sendResult(self: *Connection, id: jsonrpc.RpcId, result: json.Value) WriteError!void {
        if (!id.isValid()) return error.InvalidResponseId;
        const result_json = try json.Stringify.valueAlloc(self.allocator, result, .{});
        defer self.allocator.free(result_json);
        var buffer: Io.Writer.Allocating = .init(self.allocator);
        defer buffer.deinit();
        try jsonrpc.composer.writeResponseJson(id, result_json, &buffer.writer);
        try base_protocol.writeFrame(self.writer, buffer.written());
    }

    /// 发送错误响应。`id` 为 `.null` 或 `.none` 时写出 `null`，表示无法识别对应请求。
    pub fn sendError(
        self: *Connection,
        id: jsonrpc.RpcId,
        code: jsonrpc.ErrorCode,
        message: []const u8,
        data: ?json.Value,
    ) WriteError!void {
        var buffer: Io.Writer.Allocating = .init(self.allocator);
        defer buffer.deinit();
        if (data) |value| {
            const data_json = try json.Stringify.valueAlloc(self.allocator, value, .{});
            defer self.allocator.free(data_json);
            try jsonrpc.composer.writeErrorDataResponseJson(id, code, message, data_json, &buffer.writer);
        } else {
            try jsonrpc.composer.writeErrorResponseJson(id, code, message, &buffer.writer);
        }
        try base_protocol.writeFrame(self.writer, buffer.written());
    }

    /// 序列化并写出请求或通知。
    fn writeRequestJson(
        self: *Connection,
        id: jsonrpc.RpcId,
        method: []const u8,
        params: ?json.Value,
    ) WriteError!void {
        var buffer: Io.Writer.Allocating = .init(self.allocator);
        defer buffer.deinit();
        if (params) |value| {
            const params_json = try json.Stringify.valueAlloc(self.allocator, value, .{});
            defer self.allocator.free(params_json);
            try jsonrpc.composer.writeRequestJson(method, params_json, id, &buffer.writer);
        } else {
            try jsonrpc.composer.writeRequestJson(method, null, id, &buffer.writer);
        }
        try base_protocol.writeFrame(self.writer, buffer.written());
    }
};

test "通道读取请求与响应" {
    var storage: [1024]u8 = undefined;
    var storage_writer = Io.Writer.fixed(&storage);
    try base_protocol.writeFrame(
        &storage_writer,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}",
    );
    try base_protocol.writeFrame(
        &storage_writer,
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":null}",
    );

    var reader = Io.Reader.fixed(storage_writer.buffered());
    var output: [256]u8 = undefined;
    var writer = Io.Writer.fixed(&output);
    var connection = Connection.init(std.testing.allocator, &reader, &writer);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const first = (try connection.read(arena)).?;
    switch (first) {
        .request => |result| {
            try std.testing.expect(result.isRequest());
            try std.testing.expectEqual(@as(i64, 1), result.request_msg.request.id.num);
            try std.testing.expectEqualStrings("initialize", result.request_msg.request.method);
        },
        else => return error.TestUnexpectedResult,
    }

    const second = (try connection.read(arena)).?;
    switch (second) {
        .response => |result| {
            try std.testing.expect(result.isResponse());
            try std.testing.expect(!result.response_msg.response.hasErr());
            try std.testing.expect(result.response_msg.response.result == .null);
        },
        else => return error.TestUnexpectedResult,
    }

    try std.testing.expect((try connection.read(arena)) == null);
}

test "通道写出请求、通知、结果与错误" {
    var output: [1024]u8 = undefined;
    var writer = Io.Writer.fixed(&output);
    var reader = Io.Reader.fixed("");
    var connection = Connection.init(std.testing.allocator, &reader, &writer);

    const id = try connection.sendRequest("workspace/symbol", .{ .object = .empty });
    try std.testing.expectEqual(@as(i64, 1), id.num);
    try connection.sendNotification("exit", null);
    try connection.sendResult(.{ .str = "a\"b" }, .{ .string = "ok" });
    try connection.sendError(id, .RequestFailed, "Request failed", .{ .string = "reason" });
    try std.testing.expectError(error.InvalidResponseId, connection.sendResult(.{ .none = {} }, .{ .null = {} }));

    var decoder = base_protocol.Decoder.init(std.testing.allocator);
    var frame_reader = Io.Reader.fixed(writer.buffered());

    const expected = [_][]const u8{
        "{\"jsonrpc\":\"2.0\",\"method\":\"workspace/symbol\",\"params\":{},\"id\":1}",
        "{\"jsonrpc\":\"2.0\",\"method\":\"exit\"}",
        "{\"jsonrpc\":\"2.0\",\"result\":\"ok\",\"id\":\"a\\\"b\"}",
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"error\":{\"code\":-32803,\"message\":\"Request failed\",\"data\":\"reason\"}}",
    };
    for (expected) |expected_frame| {
        const frame = (try decoder.next(&frame_reader)).?;
        defer std.testing.allocator.free(frame);
        try std.testing.expectEqualStrings(expected_frame, frame);
    }
    try std.testing.expect((try decoder.next(&frame_reader)) == null);
}

test "通道拒绝批量消息" {
    var storage: [256]u8 = undefined;
    var storage_writer = Io.Writer.fixed(&storage);
    try base_protocol.writeFrame(
        &storage_writer,
        "[{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"m\"}]",
    );

    var reader = Io.Reader.fixed(storage_writer.buffered());
    var output: [64]u8 = undefined;
    var writer = Io.Writer.fixed(&output);
    var connection = Connection.init(std.testing.allocator, &reader, &writer);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    try std.testing.expectError(error.BatchNotSupported, connection.read(arena_state.allocator()));
}

test "非法 JSON 由解析结果携带错误" {
    var storage: [256]u8 = undefined;
    var storage_writer = Io.Writer.fixed(&storage);
    try base_protocol.writeFrame(&storage_writer, "not json");

    var reader = Io.Reader.fixed(storage_writer.buffered());
    var output: [64]u8 = undefined;
    var writer = Io.Writer.fixed(&output);
    var connection = Connection.init(std.testing.allocator, &reader, &writer);

    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const message = (try connection.read(arena_state.allocator())).?;
    switch (message) {
        .request => |result| try std.testing.expect(result.request_msg.request.hasError()),
        else => return error.TestUnexpectedResult,
    }
}

test "请求 id 到达上限后回到 1" {
    var reader = Io.Reader.fixed("");
    var output: [64]u8 = undefined;
    var writer = Io.Writer.fixed(&output);
    var connection = Connection.init(std.testing.allocator, &reader, &writer);
    connection.next_id = std.math.maxInt(i64);
    try std.testing.expectEqual(std.math.maxInt(i64), connection.allocateId().num);
    try std.testing.expectEqual(@as(i64, 1), connection.allocateId().num);
}
