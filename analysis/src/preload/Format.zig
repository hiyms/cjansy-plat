// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 预编译索引的格式常量、段标识、错误集合与显式宽度读写游标。

const std = @import("std");

/// 预编译索引格式常量、段标识、错误集合与显式宽度读写游标。
pub const Format = struct {
    /// 文件头标识字节。
    pub const magic = [8]u8{ 'C', 'J', 'P', 'L', 'D', '1', 0, 0 };
    /// 当前格式版本号。
    pub const format_version: u16 = 1;
    /// 固定文件头字节数。
    pub const header_size: u16 = 56;
    /// 单个文件可承载的最大包数。
    pub const max_packages: u16 = 0xFFFF;
    /// 单个文件允许的最大字节数。
    pub const max_bundle_bytes: u32 = 0xFFFFFFFF;
    /// 文件头中表示小端序的位。
    pub const flags_little_endian: u32 = 1;

    /// 固定文件头。
    pub const Header = struct {
        /// 位标志；bit0 置位表示小端序。
        flags: u32,
        /// 文件有效字节数，包含文件头。
        total_size: u32,
        /// `bytes[header_size..total_size]` 的 SHA-256。
        content_hash: [32]u8,
    };

    /// 段标识；未知值在完成边界校验后忽略。
    pub const SectionId = enum(u16) {
        strings = 0x0001,
        package_paths = 0x0002,
        packages = 0x0003,
        defs = 0x0004,
        nominal_headers = 0x0005,
        type_alias_headers = 0x0006,
        callable_headers = 0x0007,
        prop_types = 0x0008,
        explicit_var_types = 0x0009,
        type_pool = 0x000A,
        type_pool_offsets = 0x000B,
        top_exports = 0x000C,
        enum_ctors = 0x000D,
        extends = 0x000E,
        direct_deps = 0x000F,
        external_refs = 0x0010,
        labels = 0x0011,
    };

    /// 预编译索引格式错误集合。
    pub const Error = error{
        InvalidMagic,
        UnsupportedFormatVersion,
        TruncatedBundle,
        InvalidHeader,
        InvalidTotalSize,
        ChecksumMismatch,
        InvalidSectionTable,
        DuplicateSection,
        SectionOutOfBounds,
        MissingSection,
        InvalidStringId,
        InvalidPackagePath,
        DuplicatePackageInBundle,
        DuplicatePackageProvider,
        PackageAlreadyLoaded,
        PackageCycle,
        UnknownPackage,
        UnknownSymbol,
        MissingDependency,
        InvalidDefRecord,
        InvalidTypeRecord,
        TypeDependencyOrder,
        InvalidSymbolPath,
        InvalidAnnotationRecord,
        InvalidLabelRecord,
        InvalidPackageState,
        ViewUnavailable,
    };

    /// 需要分配器的格式操作统一使用的错误集合。
    pub const Result = Error || std.mem.Allocator.Error;

    /// 只读字节游标；所有读取先校验剩余长度。
    pub const Cursor = struct {
        /// 被读取的字节切片。
        bytes: []const u8,
        /// 当前位置，相对 `bytes` 起点。
        at: usize = 0,

        /// 返回尚未读取的字节数。
        pub inline fn remaining(self: Cursor) usize {
            return self.bytes.len - self.at;
        }

        /// 读取 1 字节。
        pub fn readU8(self: *Cursor) Error!u8 {
            return (try self.take(1))[0];
        }

        /// 读取 2 字节 little-endian。
        pub fn readU16(self: *Cursor) Error!u16 {
            const bytes = try self.take(2);
            return std.mem.readInt(u16, bytes[0..2], .little);
        }

        /// 读取 4 字节 little-endian。
        pub fn readU32(self: *Cursor) Error!u32 {
            const bytes = try self.take(4);
            return std.mem.readInt(u32, bytes[0..4], .little);
        }

        /// 读取 8 字节 little-endian。
        pub fn readU64(self: *Cursor) Error!u64 {
            const bytes = try self.take(8);
            return std.mem.readInt(u64, bytes[0..8], .little);
        }

        /// 读取 `n` 字节切片，返回借用自 `bytes` 的只读视图。
        pub fn take(self: *Cursor, n: usize) Error![]const u8 {
            if (n > self.remaining()) return error.TruncatedBundle;
            const slice = self.bytes[self.at..][0..n];
            self.at += n;
            return slice;
        }

        /// 跳过 `n` 字节。
        pub fn skip(self: *Cursor, n: usize) Error!void {
            if (n > self.remaining()) return error.TruncatedBundle;
            self.at += n;
        }
    };

    /// 只写字节缓冲；生成器用它拼装段负载。
    pub const Writer = struct {
        /// 缓冲使用的分配器。
        alloc: std.mem.Allocator,
        /// 已写入的字节。
        bytes: std.ArrayListUnmanaged(u8) = .empty,

        /// 追加 1 字节。
        pub fn writeU8(self: *Writer, value: u8) !void {
            try self.bytes.append(self.alloc, value);
        }

        /// 追加 2 字节 little-endian。
        pub fn writeU16(self: *Writer, value: u16) !void {
            try self.append(&std.mem.toBytes(std.mem.nativeToLittle(u16, value)));
        }

        /// 追加 4 字节 little-endian。
        pub fn writeU32(self: *Writer, value: u32) !void {
            try self.append(&std.mem.toBytes(std.mem.nativeToLittle(u32, value)));
        }

        /// 追加 8 字节 little-endian。
        pub fn writeU64(self: *Writer, value: u64) !void {
            try self.append(&std.mem.toBytes(std.mem.nativeToLittle(u64, value)));
        }

        /// 追加原始字节。
        pub fn append(self: *Writer, value: []const u8) !void {
            try self.bytes.appendSlice(self.alloc, value);
        }

        /// 释放缓冲。
        pub fn deinit(self: *Writer) void {
            self.bytes.deinit(self.alloc);
            self.* = undefined;
        }
    };

    /// 已编码的段负载；`bytes` 借用自调用方，`assemble` 只读。
    pub const EncodedSection = struct {
        /// 段标识。
        id: SectionId,
        /// 段负载字节。
        bytes: []const u8,
    };

    /// 组装完整文件：写文件头、段表，按 `bytes[header_size..total_size]` 计算 SHA-256。
    /// 返回字节由 `alloc` 分配，调用方负责释放。`sections` 的 `id` 必须唯一且升序。
    pub fn assemble(
        alloc: std.mem.Allocator,
        sections: []const EncodedSection,
    ) Result![]u8 {
        if (sections.len > std.math.maxInt(u32)) return error.InvalidSectionTable;
        var total: u64 = header_size + 4 + 20 * sections.len;
        for (sections, 0..) |section, i| {
            if (i > 0 and section.id == sections[i - 1].id) return error.DuplicateSection;
            if (i > 0 and @backingInt(section.id) < @backingInt(sections[i - 1].id)) {
                return error.InvalidSectionTable;
            }
            total += section.bytes.len;
            if (total > std.math.maxInt(u32)) return error.InvalidTotalSize;
        }
        const total_size: u32 = @intCast(total);

        const bytes = try alloc.alloc(u8, total_size);
        errdefer alloc.free(bytes);

        var at: usize = 0;
        @memset(bytes[0..header_size], 0);
        @memcpy(bytes[0..magic.len], &magic);
        std.mem.writeInt(u16, bytes[8..10], format_version, .little);
        std.mem.writeInt(u16, bytes[10..12], header_size, .little);
        std.mem.writeInt(u32, bytes[12..16], flags_little_endian, .little);
        std.mem.writeInt(u32, bytes[16..20], total_size, .little);
        at = header_size;

        std.mem.writeInt(u32, bytes[at..][0..4], @intCast(sections.len), .little);
        at += 4;
        const table_start = at;
        at += 20 * sections.len;

        for (sections, 0..) |section, i| {
            const entry = bytes[table_start + 20 * i ..][0..20];
            std.mem.writeInt(u16, entry[0..2], @backingInt(section.id), .little);
            std.mem.writeInt(u16, entry[2..4], 0, .little);
            std.mem.writeInt(u64, entry[4..12], at, .little);
            std.mem.writeInt(u64, entry[12..20], section.bytes.len, .little);
            @memcpy(bytes[at..][0..section.bytes.len], section.bytes);
            at += section.bytes.len;
        }
        std.debug.assert(at == total_size);

        var digest: [32]u8 = undefined;
        std.crypto.hash.sha2.Sha256.hash(bytes[header_size..total_size], &digest, .{});
        @memcpy(bytes[24..56], &digest);
        return bytes;
    }
};

