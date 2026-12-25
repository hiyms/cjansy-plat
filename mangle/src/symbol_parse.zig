// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 名字压缩与解压缩共用的符号扫描与判定函数。
//!
//! 两处共用同一套扫描规则，避免运算符字符范围、变量声明判定等实现细节分叉。

const std = @import("std");
const consts = @import("consts.zig");
const std_pkg = @import("std_pkg.zig");

/// 两字符名字所属的映射表。
pub const SpecialTable = enum { operator, std_pkg };

/// 判断字符是否属于原始类型编码。
pub fn isPrimitiveType(ch: u8) bool {
    return std.mem.indexOfScalar(u8, consts.primitive_prefix_set, ch) != null;
}

/// 判断位置 `idx` 上的两字符是否是属性访问器名字。
pub fn isPropName(mangled: []const u8, idx: usize) bool {
    return idx + 1 < mangled.len and mangled[idx] == 'p' and
        (mangled[idx + 1] == 's' or mangled[idx + 1] == 'g');
}

/// 判断位置 `idx` 上的两字符是否属于运算符编码或 `std` 包短名。
///
/// 字符范围统一为 `a`..`z`：命中与否最终由编码表判定，`z` 不会误匹配，保证压缩与解压缩判定一致。
pub fn isSpecialName(mangled: []const u8, idx: usize, table: SpecialTable) bool {
    if (idx + consts.special_name_len > mangled.len) return false;
    if (mangled[idx] < 'a' or mangled[idx] > 'z') return false;
    if (mangled[idx + 1] < 'a' or mangled[idx + 1] > 'z') return false;
    const current = mangled[idx .. idx + consts.special_name_len];
    return switch (table) {
        .operator => consts.isOperatorCode(current),
        .std_pkg => std_pkg.longName(current) != null,
    };
}

/// 判断位置上的两字符是否是运算符编码。
pub fn isOperatorName(mangled: []const u8, idx: usize) bool {
    return isSpecialName(mangled, idx, .operator);
}

/// 判断位置上的两字符是否是 `std` 包短名。
pub fn isStdPkgName(mangled: []const u8, idx: usize) bool {
    return isSpecialName(mangled, idx, .std_pkg);
}

/// 跳过已压缩引用，返回其后位置。
pub fn forwardCompressed(mangled: []const u8, idx: usize, is_compressed: *bool) usize {
    if (idx >= mangled.len) return idx;
    if (mangled[idx] == consts.compressed_prefix[0]) {
        is_compressed.* = true;
        return forwardNumber(mangled, idx + 1);
    }
    return idx;
}

/// 解析 `<长度><名字>`、运算符名字或属性名字，返回其后的位置。
///
/// 遇到 `Y<序号>` 引用时把 `is_compressed` 置为真并返回引用后的位置，供压缩侧放弃压缩。
pub fn forwardName(mangled: []const u8, is_compressed: *bool, start: usize) usize {
    const idx = forwardCompressed(mangled, start, is_compressed);
    if (is_compressed.*) return idx;
    return forwardNameBody(mangled, start);
}

/// 解析不带压缩引用预判的 `<长度><名字>`、运算符名字或属性名字。
pub fn forwardNamePlain(mangled: []const u8, start: usize) usize {
    return forwardNameBody(mangled, start);
}

/// 从 `start` 解析名字本身，不含压缩引用预判。
fn forwardNameBody(mangled: []const u8, start: usize) usize {
    if (start >= mangled.len) return start;
    if (isOperatorName(mangled, start) or isPropName(mangled, start)) {
        return start + consts.special_name_len;
    }
    if (!std.ascii.isDigit(mangled[start])) return start;
    if (mangled[start] == consts.anonymous_variable_prefix[0]) return start + 1;
    var number_len: usize = 0;
    while (start + number_len < mangled.len and std.ascii.isDigit(mangled[start + number_len])) {
        number_len += 1;
    }
    const value = std.fmt.parseInt(usize, mangled[start .. start + number_len], 10) catch return start;
    if (value > mangled.len - start - number_len) return start;
    return start + number_len + value;
}

/// 解析 `<字母数字>+_` 形式的 base62 数字编码，返回其后的位置。
pub fn forwardNumber(mangled: []const u8, start: usize) usize {
    var idx = start;
    while (idx < mangled.len and std.ascii.isAlphanumeric(mangled[idx])) idx += 1;
    if (idx < mangled.len and mangled[idx] == consts.wildcard_prefix[0]) return idx + 1;
    return start;
}

/// 解析文件名标识：`<文件名>$` 或 13 位哈希。
pub fn forwardFileNameNumber(mangled: []const u8, start: usize) usize {
    var idx = start;
    while (true) {
        if (idx >= mangled.len) return start;
        if (mangled[idx] == consts.dollar_prefix[0]) return idx + 1;
        if (idx + 1 - start == consts.file_hash_len) break;
        idx += 1;
    }
    for (mangled[start .. idx + 1]) |ch| {
        if (!std.ascii.isAlphanumeric(ch)) return start;
    }
    return idx + 1;
}

