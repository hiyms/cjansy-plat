// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! AST 编码上下文：片段文本、位置换算与 CST 遍历助手。
//!
//! CST 节点不携带绝对起点，遍历时由父节点起点累加各子节点 `text_len` 得到。所有
//! 编码函数都以 `(node, start)` 成对接收。

const std = @import("std");
const common = @import("common");
const flatbuffers = @import("flatbuffers");
const generated = @import("gen/StdAstFormat.zig");

/// 由 `schema/StdAstFormat.fbs` 生成的类型集合。
pub const ast = generated.ASTFormat;

/// 编码错误。
pub const Error = std.mem.Allocator.Error || error{
    /// 片段文本中的字节偏移越界。
    InvalidOffset,
    /// 行列换算的字节位置非法。
    InvalidPosition,
    /// CST 结构与预期不符（缺少必需子节点）。
    MalformedNode,
    /// flatbuffers 构建器的内部计算报出的错误。
    DivisionByZero,
    /// 构建器没有写入任何数据。
    Empty,
    /// 写入输出缓冲失败。
    WriteFailed,
};

/// CST 中的空白与注释标签。AST 编码跳过这些节点。
pub inline fn isTrivia(kind: common.SyntaxKind) bool {
    return switch (kind) {
        .whitespace, .newline, .line_comment, .block_comment, .doc_comment, .eof => true,
        else => false,
    };
}

/// 片段字节区间到调用点位置的映射项。
///
/// 片段文本由宏体交回的 token 重新拼接而成，位置需要回到调用点坐标系。`start`/`end` 是
/// 片段缓冲区内的区间，`line`/`column` 是区间起点在调用点坐标系的位置（1 起）。
pub const Mapping = struct {
    start: u32,
    end: u32,
    file_id: u32,
    line: i32,
    column: i32,
};

