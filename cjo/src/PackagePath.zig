// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 仓颉包完整名的解析与驻留辅助；段切片借用输入文本。

const std = @import("std");
const Format = @import("Format.zig").Format;

/// 包路径视图：可选组织名与点分隔的包路径段。
pub const PackagePath = struct {
    org: ?[]const u8,
    segments: []const []const u8,

    /// 解析 `org::a.b` 或 `a.b` 形式的完整包名；段数组由 `alloc` 分配，调用方负责释放外层切片与条目数组。
    pub fn parse(alloc: std.mem.Allocator, text: []const u8) Format.Result!PackagePath {
        if (text.len == 0) return error.InvalidPackageHeader;

        var org: ?[]const u8 = null;
        var rest = text;
        if (std.mem.indexOf(u8, text, "::")) |sep| {
            if (sep == 0) return error.InvalidPackageHeader;
            org = text[0..sep];
            rest = text[sep + 2 ..];
            if (std.mem.indexOf(u8, rest, "::") != null) return error.InvalidPackageHeader;
            if (rest.len == 0) return error.InvalidPackageHeader;
        }

        var count: usize = 1;
        for (rest) |ch| {
            if (ch == '.') count += 1;
        }
        const segments = try alloc.alloc([]const u8, count);
        errdefer alloc.free(segments);

        var index: usize = 0;
        var start: usize = 0;
        for (rest, 0..) |ch, i| {
            if (ch != '.') continue;
            if (i == start) return error.InvalidPackageHeader;
            segments[index] = rest[start..i];
            index += 1;
            start = i + 1;
        }
        if (start >= rest.len) return error.InvalidPackageHeader;
        segments[index] = rest[start..];
        return .{ .org = org, .segments = segments };
    }
};

test "包路径解析支持组织名与多段路径" {
    const gpa = std.testing.allocator;
    const path = try PackagePath.parse(gpa, "acme::demo.math");
    defer gpa.free(path.segments);
    try std.testing.expectEqualStrings("acme", path.org.?);
    try std.testing.expectEqual(@as(usize, 2), path.segments.len);
    try std.testing.expectEqualStrings("demo", path.segments[0]);
    try std.testing.expectEqualStrings("math", path.segments[1]);

    try std.testing.expectError(error.InvalidPackageHeader, PackagePath.parse(gpa, ""));
    try std.testing.expectError(error.InvalidPackageHeader, PackagePath.parse(gpa, "a..b"));
    try std.testing.expectError(error.InvalidPackageHeader, PackagePath.parse(gpa, "a."));
}
