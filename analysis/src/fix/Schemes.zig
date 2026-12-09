// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 修复方案的装配容器与冻结工具。
//!
//! 装配期方案列表与编辑都使用调用方传入的 `alloc`：冻结时内层需要按同一分配器重新绑定，
//! 使用不同分配器扩容会导致释放与重分配错配。

const std = @import("std");
const common = @import("common");

/// 单个修复方案的编辑列表。
pub const Scheme = std.ArrayListUnmanaged(common.Edit);

/// 全部候选方案的列表。
pub const SchemeList = std.ArrayListUnmanaged(Scheme);

/// 释放单个方案的编辑文本与列表。
pub fn deinitScheme(alloc: std.mem.Allocator, scheme: *Scheme) void {
    for (scheme.items) |edit| alloc.free(edit.new_text);
    scheme.deinit(alloc);
}

/// 释放装配期未冻结的方案列表：先逐个释放编辑文本，再释放内外两层列表。
pub fn deinitSchemes(alloc: std.mem.Allocator, schemes: *SchemeList) void {
    for (schemes.items) |*scheme| deinitScheme(alloc, scheme);
    schemes.deinit(alloc);
}

/// 把装配期的方案列表冻结为两层切片。
///
/// 指针内存约定：外层切片与每个方案的编辑切片都由 `alloc` 分配，编辑文本在装配时已由
/// `alloc` 分配；冻结失败时已冻结的部分由本函数释放。
pub fn freezeSchemes(
    alloc: std.mem.Allocator,
    schemes: *SchemeList,
) std.mem.Allocator.Error![][]common.Edit {
    const out = try alloc.alloc([]common.Edit, schemes.items.len);
    var frozen: usize = 0;
    errdefer {
        for (out[0..frozen]) |edits| alloc.free(edits);
        alloc.free(out);
    }
    for (schemes.items, out) |*scheme, *slot| {
        slot.* = try scheme.toOwnedSlice(alloc);
        frozen += 1;
    }
    return out;
}

test "冻结空方案列表与多方案列表" {
    const gpa = std.testing.allocator;
    var schemes: SchemeList = .empty;

    const empty = try freezeSchemes(gpa, &schemes);
    try std.testing.expectEqual(@as(usize, 0), empty.len);
    gpa.free(empty);

    var first: Scheme = .empty;
    try first.append(gpa, .{ .range = .{ .start = 1, .end = 2 }, .new_text = try gpa.dupe(u8, "a") });
    try schemes.append(gpa, first);
    var second: Scheme = .empty;
    try second.append(gpa, .{ .range = .{ .start = 3, .end = 3 }, .new_text = try gpa.dupe(u8, "b") });
    try schemes.append(gpa, second);

    const frozen = try freezeSchemes(gpa, &schemes);
    defer {
        for (frozen) |edits| {
            for (edits) |edit| gpa.free(edit.new_text);
            gpa.free(edits);
        }
        gpa.free(frozen);
    }
    try std.testing.expectEqual(@as(usize, 2), frozen.len);
    try std.testing.expectEqual(@as(usize, 1), frozen[0].len);
    try std.testing.expectEqualStrings("a", frozen[0][0].new_text);
    try std.testing.expectEqualStrings("b", frozen[1][0].new_text);
    schemes.deinit(gpa);
}
