// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 宏输入与产物的片段解析。
//!
//! 输入是自带文本的 token 流（`wire.WireToken`），因此片段源码由 token 值重新拼接：
//! 相邻 token 之间按参考实现 `CheckAddSpace` 的规则补一个空格，字面量按
//! `tokenToString` 的规则加回定界符。拼接后的文本重新词法分析与语法分析，语法树节点的
//! 字节区间相对该文本计算；`source_map` 把每个 token 的输出区间映射回该 token 在调用点
//! 坐标系里的位置，供 `ast.Ctx.pos` 换算行列。
//!
//! `parse` 的失败文本通过 `err_text` 出参回传：Zig 的错误值不携带载荷，而参考实现把
//! 诊断字符串交给仓颉侧抛出，因此失败文本与 `error.ParseFailed` 成对出现。

const std = @import("std");
const common = @import("common");
const frontend = @import("frontend");
const wire = @import("wire.zig");
const ast = @import("ast/encode.zig");
const ast_ctx = @import("ast/ctx.zig");

/// 片段解析入口类别，对应参考实现的 `CJ_AST_Parse*` 系列与 `cangjieLex` 的消费方。
pub const Kind = enum {
    /// 表达式片段，用于表达式位置的宏输入与产物。
    expr,
    /// 声明片段。
    decl,
    /// 属性访问器片段（`get { ... }` / `set(x) { ... }`）。
    prop_member,
    /// 主构造器片段。
    primary_ctor,
    /// 枚举构造器片段（枚举体成员位置）。
    enum_variant,
    /// 类体成员声明片段。
    class_body_decl,
    /// 结构体体成员声明片段。
    struct_body_decl,
    /// 接口体成员声明片段。
    interface_body_decl,
    /// 枚举体成员声明片段。
    enum_body_decl,
    /// 扩展体成员声明片段。
    extend_body_decl,
    /// 函数块局部声明片段。
    local_body_decl,
    /// 模式片段。
    pattern,
    /// 类型片段。
    type,
    /// 整份文件片段（包头、特性指令、导入与顶层声明）。
    top_level,
    /// 自定义注解实参片段。
    annotation_args,
};

/// 片段解析错误。
pub const Error = std.mem.Allocator.Error || error{
    /// 拼接后的文本与调用方提供的 `text` 不一致。
    TextMismatch,
    /// 拼接后的文本超过 `u32` 字节上限。
    TextTooLarge,
    /// 语法分析产生了诊断，文本通过 `err_text` 出参给出。
    ParseFailed,
    /// 事件流没有产生任何非平凡节点。
    EmptyFragment,
    /// 词法分析无法继续（游标非法或字符串插值嵌套过深）。
    LexFailed,
    /// 偏移超出片段文本范围。
    InvalidPosition,
};

/// 拼接结果：片段文本与每个 token 的输出区间。
pub const Layout = struct {
    /// 由 token 值拼接而成的片段文本。
    text: []u8,
    /// 与输入 token 一一对应的输出区间（半开区间）。
    spans: []common.TextRange,

    /// 释放文本与区间。
    pub fn deinit(self: *Layout, gpa: std.mem.Allocator) void {
        gpa.free(self.text);
        gpa.free(self.spans);
        self.* = undefined;
    }
};

/// 片段解析结果。
pub const Result = struct {
    /// 片段语法树的根节点。
    root: *const common.GreenNode,
    /// 根节点在片段文本中的起点。
    root_start: u32,
    /// 根节点对应的 `ASTFormat.Node` 根类别。
    root_kind: ast.RootKind,
    /// 解析器消费的 token 数量，对应参考实现的 `tokenCounter`。
    processed_tokens: usize,
    /// 每个输入 token 的输出区间到调用点位置的映射，与输入 token 一一对应且按起点升序。
    source_map: []const ast_ctx.Mapping,
    /// 片段解析事件流，不含外层合成的 `source_file` 包裹节点。
    events: []const common.Event,

    /// 片段字节区间覆盖的输入 token 下标区间（左闭右开）。
    ///
    /// 区间端点必须来自本片段的语法树；落在 token 之间的空白里时向外取整到相邻 token。
    pub fn tokenRangeOf(self: *const Result, start: u32, end: u32) struct { start: usize, end: usize } {
        var first: usize = self.source_map.len;
        var last: usize = 0;
        var found = false;
        for (self.source_map, 0..) |item, index| {
            if (item.end <= start or item.start >= end) continue;
            if (!found) {
                first = index;
                found = true;
            }
            last = index + 1;
        }
        if (!found) return .{ .start = self.source_map.len, .end = self.source_map.len };
        return .{ .start = first, .end = last };
    }
};

