// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 基于文件内容切片与字节偏移的文本行边界与空白区间工具，供 lint 与 analysis 的修复逻辑共用。
//!
//! 所有函数都只读取传入的切片，不持有状态，也不分配内存。

const std = @import("std");
const edit_mod = @import("Edit.zig");

/// 判断字节是否为水平空白（空格、制表符、换页符）；换行不在此列。
pub inline fn isHorizontalSpace(byte: u8) bool {
    return byte == ' ' or byte == '\t' or byte == '\x0c';
}

/// 返回包含 `offset` 的行首偏移，即 `offset` 之前最近的换行符之后；`offset` 超出内容长度时按内容长度计算。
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

/// 判断区间是否全为水平空白；区间起点大于终点或终点越界时返回 `false`，空区间返回 `true`。
pub fn isBlankSpan(content: []const u8, range: edit_mod.TextRange) bool {
    if (range.start > range.end or range.end > content.len) return false;
    for (content[range.start..range.end]) |byte| {
        if (!isHorizontalSpace(byte)) return false;
    }
    return true;
}

test "行边界与水平空白区间判定" {
    const text = "ab  \ncd\t \n";
    try std.testing.expectEqual(@as(u32, 0), lineStartOf(text, 0));
    try std.testing.expectEqual(@as(u32, 0), lineStartOf(text, 3));
    try std.testing.expectEqual(@as(u32, 5), lineStartOf(text, 5));
    try std.testing.expectEqual(@as(u32, 5), lineEndAfter(text, 0));
    try std.testing.expectEqual(@as(u32, 10), lineEndAfter(text, 5));
    try std.testing.expectEqual(@as(u32, 10), lineEndAfter(text, 100));
    try std.testing.expect(isBlankSpan(text, .{ .start = 2, .end = 4 }));
    try std.testing.expect(isBlankSpan(text, .{ .start = 4, .end = 4 }));
    try std.testing.expect(!isBlankSpan(text, .{ .start = 0, .end = 2 }));
    try std.testing.expect(!isBlankSpan(text, .{ .start = 5, .end = 4 }));
    try std.testing.expect(!isBlankSpan(text, .{ .start = 0, .end = 100 }));
}
