// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 文本区间与单次修改的描述。编辑只影响内存中的文本，不触碰磁盘文件。

const std = @import("std");

/// 源文件中的字节区间，左闭右开。
///
/// 所有偏移都是相对于所属文件起点的字节偏移，`start == end` 表示一个空区间，可以用作
/// 插入位置。
pub const TextRange = struct {
    start: u32, // 半开区间起点，包含
    end: u32, // 半开区间终点，不包含

    /// 空区间，作为插入的默认位置。
    pub const zero: TextRange = .{ .start = 0, .end = 0 };

    /// 区间覆盖的字节数。要求 `start <= end`。
    pub fn len(self: TextRange) u32 {
        return self.end - self.start;
    }

    pub fn isEmpty(self: TextRange) bool {
        return self.start == self.end;
    }

    /// 半开区间的成员判定：`start` 在内，`end` 不在内。
    pub fn contains(self: TextRange, offset: u32) bool {
        return self.start <= offset and offset < self.end;
    }
};

/// 描述单次修改内容：把 `range` 覆盖的旧文本换成 `new_text`。
///
/// `range` 以应用这一批 Edit 之前的文本为基准。`new_text` 不得指向被编辑文件的内容
/// 缓冲，需要引用自身片段时调用方先复制。
pub const Edit = struct { range: TextRange, new_text: []const u8 };

/// 修复方案的适用场景。
pub const Applicability = enum(u8) {
    /// 可自动安全应用。
    machine_applicable,
    /// 可能不符合作者意图，需要人工确认。
    maybe_incorrect,
    /// 仅作为手工修复提示。
    manual,
};

/// 单个候选快速修复：一段面向用户的说明与一组可整批应用的编辑。
///
/// `description` 描述该方案的动作，例如 `rename `x` to `_``；`edits` 是同一文件上按
/// `(range.start, range.end)` 升序排列且互不重叠的编辑集合；`applicability` 给出该方案的
/// 自动应用安全级别。
///
/// 指针内存约定：`description`、`edits` 切片与每个 `edit.new_text` 都由调用方传入的
/// 分配器分配；调用者按 `description`、`edit.new_text`、`edits` 切片的次序释放后再释放
/// 外层切片。
pub const QuickFix = struct {
    description: []const u8,
    edits: []const Edit,
    applicability: Applicability = .maybe_incorrect,
};

/// 装配期的单个候选修复方案：说明、可整批应用的编辑列表与适用场景。
///
/// 说明文本是否由本结构持有由 `description_owned` 标记，`deinitQuickFixScheme` 据此释放。
pub const QuickFixScheme = struct {
    description: []const u8 = "",
    description_owned: bool = false,
    edits: std.ArrayListUnmanaged(Edit) = .empty,
    applicability: Applicability = .maybe_incorrect,

    /// 空方案初始值。
    pub const empty: QuickFixScheme = .{};
};

/// 装配期的候选修复方案列表。
pub const QuickFixSchemeList = std.ArrayListUnmanaged(QuickFixScheme);

/// 设置方案说明：先按 `alloc` 复制 `description`，再释放旧的自有说明。
///
/// 指针内存约定：新说明由 `alloc` 分配并转由方案持有；传入的 `description` 只读借用，
/// 调用后可立即释放。
pub fn setQuickFixDescription(alloc: std.mem.Allocator, scheme: *QuickFixScheme, description: []const u8) std.mem.Allocator.Error!void {
    const copy = try alloc.dupe(u8, description);
    if (scheme.description_owned) alloc.free(scheme.description);
    scheme.description = copy;
    scheme.description_owned = true;
}

/// 接管一段已由 `alloc` 分配的方案说明，并释放旧的自有说明。
///
/// 供调用方先用 `allocPrint` 等构造说明时避免二次复制。
/// 指针内存约定：`description` 的所有权转移给方案，之后由 `deinitQuickFixScheme` 释放；
/// 调用方不得再释放或复用该切片。
pub fn setQuickFixDescriptionOwned(alloc: std.mem.Allocator, scheme: *QuickFixScheme, description: []const u8) void {
    if (scheme.description_owned) alloc.free(scheme.description);
    scheme.description = description;
    scheme.description_owned = true;
}