/// 判定相邻 token 之间是否补一个空格，对应参考实现的 `CheckAddSpace`。
///
/// 判定只看标签，不看文本与位置：前置 token 结束后不补空格的类别、后置 token 前不补空格
/// 的类别，以及 7 组必须紧邻的标签组合。
pub fn needsSpace(cur: common.TokenTag, next: common.TokenTag) bool {
    switch (cur) {
        .dot, .quest, .dollar, .l_paren, .l_square, .at, .at_excl, .illegal, .nl => return false,
        else => {},
    }
    switch (next) {
        .dot,
        .colon,
        .comma,
        .semi,
        .quest,
        .l_paren,
        .r_paren,
        .l_square,
        .r_square,
        .nl,
        .end,
        => return false,
        else => {},
    }
    if (cur == .greater and (next == .greater or next == .assign)) return false;
    if (cur == .quest and next == .quest) return false;
    if (cur == .l_paren and next == .r_paren) return false;
    if (cur == .l_square and next == .r_square) return false;
    if (cur == .identifier and next == .not) return false;
    if (cur == .bit_not and next == .kw_init) return false;
    return true;
}

/// 按 `tokenToString` 的规则把 token 值还原成源码文本并追加到 `out`。
pub fn appendTokenText(out: *std.ArrayListUnmanaged(u8), gpa: std.mem.Allocator, tok: wire.WireToken) std.mem.Allocator.Error!void {
    const quote: u8 = if (tok.is_single_quote) '\'' else '"';
    switch (tok.tag) {
        .multiline_raw_string => {
            for (0..tok.delimiter_num) |_| try out.append(gpa, '#');
            const escaped = std.mem.endsWith(u8, tok.value, "\\");
            if (escaped) try out.append(gpa, '\\');
            try out.append(gpa, quote);
            try out.appendSlice(gpa, tok.value);
            if (escaped) try out.append(gpa, '\\');
            try out.append(gpa, quote);
            for (0..tok.delimiter_num) |_| try out.append(gpa, '#');
        },
        .multiline_string => {
            try out.appendSlice(gpa, &.{ quote, quote, quote, '\n' });
            try out.appendSlice(gpa, tok.value);
            try out.appendSlice(gpa, &.{ quote, quote, quote });
        },
        .string_literal => {
            try out.append(gpa, quote);
            try out.appendSlice(gpa, tok.value);
            try out.append(gpa, quote);
        },
        // `J"..."`：读端 `tokens.cj` 的 `tokenToString` 会补上 `J` 前缀与引号，所以 value 只存正文。
        .jstring_literal => {
            try out.append(gpa, 'J');
            try out.append(gpa, quote);
            try out.appendSlice(gpa, tok.value);
            try out.append(gpa, quote);
        },
        .rune_literal => {
            try out.append(gpa, 'r');
            try out.append(gpa, quote);
            try out.appendSlice(gpa, tok.value);
            try out.append(gpa, quote);
        },
        else => try out.appendSlice(gpa, tok.value),
    }
}

/// 把 token 值拼接成片段文本，并记录每个 token 的输出区间。
///
/// 返回的 `text`、`spans` 由 `gpa` 分配，调用方用 `Layout.deinit` 释放。
pub fn layoutText(gpa: std.mem.Allocator, tokens: []const wire.WireToken) Error!Layout {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(gpa);
    const spans = try gpa.alloc(common.TextRange, tokens.len);
    errdefer gpa.free(spans);

    for (tokens, 0..) |tok, index| {
        if (index > 0 and needsSpace(tokens[index - 1].tag, tok.tag)) {
            try out.append(gpa, ' ');
        }
        const start: u32 = @intCast(out.items.len);
        try appendTokenText(&out, gpa, tok);
        if (out.items.len > std.math.maxInt(u32)) return error.TextTooLarge;
        spans[index] = .{ .start = start, .end = @intCast(out.items.len) };
    }
    return .{ .text = try out.toOwnedSlice(gpa), .spans = spans };
}

