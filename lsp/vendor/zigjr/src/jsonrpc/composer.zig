// Zig JR
// A Zig based JSON-RPC 2.0 library.
// Copyright (C) 2025 William W. Wong. All rights reserved.
// (williamw520@gmail.com)
//
// MIT License.  See the LICENSE file.
//

const std = @import("std");
const Allocator = std.mem.Allocator;

const RpcId = @import("request.zig").RpcId;
const errors = @import("errors.zig");
const ErrorCode = errors.ErrorCode;
const JrErrors = errors.JrErrors;
const WriteAllocError = errors.WriteAllocError;

/// Write a request message in JSON string to the writer.
pub fn writeRequestJson(method: []const u8, params_json: ?[]const u8, id: RpcId, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.writeAll("{\"jsonrpc\":\"2.0\",\"method\":");
    try std.json.Stringify.encodeJsonString(method, .{}, writer);
    if (params_json) |params| {
        try writer.writeAll(",\"params\":");
        try writer.writeAll(params);
    }
    switch (id) {
        .num => try writer.print(",\"id\":{d}", .{id.num}),
        .str => {
            try writer.writeAll(",\"id\":");
            try std.json.Stringify.encodeJsonString(id.str, .{}, writer);
        },
        .null => try writer.writeAll(",\"id\":null"),
        .none => {},
    }
    try writer.writeAll("}");
}

/// Write a JSON request built with the method, params, and id to the writer.
pub fn writeRequest(alloc: Allocator, method: []const u8, params: anytype, id: RpcId, writer: *std.Io.Writer) JrErrors!void {
    const pinfo = @typeInfo(@TypeOf(params));
    if (pinfo != .array and pinfo != .@"struct" and pinfo != .null) {
        return JrErrors.InvalidParamsType;
    }

    if (pinfo != .null) {
        // TODO: direct write to writer, without output to string.
        const params_json = try std.json.Stringify.valueAlloc(alloc, params, .{
            .emit_null_optional_fields = false,
            .emit_nonportable_numbers_as_strings = true,
        });
        defer alloc.free(params_json);
        try writeRequestJson(method, params_json, id, writer);
    } else {
        try writeRequestJson(method, null, id, writer);
    }
}

/// Build a request message in JSON string.
/// Caller needs to call alloc.free() on the returned message to free the memory.
pub fn makeRequestJson(alloc: Allocator, method: []const u8, params: anytype, id: RpcId) JrErrors![]const u8 {
    const pinfo = @typeInfo(@TypeOf(params));
    if (pinfo != .array and pinfo != .@"struct" and pinfo != .null) {
        return JrErrors.InvalidParamsType;
    }

    var output_buf = std.Io.Writer.Allocating.init(alloc);
    if (pinfo != .null) {
        const params_json = try std.json.Stringify.valueAlloc(alloc, params, .{
            .emit_null_optional_fields = false,
            .emit_nonportable_numbers_as_strings = true,
        });
        defer alloc.free(params_json);
        try writeRequestJson(method, params_json, id, &output_buf.writer);
    } else {
        try writeRequestJson(method, null, id, &output_buf.writer);
    }
    return try output_buf.toOwnedSlice();
}

/// Write a batch message of request JSONS to the writer.
pub fn writeBatchRequestJson(request_jsons: []const []const u8, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    var count: usize = 0;
    try writer.writeAll("[");
    for (request_jsons) |json| {
        if (count > 0) try writer.writeAll(", ");
        try writer.writeAll(json);
        count += 1;
    }
    try writer.writeAll("]");
}

/// Build a batch message of request JSONS.
/// Caller needs to call alloc.free() on the returned message to free the memory.
/// TODO: remove use Writer.Allocating with writeBatchRequestJson().
pub fn makeBatchRequestJson(alloc: Allocator, request_jsons: []const []const u8) WriteAllocError![]const u8 {
    var output_buf = std.Io.Writer.Allocating.init(alloc);
    try writeBatchRequestJson(request_jsons, &output_buf.writer);
    return try output_buf.toOwnedSlice();
}