/// 编码上下文。
pub const Ctx = struct {
    gpa: std.mem.Allocator,
    builder: *flatbuffers.Builder,
    text: []const u8,
    file_id: u32,
    line_index: common.LineIndex = .{},
    /// 片段区间到调用点位置的映射，按 `start` 升序；为空时使用片段自身行号。
    source_map: []const Mapping = &.{},

    /// 初始化上下文。`text` 必须与 CST 覆盖的文本一致。
    pub fn init(gpa: std.mem.Allocator, builder: *flatbuffers.Builder, text: []const u8, file_id: u32) Ctx {
        return .{ .gpa = gpa, .builder = builder, .text = text, .file_id = file_id };
    }

    /// 释放行索引。
    pub fn deinit(self: *Ctx) void {
        self.line_index.deinit(self.gpa);
        self.* = undefined;
    }

    /// 字节偏移换算成仓颉位置（行号、列号均从 1 开始，列按字节计）。
    ///
    /// 有映射时按映射项换算：取起点不晚于 `offset` 的最后一项（`offset` 落在 token 之间的
    /// 空白里或片段末尾时取前一项），用该 token 的调用点位置按换行与字节差推进；映射项的
    /// 起点都晚于 `offset` 时取第一项。没有映射时使用片段自身的行号。
    ///
    /// 以前一项而不是后一项作基准，与参考实现用 `lastToken.End()` 作节点 `end` 一致
    /// （`NodeSerialization.cpp`）：节点终点落在 token 末尾时得到该 token 的末尾位置，
    /// 而不是下一个 token 的起点。
    pub fn pos(self: *Ctx, offset: u32) Error!ast.Position {
        if (self.source_map.len > 0) {
            const item = self.source_map[self.mappingIndex(offset)];
            const target = @min(offset, @as(u32, @intCast(self.text.len)));
            var line = item.line;
            var column = item.column;
            var i = item.start;
            while (i < target) : (i += 1) {
                if (self.text[i] == '\n') {
                    line += 1;
                    column = 1;
                } else {
                    column += 1;
                }
            }
            return .{ .file_id = item.file_id, .line = line, .column = column };
        }
        const p = try self.line_index.positionOf(self.gpa, self.text, offset);
        return .{ .file_id = self.file_id, .line = @intCast(p.line + 1), .column = @intCast(p.column + 1) };
    }

    /// 起点不晚于 `offset` 的最后一项映射的下标；映射起点都晚于 `offset` 时返回 0。
    fn mappingIndex(self: *const Ctx, offset: u32) usize {
        var lo: usize = 0;
        var hi: usize = self.source_map.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            if (self.source_map[mid].start <= offset) {
                lo = mid + 1;
            } else {
                hi = mid;
            }
        }
        return if (lo == 0) 0 else lo - 1;
    }

    /// 无位置常量。仓颉侧以 `line == 0 && column == 0` 判定位置缺失。
    pub inline fn invalidPos(self: *Ctx) ast.Position {
        _ = self;
        return .{};
    }

    /// 节点覆盖的字节区间。
    pub inline fn nodeRange(self: *Ctx, node: *const common.GreenNode, start: u32) common.TextRange {
        _ = self;
        return .{ .start = start, .end = start + node.text_len };
    }

    /// 节点覆盖的源码文本。
    pub fn nodeText(self: *Ctx, node: *const common.GreenNode, start: u32) Error![]const u8 {
        const range = self.nodeRange(node, start);
        if (range.end > self.text.len) return error.InvalidOffset;
        return self.text[range.start..range.end];
    }

    /// 指定字节区间对应的源码文本；区间非法时返回 `error.InvalidOffset`。
    pub fn textSlice(self: *Ctx, start: u32, end: u32) Error![]const u8 {
        if (start > end or end > self.text.len) return error.InvalidOffset;
        return self.text[start..end];
    }

    /// 指定子节点的绝对起点。
    pub fn childStart(self: *Ctx, parent: *const common.GreenNode, parent_start: u32, index: usize) u32 {
        _ = self;
        var cursor = parent_start;
        const kids = parent.children();
        var i: usize = 0;
        while (i < index and i < kids.len) : (i += 1) cursor += kids[i].text_len;
        return cursor;
    }

    /// 第 `n` 个非平凡子节点（跳过空白与注释）；越界返回 `null`。
    pub fn sigAt(self: *Ctx, parent: *const common.GreenNode, parent_start: u32, n: usize) ?Sig {
        var cursor = parent_start;
        var seen: usize = 0;
        for (parent.children(), 0..) |child, index| {
            if (!isTrivia(child.kind)) {
                if (seen == n) return .{ .node = child, .start = cursor, .index = index };
                seen += 1;
            }
            cursor += child.text_len;
        }
        _ = self;
        return null;
    }

    /// 非平凡子节点数量。
    pub fn sigCount(self: *Ctx, parent: *const common.GreenNode) usize {
        _ = self;
        var count: usize = 0;
        for (parent.children()) |child| {
            if (!isTrivia(child.kind)) count += 1;
        }
        return count;
    }

    /// 首个指定标签的非平凡子节点。
    pub fn findSig(self: *Ctx, parent: *const common.GreenNode, parent_start: u32, kind: common.SyntaxKind) ?Sig {
        var cursor = parent_start;
        for (parent.children(), 0..) |child, index| {
            if (child.kind == kind and !isTrivia(child.kind)) {
                return .{ .node = child, .start = cursor, .index = index };
            }
            cursor += child.text_len;
        }
        _ = self;
        return null;
    }

    /// 第 `n` 个指定标签的非平凡子节点。
    pub fn findSigNth(self: *Ctx, parent: *const common.GreenNode, parent_start: u32, kind: common.SyntaxKind, n: usize) ?Sig {
        var cursor = parent_start;
        var seen: usize = 0;
        for (parent.children(), 0..) |child, index| {
            if (child.kind == kind and !isTrivia(child.kind)) {
                if (seen == n) return .{ .node = child, .start = cursor, .index = index };
                seen += 1;
            }
            cursor += child.text_len;
        }
        _ = self;
        return null;
    }

    /// 全部非平凡子节点。
    pub fn sigChildren(self: *Ctx, gpa: std.mem.Allocator, parent: *const common.GreenNode, parent_start: u32) Error![]Sig {
        _ = self;
        var out: std.ArrayListUnmanaged(Sig) = .empty;
        errdefer out.deinit(gpa);
        var cursor = parent_start;
        for (parent.children(), 0..) |child, index| {
            if (!isTrivia(child.kind)) {
                try out.append(gpa, .{ .node = child, .start = cursor, .index = index });
            }
            cursor += child.text_len;
        }
        return out.toOwnedSlice(gpa);
    }

    /// 收集 `parent` 的直接子节点中满足 `filter` 的列表元素，并把分隔逗号与 `&` 记在前一个元素上。
    ///
    /// 参考实现把列表分隔逗号与上界类型的 `&` 都记在前一个元素上（`ParseExpr.cpp` 的
    /// `ret->args.back()->commaPos`、`ParseDecl.cpp` 的 `decl.inheritedTypes.back()->bitAndPos`），
    /// 读端在元素之后拼出它们（`nodes.cj` 的 `Argument.toTokens`、`decls.cj` 的上界列表）。
    /// 分隔符是列表节点的直接子节点，因此只扫一层即可，不会把嵌套结构的逗号算进来。
    ///
    /// `after` 非空时只收集它的**之后**的元素，用于 `class A <: B & C` 这类列表之前还有
    /// 同标签节点的情形。结果追加到 `out`，内存由 `ctx.gpa` 分配。
    pub fn collectListItems(
        self: *Ctx,
        parent: *const common.GreenNode,
        parent_start: u32,
        filter: ItemFilter,
        after: ?common.SyntaxKind,
        out: *std.ArrayListUnmanaged(ListItem),
    ) Error!void {
        var cursor = parent_start;
        var started = after == null;
        for (parent.children()) |child| {
            if (started and (child.kind == .comma or child.kind == .bit_and)) {
                if (out.items.len > 0) {
                    const last = &out.items[out.items.len - 1];
                    if (child.kind == .comma) {
                        if (last.comma == null) last.comma = try self.pos(cursor);
                    } else if (last.bit_and == null) {
                        last.bit_and = try self.pos(cursor);
                    }
                }
            } else if (started and !isTrivia(child.kind) and filter(child.kind)) {
                try out.append(self.gpa, .{ .sig = .{ .node = child, .start = cursor, .index = 0 } });
            }
            if (after) |kind| {
                if (child.kind == kind) started = true;
            }
            cursor += child.text_len;
        }
    }
};

