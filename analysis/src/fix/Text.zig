// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! quickfix 文本工具：行边界、行缩进、空白与标识符判定、码点编辑距离。
//!
//! 所有函数都以文件内容切片与字节偏移为输入，不持有额外状态。

const std = @import("std");
const common = @import("common");

/// 参与码点编辑距离计算的名称码点上限。
///
/// 超过该长度的名称不参与就近更正，直接返回超出上限的距离。仓颉标识符远超这一长度的情形不现实，
/// 这样处理可以避免为编辑距离单独申请堆内存。
pub const max_codepoints: usize = 256;

/// 判断水平空白字节（空格、制表符、换页符）；换行不在此列。
inline fn isHorizontalSpace(ch: u8) bool {
    return ch == ' ' or ch == '\t' or ch == '\x0c';
}

/// 标识符起始字符判定，字符集与 `frontend.lexer` 的 `isIdentifierStart` 一致。
///
/// 非 ASCII 部分只对 u0080 到 u00FF 逐项判定，其余非代理项码点按 `Letter` 规则接受。
pub fn isIdentifierStart(cp: u21) bool {
    if (cp < 0x80) return std.ascii.isAlphabetic(@intCast(cp)) or cp == '_';
    if (cp < 0x100) return switch (cp) {
        0xaa, 0xb5, 0xb7, 0xba => true,
        0xc0...0xd6, 0xd8...0xf6, 0xf8...0xff => true,
        else => false,
    };
    return !common.utf8.isSurrogate(cp);
}

/// 标识符后续字符判定，字符集与 `frontend.lexer` 的 `isIdentifierContinue` 一致。
pub fn isIdentifierContinue(cp: u21) bool {
    if (cp < 0x80) return std.ascii.isAlphanumeric(@intCast(cp)) or cp == '_';
    return isIdentifierStart(cp);
}

/// 返回包含 `offset` 的行首偏移，即 `offset` 之前最近的换行符之后。
pub fn lineStartOf(content: []const u8, offset: u32) u32 {
    const end: usize = @min(@as(usize, offset), content.len);
    var i = end;
    while (i > 0) {
        if (content[i - 1] == '\n') return @intCast(i);
        i -= 1;
    }
    return 0;
}

/// 返回包含 `offset` 的行尾偏移，越过行尾换行符；没有换行符时返回内容长度。
pub fn lineEndAfter(content: []const u8, offset: u32) u32 {
    const start: usize = @min(@as(usize, offset), content.len);
    if (std.mem.indexOfScalarPos(u8, content, start, '\n')) |idx| return @intCast(idx + 1);
    return @intCast(content.len);
}

/// 返回 `offset` 所在行的前导空白切片；返回切片借用自 `content`。
pub fn lineIndentAt(content: []const u8, offset: u32) []const u8 {
    const start = lineStartOf(content, offset);
    var end: u32 = start;
    while (end < content.len and isHorizontalSpace(content[end])) end += 1;
    return content[start..end];
}

/// 判断区间是否非空且全为水平空白；区间越界返回 `false`。
pub fn isBlankSpan(content: []const u8, range: common.TextRange) bool {
    if (range.start > range.end or range.end > content.len) return false;
    for (content[range.start..range.end]) |ch| {
        if (!isHorizontalSpace(ch)) return false;
    }
    return true;
}

/// 判断区间是否恰好是一个合法标识符；区间越界、为空或含非法字符返回 `false`。
pub fn isIdentifierSpan(content: []const u8, range: common.TextRange) bool {
    if (range.start >= range.end or range.end > content.len) return false;
    const span = content[range.start..range.end];
    const first = common.utf8.decode(span) orelse return false;
    if (!isIdentifierStart(first.value)) return false;
    var index: usize = first.len;
    while (index < span.len) {
        const cp = common.utf8.decodeAt(span, index) orelse return false;
        if (!isIdentifierContinue(cp.value)) return false;
        index += cp.len;
    }
    return true;
}

/// 返回 `offset` 之前最近的非水平空白字节；`offset` 之前没有内容时返回 `null`。
pub fn prevNonSpace(content: []const u8, offset: u32) ?u8 {
    var cur: usize = @min(@as(usize, offset), content.len);
    while (cur > 0) {
        if (!isHorizontalSpace(content[cur - 1])) return content[cur - 1];
        cur -= 1;
    }
    return null;
}

/// 计算两个名称的码点编辑距离。
///
/// 超过 `limit` 时提前返回 `limit + 1`；任一名称码点数超过 `max_codepoints` 时同样返回 `limit + 1`。
pub fn codePointEditDistance(a: []const u8, b: []const u8, limit: usize) usize {
    var a_buf: [max_codepoints]u21 = undefined;
    var b_buf: [max_codepoints]u21 = undefined;
    const a_len = decodeCodepoints(a, &a_buf) orelse return limit + 1;
    const b_len = decodeCodepoints(b, &b_buf) orelse return limit + 1;
    if (diffExceeds(a_len, b_len, limit)) return limit + 1;

    var prev: [max_codepoints + 1]usize = undefined;
    var cur: [max_codepoints + 1]usize = undefined;
    for (0..b_len + 1) |j| prev[j] = j;

    for (0..a_len) |i| {
        cur[0] = i + 1;
        var row_min = cur[0];
        for (0..b_len) |j| {
            const cost: usize = if (a_buf[i] == b_buf[j]) 0 else 1;
            const value = @min(@min(prev[j + 1] + 1, cur[j] + 1), prev[j] + cost);
            cur[j + 1] = value;
            row_min = @min(row_min, value);
        }
        if (row_min > limit) return limit + 1;
        const swap = prev;
        prev = cur;
        cur = swap;
    }
    return @min(prev[b_len], limit + 1);
}