test "组装文件头与段表" {
    const alloc = std.testing.allocator;
    const sections = [_]Format.EncodedSection{
        .{ .id = .strings, .bytes = &.{ 0, 0, 0, 0 } },
        .{ .id = .packages, .bytes = &.{ 1, 0, 0, 0, 7 } },
    };
    const bytes = try Format.assemble(alloc, &sections);
    defer alloc.free(bytes);

    try std.testing.expectEqual(@as(usize, 56 + 4 + 40 + 9), bytes.len);
    try std.testing.expectEqualSlices(u8, &Format.magic, bytes[0..8]);
    try std.testing.expectEqual(@as(u16, 1), std.mem.readInt(u16, bytes[8..10], .little));
    try std.testing.expectEqual(@as(u16, 56), std.mem.readInt(u16, bytes[10..12], .little));
    try std.testing.expectEqual(@as(u32, 1), std.mem.readInt(u32, bytes[12..16], .little));
    try std.testing.expectEqual(@as(u32, @intCast(bytes.len)), std.mem.readInt(u32, bytes[16..20], .little));

    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes[56..], &digest, .{});
    try std.testing.expectEqualSlices(u8, &digest, bytes[24..56]);

    var cur = Format.Cursor{ .bytes = bytes, .at = 56 };
    try std.testing.expectEqual(@as(u32, 2), try cur.readU32());
    try std.testing.expectEqual(@as(u16, 0x0001), try cur.readU16());
    try std.testing.expectEqual(@as(u16, 0), try cur.readU16());
    try std.testing.expectEqual(@as(u64, 100), try cur.readU64());
    try std.testing.expectEqual(@as(u64, 4), try cur.readU64());
    try std.testing.expectEqual(@as(u16, 0x0003), try cur.readU16());
    try std.testing.expectEqual(@as(u16, 0), try cur.readU16());
    try std.testing.expectEqual(@as(u64, 104), try cur.readU64());
    try std.testing.expectEqual(@as(u64, 5), try cur.readU64());
    try cur.skip(4);
    try std.testing.expectEqualSlices(u8, &.{ 1, 0, 0, 0, 7 }, try cur.take(5));
    try std.testing.expectEqual(@as(usize, 0), cur.remaining());
}