/// 列表元素过滤器：判定一个 CST 标签是否是要收集的列表元素。
pub const ItemFilter = *const fn (common.SyntaxKind) bool;

/// 带分隔符的列表元素。
pub const ListItem = struct {
    /// 元素本身与它的绝对起点。
    sig: Sig,
    /// 紧随该元素之后的逗号位置；最后一个元素没有。
    comma: ?ast.Position = null,
    /// 紧随该元素之后的 `&` 位置；只在上界类型列表里有。
    bit_and: ?ast.Position = null,
};

/// 首个满足 `filter` 的非平凡子节点。
pub fn firstSig(sig: Sig, filter: ItemFilter) ?Sig {
    var cursor = sig.start;
    for (sig.node.children()) |child| {
        if (filter(child.kind)) return .{ .node = child, .start = cursor, .index = 0 };
        cursor += child.text_len;
    }
    return null;
}

/// 一个非平凡子节点及其绝对起点。
pub const Sig = struct {
    node: *const common.GreenNode,
    start: u32,
    index: usize,

    /// 该节点的字节区间终点。
    pub inline fn end(self: Sig) u32 {
        return self.start + self.node.text_len;
    }

    /// 该节点的文本区间。
    pub inline fn range(self: Sig) common.TextRange {
        return .{ .start = self.start, .end = self.start + self.node.text_len };
    }
};

/// 取走列表内容作为切片；空列表返回 `null`（对应字段不写入）。返回值由 `ctx.gpa` 分配。
pub fn takeList(ctx: *Ctx, comptime T: type, list: *std.ArrayListUnmanaged(T)) Error!?[]T {
    if (list.items.len == 0) return null;
    return try list.toOwnedSlice(ctx.gpa);
}

test "非平凡子节点跳过空白与注释" {
    const gpa = std.testing.allocator;
    var builder = try flatbuffers.Builder.init(gpa);
    defer builder.deinit();
    var ctx = Ctx.init(gpa, &builder, "a + b", 1);
    defer ctx.deinit();

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const lhs = try a.create(common.GreenNode);
    lhs.* = .{ .kind = .identifier, .text_len = 1, .payload = .{ .leaf = "a" } };
    const ws1 = try a.create(common.GreenNode);
    ws1.* = .{ .kind = .whitespace, .text_len = 1, .payload = .{ .leaf = " " } };
    const op = try a.create(common.GreenNode);
    op.* = .{ .kind = .add, .text_len = 1, .payload = .{ .leaf = "+" } };
    const ws2 = try a.create(common.GreenNode);
    ws2.* = .{ .kind = .whitespace, .text_len = 1, .payload = .{ .leaf = " " } };
    const rhs = try a.create(common.GreenNode);
    rhs.* = .{ .kind = .identifier, .text_len = 1, .payload = .{ .leaf = "b" } };
    const kids = try a.dupe(*const common.GreenNode, &.{ lhs, ws1, op, ws2, rhs });
    const root = try a.create(common.GreenNode);
    root.* = .{ .kind = .binary_expr, .text_len = 5, .payload = .{ .tree = kids } };

    try std.testing.expectEqual(@as(usize, 3), ctx.sigCount(root));
    const first = ctx.sigAt(root, 0, 0).?;
    try std.testing.expectEqual(common.SyntaxKind.identifier, first.node.kind);
    try std.testing.expectEqual(@as(u32, 0), first.start);
    const second = ctx.sigAt(root, 0, 1).?;
    try std.testing.expectEqual(common.SyntaxKind.add, second.node.kind);
    try std.testing.expectEqual(@as(u32, 2), second.start);
    const third = ctx.sigAt(root, 0, 2).?;
    try std.testing.expectEqual(@as(u32, 4), third.start);
    try std.testing.expectEqualStrings("b", try ctx.nodeText(third.node, third.start));
    try std.testing.expect(ctx.sigAt(root, 0, 3) == null);
    try std.testing.expectEqual(@as(i32, 1), (try ctx.pos(0)).line);
    try std.testing.expectEqual(@as(i32, 5), (try ctx.pos(4)).column);
}

