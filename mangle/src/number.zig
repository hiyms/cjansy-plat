// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 编码数字、私有文件标识与 `base62` 数值的生成与解析。
//!
//! 编译器的两个编码入口使用了相反的位序：
//! - `MangleUtils::DecimalToManglingNumber`（声明结构里的序号：作用域序号、扩展序号、维度数、
//!   元素个数、类型参数序号）把最低位先写出；
//! - `Compression::DecimalToManglingNumber`（压缩引用 `Y<序号>`）把最高位先写出。
//! 解码侧（编译器 `Demangler` 与 `Compression` 的 `DeCompression`）都按最高位先写解。
//! 本模块保留这个不对称：`encodeSymbolNumber` 对应声明结构，`encodeReferenceNumber` 对应压缩引用，
//! `decodeManglingNumber` 对应两处解码。

const std = @import("std");
const consts = @import("consts.zig");

/// 数字解析与内存分配可能产生的错误。
pub const Error = std.mem.Allocator.Error || error{InvalidManglingNumber};

/// 判断字符是否属于名字压缩使用的 base62 字符表。
pub fn isBase62Char(ch: u8) bool {
    return std.mem.indexOfScalar(u8, consts.mangling_number_chars, ch) != null;
}

/// 把十进制数字编码为声明结构使用的 `<base62>_` 序号，最低位先写（对应 `MangleUtils::DecimalToManglingNumber`）。
///
/// `0` 编码为 `_`，`1` 编码为 `0_`，`63` 编码为 `01_`。
///
/// 指针内存约定：返回值由 `alloc` 分配，调用方负责释放。
pub fn encodeSymbolNumber(alloc: std.mem.Allocator, decimal: usize) ![]const u8 {
    return encodeBase62(alloc, decimal, .least_significant_first);
}

/// 把十进制数字编码为压缩引用使用的 `<base62>_` 序号，最高位先写（对应 `Compression::DecimalToManglingNumber`）。
///
/// `0` 编码为 `_`，`1` 编码为 `0_`，`63` 编码为 `10_`。
///
/// 指针内存约定：返回值由 `alloc` 分配，调用方负责释放。
pub fn encodeReferenceNumber(alloc: std.mem.Allocator, decimal: usize) ![]const u8 {
    return encodeBase62(alloc, decimal, .most_significant_first);
}

/// 位序选择。
const Order = enum { least_significant_first, most_significant_first };

/// 按给定位序写出 `<base62>_` 编码。
fn encodeBase62(alloc: std.mem.Allocator, decimal: usize, order: Order) ![]const u8 {
    if (decimal == 0) return alloc.dupe(u8, consts.wildcard_prefix);
    var digits: [32]u8 = undefined;
    var len: usize = 0;
    var value = decimal - 1;
    while (true) {
        digits[len] = consts.mangling_number_chars[value % consts.mangling_number_chars.len];
        len += 1;
        value /= consts.mangling_number_chars.len;
        if (value == 0) break;
    }
    var out = try alloc.alloc(u8, len + 1);
    for (0..len) |i| {
        out[i] = switch (order) {
            .least_significant_first => digits[i],
            .most_significant_first => digits[len - 1 - i],
        };
    }
    out[len] = '_';
    return out;
}

/// 解码已去掉结尾 `_` 的 base62 数字串。
///
/// 空串解码为 `0`；出现非 base62 字符（包括 `_`）时返回 `null`。数值按无符号整数回绕，与编译器一致。
pub fn decodeManglingNumber(digits: []const u8) ?usize {
    if (digits.len == 0) return 0;
    var value: usize = 0;
    for (digits) |ch| {
        const digit = std.mem.indexOfScalar(u8, consts.mangling_number_chars, ch) orelse return null;
        value = value *% consts.mangling_number_chars.len +% digit;
    }
    return value;
}

/// 解码带结尾 `_` 的完整序号编码，返回声明结构序号的解码结果。
///
/// `_` 解码为 `0`；缺少结尾 `_`、出现非 base62 字符时返回 `null`。数值按无符号整数回绕。
/// 位序按最高位先写，与编译器 `Demangler` 与 `DeCompression` 一致。
pub fn decodeManglingNumberEncoded(encoded: []const u8) ?usize {
    if (std.mem.eql(u8, encoded, consts.wildcard_prefix)) return 0;
    if (encoded.len == 0 or encoded[encoded.len - 1] != consts.wildcard_prefix[0]) return null;
    const raw = decodeManglingNumber(encoded[0 .. encoded.len - 1]) orelse return null;
    return raw +% 1;
}