/// 解析一段由 token 值拼接而成的片段。
///
/// `text` 必须是 `layoutText(tokens)` 的输出，否则返回 `error.TextMismatch`；`arena` 持有
/// 语法树、事件流与位置映射，必须比返回的 `Result` 活得久。`features` 是调用方选定的
/// feature 总表，片段内字符串插值的二次词法分析与内置注解识别共用这份总表。语法诊断非空时
/// 返回 `error.ParseFailed`，诊断文本写入 `err_text`（由 `arena` 持有）。
pub fn parse(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    kind: Kind,
    text: []const u8,
    tokens: []const wire.WireToken,
    features: common.features.FeatureSet,
    file_id: u32,
    err_text: ?*[]const u8,
) Error!Result {
    return parseWithErrors(gpa, arena, kind, text, tokens, features, file_id, err_text, null);
}

/// 与 `parse` 相同，但把语法错误列表同时追加到 `errors_out`（用于调用方诊断而非仅抛异常）。
pub fn parseWithErrors(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    kind: Kind,
    text: []const u8,
    tokens: []const wire.WireToken,
    features: common.features.FeatureSet,
    file_id: u32,
    err_text: ?*[]const u8,
    errors_out: ?*std.ArrayListUnmanaged(common.ParseError),
) Error!Result {
    return parseImpl(gpa, arena, kind, text, tokens, features, file_id, err_text, errors_out, false, false);
}

/// 与 `parse` 相同，但按自定义注解解析非内置 `@名称`（供 `std.ast` 声明片段解析入口使用）。
pub fn parseWithCustomAnnotations(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    kind: Kind,
    text: []const u8,
    tokens: []const wire.WireToken,
    features: common.features.FeatureSet,
    file_id: u32,
    err_text: ?*[]const u8,
) Error!Result {
    return parseImpl(gpa, arena, kind, text, tokens, features, file_id, err_text, null, false, true);
}

/// 解析宏产物片段：声明类片段按 cjc `ParseNodes` 循环解析多个声明，直到 token 流结束。
///
/// 返回值根节点是包裹全部声明节点的 `source_file`，调用方可遍历全部节点收集子宏调用；
/// 表达式/模式等单节点片段与 `parseWithErrors` 等价。
pub fn parseProductWithErrors(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    kind: Kind,
    text: []const u8,
    tokens: []const wire.WireToken,
    features: common.features.FeatureSet,
    file_id: u32,
    err_text: ?*[]const u8,
    errors_out: ?*std.ArrayListUnmanaged(common.ParseError),
) Error!Result {
    return parseImpl(gpa, arena, kind, text, tokens, features, file_id, err_text, errors_out, true, false);
}

fn isMultiNodeKind(kind: Kind) bool {
    return switch (kind) {
        .decl, .prop_member, .primary_ctor, .enum_variant, .class_body_decl, .struct_body_decl, .interface_body_decl, .enum_body_decl, .extend_body_decl, .local_body_decl => true,
        else => false,
    };
}

