// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 基于词法单元定位声明前缀、lambda 前缀与运算符 token 的源码区间。

const std = @import("std");
const common = @import("common");

const TextRange = common.TextRange;

/// 判断词法单元是否为不承载语法的注释或换行。
inline fn isTriviaTag(tag: common.TokenTag) bool {
    return tag == .comment or tag == .nl;
}

/// 返回词法单元在源文件中的左闭右开区间。
inline fn tokenRange(token: common.Token) TextRange {
    return .{ .start = token.span.start, .end = token.span.end };
}

/// 跳过从 `index` 开始的单个 `@Name[...]` 注解，返回注解之后的 token 下标。
fn skipAnnotationTokens(tokens: []const common.Token, index: usize) usize {
    var i = index;
    if (i >= tokens.len) return i;
    if (tokens[i].tag != .at and tokens[i].tag != .at_excl) return i;
    i += 1;
    while (i < tokens.len) : (i += 1) {
        const tag = tokens[i].tag;
        if (tag == .comment or tag == .nl) continue;
        if (tag == .identifier or tag == .dot) continue;
        break;
    }
    if (i < tokens.len and tokens[i].tag == .l_square) {
        var depth: u32 = 0;
        while (i < tokens.len) : (i += 1) {
            if (tokens[i].tag == .l_square) depth += 1;
            if (tokens[i].tag == .r_square) {
                if (depth > 0) depth -= 1;
                if (depth == 0) return i + 1;
            }
        }
    }
    return i;
}

/// 返回从 `index` 起首个非注解非 trivia 的 token 下标。
fn nextDeclarationTokenIndex(tokens: []const common.Token, index: usize) ?usize {
    var i = index;
    while (i < tokens.len) {
        const tag = tokens[i].tag;
        if (isTriviaTag(tag)) {
            i += 1;
            continue;
        }
        if (tag == .at or tag == .at_excl) {
            i = skipAnnotationTokens(tokens, i);
            continue;
        }
        return i;
    }
    return null;
}

/// 在按 `span.start` 升序排列的词法单元序列中二分查找首个起点不早于 `offset` 的下标。
///
/// 前置条件：`tokens` 按 `span.start` 非递减排列；空切片返回 `0`，全部起点早于 `offset` 时返回
/// `tokens.len`。任意偏移（含等于 token 起点与超出末尾）均返回与线性扫描一致的结果。
pub fn lowerBoundTokenStart(tokens: []const common.Token, offset: u32) usize {
    var lo: usize = 0;
    var hi: usize = tokens.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (tokens[mid].span.start < offset) {
            lo = mid + 1;
        } else {
            hi = mid;
        }
    }
    return lo;
}

/// 计算声明前缀区间：跳过前置注解，保留首个修饰符或声明关键字，终点取声明名末尾。
///
/// `tokens` 为当前文件的完整词法单元序列，用于跳过注解与注释而不依赖源码子串搜索。
pub fn declPrefixRange(
    tokens: []const common.Token,
    decl_range: TextRange,
    name_range: TextRange,
) TextRange {
    var start = decl_range.start;
    const index = lowerBoundTokenStart(tokens, decl_range.start);
    if (nextDeclarationTokenIndex(tokens, index)) |first_index| {
        const tok = tokens[first_index];
        if (tok.span.start < name_range.start and tok.span.end > start) start = tok.span.start;
    }
    return .{ .start = start, .end = name_range.end };
}

/// 计算 lambda 从表达式起点到形参列表末尾的声明区间；无形参时止于左花括号。
pub fn lambdaPrefixRange(tokens: []const common.Token, lambda: *const common.LambdaExpr) TextRange {
    var end: u32 = lambda.range.start;
    if (lambda.params.len > 0) {
        end = lambda.params[lambda.params.len - 1].range().end;
    } else {
        const index = lowerBoundTokenStart(tokens, lambda.range.start);
        if (nextDeclarationTokenIndex(tokens, index)) |first_index| {
            const tok = tokens[first_index];
            if (tok.span.start < lambda.body.range.start) end = tok.span.end;
        }
    }
    return .{ .start = lambda.range.start, .end = @max(lambda.range.start, end) };
}