/// 解析包名中不含文件标识的部分。
pub fn forwardUnitPackageName(mangled: []const u8, start: usize, is_compressed: *bool) usize {
    var idx = start;
    if (isSpecialName(mangled, idx, .std_pkg)) idx += consts.special_name_len;
    if (idx != start + consts.special_name_len) {
        idx = forwardName(mangled, is_compressed, start);
        const compressed = forwardCompressed(mangled, idx, is_compressed);
        if (is_compressed.*) return compressed;
    }
    return idx;
}

/// 解析包名，含可选的 `<文件标识>`。
pub fn forwardPackageName(mangled: []const u8, start: usize, is_compressed: *bool) usize {
    const idx = forwardUnitPackageName(mangled, start, is_compressed);
    if (idx < mangled.len and mangled[idx] == consts.file_id_prefix[0]) {
        return forwardFileNameNumber(mangled, idx + 1);
    }
    return idx;
}

/// 解析原始类型编码；`idx` 越界时原样返回。
pub fn forwardPrimitiveType(mangled: []const u8, idx: usize) usize {
    if (idx >= mangled.len) return idx;
    if (mangled[idx] != 'D' and isPrimitiveType(mangled[idx])) return idx + 1;
    if (mangled[idx] == 'D' and idx + 1 < mangled.len and mangled[idx + 1] == 'h') {
        return idx + consts.special_name_len;
    }
    return idx;
}

/// 判断文本里是否含有压缩引用。
pub fn isCompressed(mangled: []const u8) bool {
    if (mangled.len == 0) return false;
    var pos: usize = 0;
    while (std.mem.indexOfPos(u8, mangled, pos, consts.compressed_prefix)) |found| {
        const next = forwardNumber(mangled, found + 1);
        if (next != found + 1) return true;
        pos = found + 1;
    }
    return false;
}

/// 判断是否全局初始化函数符号。
pub fn isGlobalEncode(mangled: []const u8) bool {
    return std.mem.startsWith(u8, mangled, consts.global_variable_init_prefix) or
        std.mem.startsWith(u8, mangled, consts.global_package_init_prefix) or
        std.mem.startsWith(u8, mangled, consts.global_file_init_prefix);
}

/// 判断是否默认参数初始化函数符号。
pub fn isDefaultParamFuncEncode(mangled: []const u8) bool {
    return std.mem.startsWith(u8, mangled, consts.func_para_init_prefix);
}

/// 判断尾部是否是变量声明路径。
pub fn isVarDeclEncode(mangled: []const u8) bool {
    if (mangled.len == 0) return false;
    if (mangled[0] == consts.suffix[0]) return true;
    if (mangled[0] == consts.compressed_prefix[0]) {
        const idx = forwardNumber(mangled, 1);
        return idx < mangled.len and mangled[idx] == consts.suffix[0];
    }
    if (std.ascii.isDigit(mangled[0])) {
        var idx = forwardNamePlain(mangled, 0);
        if (idx < mangled.len and mangled[idx] == consts.count_prefix[0]) {
            idx = forwardNumber(mangled, idx + 1);
            return idx < mangled.len and mangled[idx] == consts.suffix[0];
        }
        return idx < mangled.len and mangled[idx] == consts.suffix[0];
    }
    if (mangled[0] == consts.count_prefix[0]) {
        const idx = forwardNumber(mangled, 1);
        return idx < mangled.len and mangled[idx] == consts.suffix[0];
    }
    return false;
}

test "共享判定函数的运算符范围与编码表一致" {
    try std.testing.expect(isOperatorName("ix", 0));
    try std.testing.expect(isOperatorName("cl", 0));
    // 只有编码表命中的两字符才算运算符，`zz` 不是合法编码。
    try std.testing.expect(!isOperatorName("zz", 0));
    try std.testing.expect(!isOperatorName("iy", 0));
    try std.testing.expect(isStdPkgName("at", 0));
    try std.testing.expect(!isStdPkgName("zz", 0));
    try std.testing.expectEqual(@as(usize, 2), forwardNamePlain("ixHv", 0));
    try std.testing.expectEqual(@as(usize, 2), forwardNamePlain("1aE", 0));
}

test "原始类型扫描处理越界索引且不越界读取" {
    try std.testing.expectEqual(@as(usize, 0), forwardPrimitiveType("", 0));
    try std.testing.expectEqual(@as(usize, 5), forwardPrimitiveType("abc", 5));
    try std.testing.expectEqual(@as(usize, 1), forwardPrimitiveType("l", 0));
    try std.testing.expectEqual(@as(usize, 2), forwardPrimitiveType("Dh", 0));
    try std.testing.expectEqual(@as(usize, 0), forwardPrimitiveType("D", 0));
    try std.testing.expectEqual(@as(usize, 0), forwardPrimitiveType("Dx", 0));
}

test "共享变量声明判定识别压缩引用与局部序号" {
    try std.testing.expect(isVarDeclEncode("E"));
    try std.testing.expect(isVarDeclEncode("Y_E"));
    try std.testing.expect(isVarDeclEncode("Y0_E"));
    try std.testing.expect(!isVarDeclEncode("Y_H"));
    try std.testing.expect(isVarDeclEncode("3fooK_E"));
    try std.testing.expect(!isVarDeclEncode(""));
}