/// 把名称解码为码点数组；码点数超过 `buf.len` 或存在非法 UTF-8 序列时返回 `null`。
fn decodeCodepoints(name: []const u8, buf: *[max_codepoints]u21) ?usize {
    var count: usize = 0;
    var index: usize = 0;
    while (index < name.len) {
        const cp = common.utf8.decodeAt(name, index) orelse return null;
        if (count == buf.len) return null;
        buf[count] = cp.value;
        count += 1;
        index += cp.len;
    }
    return count;
}

/// 判断两个码点长度的差值是否超过 `limit`。
inline fn diffExceeds(a_len: usize, b_len: usize, limit: usize) bool {
    const diff = if (a_len > b_len) a_len - b_len else b_len - a_len;
    return diff > limit;
}

test "行边界与行缩进" {
    const text = "func a() {\n    let x = 1\n}\n";
    try std.testing.expectEqual(@as(u32, 0), lineStartOf(text, 0));
    try std.testing.expectEqual(@as(u32, 0), lineStartOf(text, 9));
    try std.testing.expectEqual(@as(u32, 11), lineStartOf(text, 11));
    try std.testing.expectEqual(@as(u32, 11), lineStartOf(text, 24));
    try std.testing.expectEqual(@as(u32, 25), lineStartOf(text, 25));
    try std.testing.expectEqual(@as(u32, 25), lineEndAfter(text, 11));
    try std.testing.expectEqual(@as(u32, 27), lineEndAfter(text, 25));
    try std.testing.expectEqual(@as(u32, text.len), lineEndAfter(text, text.len));
    try std.testing.expectEqualStrings("", lineIndentAt(text, 0));
    try std.testing.expectEqualStrings("    ", lineIndentAt(text, 18));
    try std.testing.expectEqualStrings("", lineIndentAt(text, 26));
}

test "空白区间判定" {
    const text = "import a.b\n    x";
    try std.testing.expect(isBlankSpan(text, .{ .start = 11, .end = 15 }));
    try std.testing.expect(isBlankSpan(text, .{ .start = 11, .end = 11 }));
    try std.testing.expect(!isBlankSpan(text, .{ .start = 7, .end = 8 }));
    try std.testing.expect(!isBlankSpan(text, .{ .start = 15, .end = 16 }));
    try std.testing.expect(!isBlankSpan(text, .{ .start = 5, .end = 2 }));
    try std.testing.expect(!isBlankSpan(text, .{ .start = 0, .end = text.len + 1 }));
}

test "标识符区间判定" {
    const text = "let conut = count + 1\nlet 中文_x = 2\nlet 1a = 3";
    try std.testing.expect(isIdentifierSpan(text, .{ .start = 4, .end = 9 }));
    try std.testing.expect(isIdentifierSpan(text, .{ .start = 12, .end = 17 }));
    try std.testing.expect(isIdentifierSpan(text, .{ .start = 26, .end = 34 }));
    try std.testing.expect(!isIdentifierSpan(text, .{ .start = 0, .end = 0 }));
    try std.testing.expect(!isIdentifierSpan(text, .{ .start = 43, .end = 45 }));
    try std.testing.expect(!isIdentifierSpan(text, .{ .start = text.len - 1, .end = text.len + 1 }));
    try std.testing.expect(!isIdentifierSpan("let a-b = 1", .{ .start = 4, .end = 7 }));
}

test "前一个非空白字节" {
    const text = "a .\n  b";
    try std.testing.expectEqual(@as(?u8, null), prevNonSpace(text, 0));
    try std.testing.expectEqual(@as(?u8, 'a'), prevNonSpace(text, 1));
    try std.testing.expectEqual(@as(?u8, '.'), prevNonSpace(text, 3));
    try std.testing.expectEqual(@as(?u8, '\n'), prevNonSpace(text, 4));
    try std.testing.expectEqual(@as(?u8, '\n'), prevNonSpace(text, 5));
}

test "码点编辑距离" {
    try std.testing.expectEqual(@as(usize, 0), codePointEditDistance("count", "count", 2));
    try std.testing.expectEqual(@as(usize, 2), codePointEditDistance("count", "conut", 2));
    try std.testing.expectEqual(@as(usize, 1), codePointEditDistance("count", "cont", 2));
    try std.testing.expectEqual(@as(usize, 2), codePointEditDistance("count", "cnt", 2));
    try std.testing.expectEqual(@as(usize, 2), codePointEditDistance("count", "cnt", 1));
    try std.testing.expectEqual(@as(usize, 1), codePointEditDistance("中a", "中b", 2));
    try std.testing.expectEqual(@as(usize, 1), codePointEditDistance("", "a", 2));
    try std.testing.expectEqual(@as(usize, 0), codePointEditDistance("", "", 2));
}
