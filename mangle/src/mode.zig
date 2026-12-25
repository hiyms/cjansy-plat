// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 数据类型与 `this` 的模态编码。
//!
//! 编码文法：
//! `<mode-set> ::= <type-mode> | <this-mode>`
//! `<type-mode> ::= "Q" <payload> "E"`，`<this-mode> ::= "W" <payload> "E"`
//! `<payload> ::= <axis-degree>+`，`<axis-degree> ::= "L" | "l"`
//!
//! 默认模态不产生任何字符，保证非模态代码的符号逐字节不变。

const std = @import("std");
const consts = @import("consts.zig");

/// 单个模态轴的取值。
pub const Degree = enum {
    /// 该轴取默认值，不参与编码。
    not,
    /// 该轴取半模态，编码为小写字母。
    half,
    /// 该轴取全模态，编码为大写字母。
    full,
};

/// 一个类型的模态信息。
pub const Info = struct {
    /// 局部模态轴。
    local: Degree = .not,

    /// 判断是否所有轴都取默认值。
    pub fn isDefault(self: Info) bool {
        return self.local == .not;
    }
};

/// 生成 `<payload>` 部分；所有轴取默认值时返回空串。
pub fn payload(info: Info) []const u8 {
    return switch (info.local) {
        .not => "",
        .half => "l",
        .full => "L",
    };
}

/// 生成 `<type-mode>`：`Q<payload>E`，所有轴取默认值时返回静态空串。
///
/// 指针内存约定：默认模态返回编译期常量 `""`，调用方不得释放；非默认模态返回值由
/// `alloc` 分配，调用方负责释放（空切片对标准分配器为空操作，仍建议仅在非空时释放）。
pub fn typeMode(alloc: std.mem.Allocator, info: Info) ![]const u8 {
    return modeSet(alloc, consts.type_mode_prefix, info);
}

/// 生成 `<this-mode>`：`W<payload>E`，所有轴取默认值时返回静态空串。
///
/// 指针内存约定：默认模态返回编译期常量 `""`，调用方不得释放；非默认模态返回值由
/// `alloc` 分配，调用方负责释放（空切片对标准分配器为空操作，仍建议仅在非空时释放）。
pub fn thisMode(alloc: std.mem.Allocator, info: Info) ![]const u8 {
    return modeSet(alloc, consts.this_mode_prefix, info);
}

/// 按给定前导字符生成 `<mode-set>`。
///
/// 指针内存约定：默认模态返回编译期常量 `""`，调用方不得释放；非默认模态返回值由
/// `alloc` 分配，调用方负责释放。
fn modeSet(alloc: std.mem.Allocator, leader: []const u8, info: Info) ![]const u8 {
    const body = payload(info);
    if (body.len == 0) return "";
    var out = try alloc.alloc(u8, leader.len + body.len + consts.suffix.len);
    @memcpy(out[0..leader.len], leader);
    @memcpy(out[leader.len .. leader.len + body.len], body);
    @memcpy(out[leader.len + body.len ..], consts.suffix);
    return out;
}

test "模态载荷编码" {
    try std.testing.expectEqualStrings("", payload(.{ .local = .not }));
    try std.testing.expectEqualStrings("l", payload(.{ .local = .half }));
    try std.testing.expectEqualStrings("L", payload(.{ .local = .full }));
}

test "类型模态与 this 模态的编码前缀" {
    const gpa = std.testing.allocator;
    const plain = try typeMode(gpa, .{});
    try std.testing.expectEqualStrings("", plain);
    // 默认模态返回静态空串，不产生空分配，也无需释放。
    try std.testing.expect((try typeMode(std.testing.failing_allocator, .{})).len == 0);
    try std.testing.expect((try thisMode(std.testing.failing_allocator, .{})).len == 0);

    const half = try typeMode(gpa, .{ .local = .half });
    defer gpa.free(half);
    try std.testing.expectEqualStrings("QlE", half);

    const full = try typeMode(gpa, .{ .local = .full });
    defer gpa.free(full);
    try std.testing.expectEqualStrings("QLE", full);

    const this_half = try thisMode(gpa, .{ .local = .half });
    defer gpa.free(this_half);
    try std.testing.expectEqualStrings("WlE", this_half);
}