/// 计算文件名的 FNV-1a 32 位哈希。
pub fn fnv1a32(input: []const u8) u32 {
    var hash: u32 = 2166136261;
    for (input) |byte| {
        hash ^= byte;
        hash *%= 16777619;
    }
    return hash;
}

/// 把文件名哈希编码为 13 位 base62 字符串。
pub fn encodeFileHash(file_name: []const u8) [consts.file_hash_len]u8 {
    var digits: [64]u8 = undefined;
    var len: usize = 0;
    var value: u64 = fnv1a32(file_name);
    while (value > 0) {
        digits[len] = consts.file_hash_chars[value % consts.file_hash_chars.len];
        len += 1;
        value /= consts.file_hash_chars.len;
    }
    while (len < consts.file_hash_len) : (len += 1) digits[len] = '0';

    var out: [consts.file_hash_len]u8 = undefined;
    for (0..consts.file_hash_len) |i| out[i] = digits[len - 1 - i];
    return out;
}

/// 去掉源文件名的 `.cj` 扩展名。
pub fn fileNameWithoutExtension(file_name: []const u8) []const u8 {
    if (file_name.len > consts.source_extension.len and
        std.mem.endsWith(u8, file_name, consts.source_extension))
    {
        return file_name[0 .. file_name.len - consts.source_extension.len];
    }
    return file_name;
}