fn parseImpl(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    kind: Kind,
    text: []const u8,
    tokens: []const wire.WireToken,
    features: common.features.FeatureSet,
    file_id: u32,
    err_text: ?*[]const u8,
    errors_out: ?*std.ArrayListUnmanaged(common.ParseError),
    multi: bool,
    custom_annotations: bool,
) Error!Result {
    var layout = try layoutText(gpa, tokens);
    defer layout.deinit(gpa);
    if (!std.mem.eql(u8, layout.text, text)) return error.TextMismatch;

    var lex_tokens: std.ArrayListUnmanaged(common.Token) = .empty;
    defer lex_tokens.deinit(gpa);
    var lexer = frontend.lexer.Lexer.newWithFeatures(text, features) catch return error.TextTooLarge;
    while (true) {
        const tok = lexer.gen() catch return error.LexFailed;
        try lex_tokens.append(gpa, tok);
        if (tok.tag == .end) break;
    }

    var parser = frontend.parser.Parser.newWithFeatures(gpa, text, lex_tokens.items, features);
    defer parser.deinit();
    parser.parse_custom_annotations = custom_annotations;
    if (multi and isMultiNodeKind(kind)) {
        while (!parser.isAtEof()) {
            const before = parser.cursor;
            _ = try parser.eatSemicolons();
            if (parser.isAtEof()) break;
            const expr_allowed = kind == .local_body_decl or kind == .decl;
            if (expr_allowed and frontend.parser.decl.peekLocalDeclKind(&parser) == null) {
                // 对应 cjc `ParseNodes`：作用域解析节点时先判 `CheckIfSeeingDecl`，非声明起始按表达式解析。
                try frontend.parser.expr.parseExpr(&parser);
            } else {
                try parseOneNode(&parser, kind);
            }
            if (parser.cursor == before) try parser.bumpErrorToken(.expected_item);
        }
    } else {
        try parseOneNode(&parser, kind);
    }
    skipTrailingSeparators(&parser, lex_tokens.items);

    if (parser.errors.items.len != 0) {
        if (err_text) |out| out.* = try describeErrors(arena, text, parser.errors.items);
        if (errors_out) |out| out.appendSlice(arena, parser.errors.items) catch return error.OutOfMemory;
        return error.ParseFailed;
    }

    // 片段解析入口不产生外层节点，补一个 `source_file` 包裹使事件流平衡，随后取首个非平凡子节点。
    var events: std.ArrayListUnmanaged(common.Event) = .empty;
    defer events.deinit(gpa);
    try events.append(gpa, .{ .start_node = .source_file });
    try events.appendSlice(gpa, parser.events.items);
    try events.append(gpa, .finish_node);
    const green = try frontend.treeBuild(gpa, arena, text, events.items);

    var root: ?*const common.GreenNode = null;
    var root_start: u32 = 0;
    var cursor: u32 = 0;
    if (multi and isMultiNodeKind(kind)) {
        root = green.root;
    } else {
        for (green.root.children()) |child| {
            if (!ast_ctx.isTrivia(child.kind)) {
                root = child;
                root_start = cursor;
                break;
            }
            cursor += child.text_len;
        }
    }
    const root_node = root orelse return error.EmptyFragment;

    const source_map = try arena.alloc(ast_ctx.Mapping, tokens.len);
    var fragment_index: common.LineIndex = .{};
    defer fragment_index.deinit(arena);
    for (tokens, 0..) |tok, index| {
        const start = layout.spans[index].start;
        // 宏体交回的 token 可能没有位置（四边形归零）：用片段自身坐标补上，
        // 否则仓颉侧 `isValidPosition` 会把对应 token 当成不存在。
        const has_position = tok.line != 0 or tok.column != 0;
        const local = try fragment_index.positionOf(arena, layout.text, start);
        source_map[index] = .{
            .start = start,
            .end = layout.spans[index].end,
            .file_id = if (tok.file_id != 0) tok.file_id else file_id,
            .line = if (has_position) tok.line else @intCast(local.line + 1),
            .column = if (has_position) tok.column else @intCast(local.column + 1),
        };
    }

    return .{
        .root = root_node,
        .root_start = root_start,
        .root_kind = if (multi and isMultiNodeKind(kind)) .file else rootKindOf(kind),
        .processed_tokens = parser.cursor,
        .source_map = source_map,
        .events = try arena.dupe(common.Event, parser.events.items),
    };
}

/// 按片段类别解析单个节点（对应编译器 `CJ_AST_Parse*` 与 `ParseDecl(scopeKind)`）。
fn parseOneNode(parser: *frontend.parser.Parser, kind: Kind) Error!void {
    switch (kind) {
        .expr => try frontend.parser.expr.parseExpr(parser),
        // 参考实现的 `CJ_AST_ParseDecl` 使用 `ScopeKind::UNKNOWN_SCOPE`：不限定声明类别与作用域。
        .decl => try frontend.parser.decl.parseDecl(parser, .unknown),
        // 前端把属性访问器的解析实现为私有函数，没有等价的片段入口；类体声明是最接近的作用域。
        .prop_member => try frontend.parser.decl.parseDecl(parser, .class_body),
        .primary_ctor => try frontend.parser.decl.parseDecl(parser, .class_body),
        .enum_variant => try frontend.parser.decl.parseEnumVariant(parser),
        .class_body_decl => try frontend.parser.decl.parseDecl(parser, .class_body),
        .struct_body_decl => try frontend.parser.decl.parseDecl(parser, .struct_body),
        .interface_body_decl => try frontend.parser.decl.parseDecl(parser, .interface_body),
        .enum_body_decl => try frontend.parser.decl.parseDecl(parser, .enum_body),
        .extend_body_decl => try frontend.parser.decl.parseDecl(parser, .extend_body),
        .local_body_decl => try frontend.parser.decl.parseDecl(parser, .local_block),
        .pattern => try frontend.parser.pattern.parsePattern(parser, true),
        .type => try frontend.parser.type_parser.parseType(parser),
        .top_level => try parser.parse(),
        .annotation_args => try frontend.parser.decl.parseAnnotation(parser),
    }
}