/// Write a normal response message in JSON to the writer.
/// Return true for valid response.  For message id that shouldn't have a response, false is returned.
pub fn writeResponseJson(id: RpcId, result_json: []const u8, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    try writer.writeAll("{\"jsonrpc\":\"2.0\",\"result\":");
    try writer.writeAll(result_json);
    try writer.writeAll(",\"id\":");
    switch (id) {
        .num => try writer.print("{d}", .{id.num}),
        .str => try std.json.Stringify.encodeJsonString(id.str, .{}, writer),
        else => unreachable, // Response must have an ID.
    }
    try writer.writeAll("}");
}

/// Build a normal response message in JSON string.
/// For message id that shouldn't have a response, null is returned.
/// Caller needs to call alloc.free() on the returned message to free the memory.
pub fn makeResponseJson(alloc: Allocator, id: RpcId, result_json: []const u8) WriteAllocError!?[]const u8 {
    if (id.isNotification())
        return null;
    var output_buf = std.Io.Writer.Allocating.init(alloc);
    try writeResponseJson(id, result_json, &output_buf.writer);
    return try output_buf.toOwnedSlice();
}

/// Writer an error response message in JSON to the writer.
pub fn writeErrorResponseJson(id: RpcId, err_code: ErrorCode, msg: []const u8, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    const code: i32 = @backingInt(err_code);
    const err_msg = if (msg.len == 0) @tagName(err_code) else msg;
    try writer.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
    try writeResponseIdJson(id, writer);
    try writer.print(",\"error\":{{\"code\":{d},\"message\":", .{code});
    try std.json.Stringify.encodeJsonString(err_msg, .{}, writer);
    try writer.writeAll("}}");
}

/// Build an error response message in JSON string.
/// Caller needs to call alloc.free() on the returned message to free the memory.
pub fn makeErrorResponseJson(alloc: Allocator, id: RpcId, err_code: ErrorCode, msg: []const u8) WriteAllocError![]const u8 {
    var output_buf = std.Io.Writer.Allocating.init(alloc);
    try writeErrorResponseJson(id, err_code, msg, &output_buf.writer);
    return try output_buf.toOwnedSlice();
}

/// Build an error response message in JSON, with the error data field set.
/// Caller needs to call alloc.free() on the returned message to free the memory.
pub fn writeErrorDataResponseJson(id: RpcId, err_code: ErrorCode, msg: []const u8, data: []const u8, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    const code: i32 = @backingInt(err_code);
    try writer.writeAll("{\"jsonrpc\":\"2.0\",\"id\":");
    try writeResponseIdJson(id, writer);
    try writer.print(",\"error\":{{\"code\":{d},\"message\":", .{code});
    try std.json.Stringify.encodeJsonString(msg, .{}, writer);
    try writer.writeAll(",\"data\":");
    try writer.writeAll(data);
    try writer.writeAll("}}");
}

/// Write the id field of a response message. An absent or null request id is written as null.
fn writeResponseIdJson(id: RpcId, writer: *std.Io.Writer) std.Io.Writer.Error!void {
    switch (id) {
        .num => try writer.print("{d}", .{id.num}),
        .str => try std.json.Stringify.encodeJsonString(id.str, .{}, writer),
        .none, .null => try writer.writeAll("null"),
    }
}

/// Build an error response message in JSON, with the error data field set.
/// Caller needs to call alloc.free() on the returned message to free the memory.
pub fn makeErrorDataResponseJson(alloc: Allocator, id: RpcId, err_code: ErrorCode, msg: []const u8, data: []const u8) WriteAllocError![]const u8 {
    var output_buf = std.Io.Writer.Allocating.init(alloc);
    try writeErrorDataResponseJson(id, err_code, msg, data, &output_buf.writer);
    return try output_buf.toOwnedSlice();
}
