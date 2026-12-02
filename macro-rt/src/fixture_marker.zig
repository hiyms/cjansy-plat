// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 夹具进程使用的崩溃标记文件路径与崩溃文本。
//!
//! 夹具进程与集成检查程序共用同一工作目录，因此用相对路径约定标记位置，避免为测试往
//! 生产配置里增加参数。崩溃文本同时写在夹具的 stderr 上，集成检查用它确认 stderr 尾部
//! 已经回收到诊断里。

const std = @import("std");

/// 标记文件所在目录，相对当前工作目录（package 根目录）。
pub const directory = ".zig-cache";

/// 夹具进程崩溃前写到 stderr 的文本。
pub const crash_stderr_text = "fixture-worker: injected crash";

/// 把会话名规范成文件名可用的字符序列。
fn sanitize(buffer: []u8, name: []const u8) []const u8 {
    const length = @min(buffer.len, name.len);
    for (name[0..length], 0..) |byte, index| {
        buffer[index] = switch (byte) {
            'a'...'z', 'A'...'Z', '0'...'9', '.', '-', '_' => byte,
            else => '_',
        };
    }
    return buffer[0..length];
}

/// 写入会话名对应的标记文件路径，返回有效切片。缓冲区不足返回 `error.NameTooLong`。
pub fn path(buffer: []u8, name: []const u8) error{NameTooLong}![]const u8 {
    const prefix = directory ++ "/fixture-crash-";
    if (buffer.len < prefix.len + name.len) return error.NameTooLong;
    @memcpy(buffer[0..prefix.len], prefix);
    const rest = sanitize(buffer[prefix.len..], name);
    return buffer[0 .. prefix.len + rest.len];
}

test "标记路径按会话名生成且字符被规范化" {
    var buffer: [128]u8 = undefined;
    const first = try path(&buffer, "org::fixture.CrashFirstCase");
    try std.testing.expect(std.mem.startsWith(u8, first, ".zig-cache/fixture-crash-"));
    try std.testing.expect(std.mem.indexOfScalar(u8, first, ':') == null);

    var other: [128]u8 = undefined;
    const second = try path(&other, "org::fixture.CrashFirstCase");
    try std.testing.expectEqualStrings(first, second);

    var tiny: [8]u8 = undefined;
    try std.testing.expectError(error.NameTooLong, path(&tiny, "org::fixture.CrashFirstCase"));
}