/// 判断文件名是否必须用哈希编码：去扩展名后超过 12 个字符或含受限字符集之外的字符。
pub fn isHashable(file_name: []const u8) bool {
    const stem = fileNameWithoutExtension(file_name);
    if (stem.len > consts.file_name_stem_max) return true;
    for (stem) |ch| {
        const allowed = (ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or
            (ch >= '0' and ch <= '9') or ch == '.' or ch == '_' or ch == '-';
        if (!allowed) return true;
    }
    return false;
}

/// 生成私有声明所在文件的标识（不含前导 `U`）。
///
/// 文件名可哈希时使用 13 位哈希，否则使用 `<不带扩展名的文件名>$`。
///
/// 指针内存约定：返回值由 `alloc` 分配，调用方负责释放。
pub fn fileMarker(alloc: std.mem.Allocator, file_name: []const u8) ![]const u8 {
    if (isHashable(file_name)) {
        const hashed = encodeFileHash(file_name);
        return alloc.dupe(u8, &hashed);
    }
    const stem = fileNameWithoutExtension(file_name);
    var out = try alloc.alloc(u8, stem.len + 1);
    @memcpy(out[0..stem.len], stem);
    out[stem.len] = '$';
    return out;
}

/// 生成带 `U` 前缀的私有声明文件标识。
///
/// 指针内存约定：返回值由 `alloc` 分配，调用方负责释放。
pub fn fileMarkerWithPrefix(alloc: std.mem.Allocator, file_name: []const u8) ![]const u8 {
    const marker = try fileMarker(alloc, file_name);
    defer alloc.free(marker);
    var out = try alloc.alloc(u8, marker.len + consts.file_id_prefix.len);
    @memcpy(out[0..consts.file_id_prefix.len], consts.file_id_prefix);
    @memcpy(out[consts.file_id_prefix.len..], marker);
    return out;
}

test "声明结构序号与压缩引用序号的位序不同" {
    const gpa = std.testing.allocator;

    const symbol_zero = try encodeSymbolNumber(gpa, 0);
    defer gpa.free(symbol_zero);
    try std.testing.expectEqualStrings("_", symbol_zero);

    const symbol_one = try encodeSymbolNumber(gpa, 1);
    defer gpa.free(symbol_one);
    try std.testing.expectEqualStrings("0_", symbol_one);

    const symbol_63 = try encodeSymbolNumber(gpa, 63);
    defer gpa.free(symbol_63);
    try std.testing.expectEqualStrings("01_", symbol_63);

    const symbol_100 = try encodeSymbolNumber(gpa, 100);
    defer gpa.free(symbol_100);
    try std.testing.expectEqualStrings("b1_", symbol_100);

    const reference_63 = try encodeReferenceNumber(gpa, 63);
    defer gpa.free(reference_63);
    try std.testing.expectEqualStrings("10_", reference_63);

    const reference_100 = try encodeReferenceNumber(gpa, 100);
    defer gpa.free(reference_100);
    try std.testing.expectEqualStrings("1b_", reference_100);

    const symbol_3843 = try encodeSymbolNumber(gpa, 3843);
    defer gpa.free(symbol_3843);
    try std.testing.expectEqualStrings("yz_", symbol_3843);

    const reference_3843 = try encodeReferenceNumber(gpa, 3843);
    defer gpa.free(reference_3843);
    try std.testing.expectEqualStrings("zy_", reference_3843);
}

test "压缩引用序号与解码互为逆运算" {
    const gpa = std.testing.allocator;
    for ([_]usize{ 0, 1, 2, 61, 62, 63, 3843 }) |value| {
        const encoded = try encodeReferenceNumber(gpa, value);
        defer gpa.free(encoded);
        try std.testing.expectEqual(@as(?usize, value), decodeManglingNumberEncoded(encoded));
    }
}

test "作用域序号编码的具体取值" {
    const gpa = std.testing.allocator;
    const zero = try encodeReferenceNumber(gpa, 0);
    defer gpa.free(zero);
    try std.testing.expectEqualStrings("_", zero);
    const one = try encodeReferenceNumber(gpa, 1);
    defer gpa.free(one);
    try std.testing.expectEqualStrings("0_", one);
    const sixty_three = try encodeReferenceNumber(gpa, 63);
    defer gpa.free(sixty_three);
    try std.testing.expectEqualStrings("10_", sixty_three);
}

test "非法 base62 数字返回 null" {
    try std.testing.expectEqual(@as(?usize, null), decodeManglingNumber("-"));
    try std.testing.expectEqual(@as(?usize, 3), decodeManglingNumber("3"));
    try std.testing.expectEqual(@as(?usize, null), decodeManglingNumberEncoded(""));
    try std.testing.expectEqual(@as(?usize, null), decodeManglingNumberEncoded("3"));
    try std.testing.expectEqual(@as(?usize, 0), decodeManglingNumberEncoded("_"));
    try std.testing.expectEqual(@as(?usize, 4), decodeManglingNumberEncoded("3_"));
}

test "文件名哈希编码为 13 位且字符全部合法" {
    const hashed = encodeFileHash("test.cj");
    try std.testing.expectEqual(consts.file_hash_len, hashed.len);
    for (hashed) |ch| try std.testing.expect(isBase62Char(ch));
}

test "文件名哈希与编译器 HashToBase62 一致" {
    const cases = [_]struct { name: []const u8, expected: []const u8 }{
        .{ .name = "test.cj", .expected = "00000003jsjqc" },
        .{ .name = "a-b_c.d.cj", .expected = "00000003jk5Ii" },
        .{ .name = "中文文件.cj", .expected = "00000000Semn0" },
        .{ .name = "very_long_file_name.cj", .expected = "00000000m3v0C" },
        .{ .name = "x.cj", .expected = "00000000fBvlY" },
    };
    for (cases) |case| {
        const hashed = encodeFileHash(case.name);
        try std.testing.expectEqualStrings(case.expected, &hashed);
    }
}

test "文件名可哈希判定" {
    try std.testing.expect(!isHashable("test.cj"));
    try std.testing.expect(!isHashable("a-b_c.d.cj"));
    try std.testing.expect(!isHashable("123456789012.cj"));
    try std.testing.expect(isHashable("1234567890123.cj"));
    try std.testing.expect(isHashable("中文文件.cj"));
    try std.testing.expect(isHashable("very_long_file_name.cj"));
}

test "私有文件标识" {
    const gpa = std.testing.allocator;
    const short = try fileMarker(gpa, "test.cj");
    defer gpa.free(short);
    try std.testing.expectEqualStrings("test$", short);
    const prefixed = try fileMarkerWithPrefix(gpa, "test.cj");
    defer gpa.free(prefixed);
    try std.testing.expectEqualStrings("Utest$", prefixed);
}
