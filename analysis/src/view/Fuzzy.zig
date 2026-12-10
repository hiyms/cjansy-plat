// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 补全候选的模糊匹配：Smith-Waterman 局部比对，容忍拼写错误与大小写差异。

const std = @import("std");

/// 匹配得分；未匹配返回 `null`。
///
/// 规则：大小写不敏感；完全前缀匹配额外加分；允许插入、删除与替换（各扣 1 分），
/// 连续匹配额外加分，鼓励在标识符里连续命中。
pub fn score(needle: []const u8, haystack: []const u8) ?u32 {
    if (needle.len == 0) return 0;
    if (haystack.len == 0) return null;

    const cols = haystack.len + 1;
    // 两行滚动数组，避免为每个候选分配整张矩阵。
    var previous: [128]i32 = undefined;
    var current: [128]i32 = undefined;
    if (cols > previous.len) return null;
    @memset(previous[0..cols], 0);
    @memset(current[0..cols], 0);

    var best: i32 = 0;
    for (needle, 0..) |needle_char, row| {
        current[0] = 0;
        for (haystack, 0..) |hay_char, col| {
            const equal = std.ascii.toLower(needle_char) == std.ascii.toLower(hay_char);
            const diagonal = previous[col] + (if (equal) @as(i32, 2) else -1);
            const up = previous[col + 1] - 1;
            const left = current[col] - 1;
            var cell = @max(0, @max(diagonal, @max(up, left)));
            if (equal and col > 0) {
                // 连续命中：前一个字符也匹配时额外加分。
                if (row > 0 and std.ascii.toLower(needle[row - 1]) == std.ascii.toLower(haystack[col - 1]))
                    cell += 1;
            }
            current[col + 1] = cell;
            if (cell > best) best = cell;
        }
        const swap = previous;
        previous = current;
        current = swap;
    }

    if (best <= 0) return null;
    var total: i32 = best;
    if (haystack.len >= needle.len and startsWithIgnoreCase(haystack, needle))
        total += 4;
    return @intCast(total);
}

/// 大小写不敏感的前缀判定。
fn startsWithIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (haystack.len < needle.len) return false;
    for (needle, 0..) |char, i| {
        if (std.ascii.toLower(char) != std.ascii.toLower(haystack[i])) return false;
    }
    return true;
}

/// 是否需要对该候选做模糊匹配。
///
/// 判定顺序：短前缀（1-2 个字符）只接受前缀匹配；其余接受前缀、子序列或删去一个字符后的
/// 子序列（即一处拼写错误）。这样 `ArryList` 能命中 `ArrayList`，而 `le` 不会命中
/// `CPointerResource` 这类只是散落包含字符的符号。
pub fn matches(needle: []const u8, haystack: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len <= 2) return startsWithIgnoreCase(haystack, needle);
    if (startsWithIgnoreCase(haystack, needle)) return true;
    if (isSubsequenceIgnoreCase(haystack, needle)) return true;
    if (needle.len > 64) return false;
    var buffer: [64]u8 = undefined;
    for (0..needle.len) |skip| {
        @memcpy(buffer[0..skip], needle[0..skip]);
        @memcpy(buffer[skip .. needle.len - 1], needle[skip + 1 ..]);
        if (isSubsequenceIgnoreCase(haystack, buffer[0 .. needle.len - 1])) return true;
    }
    return false;
}

/// `needle` 是否为 `haystack` 的子序列（大小写不敏感）。
fn isSubsequenceIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    var index: usize = 0;
    for (haystack) |char| {
        if (index >= needle.len) break;
        if (std.ascii.toLower(char) == std.ascii.toLower(needle[index])) index += 1;
    }
    return index == needle.len;
}

test "模糊匹配容忍拼写错误" {
    try std.testing.expect(matches("ArryList", "ArrayList"));
    try std.testing.expect(matches("arraylist", "ArrayList"));
    try std.testing.expect(matches("prntln", "println"));
    try std.testing.expect(!matches("zzzz", "ArrayList"));
    try std.testing.expect(matches("Ar", "ArrayList"));
    try std.testing.expect(!matches("le", "CPointerResource"));
}

test "前缀匹配得分高于散落匹配" {
    const prefix = score("Array", "ArrayList").?;
    const scattered = score("Array", "A_r_r_a_y").?;
    try std.testing.expect(prefix > scattered);
}
