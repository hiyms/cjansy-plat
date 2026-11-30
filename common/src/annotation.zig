// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 仓颉内置注解名称表。

const std = @import("std");

/// 仓颉内置注解名称表，与参考编译器及 `cangjie_spec` 一致。
pub const names = [_][]const u8{
    "Annotation",
    "Deprecated",
    "When",
    "Frozen",
    "Intrinsic",
    "Attribute",
    "ConstSafe",
    "OverflowThrowing",
    "OverflowWrapping",
    "OverflowSaturating",
    "C",
    "CallingConv",
    "FastNative",
    "Java",
    "JavaMirror",
    "JavaImpl",
    "JavaHasDefault",
    "ObjC",
    "ObjCMirror",
    "ObjCImpl",
    "ObjCInit",
    "ObjCOptional",
    "ForeignName",
    "ForeignGetterName",
    "ForeignSetterName",
    "EnsurePreparedToMock",
    "NonProduct",
};

/// 由 `names` 展开得到的键值对表，供 `StaticStringMap` 在编译期构建索引。
const name_entries: [names.len]struct { []const u8, void } = blk: {
    var entries: [names.len]struct { []const u8, void } = undefined;
    for (names, 0..) |name, i| entries[i] = .{ name, {} };
    break :blk entries;
};

/// 内置注解名称的静态串表，提供 O(1) 判定。
const builtin_names = std.StaticStringMap(void).initComptime(name_entries);

/// 判定给定标识符文本是否为仓颉内置注解名称。
pub inline fn isBuiltinAnnotationName(name: []const u8) bool {
    return builtin_names.has(name);
}

test "内置注解名称判定" {
    try std.testing.expect(isBuiltinAnnotationName("When"));
    try std.testing.expect(isBuiltinAnnotationName("ObjC"));
    try std.testing.expect(!isBuiltinAnnotationName("when"));
    try std.testing.expect(!isBuiltinAnnotationName("When2"));
    try std.testing.expect(!isBuiltinAnnotationName(""));
    try std.testing.expect(!isBuiltinAnnotationName("自定义注解"));
}
