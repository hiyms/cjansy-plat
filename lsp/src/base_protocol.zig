// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! LSP Base Protocol 的帧头读写。
//!
//! 帧由若干 `名称: 值\r\n` 头行、一个空的 `\r\n` 行与紧随其后的内容组成，其中
//! `Content-Length` 必须存在，`Content-Type` 可选。`Content-Type` 只校验 `charset`
//! 参数（存在时必须是 `utf-8`），媒体类型本身不做限制。

const std = @import("std");
const Io = std.Io;

/// `Content-Length` 头名称。
pub const content_length_header = "Content-Length";
/// `Content-Type` 头名称。
pub const content_type_header = "Content-Type";
/// `Content-Type` 头省略时使用的默认媒体类型。
pub const default_media_type = "application/vscode-jsonrpc";
/// `Content-Type` 头允许的字符集。
pub const default_charset = "utf-8";

/// 默认允许的最大头块字节数。
pub const default_max_header_bytes: usize = 8 * 1024;
/// 默认允许的最大内容字节数。
pub const default_max_content_bytes: usize = 64 * 1024 * 1024;

/// 读取一帧时可能出现的错误。
pub const ReadError = error{
    /// 底层读取失败。
    ReadFailed,
    /// 头块或内容在结束前遇到流结尾。
    UnexpectedEndOfStream,
    /// 头块总字节数超过上限。
    HeadersTooLong,
    /// 单个头行长度超过读取缓冲区容量。
    HeaderLineTooLong,
    /// 头行缺少 CRLF、缺少冒号或名称内容为空。
    InvalidHeaderLine,
    /// 头块中没有 `Content-Length`。
    MissingContentLength,
    /// `Content-Length` 出现多次。
    DuplicateContentLength,
    /// `Content-Length` 不是十进制无符号整数。
    InvalidContentLength,
    /// `Content-Length` 超过上限。
    ContentTooLarge,
    /// `Content-Type` 出现多次。
    DuplicateContentType,
    /// `Content-Type` 的媒体类型部分为空。
    InvalidContentType,
    /// `Content-Type` 的 `charset` 参数不是 `utf-8`。
    UnsupportedCharset,
    /// 分配内容缓冲区失败。
    OutOfMemory,
};

/// 写出一个完整帧：`Content-Length` 头、空行与内容。
pub fn writeFrame(writer: *Io.Writer, content: []const u8) Io.Writer.Error!void {
    try writer.print("{s}: {d}\r\n\r\n", .{ content_length_header, content.len });
    try writer.writeAll(content);
}

/// 从字节流增量读取帧。
///
/// 解码器只持有分配器与上限，不持有流状态；`next` 返回的内容由调用方使用
/// 解码器的分配器释放。
pub const Decoder = struct {
    allocator: std.mem.Allocator,
    max_header_bytes: usize = default_max_header_bytes,
    max_content_bytes: usize = default_max_content_bytes,

    /// 构造解码器。
    pub fn init(allocator: std.mem.Allocator) Decoder {
        return .{ .allocator = allocator };
    }

    /// 读取下一帧并返回内容副本。
    ///
    /// 流在帧边界处正常结束时返回 `null`；在头块或内容中途结束则返回
    /// `error.UnexpectedEndOfStream`。返回的内容属于调用方，须使用解码器的分配器释放。
    pub fn next(self: *Decoder, reader: *Io.Reader) ReadError!?[]u8 {
        const content_length = (try self.readHeaderBlock(reader)) orelse return null;
        if (content_length == 0) return &.{};
        const content = try self.allocator.alloc(u8, content_length);
        errdefer self.allocator.free(content);
        reader.readSliceAll(content) catch |err| switch (err) {
            error.EndOfStream => return error.UnexpectedEndOfStream,
            error.ReadFailed => return error.ReadFailed,
        };
        return content;
    }

    /// 读取头块并返回 `Content-Length`。
    ///
    /// 返回 `null` 表示在读取任何字节之前流已结束。
    fn readHeaderBlock(self: *Decoder, reader: *Io.Reader) ReadError!?usize {
        var content_length: ?usize = null;
        var content_type_seen = false;
        var total: usize = 0;
        while (true) {
            const maybe_raw = reader.takeDelimiter('\n') catch |err| switch (err) {
                error.ReadFailed => return error.ReadFailed,
                error.StreamTooLong => return error.HeaderLineTooLong,
            };
            const raw = maybe_raw orelse {
                if (total == 0) return null;
                return error.UnexpectedEndOfStream;
            };
            total += raw.len + 1;
            if (total > self.max_header_bytes) return error.HeadersTooLong;
            if (raw.len == 0) return error.InvalidHeaderLine;
            if (raw[raw.len - 1] != '\r') return error.InvalidHeaderLine;
            const line = raw[0 .. raw.len - 1];
            if (line.len == 0) break;

            const colon = std.mem.indexOfScalar(u8, line, ':') orelse return error.InvalidHeaderLine;
            const name = std.mem.trim(u8, line[0..colon], " \t");
            const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
            if (name.len == 0) return error.InvalidHeaderLine;

            if (std.ascii.eqlIgnoreCase(name, content_length_header)) {
                if (content_length != null) return error.DuplicateContentLength;
                content_length = try parseContentLength(value, self.max_content_bytes);
            } else if (std.ascii.eqlIgnoreCase(name, content_type_header)) {
                if (content_type_seen) return error.DuplicateContentType;
                content_type_seen = true;
                try checkContentType(value);
            }
        }
        return content_length orelse error.MissingContentLength;
    }
};