/// 在词法单元序列中查找指定标签的首个 token 区间。
///
/// 按 `span.start` 升序二分定位到起点不早于 `start` 的首个 token 后线性扫描；区间完整落在
/// `[start, end]` 内且标签匹配的首个 token 被返回，遇到终点越过 `end` 的 token 即停止。
pub fn findTokenTagRange(tokens: []const common.Token, start: u32, end: u32, tag: common.TokenTag) ?TextRange {
    const index = lowerBoundTokenStart(tokens, start);
    for (tokens[index..]) |tok| {
        if (tok.span.end > end) break;
        if (tok.tag == tag) return tokenRange(tok);
    }
    return null;
}

/// 判断两个 token 是否物理相邻。
inline fn tokensAdjacent(a: common.Token, b: common.Token) bool {
    return a.span.end == b.span.start;
}

/// 判断二元运算符对应的单个 token 标签；组合运算符（`>=`、`>>`、`??`）返回 `null`。
fn simpleBinaryOpTag(op: common.BinaryOp) ?common.TokenTag {
    return switch (op) {
        .add => .add,
        .sub => .sub,
        .mul => .mul,
        .div => .div,
        .mod => .mod,
        .exp => .exp,
        .eq => .equal,
        .ne => .not_equal,
        .lt => .less,
        .le => .less_equal,
        .gt => .greater,
        .logical_and => .logical_and,
        .logical_or => .logical_or,
        .bit_and => .bit_and,
        .bit_or => .bit_or,
        .bit_xor => .bit_xor,
        .lshift => .lshift,
        .pipeline => .pipeline,
        .composition => .composition,
        else => null,
    };
}

/// 返回从 `index` 起的下一个非注释非换行 token 下标。
fn nextSignificantToken(tokens: []const common.Token, index: usize) ?usize {
    var i = index;
    while (i < tokens.len) : (i += 1) {
        if (!isTriviaTag(tokens[i].tag)) return i;
    }
    return null;
}

/// 在 `[start, end)` 内定位表达式运算符对应的首个词法单元区间。
///
/// 注释、换行与字符串内容不会参与匹配；`>=`、`>>`、`??` 要求两个 token 物理相邻。
pub fn operatorTokenRange(
    expr: *const common.HirExpr,
    tokens: []const common.Token,
    start: u32,
    end: u32,
) ?TextRange {
    if (start > end) return null;
    const first = lowerBoundTokenStart(tokens, start);
    for (tokens[first..], first..) |tok, idx| {
        if (tok.span.start >= end) break;
        if (isTriviaTag(tok.tag)) continue;
        switch (expr.*) {
            .binary => |b| {
                if (simpleBinaryOpTag(b.op)) |tag| {
                    if (tok.tag == tag and tok.span.end <= end) return tokenRange(tok);
                } else {
                    const first_tag: common.TokenTag = switch (b.op) {
                        .ge => .greater,
                        .rshift => .greater,
                        .coalescing => .quest,
                        else => return null,
                    };
                    const second_tag: common.TokenTag = switch (b.op) {
                        .ge => .assign,
                        .rshift => .greater,
                        .coalescing => .quest,
                        else => return null,
                    };
                    if (tok.tag == first_tag) {
                        const next_index = nextSignificantToken(tokens, idx + 1) orelse continue;
                        const next = tokens[next_index];
                        if (next.tag == second_tag and tokensAdjacent(tok, next) and next.span.end <= end) {
                            return .{ .start = tok.span.start, .end = next.span.end };
                        }
                    }
                }
            },
            .unary => |u| {
                if (u.op == .neg) {
                    if (tok.tag == .sub and tok.span.end <= end) return tokenRange(tok);
                } else if ((tok.tag == .not or tok.tag == .bit_not) and tok.span.end <= end) {
                    return tokenRange(tok);
                }
            },
            else => return null,
        }
    }
    return null;
}

/// 测试用线性扫描实现：返回首个起点不早于 `offset` 的 token 下标。
fn linearLowerBoundTokenStart(tokens: []const common.Token, offset: u32) usize {
    var index: usize = 0;
    while (index < tokens.len and tokens[index].span.start < offset) : (index += 1) {}
    return index;
}