/// 片段类别对应的 `ASTFormat.Node` 根类别。
///
/// `top_level` 以整份文件为根，其余片段按 CST 根节点标签归类；`prop_member` 的产物是
/// 属性访问器声明，按声明编码。
pub fn rootKindOf(kind: Kind) ast.RootKind {
    return switch (kind) {
        .expr => .expr,
        .decl, .prop_member, .primary_ctor, .enum_variant, .class_body_decl, .struct_body_decl, .interface_body_decl, .enum_body_decl, .extend_body_decl, .local_body_decl => .decl,
        .pattern => .pattern,
        .type => .type,
        .top_level => .file,
        .annotation_args => .annotation,
    };
}

/// 按参考实现剥离片段尾部的换行与分号，使 `processed_tokens` 与 `tokenCounter` 一致。
fn skipTrailingSeparators(parser: *frontend.parser.Parser, tokens: []const common.Token) void {
    while (parser.cursor < tokens.len) {
        switch (tokens[parser.cursor].tag) {
            .nl, .semi, .comment => parser.cursor += 1,
            else => break,
        }
    }
    parser.setCursor(parser.cursor);
}

/// 把语法诊断渲染成文本，参照实现把该文本交给仓颉侧抛出。
fn describeErrors(gpa: std.mem.Allocator, text: []const u8, errors: []const common.ParseError) Error![]const u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(gpa);
    var line_index: common.LineIndex = .{};
    defer line_index.deinit(gpa);

    for (errors) |err| {
        const pos = line_index.positionOf(gpa, text, @min(err.range.start, @as(u32, @intCast(text.len)))) catch null;
        if (pos) |p| {
            try out.print(gpa, "{s} at {d}:{d}\n", .{ @tagName(err.code), p.line + 1, p.column + 1 });
        } else {
            try out.print(gpa, "{s} at {d}\n", .{ @tagName(err.code), err.range.start });
        }
    }
    return out.toOwnedSlice(gpa);
}

test "token 拼接按 CheckAddSpace 补空格并记录输出区间" {
    const gpa = std.testing.allocator;
    const tokens = [_]wire.WireToken{
        .{ .tag = .identifier, .value = "a" },
        .{ .tag = .add, .value = "+" },
        .{ .tag = .integer_literal, .value = "1" },
        .{ .tag = .semi, .value = ";" },
    };
    var layout = try layoutText(gpa, &tokens);
    defer layout.deinit(gpa);
    try std.testing.expectEqualStrings("a + 1;", layout.text);
    try std.testing.expectEqual(common.TextRange{ .start = 0, .end = 1 }, layout.spans[0]);
    try std.testing.expectEqual(common.TextRange{ .start = 2, .end = 3 }, layout.spans[1]);
    try std.testing.expectEqual(common.TextRange{ .start = 4, .end = 5 }, layout.spans[2]);
    try std.testing.expectEqual(common.TextRange{ .start = 5, .end = 6 }, layout.spans[3]);
}

test "字面量按 tokenToString 加回定界符" {
    const gpa = std.testing.allocator;
    const tokens = [_]wire.WireToken{
        .{ .tag = .string_literal, .value = "abc", .is_single_quote = false },
        .{ .tag = .rune_literal, .value = "x", .is_single_quote = true },
        .{ .tag = .rune_byte_literal, .value = "b'y'" },
        .{ .tag = .string_literal, .value = "s", .is_single_quote = true },
        .{ .tag = .multiline_raw_string, .value = "raw", .delimiter_num = 2 },
        .{ .tag = .multiline_string, .value = "ml" },
        .{ .tag = .jstring_literal, .value = "j", .is_single_quote = false },
    };
    var layout = try layoutText(gpa, &tokens);
    defer layout.deinit(gpa);
    try std.testing.expectEqualStrings(
        "\"abc\" r'x' b'y' 's' ##\"raw\"## \"\"\"\nml\"\"\" J\"j\"",
        layout.text,
    );
    try std.testing.expectEqual(common.TextRange{ .start = 40, .end = 44 }, layout.spans[6]);
}

