// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 文件存储态压缩元数据：符号态快照、文本指纹与定义位置索引。
//!
//! 本模块只保存纯值与小尺寸自有字符串，不持有指向单文件五个内存池、文本、CST、HIR
//! 或 `PackageState.arena` 的切片。

const std = @import("std");
const common = @import("common");
const ids = @import("../ids.zig");

const DefFlags = @import("PackageState.zig").DefFlags;
const DefId = ids.DefId;
const PackageId = ids.PackageId;
const SymbolKind = ids.SymbolKind;
const Visibility = ids.Visibility;

/// 文件在查询数据库中的存储态：完整态持有解析与语义缓存，符号态只保留压缩快照。
pub const Residence = enum {
    full,
    symbol_only,
};

/// 文本一致性指纹：长度与 128 位双路 Wyhash。
pub const TextFingerprint = struct {
    len: u32,
    hash: u128,

    /// 计算给定文本的指纹。
    pub fn compute(text: []const u8) TextFingerprint {
        var h0 = std.hash.Wyhash.init(0x9e3779b97f4a7c15);
        var h1 = std.hash.Wyhash.init(0xbf58476d1ce4e5b9);
        h0.update(text);
        h1.update(text);
        const lo: u128 = h0.final();
        const hi: u128 = h1.final();
        return .{ .len = @intCast(text.len), .hash = (hi << 64) | lo };
    }

    /// 判定给定文本与当前指纹是否一致。
    pub fn matches(self: TextFingerprint, text: []const u8) bool {
        if (text.len != self.len) return false;
        const actual = compute(text);
        return actual.hash == self.hash;
    }
};

/// 保存于快照的源码定位坐标，独立于 `view` 模块的 `Location` 类型。
pub const SnapshotLocation = struct {
    file: common.FileId,
    range: common.TextRange,
};

/// 公开符号摘要条目：仅由 `effective_vis == .public` 的声明构成。
pub const PublicSymbol = struct {
    def: DefId,
    name: []const u8,
    kind: SymbolKind,
    declared_vis: Visibility,
    effective_vis: Visibility,
    owner: ?DefId,
    doc: ?[]const u8,
    flags: DefFlags,
    macro_params: u8,
    loc: ?SnapshotLocation,
};

/// 类型别名指向路径末段名的记录，用于包级注解类名收集器的别名链推导。
pub const AliasTarget = struct {
    name: []const u8,
    target: []const u8,
};

/// 单个包级声明在压缩文件坐标系中的定义名位置。
pub const DefLocation = struct {
    def: DefId,
    loc: SnapshotLocation,
};

/// 压缩文件的符号态快照。`arena` 持有全部自有字符串与切片，`deinit` 释放。
pub const SymbolSnapshot = struct {
    arena: std.heap.ArenaAllocator,
    pkg: PackageId,
    /// 本文件是否声明了活跃顶层宏。
    has_macro_decl: bool,
    /// 本文件活跃顶层宏声明的单段名字。
    macro_names: []const []const u8,
    /// 本文件活跃顶层 `@Annotation` 类的类名。
    annotation_names: []const []const u8,
    /// 本文件活跃顶层类型别名指向路径末段名的记录。
    annotation_alias_targets: []const AliasTarget,
    /// 本文件公开符号摘要（`effective_vis == .public`）。
    public_defs: []const PublicSymbol,
    /// 本文件全部包级声明的定义名位置（坐标已映射到本文件或保留本文件自身坐标）。
    locations: []const DefLocation,

    /// 初始化空快照。
    pub fn init(gpa: std.mem.Allocator, pkg: PackageId) SymbolSnapshot {
        return .{
            .arena = std.heap.ArenaAllocator.init(gpa),
            .pkg = pkg,
            .has_macro_decl = false,
            .macro_names = &.{},
            .annotation_names = &.{},
            .annotation_alias_targets = &.{},
            .public_defs = &.{},
            .locations = &.{},
        };
    }

    /// 释放快照自有内存池。
    pub fn deinit(self: *SymbolSnapshot) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

test "TextFingerprint 区分长度与内容" {
    const a = TextFingerprint.compute("let x = 1\n");
    try std.testing.expect(a.matches("let x = 1\n"));
    try std.testing.expect(!a.matches("let x = 2\n"));
    try std.testing.expect(!a.matches("let x = 1\n\n"));
}

test "SymbolSnapshot 释放自有内存池" {
    const gpa = std.testing.allocator;
    var snap = SymbolSnapshot.init(gpa, PackageId.fromIndex(1));
    defer snap.deinit();
    const a = snap.arena.allocator();
    const name = try a.dupe(u8, "public");
    try std.testing.expectEqualStrings("public", name);
}
