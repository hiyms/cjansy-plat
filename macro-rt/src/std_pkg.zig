// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! `std` 包名到 mangle 短名的映射。
//!
//! 表内容照抄编译器 `include/cangjie/Mangle/StdPkg.inc`：`MangleUtils::GetOptPkgName`
//! 对 `std` 包取这里的两位短名（`std.ast` → `ax`、`std.deriving` → `ad`），其余包取
//! `<包名长度><包名>`。宏包全局初始化符号 `_CGP<可选包名>irHv` 的包名部分按这条规则生成，
//! 拼错会使 std 宏包的全局变量永不初始化。

const std = @import("std");

/// 包名到短名的条目，与 `StdPkg.inc` 逐条对应。
const entries = [_]struct { []const u8, []const u8 }{
    .{ "std.ad", "aa" },
    .{ "std.sync", "ab" },
    .{ "std.collection", "ac" },
    .{ "std.deriving", "ad" },
    .{ "std.database", "ae" },
    .{ "std.net", "af" },
    .{ "std.chirad", "ag" },
    .{ "std.io", "ah" },
    .{ "std.convert", "ai" },
    .{ "std.ffi", "aj" },
    .{ "std.argopt", "ak" },
    .{ "std.objectpool", "al" },
    .{ "std.reflect", "am" },
    .{ "std.fs", "an" },
    .{ "std.runtime", "ao" },
    .{ "std.overflow", "ap" },
    .{ "std.unittest", "aq" },
    .{ "std.binary", "ar" },
    .{ "std.unicode", "as" },
    .{ "std.core", "at" },
    .{ "std.console", "au" },
    .{ "std.random", "av" },
    .{ "std.sort", "aw" },
    .{ "std.ast", "ax" },
    .{ "std.env", "ay" },
    .{ "std.process", "ba" },
    .{ "std.time", "bb" },
    .{ "std.regex", "bc" },
    .{ "std.posix", "bd" },
    .{ "std.crypto", "be" },
    .{ "std.ref", "bf" },
    .{ "std.math", "bg" },
    .{ "std.collection.concurrent", "bh" },
    .{ "std.collection.concurrent.native", "bi" },
    .{ "std.deriving.impl", "bj" },
    .{ "std.deriving.builtins", "bk" },
    .{ "std.deriving.api", "bl" },
    .{ "std.deriving.resolve", "bm" },
    .{ "std.database.sql", "bn" },
    .{ "std.net.native", "bo" },
    .{ "std.convert.native", "bq" },
    .{ "std.objectpool.native", "bs" },
    .{ "std.fs.native", "bt" },
    .{ "std.runtime.native", "bu" },
    .{ "std.unittest.mock", "bv" },
    .{ "std.unittest.testmacro", "bw" },
    .{ "std.unittest.prop_test", "bx" },
    .{ "std.unittest.common", "by" },
    .{ "std.unittest.native", "ca" },
    .{ "std.unittest.diff", "cb" },
    .{ "std.unittest.mock.mockmacro", "cc" },
    .{ "std.unittest.mock.internal", "cd" },
    .{ "std.core.native", "ce" },
    .{ "std.random.native", "cf" },
    .{ "std.ast.native", "cg" },
    .{ "std.env.native", "ch" },
    .{ "std.process.native", "ci" },
    .{ "std.time.native", "cj" },
    .{ "std.regex.native", "ck" },
    .{ "std.posix.native", "cl" },
    .{ "std.crypto.digest", "cm" },
    .{ "std.crypto.cipher", "cn" },
    .{ "std.math.numeric", "co" },
    .{ "std.math.native", "cp" },
    .{ "std.math.numeric.native", "cq" },
    .{ "std.concurrent", "cr" },
    .{ "std.interop.arkts", "cs" },
};

/// 由 `entries` 构建的查表结构。
const table = std.StaticStringMap([]const u8).initComptime(entries);

/// 取 `std` 包的 mangle 短名；不是表内的 `std` 包时返回 `null`。
///
/// 返回的短名由编译期常量持有，生命周期与进程相同，调用方不得释放。
pub fn shortNameOf(package: []const u8) ?[]const u8 {
    return table.get(package);
}

test "std 包短名与 StdPkg.inc 一致" {
    const t = std.testing;
    try t.expectEqualStrings("ax", shortNameOf("std.ast").?);
    try t.expectEqualStrings("ad", shortNameOf("std.deriving").?);
    try t.expectEqualStrings("at", shortNameOf("std.core").?);
    try t.expectEqualStrings("cq", shortNameOf("std.math.numeric.native").?);
    try t.expectEqualStrings("cs", shortNameOf("std.interop.arkts").?);
    try t.expect(shortNameOf("demo.macros") == null);
    try t.expect(shortNameOf("std.ast.extra") == null);
    try t.expect(shortNameOf("std") == null);

    // 表与 `StdPkg.inc` 的 67 条逐条对应：键都是 `std.` 前缀，短名都是两位且互不相同。
    try t.expectEqual(@as(usize, 67), entries.len);
    for (entries) |entry| {
        try t.expect(std.mem.startsWith(u8, entry[0], "std."));
        try t.expectEqual(@as(usize, 2), entry[1].len);
        try t.expectEqualStrings(entry[1], shortNameOf(entry[0]).?);
    }
}