test "J 字符串片段重新渲染后仍能被词法器识别为单个 J 字符串" {
    const gpa = std.testing.allocator;
    const tokens = [_]wire.WireToken{
        .{ .tag = .identifier, .value = "x" },
        .{ .tag = .assign, .value = "=" },
        .{ .tag = .jstring_literal, .value = "a${b}c" },
    };
    var layout = try layoutText(gpa, &tokens);
    defer layout.deinit(gpa);
    try std.testing.expectEqualStrings("x = J\"a${b}c\"", layout.text);

    // 空白判定把 J 字符串当作字符串字面量：前后需要空格
    try std.testing.expect(needsSpace(.identifier, .jstring_literal));
    try std.testing.expect(needsSpace(.jstring_literal, .identifier));

    var lex_tokens: std.ArrayListUnmanaged(common.Token) = .empty;
    defer lex_tokens.deinit(gpa);
    var lexer = frontend.lexer.Lexer.new(layout.text) catch return error.TextTooLarge;
    while (true) {
        const tok = lexer.gen() catch return error.LexFailed;
        try lex_tokens.append(gpa, tok);
        if (tok.tag == .end) break;
    }
    try std.testing.expectEqual(common.TokenTag.jstring_literal, lex_tokens.items[2].tag);
    try std.testing.expectEqualStrings("a${b}c", common.token.value(layout.text, lex_tokens.items[2]).text);
}

test "CheckAddSpace 判定规则" {
    const t = std.testing;
    try t.expect(needsSpace(.identifier, .identifier));
    try t.expect(needsSpace(.kw_func, .identifier));
    try t.expect(needsSpace(.integer_literal, .identifier));
    try t.expect(!needsSpace(.greater, .greater));
    try t.expect(!needsSpace(.greater, .assign));
    try t.expect(!needsSpace(.quest, .quest));
    try t.expect(!needsSpace(.l_paren, .r_paren));
    try t.expect(!needsSpace(.l_square, .r_square));
    try t.expect(!needsSpace(.identifier, .not));
    try t.expect(!needsSpace(.bit_not, .kw_init));
    try t.expect(!needsSpace(.identifier, .semi));
    try t.expect(!needsSpace(.identifier, .comma));
    try t.expect(!needsSpace(.identifier, .r_paren));
    try t.expect(!needsSpace(.identifier, .colon));
    try t.expect(!needsSpace(.dot, .identifier));
    try t.expect(!needsSpace(.identifier, .dot));
    try t.expect(!needsSpace(.identifier, .l_paren));
    try t.expect(!needsSpace(.identifier, .l_square));
    try t.expect(!needsSpace(.identifier, .quest));
    try t.expect(!needsSpace(.at, .identifier));
    try t.expect(!needsSpace(.nl, .identifier));
    try t.expect(!needsSpace(.identifier, .nl));
    try t.expect(!needsSpace(.illegal, .identifier));
    try t.expect(needsSpace(.identifier, .assign));
    try t.expect(needsSpace(.kw_let, .wildcard));
}