/// 测试用线性扫描实现：在 `[start, end]` 内查找首个标签匹配的 token 区间。
fn linearFindTokenTagRange(
    tokens: []const common.Token,
    start: u32,
    end: u32,
    tag: common.TokenTag,
) ?TextRange {
    for (tokens) |tok| {
        if (tok.span.start < start) continue;
        if (tok.span.end > end) break;
        if (tok.tag == tag) return tokenRange(tok);
    }
    return null;
}

test "lowerBoundTokenStart 与线性扫描边界等价" {
    const empty: []const common.Token = &.{};
    try std.testing.expectEqual(@as(usize, 0), lowerBoundTokenStart(empty, 0));
    try std.testing.expectEqual(@as(usize, 0), lowerBoundTokenStart(empty, 42));

    var tokens: [512]common.Token = undefined;
    for (&tokens, 0..) |*tok, index| {
        const start: u32 = @intCast(index * 2);
        tok.* = .{
            .tag = if (index % 3 == 0) .comment else .identifier,
            .span = .{ .start = start, .end = start + 1 },
        };
    }
    var offset: u32 = 0;
    while (offset <= tokens[tokens.len - 1].span.end + 2) : (offset += 1) {
        try std.testing.expectEqual(
            linearLowerBoundTokenStart(&tokens, offset),
            lowerBoundTokenStart(&tokens, offset),
        );
    }
}

test "findTokenTagRange 与线性扫描在区间边界上等价" {
    const tokens = [_]common.Token{
        .{ .tag = .comment, .span = .{ .start = 0, .end = 1 } },
        .{ .tag = .identifier, .span = .{ .start = 1, .end = 2 } },
        .{ .tag = .nl, .span = .{ .start = 2, .end = 3 } },
        .{ .tag = .kw_main, .span = .{ .start = 3, .end = 4 } },
        .{ .tag = .kw_main, .span = .{ .start = 5, .end = 7 } },
    };
    const tags = [_]common.TokenTag{ .comment, .identifier, .nl, .kw_main, .kw_func };
    var start: u32 = 0;
    while (start <= 8) : (start += 1) {
        var end: u32 = start;
        while (end <= 8) : (end += 1) {
            for (tags) |tag| {
                try std.testing.expectEqual(
                    linearFindTokenTagRange(&tokens, start, end, tag),
                    findTokenTagRange(&tokens, start, end, tag),
                );
            }
        }
    }
    try std.testing.expectEqual(
        TextRange{ .start = 3, .end = 4 },
        findTokenTagRange(&tokens, 3, 6, .kw_main).?,
    );
    try std.testing.expect(findTokenTagRange(&tokens, 4, 6, .kw_main) == null);
    try std.testing.expect(findTokenTagRange(&tokens, 0, 0, .comment) == null);
    const empty: []const common.Token = &.{};
    try std.testing.expect(findTokenTagRange(empty, 0, 100, .kw_func) == null);
}