test "位置换算以起点不晚于偏移的最后一项映射为基准" {
    const gpa = std.testing.allocator;
    var builder = try flatbuffers.Builder.init(gpa);
    defer builder.deinit();
    const text = "ab cd";
    var ctx = Ctx.init(gpa, &builder, text, 1);
    defer ctx.deinit();
    const map = [_]Mapping{
        .{ .start = 0, .end = 2, .file_id = 1, .line = 3, .column = 7 },
        .{ .start = 3, .end = 5, .file_id = 1, .line = 3, .column = 10 },
    };
    ctx.source_map = &map;

    // 首 token 起点。
    try std.testing.expectEqual(@as(i32, 7), (try ctx.pos(0)).column);
    // token 末尾（处于 token 之间的空白里）得到该 token 的末尾位置，而不是下一个 token 的起点。
    try std.testing.expectEqual(@as(i32, 9), (try ctx.pos(2)).column);
    // 下一个 token 起点。
    try std.testing.expectEqual(@as(i32, 10), (try ctx.pos(3)).column);
    // 片段末尾得到最后一个 token 的末尾位置（对应参考实现的 `lastToken.End()`）。
    try std.testing.expectEqual(@as(i32, 12), (try ctx.pos(5)).column);
}

test "跨行位置的换算按前一项推进" {
    const gpa = std.testing.allocator;
    var builder = try flatbuffers.Builder.init(gpa);
    defer builder.deinit();
    const text = "ab\ncd";
    var ctx = Ctx.init(gpa, &builder, text, 1);
    defer ctx.deinit();
    const map = [_]Mapping{
        .{ .start = 0, .end = 2, .file_id = 1, .line = 1, .column = 1 },
        .{ .start = 3, .end = 5, .file_id = 1, .line = 2, .column = 1 },
    };
    ctx.source_map = &map;

    try std.testing.expectEqual(@as(i32, 1), (try ctx.pos(2)).line);
    try std.testing.expectEqual(@as(i32, 3), (try ctx.pos(2)).column);
    try std.testing.expectEqual(@as(i32, 2), (try ctx.pos(3)).line);
    const end = try ctx.pos(5);
    try std.testing.expectEqual(@as(i32, 2), end.line);
    try std.testing.expectEqual(@as(i32, 3), end.column);
}

test "列表逗号记在前一个元素上" {
    const gpa = std.testing.allocator;
    var builder = try flatbuffers.Builder.init(gpa);
    defer builder.deinit();
    var ctx = Ctx.init(gpa, &builder, "a, b, c", 1);
    defer ctx.deinit();

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const kinds = [_]common.SyntaxKind{ .identifier, .comma, .whitespace, .identifier, .comma, .whitespace, .identifier };
    const lens = [_]u32{ 1, 1, 1, 1, 1, 1, 1 };
    var kids: std.ArrayListUnmanaged(*const common.GreenNode) = .empty;
    defer kids.deinit(gpa);
    for (kinds, lens) |kind, len| {
        const node = try a.create(common.GreenNode);
        node.* = .{ .kind = kind, .text_len = len, .payload = .{ .leaf = "x" } };
        try kids.append(gpa, node);
    }
    const root = try a.create(common.GreenNode);
    root.* = .{ .kind = .call_expr, .text_len = 7, .payload = .{ .tree = try a.dupe(*const common.GreenNode, kids.items) } };

    var items: std.ArrayListUnmanaged(ListItem) = .empty;
    defer items.deinit(gpa);
    try ctx.collectListItems(root, 0, isIdentKind, null, &items);
    try std.testing.expectEqual(@as(usize, 3), items.items.len);
    // 逗号属于前一个元素：只有前两个元素带逗号。
    try std.testing.expectEqual(@as(i32, 2), items.items[0].comma.?.column);
    try std.testing.expectEqual(@as(i32, 5), items.items[1].comma.?.column);
    try std.testing.expect(items.items[2].comma == null);
    // `after` 只收集它之后的元素。
    var tail: std.ArrayListUnmanaged(ListItem) = .empty;
    defer tail.deinit(gpa);
    try ctx.collectListItems(root, 0, isIdentKind, .comma, &tail);
    try std.testing.expectEqual(@as(usize, 2), tail.items.len);
    try std.testing.expectEqual(@as(u32, 6), tail.items[1].sig.start);
    try std.testing.expect(firstSig(.{ .node = root, .start = 0, .index = 0 }, isIdentKind) != null);
}

/// 测试用过滤器：只选标识符叶子。
fn isIdentKind(kind: common.SyntaxKind) bool {
    return kind == .identifier;
}