test "表达式片段解析产出根节点与位置映射" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const tokens = [_]wire.WireToken{
        .{ .tag = .identifier, .value = "a", .file_id = 3, .line = 4, .column = 7 },
        .{ .tag = .add, .value = "+", .file_id = 3, .line = 4, .column = 9 },
        .{ .tag = .integer_literal, .value = "1", .file_id = 3, .line = 4, .column = 11 },
    };
    var layout = try layoutText(gpa, &tokens);
    defer layout.deinit(gpa);

    var err_text: []const u8 = "";
    const result = try parse(gpa, arena, .expr, layout.text, &tokens, common.features.default_set, 3, &err_text);
    try std.testing.expectEqual(ast.RootKind.expr, result.root_kind);
    try std.testing.expectEqual(common.SyntaxKind.binary_expr, result.root.kind);
    try std.testing.expectEqual(@as(u32, 0), result.root_start);
    try std.testing.expectEqual(@as(usize, 3), result.processed_tokens);
    try std.testing.expectEqual(@as(usize, 3), result.source_map.len);
    try std.testing.expectEqual(@as(u32, 3), result.source_map[0].file_id);
    try std.testing.expectEqual(@as(i32, 4), result.source_map[1].line);
    try std.testing.expectEqual(@as(i32, 9), result.source_map[1].column);
    try std.testing.expect(result.events.len > 0);

    const covered = result.tokenRangeOf(0, @intCast(layout.text.len));
    try std.testing.expectEqual(@as(usize, 0), covered.start);
    try std.testing.expectEqual(@as(usize, 3), covered.end);
}

test "无位置的 token 用片段自身坐标补齐全位置" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 宏体用 `Token(kind)` 构造的 token 位置为 (0,0)，仓颉侧 `isValidPosition` 会把它们当成不存在。
    const tokens = [_]wire.WireToken{
        .{ .tag = .identifier, .value = "a", .file_id = 5 },
        .{ .tag = .add, .value = "+", .file_id = 5 },
        .{ .tag = .integer_literal, .value = "1", .file_id = 5 },
    };
    var layout = try layoutText(gpa, &tokens);
    defer layout.deinit(gpa);

    var err_text: []const u8 = "";
    const result = try parse(gpa, arena, .expr, layout.text, &tokens, common.features.default_set, 5, &err_text);
    try std.testing.expectEqual(@as(i32, 1), result.source_map[0].line);
    try std.testing.expectEqual(@as(i32, 1), result.source_map[0].column);
    try std.testing.expectEqual(@as(i32, 5), result.source_map[2].column);
    try std.testing.expectEqual(@as(u32, 5), result.source_map[0].file_id);
}

test "语法错误返回 ParseFailed 并携带文本" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const tokens = [_]wire.WireToken{
        .{ .tag = .add, .value = "+" },
        .{ .tag = .integer_literal, .value = "1" },
    };
    var layout = try layoutText(gpa, &tokens);
    defer layout.deinit(gpa);

    var err_text: []const u8 = "";
    try std.testing.expectError(
        error.ParseFailed,
        parse(gpa, arena, .expr, layout.text, &tokens, common.features.default_set, 0, &err_text),
    );
    try std.testing.expect(err_text.len > 0);
}

test "文本与 token 拼接不一致时被拒绝" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const tokens = [_]wire.WireToken{.{ .tag = .identifier, .value = "a" }};
    try std.testing.expectError(
        error.TextMismatch,
        parse(gpa, arena_state.allocator(), .expr, "b", &tokens, common.features.default_set, 0, null),
    );
}

/// 取得 `hw/effect:1.0` 的 feature 总表。
fn effectFeatureSet() !common.features.FeatureSet {
    return switch (common.features.resolveList("hw/effect:1.0")) {
        .ok => |set| set,
        .invalid_ref, .failure => error.UnexpectedFeatureOutcome,
    };
}

test "effect lexer 表下 perform 调用解析为 perform_expr" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const tokens = [_]wire.WireToken{
        .{ .tag = .kw_perform, .value = "perform" },
        .{ .tag = .identifier, .value = "Cmd" },
        .{ .tag = .l_paren, .value = "(" },
        .{ .tag = .r_paren, .value = ")" },
    };
    var layout = try layoutText(gpa, &tokens);
    defer layout.deinit(gpa);

    var err_text: []const u8 = "";
    const result = try parse(
        gpa,
        arena,
        .expr,
        layout.text,
        &tokens,
        try effectFeatureSet(),
        0,
        &err_text,
    );
    try std.testing.expectEqual(common.SyntaxKind.perform_expr, result.root.kind);
}

