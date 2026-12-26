// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! `std` 包完整名与两字符短名之间的双向映射。
//!
//! 表内容与编译器 `include/cangjie/Mangle/StdPkg.inc` 逐条对应。

const std = @import("std");

/// 一条包名映射。
pub const Entry = struct {
    /// 完整包名。
    name: []const u8,
    /// 编码后使用的两字符短名。
    short: []const u8,
};

/// 全部映射条目。
pub const entries = [_]Entry{
    .{ .name = "std.ad", .short = "aa" },
    .{ .name = "std.sync", .short = "ab" },
    .{ .name = "std.collection", .short = "ac" },
    .{ .name = "std.deriving", .short = "ad" },
    .{ .name = "std.database", .short = "ae" },
    .{ .name = "std.net", .short = "af" },
    .{ .name = "std.chirad", .short = "ag" },
    .{ .name = "std.io", .short = "ah" },
    .{ .name = "std.convert", .short = "ai" },
    .{ .name = "std.ffi", .short = "aj" },
    .{ .name = "std.argopt", .short = "ak" },
    .{ .name = "std.objectpool", .short = "al" },
    .{ .name = "std.reflect", .short = "am" },
    .{ .name = "std.fs", .short = "an" },
    .{ .name = "std.runtime", .short = "ao" },
    .{ .name = "std.overflow", .short = "ap" },
    .{ .name = "std.unittest", .short = "aq" },
    .{ .name = "std.binary", .short = "ar" },
    .{ .name = "std.unicode", .short = "as" },
    .{ .name = "std.core", .short = "at" },
    .{ .name = "std.console", .short = "au" },
    .{ .name = "std.random", .short = "av" },
    .{ .name = "std.sort", .short = "aw" },
    .{ .name = "std.ast", .short = "ax" },
    .{ .name = "std.env", .short = "ay" },
    .{ .name = "std.process", .short = "ba" },
    .{ .name = "std.time", .short = "bb" },
    .{ .name = "std.regex", .short = "bc" },
    .{ .name = "std.posix", .short = "bd" },
    .{ .name = "std.crypto", .short = "be" },
    .{ .name = "std.ref", .short = "bf" },
    .{ .name = "std.math", .short = "bg" },
    .{ .name = "std.collection.concurrent", .short = "bh" },
    .{ .name = "std.collection.concurrent.native", .short = "bi" },
    .{ .name = "std.deriving.impl", .short = "bj" },
    .{ .name = "std.deriving.builtins", .short = "bk" },
    .{ .name = "std.deriving.api", .short = "bl" },
    .{ .name = "std.deriving.resolve", .short = "bm" },
    .{ .name = "std.database.sql", .short = "bn" },
    .{ .name = "std.net.native", .short = "bo" },
    .{ .name = "std.convert.native", .short = "bq" },
    .{ .name = "std.objectpool.native", .short = "bs" },
    .{ .name = "std.fs.native", .short = "bt" },
    .{ .name = "std.runtime.native", .short = "bu" },
    .{ .name = "std.unittest.mock", .short = "bv" },
    .{ .name = "std.unittest.testmacro", .short = "bw" },
    .{ .name = "std.unittest.prop_test", .short = "bx" },
    .{ .name = "std.unittest.common", .short = "by" },
    .{ .name = "std.unittest.native", .short = "ca" },
    .{ .name = "std.unittest.diff", .short = "cb" },
    .{ .name = "std.unittest.mock.mockmacro", .short = "cc" },
    .{ .name = "std.unittest.mock.internal", .short = "cd" },
    .{ .name = "std.core.native", .short = "ce" },
    .{ .name = "std.random.native", .short = "cf" },
    .{ .name = "std.ast.native", .short = "cg" },
    .{ .name = "std.env.native", .short = "ch" },
    .{ .name = "std.process.native", .short = "ci" },
    .{ .name = "std.time.native", .short = "cj" },
    .{ .name = "std.regex.native", .short = "ck" },
    .{ .name = "std.posix.native", .short = "cl" },
    .{ .name = "std.crypto.digest", .short = "cm" },
    .{ .name = "std.crypto.cipher", .short = "cn" },
    .{ .name = "std.math.numeric", .short = "co" },
    .{ .name = "std.math.native", .short = "cp" },
    .{ .name = "std.math.numeric.native", .short = "cq" },
    .{ .name = "std.concurrent", .short = "cr" },
    .{ .name = "std.interop.arkts", .short = "cs" },
};

/// 取完整包名对应的两字符短名；包名不在表内时返回 `null`。
///
/// 返回值借用编译期常量表，调用方不得释放。
pub fn shortName(name: []const u8) ?[]const u8 {
    for (&entries) |*entry| {
        if (std.mem.eql(u8, entry.name, name)) return entry.short;
    }
    return null;
}

/// 取两字符短名对应的完整包名；短名不在表内时返回 `null`。
///
/// 返回值借用编译期常量表，调用方不得释放。
pub fn longName(short: []const u8) ?[]const u8 {
    for (&entries) |*entry| {
        if (std.mem.eql(u8, entry.short, short)) return entry.name;
    }
    return null;
}

test "短名与包名双向对应" {
    try std.testing.expectEqualStrings("ax", shortName("std.ast").?);
    try std.testing.expectEqualStrings("std.ast", longName("ax").?);
    try std.testing.expectEqualStrings("cs", shortName("std.interop.arkts").?);
    try std.testing.expectEqualStrings("std.interop.arkts", longName("cs").?);
    try std.testing.expectEqual(@as(?[]const u8, null), shortName("my.pkg"));
    try std.testing.expectEqual(@as(?[]const u8, null), longName("zz"));
}

test "包名表与编译器 StdPkg.inc 条目数一致" {
    try std.testing.expectEqual(@as(usize, 67), entries.len);
    for (&entries) |*entry| {
        try std.testing.expectEqualStrings(entry.short, shortName(entry.name).?);
        try std.testing.expectEqualStrings(entry.name, longName(entry.short).?);
    }
}