test "组装拒绝重复段标识与降序段" {
    const alloc = std.testing.allocator;
    try std.testing.expectError(error.DuplicateSection, Format.assemble(alloc, &.{
        .{ .id = .strings, .bytes = &.{} },
        .{ .id = .strings, .bytes = &.{} },
    }));
    try std.testing.expectError(error.InvalidSectionTable, Format.assemble(alloc, &.{
        .{ .id = .packages, .bytes = &.{} },
        .{ .id = .strings, .bytes = &.{} },
    }));
}

test "游标读取越界返回截断错误" {
    var cur = Format.Cursor{ .bytes = &.{ 1, 2, 3 } };
    try std.testing.expectEqual(@as(u8, 1), try cur.readU8());
    try std.testing.expectError(error.TruncatedBundle, cur.readU32());
    try std.testing.expectEqual(@as(usize, 2), cur.remaining());
    try cur.skip(2);
    try std.testing.expectError(error.TruncatedBundle, cur.skip(1));
}

test "写入器按小端序追加" {
    var w = Format.Writer{ .alloc = std.testing.allocator };
    defer w.deinit();
    try w.writeU16(0x1234);
    try w.writeU32(0x11223344);
    try w.writeU64(0x0102030405060708);
    try std.testing.expectEqualSlices(u8, &.{
        0x34, 0x12,
        0x44, 0x33,
        0x22, 0x11,
        0x08, 0x07,
        0x06, 0x05,
        0x04, 0x03,
        0x02, 0x01,
    }, w.bytes.items);
}