/// 释放单个方案的说明、每条编辑的 `new_text` 与编辑列表，并把方案重置为空值。
///
/// 使用调用方传入的 `alloc`；释放后所有字段归零，因此重复调用安全（幂等）。
pub fn deinitQuickFixScheme(alloc: std.mem.Allocator, scheme: *QuickFixScheme) void {
    if (scheme.description_owned) alloc.free(scheme.description);
    for (scheme.edits.items) |edit| alloc.free(edit.new_text);
    scheme.edits.deinit(alloc);
    scheme.* = .empty;
}

/// 释放装配期方案列表：先逐个释放说明与编辑文本，再释放内外两层列表，使用调用方传入的 `alloc`。
///
/// 列表释放后重置为空，重复调用安全（幂等）。
pub fn deinitQuickFixSchemes(alloc: std.mem.Allocator, schemes: *QuickFixSchemeList) void {
    for (schemes.items) |*scheme| deinitQuickFixScheme(alloc, scheme);
    schemes.deinit(alloc);
    schemes.* = .empty;
}

/// 把装配期的方案列表冻结为 `QuickFix` 切片。
///
/// 指针内存约定：外层切片、每个方案的 `description`、编辑切片与每个 `new_text` 都由
/// `alloc` 分配；冻结失败时已冻结的方案由本函数释放。编辑列表所有权转移到返回值，
/// 调用方仍需对方案列表本身执行 `deinitQuickFixSchemes`。
pub fn freezeQuickFixSchemes(alloc: std.mem.Allocator, schemes: *QuickFixSchemeList) std.mem.Allocator.Error![]QuickFix {
    const out = try alloc.alloc(QuickFix, schemes.items.len);
    var frozen: usize = 0;
    errdefer {
        for (out[0..frozen]) |fix| {
            alloc.free(fix.description);
            for (fix.edits) |edit| alloc.free(edit.new_text);
            alloc.free(fix.edits);
        }
        alloc.free(out);
    }
    for (schemes.items, out) |*scheme, *slot| {
        const description = try alloc.dupe(u8, scheme.description);
        errdefer alloc.free(description);
        const edits = try scheme.edits.toOwnedSlice(alloc);
        slot.* = .{ .description = description, .edits = edits, .applicability = scheme.applicability };
        frozen += 1;
    }
    return out;
}

test "装配方案说明替换与冻结" {
    const alloc = std.testing.allocator;
    var schemes: QuickFixSchemeList = .empty;
    defer deinitQuickFixSchemes(alloc, &schemes);

    var scheme: QuickFixScheme = .empty;
    defer deinitQuickFixScheme(alloc, &scheme);
    try setQuickFixDescription(alloc, &scheme, "first");
    try setQuickFixDescription(alloc, &scheme, "second");
    try std.testing.expectEqualStrings("second", scheme.description);
    try scheme.edits.append(alloc, .{ .range = .{ .start = 0, .end = 1 }, .new_text = try alloc.dupe(u8, "x") });
    try schemes.append(alloc, scheme);
    scheme = .empty;

    const frozen = try freezeQuickFixSchemes(alloc, &schemes);
    defer {
        for (frozen) |fix| {
            alloc.free(fix.description);
            for (fix.edits) |edit| alloc.free(edit.new_text);
            alloc.free(fix.edits);
        }
        alloc.free(frozen);
    }
    try std.testing.expectEqual(@as(usize, 1), frozen.len);
    try std.testing.expectEqualStrings("second", frozen[0].description);
    try std.testing.expectEqualStrings("x", frozen[0].edits[0].new_text);
}

test "方案释放幂等且支持接管自有说明" {
    const alloc = std.testing.allocator;
    var scheme: QuickFixScheme = .empty;
    defer deinitQuickFixScheme(alloc, &scheme);
    setQuickFixDescriptionOwned(alloc, &scheme, try alloc.dupe(u8, "owned"));
    try std.testing.expectEqualStrings("owned", scheme.description);
    try scheme.edits.append(alloc, .{ .range = .{ .start = 0, .end = 1 }, .new_text = try alloc.dupe(u8, "y") });

    deinitQuickFixScheme(alloc, &scheme);
    try std.testing.expectEqual(@as(usize, 0), scheme.description.len);
    try std.testing.expect(!scheme.description_owned);
    try std.testing.expectEqual(@as(usize, 0), scheme.edits.items.len);
    // 二次释放安全：字段已重置为空值。
    deinitQuickFixScheme(alloc, &scheme);
}