/// 解析 `Content-Length` 头的值并检查上限。
fn parseContentLength(value: []const u8, max_content_bytes: usize) ReadError!usize {
    if (value.len == 0) return error.InvalidContentLength;
    for (value) |byte| {
        if (!std.ascii.isDigit(byte)) return error.InvalidContentLength;
    }
    const length = std.fmt.parseInt(usize, value, 10) catch |err| switch (err) {
        error.Overflow => return error.ContentTooLarge,
        error.InvalidCharacter => return error.InvalidContentLength,
    };
    if (length > max_content_bytes) return error.ContentTooLarge;
    return length;
}

/// 校验 `Content-Type` 头的值：媒体类型非空，`charset` 参数存在时必须是 `utf-8`。
fn checkContentType(value: []const u8) ReadError!void {
    var parts = std.mem.splitScalar(u8, value, ';');
    const media_type = std.mem.trim(u8, parts.first(), " \t");
    if (media_type.len == 0) return error.InvalidContentType;
    while (parts.next()) |part| {
        const parameter = std.mem.trim(u8, part, " \t");
        if (parameter.len == 0) continue;
        const equals = std.mem.indexOfScalar(u8, parameter, '=') orelse continue;
        const name = std.mem.trim(u8, parameter[0..equals], " \t");
        if (!std.ascii.eqlIgnoreCase(name, "charset")) continue;
        var charset = std.mem.trim(u8, parameter[equals + 1 ..], " \t");
        if (charset.len >= 2 and charset[0] == '"' and charset[charset.len - 1] == '"') {
            charset = charset[1 .. charset.len - 1];
        }
        if (!std.ascii.eqlIgnoreCase(charset, default_charset)) return error.UnsupportedCharset;
    }
}

test "写出帧" {
    var buffer: [128]u8 = undefined;
    var writer = Io.Writer.fixed(&buffer);
    try writeFrame(&writer, "{\"jsonrpc\":\"2.0\"}");
    try std.testing.expectEqualStrings(
        "Content-Length: 17\r\n\r\n{\"jsonrpc\":\"2.0\"}",
        writer.buffered(),
    );
}

test "读取单帧" {
    var decoder = Decoder.init(std.testing.allocator);
    var reader = Io.Reader.fixed("Content-Length: 5\r\n\r\nhello");
    const content = (try decoder.next(&reader)).?;
    defer std.testing.allocator.free(content);
    try std.testing.expectEqualStrings("hello", content);
    try std.testing.expectEqual(@as(?[]u8, null), try decoder.next(&reader));
}

test "连续读取多帧并忽略未知头" {
    var decoder = Decoder.init(std.testing.allocator);
    var reader = Io.Reader.fixed(
        "content-length: 2\r\nX-Unknown: value\r\ncontent-type: application/vscode-jsonrpc; charset=utf-8\r\n\r\n{}" ++
            "Content-Length: 0\r\n\r\n" ++
            "CONTENT-LENGTH: 3\r\n\r\nabc",
    );
    const first = (try decoder.next(&reader)).?;
    defer std.testing.allocator.free(first);
    try std.testing.expectEqualStrings("{}", first);
    const second = (try decoder.next(&reader)).?;
    defer std.testing.allocator.free(second);
    try std.testing.expectEqualStrings("", second);
    const third = (try decoder.next(&reader)).?;
    defer std.testing.allocator.free(third);
    try std.testing.expectEqualStrings("abc", third);
    try std.testing.expectEqual(@as(?[]u8, null), try decoder.next(&reader));
}