test "默认 lexer 表下 perform 调用不解析为 perform_expr" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 默认表下 `perform` 是标识符，表达式只到该路径为止，不产生 `perform_expr`。
    const tokens = [_]wire.WireToken{
        .{ .tag = .identifier, .value = "perform" },
        .{ .tag = .identifier, .value = "Cmd" },
        .{ .tag = .l_paren, .value = "(" },
        .{ .tag = .r_paren, .value = ")" },
    };
    var layout = try layoutText(gpa, &tokens);
    defer layout.deinit(gpa);

    var err_text: []const u8 = "";
    const result = try parse(
        gpa,
        arena,
        .expr,
        layout.text,
        &tokens,
        common.features.default_set,
        0,
        &err_text,
    );
    try std.testing.expectEqual(common.SyntaxKind.path_expr, result.root.kind);
}

test "effect lexer 表下字符串插值中的 perform 调用解析成功" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const tokens = [_]wire.WireToken{
        .{ .tag = .string_literal, .value = "${perform Cmd()}" },
    };
    var layout = try layoutText(gpa, &tokens);
    defer layout.deinit(gpa);

    var err_text: []const u8 = "";
    const result = try parse(
        gpa,
        arena,
        .expr,
        layout.text,
        &tokens,
        try effectFeatureSet(),
        0,
        &err_text,
    );
    try std.testing.expectEqual(common.SyntaxKind.str_interpolation_expr, result.root.kind);
}

test "默认 lexer 表下字符串插值中的 perform 调用解析失败" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const tokens = [_]wire.WireToken{
        .{ .tag = .string_literal, .value = "${perform Cmd()}" },
    };
    var layout = try layoutText(gpa, &tokens);
    defer layout.deinit(gpa);

    var err_text: []const u8 = "";
    try std.testing.expectError(
        error.ParseFailed,
        parse(gpa, arena, .expr, layout.text, &tokens, common.features.default_set, 0, &err_text),
    );
    try std.testing.expect(err_text.len > 0);
}

test "产物多节点解析与作用域声明入口" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // 两个局部声明按 `ParseNodes` 逐个解析，根节点为包裹全部节点的 `source_file`。
    const tokens = [_]wire.WireToken{
        .{ .tag = .kw_var, .value = "var" },
        .{ .tag = .identifier, .value = "a" },
        .{ .tag = .assign, .value = "=" },
        .{ .tag = .integer_literal, .value = "1" },
        .{ .tag = .nl, .value = "\n" },
        .{ .tag = .kw_var, .value = "var" },
        .{ .tag = .identifier, .value = "b" },
        .{ .tag = .assign, .value = "=" },
        .{ .tag = .integer_literal, .value = "2" },
    };
    const layout = try layoutText(arena, &tokens);
    var err_text: []const u8 = "";
    var errors: std.ArrayListUnmanaged(common.ParseError) = .empty;
    const parsed = try parseProductWithErrors(
        arena,
        arena,
        .local_body_decl,
        layout.text,
        &tokens,
        common.features.default_set,
        1,
        &err_text,
        &errors,
    );
    try std.testing.expectEqual(@as(usize, 0), errors.items.len);
    try std.testing.expectEqual(common.SyntaxKind.source_file, parsed.root.kind);
    try std.testing.expectEqual(@as(usize, 2), parsed.root.children().len);

    // 类体作用域声明入口识别主构造器 `A(i: Int64) {}`。
    const ctor_tokens = [_]wire.WireToken{
        .{ .tag = .identifier, .value = "A" },
        .{ .tag = .l_paren, .value = "(" },
        .{ .tag = .identifier, .value = "i" },
        .{ .tag = .colon, .value = ":" },
        .{ .tag = .identifier, .value = "Int64" },
        .{ .tag = .r_paren, .value = ")" },
        .{ .tag = .l_curl, .value = "{" },
        .{ .tag = .r_curl, .value = "}" },
    };
    const ctor_layout = try layoutText(arena, &ctor_tokens);
    errors.clearRetainingCapacity();
    const ctor_parsed = try parseProductWithErrors(
        arena,
        arena,
        .class_body_decl,
        ctor_layout.text,
        &ctor_tokens,
        common.features.default_set,
        1,
        &err_text,
        &errors,
    );
    try std.testing.expectEqual(@as(usize, 0), errors.items.len);
    try std.testing.expectEqual(common.SyntaxKind.source_file, ctor_parsed.root.kind);
    try std.testing.expectEqual(@as(usize, 1), ctor_parsed.root.children().len);
    try std.testing.expectEqual(common.SyntaxKind.primary_ctor_decl, ctor_parsed.root.children()[0].kind);
}