test "operatorTokenRange 二分定位覆盖组合运算符、相邻性与边界" {
    const tokens = [_]common.Token{
        .{ .tag = .identifier, .span = .{ .start = 0, .end = 1 } },
        .{ .tag = .add, .span = .{ .start = 2, .end = 3 } },
        .{ .tag = .nl, .span = .{ .start = 3, .end = 4 } },
        .{ .tag = .greater, .span = .{ .start = 4, .end = 5 } },
        .{ .tag = .assign, .span = .{ .start = 5, .end = 6 } },
        .{ .tag = .greater, .span = .{ .start = 7, .end = 8 } },
        .{ .tag = .comment, .span = .{ .start = 8, .end = 9 } },
        .{ .tag = .assign, .span = .{ .start = 9, .end = 10 } },
        .{ .tag = .quest, .span = .{ .start = 11, .end = 12 } },
        .{ .tag = .quest, .span = .{ .start = 12, .end = 13 } },
        .{ .tag = .sub, .span = .{ .start = 14, .end = 15 } },
        .{ .tag = .not, .span = .{ .start = 16, .end = 17 } },
    };
    var operand: common.HirExpr = .{ .unit_lit = .{ .range = .{ .start = 0, .end = 1 } } };
    var add_expr: common.HirExpr = .{ .binary = .{
        .op = .add,
        .lhs = &operand,
        .rhs = &operand,
        .range = .{ .start = 0, .end = 10 },
    } };
    var ge_expr: common.HirExpr = .{ .binary = .{
        .op = .ge,
        .lhs = &operand,
        .rhs = &operand,
        .range = .{ .start = 0, .end = 10 },
    } };
    var coalesce_expr: common.HirExpr = .{ .binary = .{
        .op = .coalescing,
        .lhs = &operand,
        .rhs = &operand,
        .range = .{ .start = 0, .end = 13 },
    } };
    var neg_expr: common.HirExpr = .{ .unary = .{
        .op = .neg,
        .operand = &operand,
        .range = .{ .start = 0, .end = 15 },
    } };
    var not_expr: common.HirExpr = .{ .unary = .{
        .op = .not,
        .operand = &operand,
        .range = .{ .start = 0, .end = 17 },
    } };

    try std.testing.expectEqual(TextRange{ .start = 2, .end = 3 }, operatorTokenRange(&add_expr, &tokens, 0, 10).?);
    try std.testing.expect(operatorTokenRange(&add_expr, &tokens, 3, 10) == null);
    try std.testing.expectEqual(TextRange{ .start = 4, .end = 6 }, operatorTokenRange(&ge_expr, &tokens, 0, 10).?);
    try std.testing.expect(operatorTokenRange(&ge_expr, &tokens, 6, 10) == null);
    try std.testing.expectEqual(TextRange{ .start = 11, .end = 13 }, operatorTokenRange(&coalesce_expr, &tokens, 10, 13).?);
    try std.testing.expectEqual(TextRange{ .start = 14, .end = 15 }, operatorTokenRange(&neg_expr, &tokens, 0, 17).?);
    try std.testing.expectEqual(TextRange{ .start = 16, .end = 17 }, operatorTokenRange(&not_expr, &tokens, 15, 17).?);
    try std.testing.expect(operatorTokenRange(&add_expr, &tokens, 5, 4) == null);
    try std.testing.expect(operatorTokenRange(&add_expr, &tokens, 100, 200) == null);
}

test "declPrefixRange 与 lambdaPrefixRange 跳过注解并定位起点" {
    const tokens = [_]common.Token{
        .{ .tag = .comment, .span = .{ .start = 0, .end = 1 } },
        .{ .tag = .nl, .span = .{ .start = 1, .end = 2 } },
        .{ .tag = .at, .span = .{ .start = 2, .end = 3 } },
        .{ .tag = .identifier, .span = .{ .start = 3, .end = 8 } },
        .{ .tag = .l_square, .span = .{ .start = 8, .end = 9 } },
        .{ .tag = .identifier, .span = .{ .start = 9, .end = 10 } },
        .{ .tag = .r_square, .span = .{ .start = 10, .end = 11 } },
        .{ .tag = .kw_open, .span = .{ .start = 12, .end = 16 } },
        .{ .tag = .kw_func, .span = .{ .start = 17, .end = 21 } },
        .{ .tag = .identifier, .span = .{ .start = 22, .end = 25 } },
        .{ .tag = .l_curl, .span = .{ .start = 30, .end = 31 } },
    };
    try std.testing.expectEqual(
        TextRange{ .start = 12, .end = 25 },
        declPrefixRange(&tokens, .{ .start = 2, .end = 25 }, .{ .start = 22, .end = 25 }),
    );
    try std.testing.expectEqual(
        TextRange{ .start = 12, .end = 25 },
        declPrefixRange(&tokens, .{ .start = 12, .end = 25 }, .{ .start = 22, .end = 25 }),
    );
    const body: common.BlockExpr = .{ .range = .{ .start = 31, .end = 40 } };
    const lambda: common.LambdaExpr = .{
        .body = &body,
        .range = .{ .start = 30, .end = 40 },
    };
    try std.testing.expectEqual(TextRange{ .start = 30, .end = 31 }, lambdaPrefixRange(&tokens, &lambda));
    const empty: []const common.Token = &.{};
    try std.testing.expectEqual(TextRange{ .start = 30, .end = 30 }, lambdaPrefixRange(empty, &lambda));
}