test "charset 大小写与引号" {
    var decoder = Decoder.init(std.testing.allocator);
    var reader = Io.Reader.fixed("Content-Length: 1\r\nContent-Type: application/vscode-jsonrpc;charset=\"UTF-8\"\r\n\r\nx");
    const content = (try decoder.next(&reader)).?;
    defer std.testing.allocator.free(content);
    try std.testing.expectEqualStrings("x", content);
}

test "拒绝非法帧" {
    var decoder = Decoder.init(std.testing.allocator);

    var missing = Io.Reader.fixed("Content-Type: application/vscode-jsonrpc\r\n\r\nx");
    try std.testing.expectError(error.MissingContentLength, decoder.next(&missing));

    var duplicate = Io.Reader.fixed("Content-Length: 1\r\nContent-Length: 1\r\n\r\nx");
    try std.testing.expectError(error.DuplicateContentLength, decoder.next(&duplicate));

    var invalid = Io.Reader.fixed("Content-Length: +1\r\n\r\nx");
    try std.testing.expectError(error.InvalidContentLength, decoder.next(&invalid));

    var empty = Io.Reader.fixed("Content-Length: \r\n\r\nx");
    try std.testing.expectError(error.InvalidContentLength, decoder.next(&empty));

    var no_colon = Io.Reader.fixed("Content-Length 1\r\n\r\nx");
    try std.testing.expectError(error.InvalidHeaderLine, decoder.next(&no_colon));

    var lf_only = Io.Reader.fixed("Content-Length: 1\n\nx");
    try std.testing.expectError(error.InvalidHeaderLine, decoder.next(&lf_only));

    var no_terminator = Io.Reader.fixed("Content-Length: 1\r\n");
    try std.testing.expectError(error.UnexpectedEndOfStream, decoder.next(&no_terminator));

    var short_body = Io.Reader.fixed("Content-Length: 4\r\n\r\nabc");
    try std.testing.expectError(error.UnexpectedEndOfStream, decoder.next(&short_body));

    var bad_charset = Io.Reader.fixed("Content-Length: 1\r\nContent-Type: application/vscode-jsonrpc; charset=utf-16\r\n\r\nx");
    try std.testing.expectError(error.UnsupportedCharset, decoder.next(&bad_charset));

    var duplicate_type = Io.Reader.fixed("Content-Length: 1\r\nContent-Type: application/vscode-jsonrpc\r\nContent-Type: application/vscode-jsonrpc\r\n\r\nx");
    try std.testing.expectError(error.DuplicateContentType, decoder.next(&duplicate_type));

    var empty_type = Io.Reader.fixed("Content-Length: 1\r\nContent-Type: \r\n\r\nx");
    try std.testing.expectError(error.InvalidContentType, decoder.next(&empty_type));
}

test "头块与内容上限" {
    var decoder = Decoder.init(std.testing.allocator);
    decoder.max_header_bytes = 8;
    var long_headers = Io.Reader.fixed("Content-Length: 1\r\n\r\nx");
    try std.testing.expectError(error.HeadersTooLong, decoder.next(&long_headers));

    decoder.max_header_bytes = default_max_header_bytes;
    decoder.max_content_bytes = 2;
    var large_body = Io.Reader.fixed("Content-Length: 3\r\n\r\nabc");
    try std.testing.expectError(error.ContentTooLarge, decoder.next(&large_body));

    var overflow_body = Io.Reader.fixed("Content-Length: 999999999999999999999999999\r\n\r\nabc");
    try std.testing.expectError(error.ContentTooLarge, decoder.next(&overflow_body));
}

test "单个头行超出 reader 缓冲区" {
    var source = Io.Reader.fixed("Content-Length: 1\r\n\r\nx");
    var limited_buffer: [4]u8 = undefined;
    var limited: Io.Reader.Limited = .init(&source, .unlimited, &limited_buffer);
    var decoder = Decoder.init(std.testing.allocator);
    try std.testing.expectError(error.HeaderLineTooLong, decoder.next(&limited.interface));
}

test "空流返回 null" {
    var decoder = Decoder.init(std.testing.allocator);
    var reader = Io.Reader.fixed("");
    try std.testing.expectEqual(@as(?[]u8, null), try decoder.next(&reader));
}
