// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 仓颉源码的语法解析器。
//!
//! 非流式设计：`parse` 一次性完成整份输入的解析，完整事件流写入 `events` 成员，交由下游
//! `GreenBuilder` 构造只读绿树；调用者是直接从 `events.items` 读取事件，无需逐个拉取。
//! 表达式部分使用 Pratt 解析，其余部分使用递归下降，并严格遵循三项核心不变式：
//! 1. 只读前瞻：所有 `peek*` 方法只读取游标，不向事件流发射任何词法单元。
//! 2. 完全的前导 Trivia 发射：所有空白（`whitespace`）、换行（`newline`）与注释均作为后续语法节点或
//!    词法单元的前导 Trivia 发射在其内部开头，文件末尾残余 Trivia 归属 `source_file`；`///` 与 `/**...*/`
//!    文档注释归属其修饰的声明对象，语句块内的文档注释按普通块注释处理，其余无注释对象的位置记录
//!    `dangling_doc_comment`。
//! 3. 点分路径平铺：同链的 `a.b.c`、`a?.b.c`、`g().b.c` 始终平铺在单个 `path_expr` 或 `path_type` 内，
//!    每段均由 `path_segment` 表示。

const std = @import("std");
const common = @import("common");
const lint_hook = @import("lint_hook.zig");
const TokenTag = common.TokenTag;
const SyntaxKind = common.SyntaxKind;

pub const lexer = @import("./lexer.zig");
pub const decl = @import("./parser/decl.zig");
pub const expr = @import("./parser/expr.zig");
pub const type_parser = @import("./parser/type.zig");
pub const pattern = @import("./parser/pattern.zig");

/// 递归下降与 Pratt 嵌套深度上限，防止极端输入耗尽调用空间。
pub const max_recursion_depth: u32 = 256;

/// 语法错误码，定义于 `common.parse_error`。
pub const ParseErrorCode = common.ParseErrorCode;

/// 语法错误，定义于 `common.parse_error`。
pub const ParseError = common.ParseError;

/// 将单个 `ParseError` 转换为平台统一的 `common.Diagnostic`。
pub const parseErrorToDiagnostic = common.parse_error.parseErrorToDiagnostic;

/// 词法叶子事件，定义于 `common.event`。
pub const TokenEvent = common.TokenEvent;

/// 解析事件，定义于 `common.event`。
///
/// Parser 解析完整份输入后从 `events.items` 暴露完整事件流，把 Green CST 构建交给 GreenBuilder，
/// 以保证绿树的只读性。
pub const Event = common.Event;

/// 解析上下文限制标志，控制区间步长、半开切片与 `if`/`while` 的 `let` 解构条件。
pub const Restrictions = packed struct {
    /// 是否允许 `range_expr` 解析 `: step` 步长部分。
    allow_range_colon: bool = true,
    /// 是否允许 `range_expr` 省略右端点（用于下标切片 `arr[1..]`）。
    allow_open_range_end: bool = false,
    /// 是否允许 `let pattern <- expr` 条件解构（仅在 `if` / `while` 条件及其单元素括号内启用）。
    allow_let_condition: bool = false,
};

/// 前瞻回溯检查点，完整保存游标、前瞻缓存、事件缓冲长度、已发射字节位置、递归深度、错误列表长度与上下文限制。
pub const Checkpoint = struct {
    cursor: usize,
    sig_no_nl_idx: usize,
    sig_no_nl_tag: TokenTag,
    sig_idx: usize,
    sig_tag: TokenTag,
    event_len: usize,
    emitted_pos: u32,
    depth: u32,
    error_len: usize,
    restrictions: Restrictions,
};

/// 组合运算符识别结果。
pub const CombinedOp = struct {
    kind: SyntaxKind,
    /// 构成该组合运算符的原始词法单元数量（2 或 3）。
    token_count: u8,
};

/// 逗号分隔列表的恢复上下文类型，用于决定外层硬同步边界（避免未闭合列表吞噬外层代码）。
pub const ListContext = enum {
    paren_expr_list,
    square_expr_list,
    func_param_list,
    primary_ctor_param_list,
    type_param_list,
    type_arg_list,
    paren_type_list,
    pattern_list,
    brace_list,
};

/// 语法解析器。
///
/// 表达式部分使用 Pratt 解析，其余部分使用递归下降。对于传入的任意切片，保证不崩溃且事件流平衡。
pub const Parser = struct {
    allocator: std.mem.Allocator,
    /// 当前解析切片对应的源码文本（由调用者持有，借用期间保持有效）。
    source: []const u8,
    /// 词法单元切片（由调用者持有，借用期间保持有效）。
    tokens: []const common.Token,
    /// 当前源码长度上限（钳制在 `u32` 范围内）。
    source_len: u32,
    /// 全局文件起始位置；顶层文件为 `0`，字符串插值子解析器为插值内容起始字节位置。
    base_offset: u32 = 0,
    /// 当前尚未处理的词法单元下标。
    cursor: usize = 0,
    /// 自当前游标起跳过注释后的首个词法单元下标（越界时为 `tokens.len`）。
    sig_no_nl_idx: usize = 0,
    /// `sig_no_nl_idx` 对应的词法标签（越界时为 `.end`）。
    sig_no_nl_tag: TokenTag = .end,
    /// 自当前游标起跳过注释与换行后的首个词法单元下标（越界时为 `tokens.len`）。
    sig_idx: usize = 0,
    /// `sig_tag` 为 `sig_idx` 对应的词法标签（越界时为 `.end`）。
    sig_tag: TokenTag = .end,
    /// 相对于 `source` 已发射到事件流的字节位置，用于合成 `SyntaxKind.whitespace`。
    emitted_pos: u32 = 0,
    /// 解析后的事件流，由 `allocator` 分配并在 `deinit` 时释放。
    ///
    /// `parse` 成功后 `events.items` 即为整份输入的完整事件流；解析期间作为可增长缓冲区使用。
    events: std.ArrayList(Event) = .empty,
    /// 解析过程中产生的全部 `ParseError`，由 `allocator` 分配并在 `deinit` 时释放。
    errors: std.ArrayList(ParseError) = .empty,
    /// 当前递归嵌套深度。
    depth: u32 = 0,
    /// 是否正在解析无括号宏调用的声明输入（用于对齐 cjc `ParseVarDecl` 的缺类型/初始化诊断）。
    in_macro_call_input: bool = false,
    /// 是否按自定义注解解析非内置 `@名称`（对应 cjc 宏展开产物重解析时的 `enableCustomAnno`）。
    parse_custom_annotations: bool = false,
    /// 当前语法上下文限制标志。
    restrictions: Restrictions = .{},
    /// 是否处于语句块内部；此时文档注释按普通块注释处理，不产生 `dangling_doc_comment` 诊断。
    in_stmt_block: bool = false,
    /// 词法分析采用的 lexer 部分表，由 `features` 派生；字符串插值的二次词法分析沿用该表。
    lexer_features: common.features.PartTable = common.features.default_lexer_table,
    /// 生效的 feature 总表，内置注解识别与字符串插值共用同一份总表。
    features: common.features.FeatureSet = common.features.default_set,
    /// 可选前端 lint 钩子；为 `null` 时语法钩子直接跳过，不产生额外分配。
    ///
    /// 钩子的 `ctx` 与回调函数指针仅借用，调用方须保证在 `Parser` 全部使用期间持续有效。
    lint_hook: ?lint_hook.LintHook = null,
    /// 当前源码对应的文件标识，写入语法钩子产生的诊断。
    ///
    /// 构造时传入的 `file` 原样保存，即使未启用 lint 钩子也不改写；未启用钩子时不会发射诊断。
    file: common.FileId = common.FileId.invalid,
    /// 当前正在解析的 interface 关键字节区间，供接口成员冗余修饰符诊断关联外层 interface。
    interface_decl_range: ?common.TextRange = null,
    /// 当前正在解析的成员所属类是否带 `abstract` 修饰符，供成员冗余修饰符检查使用。
    owner_abstract: bool = false,

    /// 用默认 feature 总表创建语法解析器，此时尚未解析。
    ///
    /// `source` 与 `tokens` 均借用自调用者，本结构体不复制也不负责释放它们的内存；
    /// 使用结束后调用者须调用 `deinit` 释放内部事件与错误缓冲区。
    pub fn new(
        allocator: std.mem.Allocator,
        source: []const u8,
        tokens: []const common.Token,
    ) Parser {
        return initWithFeatures(
            allocator,
            source,
            tokens,
            common.features.default_set,
            null,
            common.FileId.invalid,
        );
    }

    /// 用 feature 总表 `set` 创建语法解析器，不启用 lint 钩子。
    ///
    /// 总表是唯一来源：lexer 部分表在构造时从它派生。`source` 与 `tokens` 借用约定与 `new` 相同。
    pub fn newWithFeatures(
        allocator: std.mem.Allocator,
        source: []const u8,
        tokens: []const common.Token,
        set: common.features.FeatureSet,
    ) Parser {
        return initWithFeatures(allocator, source, tokens, set, null, common.FileId.invalid);
    }

    /// 用 feature 总表 `set` 与前端 lint 钩子 `hook` 创建语法解析器。
    ///
    /// `hook` 为 `null` 时全部语法钩子跳过；`file` 写入每条语法阶段诊断，
    /// 且即使 `hook` 为 `null` 也原样保留在 `Parser.file` 字段中；
    /// `source` 与 `tokens` 借用约定与 `new` 相同。
    ///
    /// 指针内存约定：`hook.ctx` 与回调函数指针仅作借用，调用方须保证其生命周期覆盖
    /// 本 `Parser` 的全部使用期间（包括全部 `parse` 调用）；钩子内保存裸指针指向的状态时，
    /// 调用方须保证该状态在整个期间保持有效且不被提前释放或移动。
    pub fn newWithFeaturesAndLint(
        allocator: std.mem.Allocator,
        source: []const u8,
        tokens: []const common.Token,
        set: common.features.FeatureSet,
        hook: ?lint_hook.LintHook,
        file: common.FileId,
    ) Parser {
        return initWithFeatures(allocator, source, tokens, set, hook, file);
    }

    /// 唯一构造点：保存总表、lint 钩子与文件标识并派生 lexer 部分表，然后同步前瞻状态。
    fn initWithFeatures(
        allocator: std.mem.Allocator,
        source: []const u8,
        tokens: []const common.Token,
        set: common.features.FeatureSet,
        hook: ?lint_hook.LintHook,
        file: common.FileId,
    ) Parser {
        const clamped_len: u32 = @intCast(@min(source.len, std.math.maxInt(u32)));
        var p: Parser = .{
            .allocator = allocator,
            .source = source,
            .tokens = tokens,
            .source_len = clamped_len,
            .features = set,
            .lexer_features = set.part(.lexer),
            .lint_hook = hook,
            .file = file,
        };
        p.syncLookahead();
        return p;
    }

    /// 释放解析器内部的事件缓冲区与 `errors` 错误列表内存。
    ///
    /// 不释放构造时借用的 `source` 与 `tokens`。
    pub fn deinit(self: *Parser) void {
        self.events.deinit(self.allocator);
        self.errors.deinit(self.allocator);
        self.* = undefined;
    }

    /// 单趟从 `self.cursor` 同步更新跳过注释与换行的前瞻下标与标签缓存。
    pub inline fn syncLookahead(self: *Parser) void {
        const toks = self.tokens;
        var idx = self.cursor;
        while (idx < toks.len and toks[idx].tag == .comment) : (idx += 1) {}
        self.sig_no_nl_idx = idx;
        if (idx >= toks.len) {
            self.sig_no_nl_tag = .end;
            self.sig_idx = toks.len;
            self.sig_tag = .end;
            return;
        }
        const no_nl_tag = toks[idx].tag;
        self.sig_no_nl_tag = no_nl_tag;
        if (no_nl_tag != .nl) {
            self.sig_idx = idx;
            self.sig_tag = no_nl_tag;
            return;
        }
        idx += 1;
        while (idx < toks.len) : (idx += 1) {
            const tag = toks[idx].tag;
            if (tag != .comment and tag != .nl) {
                self.sig_idx = idx;
                self.sig_tag = tag;
                return;
            }
        }
        self.sig_idx = toks.len;
        self.sig_tag = .end;
    }

    /// 更新当前游标并立即同步前瞻缓存。
    pub inline fn setCursor(self: *Parser, new_cursor: usize) void {
        self.cursor = new_cursor;
        self.syncLookahead();
    }

    /// 复位解析状态与事件/诊断缓冲，保留已分配容量供重复解析复用。
    fn resetParseState(self: *Parser) void {
        self.events.clearRetainingCapacity();
        self.errors.clearRetainingCapacity();
        self.setCursor(0);
        self.emitted_pos = 0;
        self.depth = 0;
        self.restrictions = .{};
    }

    /// 一次性解析整份输入，把完整事件流写入 `events`、语法诊断写入 `errors`。
    ///
    /// 每次调用先复位状态并清理上一轮事件，因此可重复调用；已分配的事件缓冲容量会保留。
    /// 按词法单元数量预先分配事件缓冲；若期间发生内存不足，会清空半成品数据并复位
    /// 解析状态，使同一个解析器可以重新调用 `parse`。
    pub fn parse(self: *Parser) std.mem.Allocator.Error!void {
        self.resetParseState();
        errdefer self.resetParseState();
        if (self.events.capacity == 0) {
            // 事件数量约为词法单元数量的 2.5 到 3.4 倍（叶子事件与节点开闭事件叠加）。
            // 按 3.5 倍预留可让常规文件一次分配完成，避开解析末段的扩容拷贝。
            const est_cap: usize = if (self.tokens.len == 0)
                8
            else
                (self.tokens.len *| 3) +| (self.tokens.len >> 1) +| 64;
            try self.events.ensureTotalCapacityPrecise(self.allocator, est_cap);
        }
        try decl.parseSourceFile(self);
    }

    /// 将当前切片内的局部字节位置通过饱和加法映射为全局文件字节位置，防止 `u32` 溢出。
    pub inline fn globalPos(self: *const Parser, local: u32) u32 {
        return self.base_offset +| local;
    }

    /// 将词法 `Span` 防御性钳制到当前 `source` 合法范围，并转换为 `TextRange`。
    pub inline fn safeRange(self: *const Parser, span: common.Span) common.TextRange {
        const start = @min(span.start, self.source_len);
        const end = @max(start, @min(span.end, self.source_len));
        return .{ .start = start, .end = end };
    }

    /// 安全获取指定词法单元对应的源码切片，越界或倒置区间返回空切片。
    ///
    /// 返回的切片借用自 `self.source`，调用者不可释放，且其生命周期不超过 `self.source`。
    pub inline fn tokenText(self: *const Parser, tok: common.Token) []const u8 {
        const r = self.safeRange(tok.span);
        return self.source[r.start..r.end];
    }

    /// 返回自 `start_idx` 起跳过注释（以及可选跳过换行）后的首个词法单元下标；到达末尾返回 `tokens.len`。
    pub inline fn nextSignificantIndex(self: *const Parser, start_idx: usize, skip_nl: bool) usize {
        var idx = start_idx;
        const toks = self.tokens;
        while (idx < toks.len) : (idx += 1) {
            const tag = toks[idx].tag;
            if (tag == .comment) continue;
            if (skip_nl and tag == .nl) continue;
            return idx;
        }
        return toks.len;
    }

    /// 只读查询自当前游标起第 `nth`（从 0 起）个非 Trivia 词法单元下标；越界返回 `null`。
    pub fn peekIndexNth(self: *const Parser, nth: usize, skip_nl: bool) ?usize {
        const first_idx = if (skip_nl) self.sig_idx else self.sig_no_nl_idx;
        const first_tag = if (skip_nl) self.sig_tag else self.sig_no_nl_tag;
        if (first_idx >= self.tokens.len or first_tag == .end) return null;
        if (nth == 0) return first_idx;

        var idx = first_idx + 1;
        var count: usize = 1;
        const toks = self.tokens;
        while (idx < toks.len) : (idx += 1) {
            const tag = toks[idx].tag;
            if (tag == .comment or (skip_nl and tag == .nl)) continue;
            if (tag == .end) return null;
            if (count == nth) return idx;
            count += 1;
        }
        return null;
    }

    /// 只读前瞻当前有效词法单元标签（跳过注释与换行）；到达文件尾返回 `.end`。
    pub inline fn peek(self: *const Parser) TokenTag {
        return self.sig_tag;
    }

    /// 只读前瞻当前有效词法单元标签（仅跳过注释，保留换行 `.nl`）；到达文件尾返回 `.end`。
    pub inline fn peekNoNl(self: *const Parser) TokenTag {
        return self.sig_no_nl_tag;
    }

    /// 只读前瞻第 `nth`（从 0 起）个跳过注释与换行后的词法单元标签；越界返回 `.end`。
    pub inline fn peekNth(self: *const Parser, nth: usize) TokenTag {
        if (nth == 0) return self.sig_tag;
        const idx = self.peekIndexNth(nth, true) orelse return .end;
        return self.tokens[idx].tag;
    }

    /// 只读前瞻第 `nth`（从 0 起）个词法单元文本（跳过注释与换行）；越界返回空切片。
    ///
    /// 返回的切片借用自 `self.source` 或静态空字面量，调用者不可释放，生命周期不超过 `self.source`。
    pub inline fn peekTextNth(self: *const Parser, nth: usize) []const u8 {
        const idx = self.peekIndexNth(nth, true) orelse return "";
        return self.tokenText(self.tokens[idx]);
    }

    /// 只读判断当前游标至下一个有效词法单元之间是否存在换行符。
    pub inline fn hasNewlineBefore(self: *const Parser) bool {
        return self.sig_no_nl_tag == .nl;
    }

    /// 只读判断当前是否位于指定标签上（跳过注释与换行）。
    pub inline fn at(self: *const Parser, tag: TokenTag) bool {
        return self.sig_tag == tag;
    }

    /// 只读判断当前位置是否匹配指定标识符文本（跳过注释与换行，要求为普通 `.identifier`）。
    pub inline fn atIdentText(self: *const Parser, expected: []const u8) bool {
        if (self.sig_tag != .identifier) return false;
        return std.mem.eql(u8, self.tokenText(self.tokens[self.sig_idx]), expected);
    }

    /// 只读判断当前位置（跳过注释，可选跳过换行）是否构成相邻的组合运算符（`??`、`>>`、`>>=`、`>=`）。
    pub inline fn peekCombinedOp(self: *const Parser, skip_nl: bool) ?CombinedOp {
        const idx = if (skip_nl) self.sig_idx else self.sig_no_nl_idx;
        return self.combinedOpAt(idx);
    }

    /// 只读判断给定下标处是否构成物理相邻的组合运算符（`??`、`>>`、`>>=`、`>=`）。
    pub inline fn combinedOpAt(self: *const Parser, idx: usize) ?CombinedOp {
        if (idx >= self.tokens.len or self.tokens.len - idx < 2) return null;
        const t0 = self.tokens[idx];
        if (t0.tag != .quest and t0.tag != .greater) return null;
        const t1 = self.tokens[idx + 1];
        if (t0.span.end != t1.span.start) return null;

        if (t0.tag == .quest) {
            return if (t1.tag == .quest) .{ .kind = .coalescing, .token_count = 2 } else null;
        }
        if (t1.tag == .assign) {
            return .{ .kind = .greater_equal, .token_count = 2 };
        }
        if (t1.tag == .greater) {
            if (self.tokens.len - idx >= 3) {
                const t2 = self.tokens[idx + 2];
                if (t1.span.end == t2.span.start and t2.tag == .assign) {
                    return .{ .kind = .rshift_assign, .token_count = 3 };
                }
            }
            return .{ .kind = .rshift, .token_count = 2 };
        }
        return null;
    }

    /// 判断两词法单元在源码字节上是否物理紧邻。
    pub inline fn isAdjacent(a: common.Token, b: common.Token) bool {
        return a.span.end == b.span.start;
    }

    /// 只读返回当前有效词法单元对应的全局字节区间（用于错误定位）。
    pub fn currentErrorRange(self: *const Parser) common.TextRange {
        if (self.sig_idx < self.tokens.len and self.sig_tag != .end) {
            const r = self.safeRange(self.tokens[self.sig_idx].span);
            return .{
                .start = self.globalPos(r.start),
                .end = self.globalPos(r.end),
            };
        }
        const pos = self.globalPos(self.emitted_pos);
        return .{ .start = pos, .end = pos };
    }

    /// 保存当前状态作为回溯检查点。
    pub inline fn checkpoint(self: *const Parser) Checkpoint {
        return .{
            .cursor = self.cursor,
            .sig_no_nl_idx = self.sig_no_nl_idx,
            .sig_no_nl_tag = self.sig_no_nl_tag,
            .sig_idx = self.sig_idx,
            .sig_tag = self.sig_tag,
            .event_len = self.events.items.len,
            .emitted_pos = self.emitted_pos,
            .depth = self.depth,
            .error_len = self.errors.items.len,
            .restrictions = self.restrictions,
        };
    }

    /// 回退解析器状态至指定检查点。
    pub inline fn rollback(self: *Parser, cp: Checkpoint) void {
        self.cursor = cp.cursor;
        self.sig_no_nl_idx = cp.sig_no_nl_idx;
        self.sig_no_nl_tag = cp.sig_no_nl_tag;
        self.sig_idx = cp.sig_idx;
        self.sig_tag = cp.sig_tag;
        self.events.shrinkRetainingCapacity(cp.event_len);
        self.emitted_pos = cp.emitted_pos;
        self.depth = cp.depth;
        self.errors.shrinkRetainingCapacity(cp.error_len);
        self.restrictions = cp.restrictions;
    }

    /// 进入一层递归；超出 `max_recursion_depth` 时记录诊断并返回 `false`。
    pub inline fn enterDepth(self: *Parser) std.mem.Allocator.Error!bool {
        if (self.depth >= max_recursion_depth) {
            @branchHint(.cold);
            try self.emitError(.recursive_depth_limit);
            return false;
        }
        self.depth += 1;
        return true;
    }

    /// 退出一层递归。
    pub inline fn leaveDepth(self: *Parser) void {
        std.debug.assert(self.depth > 0);
        self.depth -= 1;
    }

    /// 冷路径扩容内部事件缓冲区，分离慢路径以减小热路径内联代码体积。
    fn growEvents(self: *Parser, additional: usize) std.mem.Allocator.Error!void {
        @branchHint(.cold);
        try self.events.ensureUnusedCapacity(self.allocator, additional);
    }

    /// 向内部事件缓冲区追加单个事件。
    inline fn appendEvent(self: *Parser, ev: Event) std.mem.Allocator.Error!void {
        if (self.events.items.len == self.events.capacity) {
            try self.growEvents(1);
        }
        self.events.appendAssumeCapacity(ev);
    }

    /// 发射一个 `start_node` 事件。
    pub inline fn startNode(self: *Parser, kind: SyntaxKind) std.mem.Allocator.Error!void {
        try self.appendEvent(.{ .start_node = kind });
    }

    /// 原地修改指定事件下标处的 `start_node` 节点标签（用于单趟消除括号表达式与元组的前瞻扫描）。
    pub inline fn setNodeKindAt(self: *Parser, event_idx: usize, kind: SyntaxKind) void {
        std.debug.assert(event_idx < self.events.items.len);
        std.debug.assert(std.meta.activeTag(self.events.items[event_idx]) == .start_node);
        self.events.items[event_idx] = .{ .start_node = kind };
    }

    /// 返回紧邻 `end_idx` 之前结束的完整节点的起始事件下标。
    ///
    /// `end_idx` 是节点结束之后的下一个事件位置；其前驱不是 `finish_node` 或
    /// 事件流中不存在匹配的起始事件时返回 `null`。
    pub fn nodeStartEndingAt(self: *const Parser, end_idx: usize) ?usize {
        if (end_idx == 0) return null;
        switch (self.events.items[end_idx - 1]) {
            .finish_node => {},
            else => return null,
        }

        var idx = end_idx;
        var depth: usize = 0;
        while (idx > 0) {
            idx -= 1;
            switch (self.events.items[idx]) {
                .finish_node => depth += 1,
                .start_node, .wrap_node => {
                    if (depth == 0) return null;
                    depth -= 1;
                    if (depth == 0) return idx;
                },
                else => {},
            }
        }
        return null;
    }

    /// 返回最后一个已完整发射节点的起始事件下标；事件流末尾不是完整节点时返回 `null`。
    pub fn lastNodeStart(self: *const Parser) ?usize {
        return self.nodeStartEndingAt(self.events.items.len);
    }

    /// 返回指定事件下标处的节点标签；该事件不是节点起始时返回 `null`。
    pub fn nodeKindAt(self: *const Parser, event_idx: usize) ?SyntaxKind {
        if (event_idx >= self.events.items.len) return null;
        return switch (self.events.items[event_idx]) {
            .start_node => |kind| kind,
            .wrap_node => |kind| kind,
            else => null,
        };
    }

    /// 发射一个 `wrap_node` 事件，包裹当前父节点最后一项已完成子节点。
    pub inline fn wrapNode(self: *Parser, kind: SyntaxKind) std.mem.Allocator.Error!void {
        try self.appendEvent(.{ .wrap_node = kind });
    }

    /// 发射一个 `finish_node` 事件。
    pub inline fn finishNode(self: *Parser) std.mem.Allocator.Error!void {
        try self.appendEvent(.finish_node);
    }

    /// 在当前有效词法单元位置记录一条语法错误诊断。
    pub fn emitError(self: *Parser, code: ParseErrorCode) std.mem.Allocator.Error!void {
        @branchHint(.cold);
        try self.emitErrorAt(code, self.currentErrorRange());
    }

    /// 在指定全局字节区间记录一条语法错误诊断，同时存入 `errors` 成员与事件流。
    pub fn emitErrorAt(self: *Parser, code: ParseErrorCode, range: common.TextRange) std.mem.Allocator.Error!void {
        @branchHint(.cold);
        try self.emitErrorDetailAt(code, range, null);
    }

    /// 在指定全局字节区间记录一条带动态上下文词的语法错误（如 increment/decrement）。
    pub fn emitErrorDetailAt(self: *Parser, code: ParseErrorCode, range: common.TextRange, detail: ?[]const u8) std.mem.Allocator.Error!void {
        @branchHint(.cold);
        const err_item: ParseError = .{ .code = code, .range = range, .detail = detail };
        try self.errors.append(self.allocator, err_item);
        errdefer _ = self.errors.pop();
        try self.appendEvent(.{ .parse_error = err_item });
    }

    /// 在当前有效词法单元位置记录一条带动态上下文词的语法错误。
    pub fn emitErrorDetail(self: *Parser, code: ParseErrorCode, detail: ?[]const u8) std.mem.Allocator.Error!void {
        @branchHint(.cold);
        try self.emitErrorDetailAt(code, self.currentErrorRange(), detail);
    }

    /// 发射单个 CST 叶子事件，自动补发前导水平空白并钳制区间维持单调不回退与无重复字节。
    pub inline fn emitLeaf(self: *Parser, kind: SyntaxKind, local_range: common.TextRange) std.mem.Allocator.Error!void {
        const clamped_start = @max(self.emitted_pos, @min(local_range.start, self.source_len));
        const clamped_end = @max(clamped_start, @min(local_range.end, self.source_len));

        if (self.emitted_pos < clamped_start) {
            if (self.events.capacity - self.events.items.len < 2) {
                try self.growEvents(2);
            }
            self.events.appendAssumeCapacity(.{ .token = .{
                .kind = .whitespace,
                .range = .{
                    .start = self.globalPos(self.emitted_pos),
                    .end = self.globalPos(clamped_start),
                },
            } });
            self.events.appendAssumeCapacity(.{ .token = .{
                .kind = kind,
                .range = .{
                    .start = self.globalPos(clamped_start),
                    .end = self.globalPos(clamped_end),
                },
            } });
        } else {
            try self.appendEvent(.{ .token = .{
                .kind = kind,
                .range = .{
                    .start = self.globalPos(clamped_start),
                    .end = self.globalPos(clamped_end),
                },
            } });
        }
        self.emitted_pos = clamped_end;
    }

    /// 补发 `emitted_pos` 至 `source_len` 之间的尾部水平空白（用于文件末尾与插值片段末尾）。
    pub fn emitTrailingWhitespace(self: *Parser) std.mem.Allocator.Error!void {
        if (self.emitted_pos < self.source_len) {
            try self.appendEvent(.{ .token = .{
                .kind = .whitespace,
                .range = .{
                    .start = self.globalPos(self.emitted_pos),
                    .end = self.globalPos(self.source_len),
                },
            } });
            self.emitted_pos = self.source_len;
        }
    }

    /// 补发 `emitted_pos` 至当前游标词法单元起点之间的水平空白，使新开启子节点首字符精确对应首个非空白字符。
    pub inline fn emitPendingWhitespace(self: *Parser) std.mem.Allocator.Error!void {
        if (self.cursor >= self.tokens.len) return;
        const tok = self.tokens[self.cursor];
        if (tok.tag == .end) return;
        const range = self.safeRange(tok.span);
        if (self.emitted_pos < range.start) {
            try self.appendEvent(.{ .token = .{
                .kind = .whitespace,
                .range = .{
                    .start = self.globalPos(self.emitted_pos),
                    .end = self.globalPos(range.start),
                },
            } });
            self.emitted_pos = range.start;
        }
    }

    /// 内部公共前导 Trivia 发射慢路径：实际存在待消费的注释或换行时执行。
    fn emitTriviaLoop(
        self: *Parser,
        include_nl: bool,
        allow_doc_comment: bool,
    ) std.mem.Allocator.Error!void {
        var dangling_doc_start: ?u32 = null;
        var dangling_doc_end: u32 = 0;

        while (self.cursor < self.tokens.len) {
            const tok = self.tokens[self.cursor];
            if (tok.tag == .comment) {
                const classified = common.classifyComment(self.tokenText(tok));
                // 文档注释仅在允许归属声明对象时保留 `.doc_comment`；
                // 语句块内与无归属位置按模块注释约定降为普通块注释叶子，诊断仍按原始分类判定。
                const kind: SyntaxKind = if (!allow_doc_comment and classified == .doc_comment)
                    .block_comment
                else
                    classified;
                const range = self.safeRange(tok.span);
                try self.emitLeaf(kind, range);
                if (!allow_doc_comment and !self.in_stmt_block) {
                    if (classified == .doc_comment) {
                        if (dangling_doc_start == null) {
                            dangling_doc_start = range.start;
                        }
                        dangling_doc_end = range.end;
                    } else if (dangling_doc_start) |s| {
                        try self.emitErrorAt(.dangling_doc_comment, .{
                            .start = self.globalPos(s),
                            .end = self.globalPos(dangling_doc_end),
                        });
                        dangling_doc_start = null;
                    }
                }
                self.cursor += 1;
            } else if (include_nl and tok.tag == .nl) {
                try self.emitLeaf(.newline, self.safeRange(tok.span));
                self.cursor += 1;
            } else {
                break;
            }
        }

        self.syncLookahead();

        if (dangling_doc_start) |s| {
            try self.emitErrorAt(.dangling_doc_comment, .{
                .start = self.globalPos(s),
                .end = self.globalPos(dangling_doc_end),
            });
        }
    }

    /// 内部公共前导 Trivia 发射：无待消费注释或换行时零循环短路，按需补发其后的水平空白。
    inline fn emitTriviaInternal(
        self: *Parser,
        include_nl: bool,
        allow_doc_comment: bool,
        emit_pending_ws: bool,
    ) std.mem.Allocator.Error!void {
        const target_idx = if (include_nl) self.sig_idx else self.sig_no_nl_idx;
        if (self.cursor < target_idx) {
            try self.emitTriviaLoop(include_nl, allow_doc_comment);
        }
        if (emit_pending_ws) {
            try self.emitPendingWhitespace();
        }
    }

    /// 消费并向事件流发射当前游标处连续的 Trivia（注释；当 `include_nl` 为真时含换行）。
    pub inline fn emitTrivia(self: *Parser, include_nl: bool, allow_doc_comment: bool) std.mem.Allocator.Error!void {
        try self.emitTriviaInternal(include_nl, allow_doc_comment, false);
    }

    /// 在已开启的语法节点开头发射全部前导 Trivia（注释、换行与紧接其后的水平空白）。
    pub inline fn emitLeadingTrivia(self: *Parser, allow_doc_comment: bool) std.mem.Allocator.Error!void {
        try self.emitTriviaInternal(true, allow_doc_comment, true);
    }

    /// 若当前前导 Trivia 序列中存在文档注释，则在当前声明节点层发射至最后一个文档注释为止，
    /// 使文档注释成为声明对象的直接成员且保留其后换行与空白作为下一子节点的 leading trivia。
    pub fn emitPendingDocComments(self: *Parser) std.mem.Allocator.Error!void {
        if (self.cursor == self.sig_idx) return;
        var idx = self.cursor;
        var last_doc_idx: ?usize = null;
        while (idx < self.sig_idx) : (idx += 1) {
            const tok = self.tokens[idx];
            if (tok.tag == .comment and common.classifyComment(self.tokenText(tok)) == .doc_comment) {
                last_doc_idx = idx;
            }
        }
        const stop_idx = last_doc_idx orelse return;
        while (self.cursor <= stop_idx) {
            const tok = self.tokens[self.cursor];
            if (tok.tag == .comment) {
                try self.emitLeaf(common.classifyComment(self.tokenText(tok)), self.safeRange(tok.span));
            } else if (tok.tag == .nl) {
                try self.emitLeaf(.newline, self.safeRange(tok.span));
            }
            self.cursor += 1;
        }
        self.syncLookahead();
    }

    /// 内部公共词法消费：先发射前导 Trivia，再发射当前词法单元（可选覆盖标签）。
    inline fn bumpInternal(
        self: *Parser,
        skip_nl: bool,
        allow_doc_comment: bool,
        kind_override: ?SyntaxKind,
    ) std.mem.Allocator.Error!void {
        try self.emitTrivia(skip_nl, allow_doc_comment);
        if (self.cursor >= self.tokens.len) return;
        const tok = self.tokens[self.cursor];
        if (tok.tag == .end) return;
        const kind = kind_override orelse common.tokenToSyntaxKind(tok.tag, self.tokenText(tok));
        try self.emitLeaf(kind, self.safeRange(tok.span));
        self.setCursor(self.cursor + 1);
    }

    /// 消费下一个非 Trivia 词法单元，发射其前导 Trivia 并按默认映射为 `SyntaxKind` 发射叶子。
    pub inline fn bump(self: *Parser) std.mem.Allocator.Error!void {
        try self.bumpInternal(true, false, null);
    }

    /// 消费下一个非 Trivia 词法单元且允许前导存在文档注释（用于 `quote` 与宏原始词法片段）。
    pub inline fn bumpAllowDoc(self: *Parser) std.mem.Allocator.Error!void {
        try self.bumpInternal(true, true, null);
    }

    /// 消费下一个非 Trivia 词法单元并覆盖发射的 `SyntaxKind`（如将上下文关键字发射为 `.identifier`）。
    pub inline fn bumpAs(self: *Parser, kind: SyntaxKind) std.mem.Allocator.Error!void {
        try self.bumpInternal(true, false, kind);
    }

    /// 消费同行下一个非注释词法单元（不跳过换行），按默认映射发射。
    pub inline fn bumpNoNl(self: *Parser) std.mem.Allocator.Error!void {
        try self.bumpInternal(false, false, null);
    }

    /// 消费当前位置处的组合运算符（如 `??`、`>>`、`>>=`、`>=`），合并为单个 `TokenEvent` 发射。
    pub inline fn bumpCombined(self: *Parser, op: CombinedOp, skip_nl: bool) std.mem.Allocator.Error!void {
        try self.bumpCombinedInternal(op, skip_nl, false);
    }

    /// 消费组合运算符且允许前导存在文档注释（用于 `quote` 与宏原始词法片段）。
    pub inline fn bumpCombinedAllowDoc(self: *Parser, op: CombinedOp, skip_nl: bool) std.mem.Allocator.Error!void {
        try self.bumpCombinedInternal(op, skip_nl, true);
    }

    /// 内部组合运算符消费逻辑。
    fn bumpCombinedInternal(
        self: *Parser,
        op: CombinedOp,
        skip_nl: bool,
        allow_doc_comment: bool,
    ) std.mem.Allocator.Error!void {
        try self.emitTrivia(skip_nl, allow_doc_comment);
        const count: usize = op.token_count;
        if (count == 0 or self.cursor >= self.tokens.len or self.tokens.len - self.cursor < count) return;
        const first = self.safeRange(self.tokens[self.cursor].span);
        const last = self.safeRange(self.tokens[self.cursor + count - 1].span);
        const merged: common.TextRange = .{
            .start = first.start,
            .end = @max(first.start, last.end),
        };
        try self.emitLeaf(op.kind, merged);
        self.setCursor(self.cursor + count);
    }

    /// 若当前有效词法单元匹配 `tag` 则消费并返回 `true`，否则不消费并返回 `false`。
    pub inline fn eat(self: *Parser, tag: TokenTag) std.mem.Allocator.Error!bool {
        if (self.sig_tag == tag) {
            try self.bump();
            return true;
        }
        return false;
    }

    /// 期望当前有效词法单元为 `tag`；匹配则消费并返回 `true`，不匹配则记录 `expected_token` 错误并返回 `false`。
    pub inline fn expect(self: *Parser, tag: TokenTag) std.mem.Allocator.Error!bool {
        if (self.sig_tag == tag) {
            try self.bump();
            return true;
        }
        try self.emitError(.expected_token);
        return false;
    }

    /// 期望当前有效词法单元为闭合定界符（`)`、`]`、`}`）；不匹配时记录 `unclosed_delimiter` 错误。
    pub inline fn expectClosing(self: *Parser, tag: TokenTag) std.mem.Allocator.Error!bool {
        if (self.sig_tag == tag) {
            try self.bump();
            return true;
        }
        try self.emitError(.unclosed_delimiter);
        return false;
    }

    /// 消费一个标识符或上下文关键字并统一发射为 `SyntaxKind.identifier`；不匹配时记录 `expected_identifier`。
    pub inline fn expectIdent(self: *Parser) std.mem.Allocator.Error!bool {
        if (self.sig_tag.isIdentLike()) {
            try self.bumpAs(.identifier);
            return true;
        }
        try self.emitError(.expected_identifier);
        return false;
    }

    /// 消费一个包名段（标识符、上下文关键字或反引号包名）；不匹配时记录 `expected_identifier`。
    pub fn expectPackageIdent(self: *Parser) std.mem.Allocator.Error!bool {
        const tag = self.sig_tag;
        if (tag == .package_identifier) {
            try self.emitErrorAt(.package_name_has_backtick, self.currentErrorRange());
            try self.bump();
            return true;
        }
        if (tag.isIdentLike()) {
            if (self.sig_idx < self.tokens.len) {
                const tok = self.tokens[self.sig_idx];
                const text = self.tokenText(tok);
                if (text.len >= 2 and text[0] == '`') {
                    try self.emitErrorAt(.package_name_has_backtick, self.currentErrorRange());
                }
            }
            try self.bumpAs(.identifier);
            return true;
        }
        try self.emitError(.expected_identifier);
        return false;
    }

    /// 消费一个无法识别的词法单元并包裹在 `error_node` 内，记录对应错误码以维持无损与游标前进。
    pub fn bumpErrorToken(self: *Parser, code: ParseErrorCode) std.mem.Allocator.Error!void {
        if (self.sig_idx >= self.tokens.len) return;
        const tok = self.tokens[self.sig_idx];
        if (tok.tag == .end) return;

        const actual_code: ParseErrorCode = if (tok.tag == .illegal) .illegal_token else code;
        try self.emitError(actual_code);
        try self.startNode(.error_node);
        try self.emitLeadingTrivia(false);
        if (self.cursor < self.tokens.len and self.tokens[self.cursor].tag != .end) {
            const cur = self.tokens[self.cursor];
            try self.emitLeaf(common.tokenToSyntaxKind(cur.tag, self.tokenText(cur)), self.safeRange(cur.span));
            self.setCursor(self.cursor + 1);
        }
        try self.finishNode();
    }

    /// 最小范围合并消费连续的同行非法或多余闭定界符词法单元到单个 `error_node`，
    /// 遇换行、分号、花括号、声明起始或合法表达式起始立即停止，兼顾最少 Token 消耗与抑制错误风暴。
    /// 当 `code` 为 `null` 时表示错误已由前序解析步骤记录，不再重复发射诊断。
    pub fn bumpErrorRun(self: *Parser, code: ?ParseErrorCode, stop_at_r_curl: bool) std.mem.Allocator.Error!void {
        if (self.sig_idx >= self.tokens.len) return;
        const first = self.tokens[self.sig_idx];
        if (first.tag == .end) return;

        if (code) |err_code| {
            const actual_code: ParseErrorCode = if (first.tag == .illegal) .illegal_token else err_code;
            try self.emitError(actual_code);
        }
        try self.startNode(.error_node);
        try self.emitLeadingTrivia(false);
        if (self.cursor < self.tokens.len and self.tokens[self.cursor].tag != .end) {
            const cur = self.tokens[self.cursor];
            try self.emitLeaf(common.tokenToSyntaxKind(cur.tag, self.tokenText(cur)), self.safeRange(cur.span));
            self.setCursor(self.cursor + 1);
        }

        // 仅在同行内继续合并连续的 `.illegal` 或孤立冗余闭合符 `)` / `]`
        while (self.cursor < self.tokens.len) {
            const next_no_nl = self.sig_no_nl_tag;
            if (next_no_nl == .end or next_no_nl == .nl or next_no_nl == .semi or next_no_nl == .l_curl) break;
            if (stop_at_r_curl and next_no_nl == .r_curl) break;
            if (next_no_nl != .illegal and next_no_nl != .r_paren and next_no_nl != .r_square) break;
            try self.bumpNoNl();
        }
        try self.finishNode();
    }

    /// 仅消费显式分号分隔符 `;`（不提前消费换行与注释，将其保留为后续节点的 leading trivia）。
    pub inline fn eatSemicolons(self: *Parser) std.mem.Allocator.Error!bool {
        if (self.sig_tag != .semi) return false;
        while (self.sig_tag == .semi) {
            try self.bump();
        }
        return true;
    }

    /// 判定标签是否为明确不可作为列表元素的顶层或成员声明关键字。
    pub inline fn isHardDeclKeyword(tag: TokenTag) bool {
        return switch (tag) {
            .kw_func,
            .kw_class,
            .kw_struct,
            .kw_interface,
            .kw_enum,
            .kw_extend,
            .kw_foreign,
            .kw_import,
            .kw_package,
            .kw_main,
            .kw_macro,
            .kw_prop,
            .kw_type,
            => true,
            else => false,
        };
    }

    /// 跨行新声明边界判定的慢路径（仅在 `hasNewlineBefore()` 为真时进入）。
    fn isNewlineDeclBoundarySlow(self: *const Parser) bool {
        const idx = self.sig_idx;
        if (idx >= self.tokens.len) return false;
        const tag = self.sig_tag;
        if (isHardDeclKeyword(tag)) return true;
        return switch (tag) {
            .kw_let, .kw_var, .kw_const, .kw_init => true,
            .bit_not => blk: {
                const next = self.nextSignificantIndex(idx + 1, true);
                break :blk next < self.tokens.len and self.tokens[next].tag == .kw_init;
            },
            .at, .at_excl => decl.isAnnotationFollowedByDeclAt(self, idx),
            else => decl.isModifierFollowedByDeclAt(self, idx),
        };
    }

    /// 只读判断当前位置是否跨行到达了一条新声明的明确起始边界（用于 LSP 编辑态防止前一行未写完的表达式/类型/点号吞并下一行声明）。
    ///
    /// 前一个有效词法单元是二元/赋值运算符、逗号、冒号或左括号时，当前位置仍处于待补全的
    /// 表达式上下文（例如 `var x =\n@M func f(){}`），不按新声明边界处理。
    pub inline fn isNewlineDeclBoundary(self: *const Parser) bool {
        if (!self.hasNewlineBefore()) return false;
        if (self.sig_tag != .at and self.sig_tag != .at_excl) return self.isNewlineDeclBoundarySlow();
        var idx = self.sig_idx;
        while (idx > 0) {
            idx -= 1;
            switch (self.tokens[idx].tag) {
                .comment, .nl => continue,
                .assign,
                .add,
                .sub,
                .mul,
                .div,
                .mod,
                .exp,
                .bit_and,
                .bit_or,
                .bit_xor,
                .lshift,
                .logical_and,
                .logical_or,
                .equal,
                .not_equal,
                .less,
                .greater,
                .less_equal,
                .range_op,
                .closed_range_op,
                .arrow,
                .backarrow,
                .comma,
                .colon,
                .l_paren,
                .l_square,
                .quest,
                => return false,
                else => break,
            }
        }
        return self.isNewlineDeclBoundarySlow();
    }

    /// 只读判断当前位置是否为主构造器成员参数起始（`[public|private|protected|internal] (let | var)`）。
    pub fn isPrimaryCtorMemberParamStart(self: *const Parser) bool {
        const t0 = self.sig_tag;
        if (t0 == .kw_let or t0 == .kw_var) return true;
        if (t0 == .kw_public or t0 == .kw_private or t0 == .kw_protected or t0 == .kw_internal) {
            const t1 = self.peekNth(1);
            return t1 == .kw_let or t1 == .kw_var;
        }
        return false;
    }

    /// 判定当前词法位置是否命中指定列表上下文的外层同步恢复边界；命中时列表应立即停止而不吞并外层词法单元。
    pub inline fn shouldStopList(self: *const Parser, ctx: ListContext) bool {
        const tag = self.sig_tag;
        if (tag == .end or isHardDeclKeyword(tag)) return true;

        const stopped_by_tag = switch (ctx) {
            .paren_expr_list => switch (tag) {
                .r_paren, .r_curl, .r_square, .semi, .kw_let, .kw_var, .kw_const => true,
                else => false,
            },
            .square_expr_list => switch (tag) {
                .r_square, .r_curl, .r_paren, .semi, .kw_let, .kw_var, .kw_const => true,
                else => false,
            },
            .func_param_list, .primary_ctor_param_list => switch (tag) {
                .r_paren, .l_curl, .r_curl, .r_square, .semi, .kw_where => true,
                else => false,
            },
            .type_param_list => switch (tag) {
                .greater, .l_curl, .r_curl, .l_paren, .r_paren, .l_square, .r_square, .upperbound, .kw_where, .assign, .semi => true,
                else => false,
            },
            .type_arg_list => switch (tag) {
                .greater, .l_curl, .r_curl, .r_paren, .r_square, .assign, .semi => true,
                else => false,
            },
            .paren_type_list => switch (tag) {
                .r_paren, .l_curl, .r_curl, .r_square, .assign, .semi, .arrow => true,
                else => false,
            },
            .pattern_list => switch (tag) {
                .r_paren, .l_curl, .r_curl, .r_square, .double_arrow, .backarrow, .assign, .semi, .kw_in, .kw_where => true,
                else => false,
            },
            .brace_list => switch (tag) {
                .r_curl, .semi => true,
                else => false,
            },
        };
        if (stopped_by_tag) return true;

        if (ctx == .primary_ctor_param_list) {
            return self.isNewlineDeclBoundary() and !self.isPrimaryCtorMemberParamStart();
        }
        return self.isNewlineDeclBoundary();
    }

    /// 只读判断当前词法单元是否可以合法起始一条常规表达式（用于逗号分隔列表的漏逗号恢复判定）。
    pub fn canStartExpr(self: *const Parser) bool {
        if (self.isNewlineDeclBoundary()) return false;
        const tag = self.sig_tag;
        return switch (tag) {
            .integer_literal,
            .float_literal,
            .rune_literal,
            .rune_byte_literal,
            .bool_literal,
            .string_literal,
            .jstring_literal,
            .multiline_string,
            .multiline_raw_string,
            .wildcard,
            .l_paren,
            .l_square,
            .l_curl,
            .sub,
            .not,
            .kw_if,
            .kw_match,
            .kw_while,
            .kw_do,
            .kw_for,
            .kw_try,
            .kw_throw,
            .kw_return,
            .kw_break,
            .kw_continue,
            .kw_spawn,
            .kw_synchronized,
            .kw_unsafe,
            .kw_quote,
            .kw_perform,
            .kw_resume,
            .kw_varray,
            .kw_this,
            .kw_super,
            .kw_this_type,
            .kw_inout,
            .at,
            => true,
            else => tag.isPrimitiveType() or tag.isIdentLike(),
        };
    }

    /// 只读判断当前词法单元是否可以合法起始一个模式（用于模式列表的漏逗号恢复判定）。
    pub fn canStartPattern(self: *const Parser) bool {
        if (self.isNewlineDeclBoundary()) return false;
        const tag = self.sig_tag;
        return switch (tag) {
            .wildcard,
            .l_paren,
            .integer_literal,
            .float_literal,
            .rune_literal,
            .rune_byte_literal,
            .bool_literal,
            .string_literal,
            .jstring_literal,
            .multiline_string,
            .multiline_raw_string,
            => true,
            .sub => blk: {
                const next = self.peekNth(1);
                break :blk next == .integer_literal or next == .float_literal;
            },
            else => tag.isIdentLike(),
        };
    }

    /// 判定当前是否位于文件尾（跳过注释与换行后为 `.end`）。
    pub inline fn isAtEof(self: *const Parser) bool {
        return self.sig_tag == .end;
    }

    /// 判定当前游标处（不跳过换行）是否位于语句终止位置（换行、`;`、`}`、`)`、`]`、`eof`）。
    pub inline fn atStmtTerminator(self: *const Parser) bool {
        return switch (self.sig_no_nl_tag) {
            .nl, .semi, .r_curl, .r_paren, .r_square, .end => true,
            else => false,
        };
    }

    /// 在文件结束时发射所有残余词法单元、文件末尾 Trivia（归属 `source_file`）与 `SyntaxKind.eof`。
    pub fn finishFile(self: *Parser) std.mem.Allocator.Error!void {
        while (self.cursor < self.tokens.len) {
            if (self.sig_idx >= self.tokens.len or self.sig_tag == .end) {
                try self.emitTrivia(true, false);
                if (self.cursor < self.tokens.len and self.tokens[self.cursor].tag == .end) {
                    self.setCursor(self.cursor + 1);
                }
                break;
            }
            try self.bumpErrorToken(.unexpected_token);
        }
        try self.emitTrailingWhitespace();
        try self.appendEvent(.{ .token = .{
            .kind = .eof,
            .range = .{
                .start = self.globalPos(self.emitted_pos),
                .end = self.globalPos(self.emitted_pos),
            },
        } });
    }
};

/// 对外导出的语法解析器类型别名，指向 `Parser`。
pub const t = Parser;

/// 将前端 lint 钩子返回的 `lint_hook.Error` 收敛到解析器的分配错误集合。
///
/// 委托 `lint_hook.toAllocatorError` 统一处理：`OutOfMemory` 原样返回；其余错误表示钩子状态非法、
/// 收到非法区间或配置错误，属于调用方装配错误，按 fail-fast 在调用点直接 panic。
/// 该函数为公开入口并从 `frontend` 根模块重新导出，供外部调用方复用以保持同一错误语义。
pub fn lintErrorToAllocatorError(err: lint_hook.Error) std.mem.Allocator.Error {
    return lint_hook.toAllocatorError(err, "parser");
}

// ---------------- 测试辅助与单元测试 ----------------

/// 测试用模拟树节点，用于验证事件流的开闭平衡、`wrap_node` 语义及字节无损覆盖。
const TestNode = struct {
    kind: SyntaxKind,
    children: std.ArrayList(TestChild) = .empty,

    /// 递归释放测试节点树占用的内存。
    fn deinit(self: *TestNode, allocator: std.mem.Allocator) void {
        for (self.children.items) |*child| {
            switch (child.*) {
                .node => |*n| n.deinit(allocator),
                .token => {},
            }
        }
        self.children.deinit(allocator);
    }

    /// 判断整棵子树内是否包含指定标签的内部节点或叶子节点。
    fn hasKind(self: *const TestNode, target: SyntaxKind) bool {
        if (self.kind == target) return true;
        for (self.children.items) |*child| {
            switch (child.*) {
                .node => |*n| if (n.hasKind(target)) return true,
                .token => |tok| if (tok.kind == target) return true,
            }
        }
        return false;
    }

    /// 统计子树内指定标签的内部节点数量。
    fn countKind(self: *const TestNode, target: SyntaxKind) usize {
        var total: usize = if (self.kind == target) 1 else 0;
        for (self.children.items) |*child| {
            switch (child.*) {
                .node => |*n| total += n.countKind(target),
                .token => {},
            }
        }
        return total;
    }

    /// 深度优先查找子树内第一个匹配指定标签的内部节点指针。
    ///
    /// 返回的指针借用自 `self` 树内部节点，调用者不可释放，生命周期不超过 `self`。
    fn findFirst(self: *const TestNode, target: SyntaxKind) ?*const TestNode {
        if (self.kind == target) return self;
        for (self.children.items) |*child| {
            switch (child.*) {
                .node => |*n| if (n.findFirst(target)) |found| return found,
                .token => {},
            }
        }
        return null;
    }

    /// 返回当前节点的第 `nth`（从 0 起）个内部子节点指针（忽略叶子）。
    ///
    /// 返回的指针借用自 `self` 树内部节点，调用者不可释放，生命周期不超过 `self`。
    fn nthChildNode(self: *const TestNode, nth: usize) ?*const TestNode {
        var idx: usize = 0;
        for (self.children.items) |*child| {
            switch (child.*) {
                .node => |*n| {
                    if (idx == nth) return n;
                    idx += 1;
                },
                .token => {},
            }
        }
        return null;
    }

    /// 返回当前节点中第一个非空白、非注释、非换行的直接叶子标签。
    fn firstDirectOperator(self: *const TestNode) ?SyntaxKind {
        for (self.children.items) |*child| {
            switch (child.*) {
                .node => {},
                .token => |tok| switch (tok.kind) {
                    .whitespace, .newline, .line_comment, .block_comment, .doc_comment => continue,
                    else => return tok.kind,
                },
            }
        }
        return null;
    }

    /// 将所有叶子字节切片按顺序还原为完整源码文本。
    ///
    /// 返回切片由 `allocator` 分配，调用者负责释放。
    fn reconstruct(self: *const TestNode, allocator: std.mem.Allocator, source: []const u8) ![]u8 {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(allocator);
        try self.reconstructInto(allocator, source, &out);
        return out.toOwnedSlice(allocator);
    }

    /// 递归追加叶子字节到输出缓冲。
    fn reconstructInto(
        self: *const TestNode,
        allocator: std.mem.Allocator,
        source: []const u8,
        out: *std.ArrayList(u8),
    ) !void {
        for (self.children.items) |*child| {
            switch (child.*) {
                .node => |*n| try n.reconstructInto(allocator, source, out),
                .token => |tok| {
                    if (tok.kind == .eof) continue;
                    try out.appendSlice(allocator, source[tok.range.start..tok.range.end]);
                },
            }
        }
    }
};

const TestChild = union(enum) {
    node: TestNode,
    token: TokenEvent,
};

const ParseTestResult = struct {
    root: TestNode,
    errors: std.ArrayList(ParseError),

    /// 释放解析测试结果内存。
    fn deinit(self: *ParseTestResult, allocator: std.mem.Allocator) void {
        self.root.deinit(allocator);
        self.errors.deinit(allocator);
    }
};

/// 用默认启用表词法分析并运行 `Parser.parse()`，模拟 `GreenBuilder` 消费全部事件，强制校验：
/// 1. `start_node`/`wrap_node` 与 `finish_node` 严格成对平衡；
/// 2. 全部叶子区间单调不重叠且无损还原原源码文本。
fn parseAndVerify(allocator: std.mem.Allocator, source: []const u8) !ParseTestResult {
    return parseAndVerifyWithFeatures(allocator, source, common.features.default_set);
}

/// 用总表 `set` 词法分析并运行 `Parser.parse()`，强制校验与 `parseAndVerify` 相同的条件。
///
/// 解析器由 `Parser.newWithFeatures` 构造，因此同时覆盖解析器保存的 lexer 部分表。
fn parseAndVerifyWithFeatures(
    allocator: std.mem.Allocator,
    source: []const u8,
    set: common.features.FeatureSet,
) !ParseTestResult {
    var tok_list: std.ArrayList(common.Token) = .empty;
    defer tok_list.deinit(allocator);

    var lex = try lexer.Lexer.newWithFeatures(source, set);
    while (true) {
        const tok = try lex.gen();
        try tok_list.append(allocator, tok);
        if (tok.tag == .end) break;
    }

    return parseTokensAndVerifyWithFeatures(allocator, source, tok_list.items, set, true);
}

/// 使用外部提供的词法切片与总表 `set` 运行 `Parser.parse()`，并验证与 `parseTokensAndVerify` 相同的条件。
fn parseTokensAndVerifyWithFeatures(
    allocator: std.mem.Allocator,
    source: []const u8,
    tokens: []const common.Token,
    set: common.features.FeatureSet,
    check_lossless: bool,
) !ParseTestResult {
    var parser = Parser.newWithFeatures(allocator, source, tokens, set);
    defer parser.deinit();
    return verifyParserEvents(allocator, &parser, source, check_lossless);
}

/// 使用外部提供的词法切片运行 `Parser.parse()` 并验证事件流平衡、叶子区间单调性与无损还原。
fn parseTokensAndVerify(
    allocator: std.mem.Allocator,
    source: []const u8,
    tokens: []const common.Token,
    check_lossless: bool,
) !ParseTestResult {
    var parser = Parser.new(allocator, source, tokens);
    defer parser.deinit();
    return verifyParserEvents(allocator, &parser, source, check_lossless);
}

/// 在已完成构造的 `parser` 上运行 `parse()` 并校验事件流，返回测试树与错误列表。
fn verifyParserEvents(
    allocator: std.mem.Allocator,
    parser: *Parser,
    source: []const u8,
    check_lossless: bool,
) !ParseTestResult {
    try parser.parse();

    var frames: std.ArrayList(TestNode) = .empty;
    defer {
        for (frames.items) |*f| f.deinit(allocator);
        frames.deinit(allocator);
    }

    var errors: std.ArrayList(ParseError) = .empty;
    errdefer errors.deinit(allocator);

    var root_opt: ?TestNode = null;
    errdefer if (root_opt) |*r| r.deinit(allocator);

    var prev_end: u32 = 0;

    for (parser.events.items) |ev| {
        switch (ev) {
            .start_node => |kind| {
                try frames.append(allocator, .{ .kind = kind });
            },
            .wrap_node => |kind| {
                try std.testing.expect(frames.items.len > 0);
                var parent = &frames.items[frames.items.len - 1];
                try std.testing.expect(parent.children.items.len > 0);
                const last_child = parent.children.pop().?;
                var wrapped: TestNode = .{ .kind = kind };
                errdefer wrapped.deinit(allocator);
                try wrapped.children.append(allocator, last_child);
                try frames.append(allocator, wrapped);
            },
            .token => |tok| {
                try std.testing.expect(frames.items.len > 0);
                try std.testing.expect(tok.range.start <= tok.range.end);
                try std.testing.expect(tok.range.start >= prev_end);
                prev_end = tok.range.end;
                var current = &frames.items[frames.items.len - 1];
                try current.children.append(allocator, .{ .token = tok });
            },
            .finish_node => {
                try std.testing.expect(frames.items.len > 0);
                const finished = frames.pop().?;
                if (frames.items.len == 0) {
                    try std.testing.expect(root_opt == null);
                    root_opt = finished;
                } else {
                    var parent = &frames.items[frames.items.len - 1];
                    try parent.children.append(allocator, .{ .node = finished });
                }
            },
            .parse_error => |err_item| {
                try errors.append(allocator, err_item);
            },
        }
    }

    try std.testing.expectEqual(@as(usize, 0), frames.items.len);
    try std.testing.expect(root_opt != null);
    try std.testing.expectEqualSlices(ParseError, parser.errors.items, errors.items);
    var root = root_opt.?;

    if (check_lossless) {
        const rebuilt = try root.reconstruct(allocator, source);
        defer allocator.free(rebuilt);
        try std.testing.expectEqualStrings(source, rebuilt);
    }

    return .{ .root = root, .errors = errors };
}

test "源文件头部特性、包声明与多种导入无损解析" {
    const gpa = std.testing.allocator;
    const src =
        \\features { os.linux, net.tls }
        \\public macro package org::a.b.`c-d`
        \\import std.core.*
        \\public import org::pkg.{Foo, Bar as Baz, sub.*}
        \\@When[os == "Linux"]
        \\import extra.mod as M
        \\
    ;
    var res = try parseAndVerify(gpa, src);
    defer res.deinit(gpa);

    // 包名中的反引号段（`c-d`）按编译器语义报 `package_name_has_backtick`。
    try std.testing.expectEqual(@as(usize, 1), res.errors.items.len);
    try std.testing.expect(res.root.hasKind(.features_directive));
    try std.testing.expect(res.root.hasKind(.features_set));
    try std.testing.expect(res.root.hasKind(.feature_id));
    try std.testing.expect(res.root.hasKind(.package_header));
    try std.testing.expect(res.root.hasKind(.package_name));
    try std.testing.expectEqual(@as(usize, 3), res.root.countKind(.import_spec));
    try std.testing.expect(res.root.hasKind(.annotation));
}

test "类、接口、结构体、枚举、扩展、属性、主构造器与析构器解析" {
    const gpa = std.testing.allocator;
    const src =
        \\public sealed interface Drawable<T> <: Base & Named where T <: Hashable {
        \\    func draw(): Unit
        \\    mut prop size: Int64
        \\}
        \\public open class Box<T> <: Drawable<T> {
        \\    static init() { let x = 1 }
        \\    public const Box(public let value: T, var tag!: Int64 = 0) {
        \\        super()
        \\    }
        \\    public init(v: T) {
        \\        this(v)
        \\    }
        \\    ~init() {}
        \\    public mut prop size: Int64 {
        \\        get() { 1 }
        \\        set(v) { _ = v }
        \\    }
        \\    public operator func ()(x: Int64): Int64 { x }
        \\    public operator func >>(n: Int64): Int64 { n }
        \\}
        \\struct Point {
        \\    Point(let x: Int64, let y: Int64) {}
        \\}
        \\enum Color {
        \\    | Red
        \\    | Rgb(UInt8, UInt8, UInt8)
        \\    | ...
        \\    public func isRed(): Bool { true }
        \\}
        \\extend<T> Box<T> <: Equatable<Box<T>> where T <: Equatable<T> {
        \\    public operator func ==(other: Box<T>): Bool { true }
        \\}
        \\extend Int64 <: Drawable<Int64> {
        \\    public func draw(): Unit {}
        \\}
        \\foreign {
        \\    @FastNative
        \\    func printf(fmt: CString, ...): Int32
        \\}
        \\type MyBox<T> = Box<T>
        \\public macro Echo(attr: Tokens, input: Tokens): Tokens {
        \\    quote($attr + $input)
        \\}
        \\main(args: Array<String>): Int64 { 0 }
        \\
    ;
    var res = try parseAndVerify(gpa, src);
    defer res.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 0), res.errors.items.len);
    try std.testing.expect(res.root.hasKind(.interface_decl));
    try std.testing.expect(res.root.hasKind(.class_decl));
    try std.testing.expect(res.root.hasKind(.primary_ctor_decl));
    try std.testing.expect(res.root.hasKind(.init_decl));
    try std.testing.expect(res.root.hasKind(.finalizer_decl));
    try std.testing.expect(res.root.hasKind(.prop_decl));
    try std.testing.expect(res.root.hasKind(.prop_getter));
    try std.testing.expect(res.root.hasKind(.prop_setter));
    try std.testing.expect(res.root.hasKind(.struct_decl));
    try std.testing.expect(res.root.hasKind(.enum_decl));
    try std.testing.expect(res.root.hasKind(.enum_constructor));
    try std.testing.expect(res.root.hasKind(.extend_decl));
    try std.testing.expect(res.root.hasKind(.foreign_decl));
    try std.testing.expect(res.root.hasKind(.foreign_block));
    try std.testing.expect(res.root.hasKind(.type_alias_decl));
    try std.testing.expect(res.root.hasKind(.macro_decl));
    try std.testing.expect(res.root.hasKind(.main_decl));
    try std.testing.expect(res.root.hasKind(.rshift));
}

test "struct 成员的 protected 修饰符与 set(_) 形参完整解析" {
    const gpa = std.testing.allocator;
    const src =
        \\struct Duration {
        \\    protected let sec: Int64
        \\    protected var ns: UInt32 = 0
        \\    protected const init(sec!: Int64) {
        \\        this.sec = sec
        \\    }
        \\    protected func seconds(): Int64 { sec }
        \\    protected prop nanos: UInt32 {
        \\        get() { ns }
        \\    }
        \\    @Frozen
        \\    @OverflowWrapping
        \\    protected unsafe func getUnchecked(index: Int64): Int64 { index }
        \\}
        \\struct Frozen {
        \\    protected mut prop body: Int64 {
        \\        get() { 0 }
        \\        set(_) { throw ASTException("no body") }
        \\    }
        \\}
        \\
    ;
    var res = try parseAndVerify(gpa, src);
    defer res.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), res.errors.items.len);
    try std.testing.expectEqual(@as(usize, 2), res.root.countKind(.struct_decl));
    try std.testing.expectEqual(@as(usize, 2), res.root.countKind(.var_decl));
    try std.testing.expectEqual(@as(usize, 1), res.root.countKind(.init_decl));
    try std.testing.expectEqual(@as(usize, 2), res.root.countKind(.func_decl));
    try std.testing.expectEqual(@as(usize, 2), res.root.countKind(.prop_decl));
    try std.testing.expectEqual(@as(usize, 0), res.root.countKind(.error_node));

    // `set(_)` 的参数按一般形参解析：func_param 节点内为 wildcard，函数体完整
    const setter = res.root.findFirst(.prop_setter).?;
    try std.testing.expect(setter.hasKind(.func_param));
    try std.testing.expect(setter.hasKind(.wildcard));
    try std.testing.expectEqual(@as(usize, 1), setter.countKind(.block));
    try std.testing.expect(setter.hasKind(.throw_expr));

    // 接口成员的 `protected` 修饰符由解析器保留为常规声明节点，语义合法性由 `declCheck` 判定
    var iface = try parseAndVerify(gpa, "interface I {\n    protected func f(): Unit\n}\n");
    defer iface.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), iface.errors.items.len);
    try std.testing.expectEqual(@as(usize, 1), iface.root.countKind(.func_decl));
}

test "类型系统、嵌套可空、嵌套泛型与 VArray 消歧" {
    const gpa = std.testing.allocator;
    const src =
        \\let a: ??Int64 = None
        \\let b: Array<Array<Map<String, Int64>>> = []
        \\let c: (Int64) = 1
        \\let d: (x: Int64, y: String) = (1, "a")
        \\let e: (Int64, String) -> Unit = { x, y => () }
        \\let f: () -> VArray<Int64, $8> = { => VArray<Int64, $8>(repeat: 0) }
        \\let g: Int64 = foo<Array<Int64>>(1)
        \\let h: Bool = a < b && c > d
        \\let i: Int64 = arr<Int64>[0]
        \\let j: Int64 = val<Int64> + 1
        \\let k: (Bool, Bool) = (a < b, c >= 0)
        \\
    ;
    var res = try parseAndVerify(gpa, src);
    defer res.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 0), res.errors.items.len);
    try std.testing.expectEqual(@as(usize, 2), res.root.countKind(.option_type));
    try std.testing.expect(!res.root.hasKind(.coalescing));
    try std.testing.expect(!res.root.hasKind(.rshift));
    try std.testing.expect(res.root.hasKind(.paren_type));
    try std.testing.expect(res.root.hasKind(.tuple_type));
    try std.testing.expect(res.root.hasKind(.func_type));
    try std.testing.expect(res.root.hasKind(.varray_type));
    try std.testing.expect(res.root.hasKind(.constant_type));
    try std.testing.expect(res.root.hasKind(.varray_expr));
    try std.testing.expect(res.root.hasKind(.greater_equal));
    try std.testing.expect(!res.root.hasKind(.assign_expr));
}

test "表达式优先级、非结合比较与赋值、可选链与路径平铺" {
    const gpa = std.testing.allocator;
    const src =
        \\func demo() {
        \\    let r1 = a /* keep */ + b * c ** d ** e
        \\    let r2 = x < y == true & flag | mask
        \\    let r3 = 0..10:2
        \\    let r3b = 0..5 == 0..5
        \\    let r3c = 1..10 is Range<Int64>
        \\    let r4 = a ?? b ?? c |> f ~> g
        \\    let r5 = obj.a.b?.c
        \\    let r6 = getObj()?.field.next?(1)?[0]?{ x => x }
        \\    let r7 = arr[..5]
        \\    let r8 = arr[1..]
        \\    let r9 = arr[..]
        \\    let r9b = arr[0, ..5]
        \\    let r10 = [1, *other, 2]
        \\    let r11 = Int64(3.14)
        \\    let r12 = Rune(65)
        \\    let r13 = x is ?Int64
        \\    let r14 = x as Box<Int64>
        \\    let r15 = This.create()
        \\    (a, _) = (1, 2)
        \\    x >>= 2
        \\    x++
        \\    a
        \\    (b, c) = (1, 2)
        \\}
        \\
    ;
    var res = try parseAndVerify(gpa, src);
    defer res.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 0), res.errors.items.len);
    try std.testing.expect(res.root.hasKind(.block_comment));
    try std.testing.expect(res.root.hasKind(.range_expr));
    try std.testing.expect(res.root.hasKind(.coalescing));
    try std.testing.expect(res.root.hasKind(.rshift_assign));
    try std.testing.expect(res.root.hasKind(.inc_or_dec_expr));
    try std.testing.expect(res.root.hasKind(.type_conv_expr));
    try std.testing.expect(res.root.hasKind(.is_expr));
    try std.testing.expect(res.root.hasKind(.as_expr));
    try std.testing.expect(res.root.hasKind(.optional_expr));
    try std.testing.expect(res.root.hasKind(.trailing_closure_expr));
    try std.testing.expect(res.root.hasKind(.assign_expr));
}

test "非结合比较、非结合赋值、非结合区间与非法后缀自增报告预期错误" {
    const gpa = std.testing.allocator;

    const cases = [_]struct { src: []const u8, code: ParseErrorCode }{
        .{ .src = "func f() { let x = a < b < c }", .code = .non_associative_comparison },
        .{ .src = "func f() { let x = a == b == c }", .code = .non_associative_comparison },
        .{ .src = "func f() { a = b = 0 }", .code = .non_associative_assignment },
        .{ .src = "func f() { a++-- }", .code = .non_associative_operator },
        .{ .src = "func f() { 1..2..3 }", .code = .non_associative_operator },
    };
    for (cases) |c| {
        var res = try parseAndVerify(gpa, c.src);
        defer res.deinit(gpa);
        try std.testing.expect(res.errors.items.len >= 1);
        try std.testing.expectEqual(c.code, res.errors.items[0].code);
    }
}

test "控制流、模式匹配、异常与代数效应、并发与条件表达式边界" {
    const gpa = std.testing.allocator;
    // 源码含 `perform`、`handle`、`resume`、`throwing`，需启用 `hw/effect:1.0` 才是关键字。
    const effect_set = try expectFeatureSet("hw/effect:1.0");
    const src =
        \\func flow(opt: ?Int64, optBool: ?Bool, public: Int64) {
        \\    if (optBool ?? false) {
        \\        let x = public
        \\    }
        \\    if (x |> isValid) {
        \\        let y = 1
        \\    }
        \\    if (({ => let tmp = 1; tmp })() == 1) {
        \\        let z = 1
        \\    }
        \\    if (Int64(f { 1 }) > 0) {
        \\        let w = 1
        \\    }
        \\    if (let Some(v) <- opt && v > 0) {
        \\        let x = public + v
        \\    } else {
        \\        return
        \\    }
        \\    while (let Some(n) <- opt) {
        \\        break
        \\    }
        \\    do {
        \\        continue
        \\    } while (false)
        \\    for ((k, v) in items where k > 0) {
        \\        _ = v
        \\    }
        \\    match (opt) {
        \\        case Some(1) | Some(-2) where true =>
        \\            let a = 1
        \\            a + 1
        \\        case Option
        \\        <Int64>.Some(x) => x
        \\        case () => return
        \\        case x: Int64 => x
        \\        case _ => 0
        \\    }
        \\    match {
        \\        case true => 1
        \\        case _ => 2
        \\    }
        \\    try (f: File = open(), g = open()) {
        \\        let r = perform Ask(1)
        \\        unsafe { _ = r }
        \\    } catch (e: IOError | NetError) {
        \\        throw e
        \\    } handle (cmd: Ask) {
        \\        resume cmd with 42
        \\        resume cmd throwing err
        \\    } finally {
        \\        spawn {
        \\            synchronized (mtx) { () }
        \\        }
        \\    }
        \\}
        \\
    ;
    var res = try parseAndVerifyWithFeatures(gpa, src, effect_set);
    defer res.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 0), res.errors.items.len);
    try std.testing.expect(res.root.hasKind(.if_expr));
    try std.testing.expect(res.root.hasKind(.let_pattern_destructor));
    try std.testing.expect(res.root.hasKind(.while_expr));
    try std.testing.expect(res.root.hasKind(.do_while_expr));
    try std.testing.expect(res.root.hasKind(.for_in_expr));
    try std.testing.expect(res.root.hasKind(.match_expr));
    try std.testing.expect(res.root.hasKind(.match_case));
    try std.testing.expect(res.root.hasKind(.match_case_other));
    try std.testing.expect(res.root.hasKind(.pattern_guard));
    try std.testing.expect(res.root.hasKind(.const_pattern));
    try std.testing.expect(res.root.hasKind(.unit_literal));
    try std.testing.expect(res.root.hasKind(.try_expr));
    try std.testing.expect(res.root.hasKind(.resource_spec));
    try std.testing.expect(res.root.hasKind(.catch_clause));
    try std.testing.expect(res.root.hasKind(.except_type_pattern));
    try std.testing.expect(res.root.hasKind(.handle_clause));
    try std.testing.expect(res.root.hasKind(.command_type_pattern));
    try std.testing.expect(res.root.hasKind(.finally_clause));
    try std.testing.expect(res.root.hasKind(.perform_expr));
    try std.testing.expect(res.root.hasKind(.resume_expr));
    try std.testing.expect(res.root.hasKind(.spawn_expr));
    try std.testing.expect(res.root.hasKind(.synchronized_expr));
    try std.testing.expect(res.root.hasKind(.unsafe_expr));
}

/// 解析 feature 列表文本，返回启用总表；列表非法或校验失败时终止测试。
fn expectFeatureSet(text: []const u8) !common.features.FeatureSet {
    return common.features.resolveListOrError(text) catch error.UnexpectedFeatureOutcome;
}

/// 返回让内置注解 `name` 生效的 feature 总表；无条件注解返回默认总表。
fn featureSetForAnnotation(name: []const u8) !common.features.FeatureSet {
    var set = common.features.default_set;
    if (common.annotation.requiredFeature(name)) |required| set.insert(required);
    return set;
}

test "默认启用表下代数效应关键字按标识符解析，不产生效应节点" {
    const gpa = std.testing.allocator;

    var perform_res = try parseAndVerify(gpa, "func f(): Unit { perform Ask(1) }");
    defer perform_res.deinit(gpa);
    try std.testing.expect(!perform_res.root.hasKind(.perform_expr));

    var handle_res = try parseAndVerify(gpa,
        \\func f() {
        \\    try {
        \\        let x = 1
        \\    } catch (e: Exception) {
        \\    } handle (cmd: Ask) {
        \\        resume cmd with 42
        \\    }
        \\}
    );
    defer handle_res.deinit(gpa);
    try std.testing.expect(!handle_res.root.hasKind(.handle_clause));
    try std.testing.expect(!handle_res.root.hasKind(.resume_expr));
}

test "启用 hw/effect:1.0 后同一源码产生代数效应节点" {
    const gpa = std.testing.allocator;
    const effect_set = try expectFeatureSet("hw/effect:1.0");

    var perform_res = try parseAndVerifyWithFeatures(gpa, "func f(): Unit { perform Ask(1) }", effect_set);
    defer perform_res.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), perform_res.errors.items.len);
    try std.testing.expect(perform_res.root.hasKind(.perform_expr));

    var handle_res = try parseAndVerifyWithFeatures(gpa,
        \\func f() {
        \\    try {
        \\        let x = 1
        \\    } catch (e: Exception) {
        \\    } handle (cmd: Ask) {
        \\        resume cmd with 42
        \\    }
        \\}
    , effect_set);
    defer handle_res.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), handle_res.errors.items.len);
    try std.testing.expect(handle_res.root.hasKind(.handle_clause));
    try std.testing.expect(handle_res.root.hasKind(.resume_expr));
}

test "字符串插值的二次词法分析沿用解析器的 lexer 部分表" {
    const gpa = std.testing.allocator;
    const src =
        \\func f() {
        \\    let s = "${perform Cmd()}"
        \\}
    ;

    var default_res = try parseAndVerify(gpa, src);
    defer default_res.deinit(gpa);
    try std.testing.expect(default_res.root.hasKind(.str_interpolation_expr));
    try std.testing.expect(!default_res.root.hasKind(.perform_expr));

    const effect_set = try expectFeatureSet("hw/effect:1.0");
    var effect_res = try parseAndVerifyWithFeatures(gpa, src, effect_set);
    defer effect_res.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), effect_res.errors.items.len);
    try std.testing.expect(effect_res.root.hasKind(.str_interpolation_expr));
    try std.testing.expect(effect_res.root.hasKind(.perform_expr));
}

test "quote 表达式：转义、插值边界、token_part 干净切分与错误校验" {
    const gpa = std.testing.allocator;
    const src =
        \\func testQuote() {
        \\    let q1 = quote(2 + $x + $(y + 1))
        \\    let q2 = quote(\( \) \$ \@ \$x \$(a + b))
        \\    let q3 = quote(quote(x))
        \\    let q4 = quote($(quote($t)))
        \\    let q5 = quote(@PlusOne($x) + a >> b >= c ?? d)
        \\    let q6 = quote(
        \\        var a = 3
        \\        var b = 4
        \\    )
        \\}
        \\
    ;
    var res = try parseAndVerify(gpa, src);
    defer res.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 0), res.errors.items.len);
    try std.testing.expectEqual(@as(usize, 7), res.root.countKind(.quote_expr));
    try std.testing.expect(res.root.hasKind(.token_part));
    try std.testing.expect(res.root.hasKind(.quote_interpolation));
    try std.testing.expect(res.root.hasKind(.rshift));
    try std.testing.expect(res.root.hasKind(.greater_equal));
    try std.testing.expect(res.root.hasKind(.coalescing));

    // token_part 不吞入尾随注释与换行
    {
        const s = "let q = quote(a /* c */\n$x)";
        var r = try parseAndVerify(gpa, s);
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 0), r.errors.items.len);
        const tp = r.root.findFirst(.token_part).?;
        const tp_txt = try tp.reconstruct(gpa, s);
        defer gpa.free(tp_txt);
        try std.testing.expectEqualStrings("a", tp_txt);
        const qi = r.root.findFirst(.quote_interpolation).?;
        const qi_txt = try qi.reconstruct(gpa, s);
        defer gpa.free(qi_txt);
        try std.testing.expectEqualStrings(" /* c */\n$x", qi_txt);
    }

    // quote 语法错误边界（未转义孤立 $、不匹配括号、quote 后换行、非紧邻反斜杠）
    for ([_][]const u8{
        "let q = quote(1 + $ + 2)",
        "let q = quote(()",
        "let q = quote\n(1)",
        "let q = quote(\\ )",
    }) |bad_src| {
        var bad = try parseAndVerify(gpa, bad_src);
        defer bad.deinit(gpa);
        try std.testing.expect(bad.errors.items.len >= 1);
    }

    // 面向分析平台的宽松建树：空 quote() 与 $(...) 内任意表达式正常构建 CST
    for ([_][]const u8{
        "let q = quote()",
        "let q = quote($(return 1))",
        "let q = quote($(try {} finally {}))",
    }) |relaxed_src| {
        var r = try parseAndVerify(gpa, relaxed_src);
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 0), r.errors.items.len);
        try std.testing.expect(r.root.hasKind(.quote_expr));
    }

    // quote 后换行且缺少 `(` 只报一次错误
    {
        var bad = try parseAndVerify(gpa, "func f() { let q = quote\nfoo }");
        defer bad.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 1), bad.errors.items.len);
    }
}

test "宏调用、自定义注解、内置注解、参数宏、枚举构造器宏与 @IfAvailable" {
    const gpa = std.testing.allocator;
    const src =
        \\@Deprecated["old", strict: true]
        \\@!CustomAnno[key: "v"]
        \\@Outer[a + \[1\]]
        \\@Inner
        \\public class S {
        \\    func f(@ParamMacro x: Int64, @Deprecated["old"] @MyAnno y: Int64, @!ParamAnno[1] z: Int64) {
        \\        let a = @Twice(1 + \( + 2)
        \\        let b = @sourceLine()
        \\        let c = @M1 @M2(1)
        \\        let d = @M[\]](1 + 2) + 3
        \\        @M[\[] let e = 1
        \\        let g = @IfAvailable(arg: v, { => 1 }, { => 2 })
        \\    }
        \\}
        \\enum E {
        \\    | @MyAnno Red
        \\    | @Deprecated["old"] @MyMacro Green(Int64)
        \\    | Blue
        \\}
        \\
    ;
    var res = try parseAndVerify(gpa, src);
    defer res.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 0), res.errors.items.len);
    try std.testing.expect(res.root.hasKind(.annotation));
    try std.testing.expect(res.root.hasKind(.macro_expand_decl));
    try std.testing.expect(res.root.hasKind(.macro_expand_param));
    try std.testing.expect(res.root.hasKind(.macro_expand_expr));
    try std.testing.expect(res.root.hasKind(.macro_attributes));
    try std.testing.expect(res.root.hasKind(.macro_input));
    try std.testing.expect(res.root.hasKind(.if_available_expr));
    try std.testing.expectEqual(@as(usize, 3), res.root.countKind(.enum_constructor));
}

test "内置注解表与内部类型写法全部进入 CST" {
    const gpa = std.testing.allocator;

    // 每个内置注解名在启用其所需 feature 后都按 annotation 节点归属声明，不会退化为宏展开
    for (common.annotation.names) |name| {
        const src = try std.fmt.allocPrint(gpa, "@{s}[arg]\nfunc f(): Unit {{}}\n", .{name});
        defer gpa.free(src);
        const set = try featureSetForAnnotation(name);
        var res = try parseAndVerifyWithFeatures(gpa, src, set);
        defer res.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 0), res.errors.items.len);
        try std.testing.expectEqual(@as(usize, 0), res.root.countKind(.macro_expand_decl));
        const func = res.root.findFirst(.func_decl).?;
        try std.testing.expectEqual(@as(usize, 1), func.countKind(.annotation));
    }

    // 内部类型与不安全上下文写法：RawArray/CPointer/CFunc/VArray/CString/CType/This/foreign/unsafe
    const src =
        \\@Intrinsic
        \\func sizeOfType<T>(): UIntNative where T <: CType
        \\
        \\@FastNative
        \\foreign func malloc(size: UIntNative): CPointer<Unit>
        \\
        \\@CallingConv[c]
        \\@ForeignName["cj_named"]
        \\foreign func named(size: UIntNative): CPointer<Unit>
        \\
        \\@C
        \\struct ParseRes {
        \\    let node: CPointer<UInt8> = CPointer<UInt8>()
        \\}
        \\
        \\foreign {
        \\    @C
        \\    func cFn(p: CPointer<Int64>): CFunc<(Int64) -> Unit>
        \\}
        \\
        \\@When[os == "Linux"]
        \\@Frozen
        \\public func platform(): Unit {}
        \\
        \\@OverflowWrapping
        \\func ow(x: Int8): Int8 { x + x }
        \\
        \\@OverflowThrowing
        \\func ot(x: Int8): Int8 { x + x }
        \\
        \\@OverflowSaturating
        \\func osat(x: Int8): Int8 { x + x }
        \\
        \\func useInternals(
        \\    arr: RawArray<Int64>,
        \\    p: CPointer<Int64>,
        \\    v: VArray<Int64, $2>,
        \\    s: CString,
        \\    t: CType,
        \\    f: CFunc<(CString, Bool) -> Int8>,
        \\): This {
        \\    unsafe { return arr[0] }
        \\}
        \\
    ;
    var res = try parseAndVerify(gpa, src);
    defer res.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), res.errors.items.len);
    try std.testing.expect(res.root.hasKind(.varray_type));
    try std.testing.expect(res.root.hasKind(.foreign_block));
    try std.testing.expect(res.root.hasKind(.unsafe_expr));
    try std.testing.expect(res.root.hasKind(.this_type));
    try std.testing.expectEqual(@as(usize, 0), res.root.countKind(.macro_expand_decl));
    try std.testing.expectEqual(@as(usize, 3), res.root.countKind(.foreign_decl));
}

test "点分路径注解按宏调用解析，只有单段内置名归属声明" {
    const gpa = std.testing.allocator;
    const src =
        \\@pkg.When[false]
        \\class A {}
        \\
        \\@When[debug]
        \\class B {}
        \\
        \\@`When`[false]
        \\class C {}
        \\
    ;
    var res = try parseAndVerify(gpa, src);
    defer res.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), res.errors.items.len);
    // 点分路径与反引号标识符都是宏调用，只有单段 `@When` 归属声明。
    try std.testing.expectEqual(@as(usize, 2), res.root.countKind(.macro_expand_decl));
    try std.testing.expectEqual(@as(usize, 1), res.root.countKind(.annotation));
}

test "默认总表下 Java 与 ObjC 注解不按内置注解解析" {
    const gpa = std.testing.allocator;
    const src =
        \\@Java[Pack: "p", Name: "A"]
        \\class A {}
        \\
        \\@ObjC
        \\class B {}
        \\
    ;
    var res = try parseAndVerify(gpa, src);
    defer res.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), res.errors.items.len);
    try std.testing.expectEqual(@as(usize, 2), res.root.countKind(.macro_expand_decl));
    try std.testing.expectEqual(@as(usize, 0), res.root.countKind(.annotation));
}

test "启用 cjmp/java:1.0 后 Java 组按内置注解解析且 ObjC 组仍不生效" {
    const gpa = std.testing.allocator;
    const java_set = try expectFeatureSet("cjmp/java:1.0");
    const src =
        \\@Java[Pack: "p", Name: "A"]
        \\class A {}
        \\
        \\@JavaMirror[Java: A]
        \\class M {}
        \\
        \\@ObjC
        \\class B {}
        \\
    ;
    var res = try parseAndVerifyWithFeatures(gpa, src, java_set);
    defer res.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), res.errors.items.len);
    // 仅 @ObjC 退化为声明位置宏调用，Java 组两个注解均归属声明。
    try std.testing.expectEqual(@as(usize, 1), res.root.countKind(.macro_expand_decl));
    try std.testing.expectEqual(@as(usize, 2), res.root.countKind(.annotation));
}

test "启用 cjmp/objc:1.0 后 ObjC 组按内置注解解析且 Java 组仍不生效" {
    const gpa = std.testing.allocator;
    const objc_set = try expectFeatureSet("cjmp/objc:1.0");
    const src =
        \\@ObjC
        \\class A {}
        \\
        \\@ObjCOptional
        \\class B {}
        \\
        \\@Java[Pack: "p", Name: "C"]
        \\class C {}
        \\
    ;
    var res = try parseAndVerifyWithFeatures(gpa, src, objc_set);
    defer res.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), res.errors.items.len);
    try std.testing.expectEqual(@as(usize, 1), res.root.countKind(.macro_expand_decl));
    try std.testing.expectEqual(@as(usize, 2), res.root.countKind(.annotation));
}

test "opencj/global_embed_api 不改变注解识别结果" {
    const gpa = std.testing.allocator;
    const embed_set = try expectFeatureSet("opencj/global_embed_api");
    const src =
        \\@Java[Pack: "p", Name: "A"]
        \\class A {}
        \\
    ;
    var res = try parseAndVerifyWithFeatures(gpa, src, embed_set);
    defer res.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), res.errors.items.len);
    try std.testing.expectEqual(@as(usize, 1), res.root.countKind(.macro_expand_decl));
    try std.testing.expectEqual(@as(usize, 0), res.root.countKind(.annotation));
}

test "声明消歧：上下文关键字主构造器、const 消歧、块内上下文关键字与非法前置修饰符防自递归" {
    const gpa = std.testing.allocator;
    const src =
        \\const public = 1
        \\const open: Int64 = 2
        \\class open {
        \\    open() {}
        \\    const Box(x) = Box(1)
        \\    const common func helper(): Int64 { 0 }
        \\}
        \\struct common {
        \\    common(let x: Int64) {}
        \\}
        \\func locals() {
        \\    let open = 1
        \\    let public = 2
        \\    let common = 3
        \\    open
        \\    let x = public
        \\    public
        \\    func inner() {}
        \\    common
        \\    var y = 4
        \\}
        \\
    ;
    var res = try parseAndVerify(gpa, src);
    defer res.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 0), res.errors.items.len);
    try std.testing.expectEqual(@as(usize, 2), res.root.countKind(.primary_ctor_decl));

    // 非法位置：修饰符与声明类别不相容、局部类型声明、声明项之后的导入
    {
        const misplaced =
            \\public foreign func foo(): Unit
            \\public main() {
            \\    class LocalClass {
            \\        const X: Int64 = 1
            \\        func inner() { func nested() {} }
            \\    }
            \\    match (x) {}
            \\    try { 1 }
            \\}
            \\import std.{ a.{b} }
            \\import std.{}
            \\
        ;
        var r = try parseAndVerify(gpa, misplaced);
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 7), r.errors.items.len);
        var position_errors: usize = 0;
        for (r.errors.items) |e| {
            if (e.code == ParseErrorCode.invalid_declaration_position) position_errors += 1;
        }
        try std.testing.expectEqual(@as(usize, 3), position_errors);
        try std.testing.expectEqual(@as(usize, 3), r.root.countKind(.error_node));
        try std.testing.expect(r.root.hasKind(.foreign_decl));
        try std.testing.expect(r.root.hasKind(.class_decl));
        try std.testing.expect(r.root.hasKind(.match_expr));
        try std.testing.expect(r.root.hasKind(.try_expr));
        try std.testing.expectEqual(@as(usize, 2), r.root.countKind(.import_spec));
    }
}

test "单行与多行字符串插值展开、转义跳过与未闭合插值无损防御" {
    const gpa = std.testing.allocator;
    const src =
        \\let s1 = "hello ${name}, sum=${let t = 1; t + 2} \${escaped}"
        \\let s2 = """
        \\line1 ${a + b}
        \\line2 ${
        \\    let k = "inner ${c}"
        \\    k
        \\}
        \\"""
        \\let s3 = "plain string without interp"
        \\
    ;
    var res = try parseAndVerify(gpa, src);
    defer res.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 0), res.errors.items.len);
    try std.testing.expectEqual(@as(usize, 3), res.root.countKind(.str_interpolation_expr));
    try std.testing.expect(res.root.hasKind(.string_content));
    try std.testing.expect(res.root.hasKind(.interpolation_expr));
    try std.testing.expect(res.root.hasKind(.string_literal));

    // 外部传入畸形未闭合插值 .string_literal 保持严格无损不重复发射前段
    {
        const raw = "\"a${b\"";
        const toks = [_]common.Token{
            .{ .tag = .string_literal, .span = .{ .start = 0, .end = @intCast(raw.len) } },
            .{ .tag = .end, .span = .{ .start = @intCast(raw.len), .end = @intCast(raw.len) } },
        };
        var r = try parseTokensAndVerify(gpa, raw, &toks, true);
        defer r.deinit(gpa);
        try std.testing.expect(r.errors.items.len >= 1);
    }
}

test "J 字符串在表达式、模式与默认值位置与普通字符串同等接受" {
    const gpa = std.testing.allocator;
    const src =
        \\let a = J"x"
        \\let b = J"a{b}c"
        \\let c = J""
        \\func f(s: String = J"d"): String { J"e" }
        \\func g(x: String) {
        \\    match (x) {
        \\        case J"p" => 1
        \\        case J"${q}" => 2
        \\        case _ => 3
        \\    }
        \\}
        \\
    ;
    var res = try parseAndVerify(gpa, src);
    defer res.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 0), res.errors.items.len);
    // `J"..."` 永远是单个叶子（`countKind` 不计 token 叶子，这里用 `hasKind` 判定），
    // 不会展开为 `str_interpolation_expr`
    try std.testing.expect(res.root.hasKind(.jstring_literal));
    try std.testing.expectEqual(@as(usize, 2), res.root.countKind(.const_pattern));
    try std.testing.expectEqual(@as(usize, 0), res.root.countKind(.str_interpolation_expr));
}

test "wrap_node 安全性、极端递归、畸形 span、base_offset 饱和与 OOM 恢复" {
    const gpa = std.testing.allocator;

    // 缺失左操作数紧接中缀/后缀/条件运算符绝不触发 wrap_node 崩溃
    for ([_][]const u8{
        "func f() { + 1 }",
        "func f() { * 2 }",
        "func f() { .a }",
        "func f() { ++ }",
        "func f() { ?.(a) }",
        "func f() { ?(1) }",
        "func f() { ?[0] }",
        "func f() { ?{ 1 } }",
        "let x = + 1",
        "let x = ( + 1)",
        "func f() { a + * b }",
        "func f() { - ++ }",
        "func f() { if (&& a) {} }",
        "func f() { if (|| a) {} }",
        "func f() { if (a || && b) {} }",
        "let x: Array<> = []",
        "class A<> {}",
        "func f(x: (Foo<Int64), y: () -> Int64) {}",
    }) |bad_src| {
        var r = try parseAndVerify(gpa, bad_src);
        defer r.deinit(gpa);
        try std.testing.expect(r.errors.items.len >= 1);
    }

    // 空源码、仅空白无 tokens、乱序/越界 span 均保持单调无损不崩溃
    {
        var r1 = try parseTokensAndVerify(gpa, "", &.{}, true);
        defer r1.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 0), r1.errors.items.len);

        var r2 = try parseTokensAndVerify(gpa, "   \t ", &.{}, true);
        defer r2.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 0), r2.errors.items.len);

        const bad_tokens = [_]common.Token{
            .{ .tag = .kw_let, .span = .{ .start = 100, .end = 50 } },
            .{ .tag = .illegal, .span = .{ .start = 0, .end = 999 } },
        };
        var r3 = try parseTokensAndVerify(gpa, "abc", &bad_tokens, true);
        defer r3.deinit(gpa);
        try std.testing.expect(r3.errors.items.len >= 1);
    }

    // 无 .end 结尾的未闭合定界符正确报告 unclosed_delimiter
    {
        const raw = "quote(a";
        const toks = [_]common.Token{
            .{ .tag = .kw_quote, .span = .{ .start = 0, .end = 5 } },
            .{ .tag = .l_paren, .span = .{ .start = 5, .end = 6 } },
            .{ .tag = .identifier, .span = .{ .start = 6, .end = 7 } },
        };
        var r = try parseTokensAndVerify(gpa, raw, &toks, true);
        defer r.deinit(gpa);
        try std.testing.expect(r.errors.items.len >= 1);
    }

    // base_offset 极大时不触发 u32 溢出崩溃
    {
        const raw = "let x = 1";
        var tok_list: std.ArrayList(common.Token) = .empty;
        defer tok_list.deinit(gpa);
        var lex = try lexer.Lexer.new(raw);
        while (true) {
            const tok = try lex.gen();
            try tok_list.append(gpa, tok);
            if (tok.tag == .end) break;
        }
        var p = Parser.new(gpa, raw, tok_list.items);
        defer p.deinit();
        p.base_offset = std.math.maxInt(u32);
        try p.parse();
    }

    // 超深括号 + 尾随闭包、超长前缀负号、超长 else if 均安全触发 recursive_depth_limit 且不无限循环
    {
        var b1: std.ArrayList(u8) = .empty;
        defer b1.deinit(gpa);
        try b1.appendSlice(gpa, "let x = ");
        for (0..255) |_| try b1.append(gpa, '(');
        try b1.appendSlice(gpa, "a { 1 }");
        for (0..255) |_| try b1.append(gpa, ')');
        var r = try parseAndVerify(gpa, b1.items);
        defer r.deinit(gpa);
        try std.testing.expect(r.errors.items.len >= 1);
    }
    {
        var b2: std.ArrayList(u8) = .empty;
        defer b2.deinit(gpa);
        try b2.appendSlice(gpa, "let x = ");
        for (0..400) |_| try b2.append(gpa, '-');
        try b2.append(gpa, '1');
        var r = try parseAndVerify(gpa, b2.items);
        defer r.deinit(gpa);
        try std.testing.expect(r.errors.items.len >= 1);
    }
    {
        var b3: std.ArrayList(u8) = .empty;
        defer b3.deinit(gpa);
        try b3.appendSlice(gpa, "func f() { if (a) {} ");
        for (0..300) |_| try b3.appendSlice(gpa, "else if (a) {} ");
        try b3.append(gpa, '}');
        var r = try parseAndVerify(gpa, b3.items);
        defer r.deinit(gpa);
        try std.testing.expect(r.errors.items.len >= 1);
    }

    // 分配失败（OOM）无泄漏且保持状态可安全重试
    {
        const raw = "func f(a: Int64): Int64 { a + 1 }";
        var tok_list: std.ArrayList(common.Token) = .empty;
        defer tok_list.deinit(gpa);
        var lex = try lexer.Lexer.new(raw);
        while (true) {
            const tok = try lex.gen();
            try tok_list.append(gpa, tok);
            if (tok.tag == .end) break;
        }
        try std.testing.checkAllAllocationFailures(gpa, struct {
            /// 在受限分配器下完整运行一次 `Parser.parse()`。
            fn run(alloc: std.mem.Allocator, src: []const u8, toks: []const common.Token) !void {
                var p = Parser.new(alloc, src, toks);
                defer p.deinit();
                try p.parse();
            }
        }.run, .{ raw, tok_list.items });
    }
}

test "精确树形校验：wrap_node 不误抓 Trivia、优先级与结合性、点分路径平铺" {
    const gpa = std.testing.allocator;

    {
        var res = try parseAndVerify(gpa, "func f() { a /* c */ + b }");
        defer res.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 0), res.errors.items.len);
        const bin = res.root.findFirst(.binary_expr).?;
        try std.testing.expect(bin.children.items.len >= 3);
        try std.testing.expect(bin.children.items[0] == .node);
        try std.testing.expectEqual(SyntaxKind.path_expr, bin.children.items[0].node.kind);
        try std.testing.expectEqual(@as(?SyntaxKind, .add), bin.firstDirectOperator());
    }
    {
        var res = try parseAndVerify(gpa, "func f() { a ** b ** c }");
        defer res.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 0), res.errors.items.len);
        const outer = res.root.findFirst(.binary_expr).?;
        try std.testing.expectEqual(@as(?SyntaxKind, .exp), outer.firstDirectOperator());
        try std.testing.expectEqual(SyntaxKind.path_expr, outer.nthChildNode(0).?.kind);
        try std.testing.expectEqual(SyntaxKind.binary_expr, outer.nthChildNode(1).?.kind);
    }
    {
        var res = try parseAndVerify(gpa, "func f() { a ?? b ?? c }");
        defer res.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 0), res.errors.items.len);
        const outer = res.root.findFirst(.binary_expr).?;
        try std.testing.expectEqual(@as(?SyntaxKind, .coalescing), outer.firstDirectOperator());
        try std.testing.expectEqual(SyntaxKind.path_expr, outer.nthChildNode(0).?.kind);
        try std.testing.expectEqual(SyntaxKind.binary_expr, outer.nthChildNode(1).?.kind);
    }
    {
        var res = try parseAndVerify(gpa, "func f() { a |> b |> c }");
        defer res.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 0), res.errors.items.len);
        const outer = res.root.findFirst(.binary_expr).?;
        try std.testing.expectEqual(@as(?SyntaxKind, .pipeline), outer.firstDirectOperator());
        try std.testing.expectEqual(SyntaxKind.binary_expr, outer.nthChildNode(0).?.kind);
        try std.testing.expectEqual(SyntaxKind.path_expr, outer.nthChildNode(1).?.kind);
    }
    {
        var res = try parseAndVerify(gpa, "func f() { a < b == c & d ^ e | g }");
        defer res.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 0), res.errors.items.len);
        const bit_or = res.root.findFirst(.binary_expr).?;
        try std.testing.expectEqual(@as(?SyntaxKind, .bit_or), bit_or.firstDirectOperator());
        const bit_xor = bit_or.nthChildNode(0).?;
        try std.testing.expectEqual(@as(?SyntaxKind, .bit_xor), bit_xor.firstDirectOperator());
        const bit_and = bit_xor.nthChildNode(0).?;
        try std.testing.expectEqual(@as(?SyntaxKind, .bit_and), bit_and.firstDirectOperator());
        const eq = bit_and.nthChildNode(0).?;
        try std.testing.expectEqual(@as(?SyntaxKind, .equal), eq.firstDirectOperator());
        const lt = eq.nthChildNode(0).?;
        try std.testing.expectEqual(@as(?SyntaxKind, .less), lt.firstDirectOperator());
    }
    {
        var res = try parseAndVerify(gpa, "func f() { a.b.c }");
        defer res.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 0), res.errors.items.len);
        try std.testing.expectEqual(@as(usize, 1), res.root.countKind(.path_expr));
        const path = res.root.findFirst(.path_expr).?;
        try std.testing.expectEqual(@as(usize, 3), path.countKind(.path_segment));
    }
    {
        var res = try parseAndVerify(gpa, "func f() { g().b.c }");
        defer res.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 0), res.errors.items.len);
        const outer_path = res.root.findFirst(.path_expr).?;
        const seg0 = outer_path.nthChildNode(0).?;
        try std.testing.expectEqual(SyntaxKind.path_segment, seg0.kind);
        try std.testing.expectEqual(SyntaxKind.call_expr, seg0.nthChildNode(0).?.kind);
        try std.testing.expectEqual(SyntaxKind.path_segment, outer_path.nthChildNode(1).?.kind);
        try std.testing.expectEqual(SyntaxKind.path_segment, outer_path.nthChildNode(2).?.kind);
    }
}

test "禁止跨行连接的表达式、新行一元负号、带注解 lambda 与尾随闭包边界" {
    const gpa = std.testing.allocator;

    {
        const src =
            \\func f() {
            \\    a
            \\    (b, c) = (1, 2)
            \\    foo()
            \\    [1, 2]
            \\    doSomething()
            \\    -1
            \\    return
            \\    42
            \\}
            \\
        ;
        var res = try parseAndVerify(gpa, src);
        defer res.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 0), res.errors.items.len);
        // 换行后 `-` 不续接表达式，`-1` 单独成一条一元表达式语句；`return` 与 `42` 仍按最长匹配连接
        try std.testing.expectEqual(@as(usize, 7), res.root.countKind(.expression_statement));
        try std.testing.expectEqual(@as(usize, 2), res.root.countKind(.call_expr));
        try std.testing.expectEqual(@as(usize, 0), res.root.countKind(.subscript_expr));
        try std.testing.expectEqual(@as(usize, 1), res.root.countKind(.unary_expr));
        try std.testing.expectEqual(@as(usize, 0), res.root.countKind(.binary_expr));
        try std.testing.expectEqual(@as(usize, 1), res.root.countKind(.return_expr));
    }

    // 一元负号后换行报错
    {
        var res = try parseAndVerify(gpa, "func f() {\n    -\n    1\n}");
        defer res.deinit(gpa);
        try std.testing.expect(res.errors.items.len >= 1);
    }

    // lambdaHasArrow 不被 `<` 配嵌套 match 误判
    {
        const src =
            \\func f() {
            \\    foo {
            \\        let k = a < b
            \\        match {
            \\            case c > d => 1
            \\            case _ => 0
            \\        }
            \\    }
            \\}
            \\
        ;
        var res = try parseAndVerify(gpa, src);
        defer res.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 0), res.errors.items.len);
    }

    // 带注解 lambda、带注解尾随闭包、late 宏、表达式宏体与泛型优先消歧
    {
        const src =
            \\public late macro FindType(varDecl: VarDecl) {}
            \\public macro Id(x: Tokens): Tokens = quote($x)
            \\func open(public: Int64, get: Int64) {
            \\    let sealed = public + get
            \\    let fn1 = @OverflowWrapping { x => x + 1 }
            \\    let fn2 = foo @OverflowWrapping { x => x + 1 }
            \\    let g = (c < d, e > (f))
            \\    unsafe { inner() }
            \\    _ = sealed
            \\    _ = fn1
            \\    _ = fn2
            \\    _ = g
            \\}
            \\
        ;
        var res = try parseAndVerify(gpa, src);
        defer res.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 0), res.errors.items.len);
        try std.testing.expectEqual(@as(usize, 2), res.root.countKind(.macro_decl));
        try std.testing.expect(res.root.hasKind(.annotation));
        try std.testing.expect(res.root.hasKind(.lambda_expr));
        try std.testing.expect(res.root.hasKind(.trailing_closure_expr));
        try std.testing.expect(res.root.hasKind(.type_argument_list));
        try std.testing.expect(res.root.hasKind(.unsafe_expr));
    }

    // 非尾随带注解 lambda 省略 `=>` 报错
    {
        var bad = try parseAndVerify(gpa, "let fn1 = @OverflowWrapping { 1 + 2 }");
        defer bad.deinit(gpa);
        try std.testing.expect(bad.errors.items.len >= 1);
    }
}

test "换行后的 `-` 与 `?` 不续接表达式" {
    const gpa = std.testing.allocator;

    // `if` 自身的块结束后，下一行 `-1` 是新的一元表达式语句而非减法
    var if_case = try parseAndVerify(gpa, "func f() {\n    if (true) { 1 }\n    -1\n}\n");
    defer if_case.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), if_case.errors.items.len);
    // `if` 块内的 `1`、`if` 表达式语句与 `-1` 共计三条
    try std.testing.expectEqual(@as(usize, 3), if_case.root.countKind(.expression_statement));
    try std.testing.expectEqual(@as(usize, 0), if_case.root.countKind(.binary_expr));
    try std.testing.expectEqual(@as(usize, 1), if_case.root.countKind(.unary_expr));

    // `a` 与 `-1` 各成一条语句，不组成减法
    var path_case = try parseAndVerify(gpa, "func f() {\n    a\n    -1\n}\n");
    defer path_case.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), path_case.errors.items.len);
    try std.testing.expectEqual(@as(usize, 2), path_case.root.countKind(.expression_statement));
    try std.testing.expectEqual(@as(usize, 0), path_case.root.countKind(.binary_expr));
    try std.testing.expectEqual(@as(usize, 1), path_case.root.countKind(.unary_expr));

    // `??` 也不跨行续接；`?? b` 不是合法语句起始，仅报告语句内部的表达式错误
    var coalescing = try parseAndVerify(gpa, "func f() {\n    a\n    ?? b\n}\n");
    defer coalescing.deinit(gpa);
    try std.testing.expect(coalescing.errors.items.len >= 1);
    try std.testing.expectEqual(@as(usize, 0), coalescing.root.countKind(.binary_expr));
}

test "LSP 编辑态错误恢复：点号补全、漏逗号、未闭合定界符与新行声明零误吞" {
    const gpa = std.testing.allocator;

    // 1. 点号补全后紧跟局部声明与带修饰符声明，零外层 Token 被吞
    {
        const src =
            \\func f() {
            \\    obj.
            \\    let x = 1
            \\    return x
            \\}
            \\
        ;
        var r = try parseAndVerify(gpa, src);
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 1), r.errors.items.len);
        try std.testing.expectEqual(@as(usize, 1), r.root.countKind(.var_decl));
        try std.testing.expectEqual(@as(usize, 1), r.root.countKind(.return_expr));
    }
    {
        const src =
            \\import std.
            \\public class A {
            \\    func m() {
            \\        this.
            \\    }
            \\    public func g() {}
            \\}
            \\
        ;
        var r = try parseAndVerify(gpa, src);
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 2), r.errors.items.len);
        try std.testing.expectEqual(@as(usize, 1), r.root.countKind(.import_spec));
        try std.testing.expectEqual(@as(usize, 1), r.root.countKind(.class_decl));
        try std.testing.expectEqual(@as(usize, 2), r.root.countKind(.func_decl));
    }

    // 2. 列表中漏敲逗号：仅报 1 次错且后续全部元素与函数体完好
    {
        var r = try parseAndVerify(gpa, "func f(a: Int64 b: Int64) { return a + b }");
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 1), r.errors.items.len);
        try std.testing.expectEqual(@as(usize, 2), r.root.countKind(.func_param));
        try std.testing.expectEqual(@as(usize, 1), r.root.countKind(.return_expr));
    }
    {
        var r = try parseAndVerify(gpa, "func f() { foo(a b); let y = 1 }");
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 1), r.errors.items.len);
        try std.testing.expectEqual(@as(usize, 2), r.root.countKind(.func_arg));
        try std.testing.expectEqual(@as(usize, 1), r.root.countKind(.var_decl));
    }
    {
        var r = try parseAndVerify(gpa, "class A<T U> { func f() {} }");
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 1), r.errors.items.len);
        try std.testing.expectEqual(@as(usize, 2), r.root.countKind(.type_parameter));
        try std.testing.expectEqual(@as(usize, 1), r.root.countKind(.func_decl));
    }
    {
        var r = try parseAndVerify(gpa, "let x: Array<Int64 String> = []");
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 1), r.errors.items.len);
        try std.testing.expectEqual(@as(usize, 1), r.root.countKind(.type_argument_list));
        try std.testing.expectEqual(@as(usize, 1), r.root.countKind(.array_lit));
    }

    // 3. 未闭合定界符绝不吞噬后续声明或函数体
    {
        const src =
            \\func f() {
            \\    foo(a,
            \\    let y = 2
            \\    bar()
            \\}
            \\func g() {}
            \\
        ;
        var r = try parseAndVerify(gpa, src);
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 1), r.errors.items.len);
        try std.testing.expectEqual(ParseErrorCode.unclosed_delimiter, r.errors.items[0].code);
        try std.testing.expectEqual(@as(usize, 2), r.root.countKind(.func_decl));
        try std.testing.expectEqual(@as(usize, 1), r.root.countKind(.var_decl));
        try std.testing.expectEqual(@as(usize, 2), r.root.countKind(.call_expr));
    }
    {
        const src =
            \\func foo(a: Int64 {
            \\    return a
            \\}
            \\func bar() {}
            \\
        ;
        var r = try parseAndVerify(gpa, src);
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 1), r.errors.items.len);
        try std.testing.expectEqual(@as(usize, 2), r.root.countKind(.func_decl));
        try std.testing.expectEqual(@as(usize, 1), r.root.countKind(.return_expr));
    }
    {
        const src =
            \\class Foo<T {
            \\    let x = 1
            \\}
            \\class Bar {}
            \\
        ;
        var r = try parseAndVerify(gpa, src);
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 1), r.errors.items.len);
        try std.testing.expectEqual(@as(usize, 2), r.root.countKind(.class_decl));
        try std.testing.expectEqual(@as(usize, 1), r.root.countKind(.var_decl));
    }
    {
        const src =
            \\let x: Array<Int64
            \\let y = 2
            \\
        ;
        var r = try parseAndVerify(gpa, src);
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 1), r.errors.items.len);
        try std.testing.expectEqual(@as(usize, 2), r.root.countKind(.var_decl));
    }

    // 4. 半成品表达式/类型/模式后紧跟新行带修饰符声明，零修饰符被吞
    for ([_][]const u8{
        "let x =\npublic func g() {}",
        "let x:\npublic func g() {}",
        "let \npublic func g() {}",
    }) |src| {
        var r = try parseAndVerify(gpa, src);
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 1), r.errors.items.len);
        try std.testing.expectEqual(@as(usize, 1), r.root.countKind(.var_decl));
        try std.testing.expectEqual(@as(usize, 1), r.root.countKind(.func_decl));
    }

    // 5. 控制流、match、枚举与行内多余闭括号最小范围恢复
    {
        var r = try parseAndVerify(gpa, "func f() { if (a > b { let x = 1 } }");
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 1), r.errors.items.len);
        try std.testing.expectEqual(@as(usize, 1), r.root.countKind(.if_expr));
        try std.testing.expectEqual(@as(usize, 1), r.root.countKind(.var_decl));
    }
    {
        var r = try parseAndVerify(gpa, "func f(x: Int64) { match (x) {\ncase 1\ncase 2 => 2\n} }");
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 1), r.errors.items.len);
        try std.testing.expectEqual(@as(usize, 2), r.root.countKind(.match_case));
    }
    {
        var r = try parseAndVerify(gpa, "enum E { Red |\npublic func f() {} }");
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 1), r.errors.items.len);
        try std.testing.expectEqual(@as(usize, 1), r.root.countKind(.enum_constructor));
        try std.testing.expectEqual(@as(usize, 1), r.root.countKind(.func_decl));
    }
    {
        var r = try parseAndVerify(gpa, "func f() { let a = 1; ))) let b = 2 }");
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 1), r.errors.items.len);
        try std.testing.expectEqual(@as(usize, 1), r.root.countKind(.error_node));
        try std.testing.expectEqual(@as(usize, 2), r.root.countKind(.var_decl));
    }
}

test "LSP 逐字符实时输入前缀测试：任意截断位置均无损且事件流平衡" {
    const gpa = std.testing.allocator;
    const sample =
        \\package demo.app
        \\import std.core.{Option, Array}
        \\@Deprecated["old"]
        \\public class User<T> <: Named where T <: Hashable {
        \\    public User(public let id: Int64, var name: T) {}
        \\    public func greet(opt: ?Int64): String {
        \\        if (let Some(v) <- opt && v > 0) {
        \\            let q = quote(1 + $v + $(v + 1))
        \\            return "hi ${v}"
        \\        }
        \\        match (opt) {
        \\            case Some(n) => "${n}"
        \\            case _ => "none"
        \\        }
        \\    }
        \\}
        \\
    ;

    for (0..sample.len + 1) |prefix_len| {
        const prefix = sample[0..prefix_len];
        var res = try parseAndVerify(gpa, prefix);
        defer res.deinit(gpa);
    }
}

test "Parser.errors 保留非结合比较错误并转换为 Diagnostic" {
    const gpa = std.testing.allocator;
    const file_id: common.FileId = .{ .index = 3, .generation = 1 };
    const src = "let ok = a < b && c > d\nlet bad = \"hi ${a < b < c}\"\n";

    var tok_list: std.ArrayList(common.Token) = .empty;
    defer tok_list.deinit(gpa);

    var lex = try lexer.Lexer.new(src);
    while (true) {
        const tok = try lex.gen();
        try tok_list.append(gpa, tok);
        if (tok.tag == .end) break;
    }

    var parser = Parser.new(gpa, src, tok_list.items);
    defer parser.deinit();
    try parser.parse();

    try std.testing.expectEqual(@as(usize, 1), parser.errors.items.len);
    try std.testing.expectEqual(ParseErrorCode.non_associative_comparison, parser.errors.items[0].code);

    const diag = try parser.errors.items[0].toDiagnostic(std.testing.failing_allocator, file_id, src);
    try std.testing.expectEqual(file_id, diag.file);
    try std.testing.expectEqual(common.Severity.err, diag.severity);
    try std.testing.expectEqualStrings("comparison operators are non-associative", diag.message);
}

test "完全 leading trivia、文件末尾 trivia 归属 source_file 与链式成员 path_segment 包装" {
    const gpa = std.testing.allocator;

    // 1. 文件头部注释归属首个顶层项，项间空行与注释归属后续项，文件末尾注释与空行归属 source_file
    {
        const src =
            \\// file header
            \\package demo
            \\
            \\// import note
            \\import std.core.*
            \\
            \\func f() {
            \\    // stmt note
            \\    let x = g().a.b
            \\    x[0]?.c.d
            \\    // before r_curl
            \\}
            \\// trailing file comment
            \\
        ;
        var res = try parseAndVerify(gpa, src);
        defer res.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 0), res.errors.items.len);

        // source_file 仅在末尾保留文件尾 trivia 与 eof，开头注释归 package_header
        try std.testing.expect(res.root.children.items[0] == .node);
        try std.testing.expectEqual(SyntaxKind.package_header, res.root.children.items[0].node.kind);
        const pkg_txt = try res.root.children.items[0].node.reconstruct(gpa, src);
        defer gpa.free(pkg_txt);
        try std.testing.expectEqualStrings("// file header\npackage demo", pkg_txt);

        // import_spec 承接前导空行与注释
        try std.testing.expect(res.root.children.items[1] == .node);
        try std.testing.expectEqual(SyntaxKind.import_spec, res.root.children.items[1].node.kind);
        const imp_txt = try res.root.children.items[1].node.reconstruct(gpa, src);
        defer gpa.free(imp_txt);
        try std.testing.expectEqualStrings("\n\n// import note\nimport std.core.*", imp_txt);

        // func_decl 承接前导空行，其后文件尾 trivia 归属 source_file
        try std.testing.expect(res.root.children.items[2] == .node);
        try std.testing.expectEqual(SyntaxKind.func_decl, res.root.children.items[2].node.kind);
        var has_trailing_comment_in_root = false;
        for (res.root.children.items[3..]) |child| {
            if (child == .token and child.token.kind == .line_comment) {
                has_trailing_comment_in_root = true;
            }
        }
        try std.testing.expect(has_trailing_comment_in_root);

        // g().a.b 与 x[0]?.c.d 的外层 path_expr 首子节点均为 path_segment
        const vdecl = res.root.findFirst(.var_decl).?;
        const call_chain = vdecl.findFirst(.path_expr).?;
        try std.testing.expectEqual(SyntaxKind.path_segment, call_chain.nthChildNode(0).?.kind);
        try std.testing.expectEqual(SyntaxKind.call_expr, call_chain.nthChildNode(0).?.nthChildNode(0).?.kind);

        const expr_stmt = res.root.findFirst(.expression_statement).?;
        const sub_chain = expr_stmt.findFirst(.path_expr).?;
        try std.testing.expectEqual(SyntaxKind.path_segment, sub_chain.nthChildNode(0).?.kind);
        try std.testing.expectEqual(SyntaxKind.subscript_expr, sub_chain.nthChildNode(0).?.nthChildNode(0).?.kind);
    }

    // 2. 纯注释与空白文件：全部 trivia 归属 source_file
    {
        const src = "// only comment\n   \n";
        var res = try parseAndVerify(gpa, src);
        defer res.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 0), res.errors.items.len);
        try std.testing.expect(res.root.hasKind(.line_comment));
    }
}

test "文档注释：支持 /// 与 /** */、归属注释对象成员，无注释对象报 dangling_doc_comment" {
    const gpa = std.testing.allocator;

    // 1. 合法文档注释（/// 与 /** */）归属对应声明对象成员；////、/**/、/*** */ 为普通注释
    {
        const src =
            \\/// 包级文档
            \\package docdemo
            \\
            \\/// 重导出说明
            \\public import std.core.*
            \\
            \\//// 普通四斜杠分割线
            \\/**/
            \\/*** 普通块注释 ***/
            \\/**
            \\ * 函数文档
            \\ */
            \\@Frozen
            \\/// 注解与修饰符之间的文档
            \\@When[os == "Linux"]
            \\/// 末尾注解之后的文档
            \\public func f(
            \\    /// 参数文档
            \\    x: Int64,
            \\): Int64 {
            \\    /// 局部变量文档
            \\    let y = x
            \\    let q = quote(/// quote 内文档注释不误报
            \\        func g() {}
            \\    )
            \\    y
            \\}
            \\
            \\/// 枚举文档
            \\enum Color {
            \\    /// 红色
            \\    | Red
            \\    | /// 绿色
            \\    Green(Int64)
            \\    ///
            \\    | @MyAnno Blue
            \\}
            \\
            \\/// 类文档
            \\class Box {
            \\    /// 主构造器文档
            \\    Box(
            \\        /// 成员参数文档
            \\        public let v: Int64,
            \\    ) {}
            \\    /// 属性文档
            \\    prop p: Int64 {
            \\        /// getter 文档
            \\        get() { v }
            \\    }
            \\}
            \\//// 文件尾普通注释不报错
            \\
        ;
        var res = try parseAndVerify(gpa, src);
        defer res.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 0), res.errors.items.len);

        // 验证文档注释直接属于目标节点成员，未游离在 source_file 且未进入 annotation 内部
        for (res.root.children.items) |child| {
            if (child == .token) {
                try std.testing.expect(child.token.kind != .doc_comment);
            }
        }
        const pkg = res.root.findFirst(.package_header).?;
        try std.testing.expect(pkg.hasKind(.doc_comment));

        const func_node = res.root.findFirst(.func_decl).?;
        var direct_func_docs: usize = 0;
        for (func_node.children.items) |child| {
            if (child == .token and child.token.kind == .doc_comment) direct_func_docs += 1;
            if (child == .node and child.node.kind == .annotation) {
                try std.testing.expect(!child.node.hasKind(.doc_comment));
            }
        }
        try std.testing.expectEqual(@as(usize, 3), direct_func_docs);

        const param_node = func_node.findFirst(.func_param).?;
        try std.testing.expect(param_node.hasKind(.doc_comment));

        const enum_node = res.root.findFirst(.enum_decl).?;
        try std.testing.expect(enum_node.hasKind(.doc_comment));
        try std.testing.expectEqual(@as(usize, 3), enum_node.countKind(.enum_constructor));
        const ctor0 = enum_node.findFirst(.enum_constructor).?;
        try std.testing.expect(ctor0.hasKind(.doc_comment));
    }

    // 2. 语句块内的文档注释按普通块注释处理：不报悬空诊断且保持无损
    const block_cases = [_][]const u8{
        "func f() {\n    let x = 1\n    /** 块尾文档注释 */\n}",
        "func f() {\n    /// 表达式语句前的文档注释\n    1 + 2\n}",
        "func f() {\n    let x = 1 + /** 运算符后的文档注释 */ 2\n}",
        "func f(): Int64 {\n    let g = { => 1 }\n    let h = { =>\n        /** lambda 体内的文档注释 */\n        2\n    }\n    if (g() > h()) { 1 } else { 2 }\n}",
        "func f(x: Int64) {\n    match (x) {\n        /** 分支前的文档注释 */\n        case 1 =>\n            /// 分支内的文档注释\n            0\n        case _ => 1\n    }\n}",
    };
    for (block_cases) |src| {
        var res = try parseAndVerify(gpa, src);
        defer res.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 0), res.errors.items.len);
        // 语句块内的文档注释按普通块注释发射叶子，不再产生 `.doc_comment`
        try std.testing.expectEqual(@as(usize, 0), res.root.countKind(.doc_comment));
        try std.testing.expect(res.root.hasKind(.block_comment));
    }

    // 3. 无注释对象的悬空文档注释一律报告 dangling_doc_comment 且保持无损
    const dangling_cases = [_][]const u8{
        "/// 文件尾孤立文档注释",
        "/** 文件尾块文档注释 */",
        "func f() {}\n/// 末尾悬空\n/// 第二行悬空\n",
        "class C {\n    func m() {}\n    /// 类体末尾悬空\n}",
        "func f(x: /** 类型前非法 */ Int64) {}",
        "/// 分号前悬空\n; func f() {}",
        "let s = \"${1 /** 插值尾悬空 */}\"",
    };
    for (dangling_cases) |bad_src| {
        var res = try parseAndVerify(gpa, bad_src);
        defer res.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 1), res.errors.items.len);
        try std.testing.expectEqual(ParseErrorCode.dangling_doc_comment, res.errors.items[0].code);
        // 无归属位置的文档注释降为普通块注释叶子，但悬空诊断与无损文本保留
        try std.testing.expectEqual(@as(usize, 0), res.root.countKind(.doc_comment));
        try std.testing.expect(res.root.hasKind(.block_comment));
    }
}

test "括号与元组原地改写、漏逗号元组恢复与超长/嵌套字符串插值" {
    const gpa = std.testing.allocator;

    // 1. 漏逗号元组 `(a b, c)` 正确识别为 `tuple_lit` 且仅报 1 次缺少分隔符错误
    {
        var r = try parseAndVerify(gpa, "let t = (a b, c)");
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 1), r.errors.items.len);
        try std.testing.expectEqual(ParseErrorCode.expected_token, r.errors.items[0].code);
        try std.testing.expectEqual(@as(usize, 1), r.root.countKind(.tuple_lit));
        try std.testing.expectEqual(@as(usize, 0), r.root.countKind(.paren_expr));
    }

    // 2. 超过 64 个词法单元的插值表达式溢出堆缓冲与多层嵌套插值均保持无损与零错误
    {
        var src_buf: std.ArrayList(u8) = .empty;
        defer src_buf.deinit(gpa);
        try src_buf.appendSlice(gpa, "let s = \"sum=${1");
        for (0..40) |_| {
            try src_buf.appendSlice(gpa, " + 1");
        }
        try src_buf.appendSlice(gpa, "}, nested=${\"a=${1 + 2}\"}\"");

        var r = try parseAndVerify(gpa, src_buf.items);
        defer r.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 0), r.errors.items.len);
        try std.testing.expectEqual(@as(usize, 2), r.root.countKind(.str_interpolation_expr));
        try std.testing.expectEqual(@as(usize, 3), r.root.countKind(.interpolation_expr));
    }
}

test "非法位置的声明包裹在 error_node 内且内部节点正常解析" {
    const gpa = std.testing.allocator;
    const src =
        \\package p
        \\import a.b
        \\func f() {}
        \\import c.d
        \\package q
        \\features { x.y }
        \\static let bad = 1
        \\prop bad: Int64 { get() { 1 } }
        \\class C {
        \\    static let ok: Int64 = 1
        \\    func m() {
        \\        class Local {}
        \\        public let x = 1
        \\        unsafe func inner() {}
        \\        func nested() {}
        \\        const c = 1
        \\        import e.f
        \\    }
        \\}
        \\interface I { let x: Int64 = 1 }
        \\struct S { ~init() {} }
        \\enum E { | A
        \\    init() {}
        \\}
        \\extend Int64 { const y = 1 }
        \\main() {}
        \\
    ;
    var res = try parseAndVerify(gpa, src);
    defer res.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 10), res.errors.items.len);
    for (res.errors.items) |e| {
        try std.testing.expectEqual(ParseErrorCode.invalid_declaration_position, e.code);
    }
    try std.testing.expectEqual(@as(usize, 10), res.root.countKind(.error_node));

    // 第一个非法位置是声明项之后的 `import c.d`，错误节点内层仍是正常的 `import_spec`
    const first_error = res.root.findFirst(.error_node).?;
    const wrapped_import = first_error.nthChildNode(0).?;
    try std.testing.expectEqual(SyntaxKind.import_spec, wrapped_import.kind);
    try std.testing.expect(wrapped_import.findFirst(.import_content) != null);
    try std.testing.expectEqual(@as(usize, 3), res.root.countKind(.import_spec));

    try std.testing.expect(res.root.hasKind(.package_header));
    try std.testing.expect(res.root.hasKind(.features_directive));
    try std.testing.expect(res.root.hasKind(.prop_decl));
    try std.testing.expect(res.root.hasKind(.class_decl));
    try std.testing.expect(res.root.hasKind(.init_decl));
    try std.testing.expect(res.root.hasKind(.finalizer_decl));
    try std.testing.expect(res.root.hasKind(.var_decl));
    try std.testing.expect(res.root.hasKind(.func_decl));
}

test "嵌套函数与局部 const 变量符合规范，不产生错误节点" {
    const gpa = std.testing.allocator;
    const src =
        \\func outer() {
        \\    const c: Int64 = 1
        \\    func inner() {
        \\        const d = 2
        \\        let e = 3
        \\    }
        \\}
        \\
    ;
    var res = try parseAndVerify(gpa, src);
    defer res.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 0), res.errors.items.len);
    try std.testing.expectEqual(@as(usize, 0), res.root.countKind(.error_node));
    try std.testing.expectEqual(@as(usize, 2), res.root.countKind(.func_decl));
    try std.testing.expectEqual(@as(usize, 3), res.root.countKind(.var_decl));

    // 局部大写标识符加括号是调用表达式，不当作主构造器
    var call = try parseAndVerify(gpa, "func f() { Foo(1) }\n");
    defer call.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), call.errors.items.len);
    try std.testing.expectEqual(@as(usize, 1), call.root.countKind(.call_expr));
}

test "类型体内不允许的成员声明包裹在 error_node 内" {
    const gpa = std.testing.allocator;
    const src =
        \\class A {
        \\    private func ok() {}
        \\    class B {}
        \\    struct C {}
        \\    interface D {}
        \\    enum E {}
        \\    type T = Int64
        \\    extend Int64 {}
        \\    foreign {}
        \\    main() {}
        \\    macro M() {}
        \\}
        \\
    ;
    var res = try parseAndVerify(gpa, src);
    defer res.deinit(gpa);

    // 成员宏声明除非法位置外还缺 `public`（`parse_expected_public_before_macro_decl`）。
    try std.testing.expectEqual(@as(usize, 11), res.errors.items.len);
    try std.testing.expectEqual(@as(usize, 9), res.root.countKind(.error_node));
    // 错误节点内部保留正常解析得到的声明节点
    try std.testing.expectEqual(@as(usize, 2), res.root.countKind(.class_decl));
    try std.testing.expect(res.root.hasKind(.struct_decl));
    try std.testing.expect(res.root.hasKind(.interface_decl));
    try std.testing.expect(res.root.hasKind(.enum_decl));
    try std.testing.expect(res.root.hasKind(.type_alias_decl));
    try std.testing.expect(res.root.hasKind(.extend_decl));
    try std.testing.expect(res.root.hasKind(.foreign_decl));
    try std.testing.expect(res.root.hasKind(.main_decl));
    try std.testing.expect(res.root.hasKind(.macro_decl));
}

test "构造器部分之后的枚举构造器包裹在 error_node 内" {
    const gpa = std.testing.allocator;
    const src =
        \\enum E {
        \\    | A
        \\    | B(Int64)
        \\    func f() {}
        \\    | C
        \\}
        \\
    ;
    var res = try parseAndVerify(gpa, src);
    defer res.deinit(gpa);

    try std.testing.expectEqual(@as(usize, 1), res.errors.items.len);
    try std.testing.expectEqual(@as(usize, 1), res.root.countKind(.error_node));
    try std.testing.expectEqual(@as(usize, 3), res.root.countKind(.enum_constructor));
    const error_node = res.root.findFirst(.error_node).?;
    try std.testing.expectEqual(SyntaxKind.enum_constructor, error_node.nthChildNode(0).?.kind);
}

test "重复 parse 清理上一轮事件并保留缓冲容量" {
    const gpa = std.testing.allocator;
    const src = "func f() { let x = 1 }\n";

    var tok_list: std.ArrayList(common.Token) = .empty;
    defer tok_list.deinit(gpa);
    var lex = try lexer.Lexer.new(src);
    while (true) {
        const tok = try lex.gen();
        try tok_list.append(gpa, tok);
        if (tok.tag == .end) break;
    }

    var parser = Parser.new(gpa, src, tok_list.items);
    defer parser.deinit();

    try parser.parse();
    const first_len = parser.events.items.len;
    const first_capacity = parser.events.capacity;
    try std.testing.expect(first_len > 0);

    try parser.parse();
    try std.testing.expectEqual(first_len, parser.events.items.len);
    try std.testing.expectEqual(first_capacity, parser.events.capacity);
}

test "规范允许的 features 注解、条件尾随闭包与最长匹配换行" {
    const gpa = std.testing.allocator;

    var features = try parseAndVerify(gpa, "@NonProduct\nfeatures { os.linux }\nfunc f() {}\n");
    defer features.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), features.errors.items.len);
    try std.testing.expectEqual(@as(usize, 1), features.root.countKind(.features_directive));
    try std.testing.expectEqual(@as(usize, 1), features.root.countKind(.annotation));

    var trailing = try parseAndVerify(gpa, "func isOk(fn: () -> Bool): Bool { fn() }\nfunc f() { if (isOk { true }) { } }\n");
    defer trailing.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), trailing.errors.items.len);
    try std.testing.expectEqual(@as(usize, 1), trailing.root.countKind(.trailing_closure_expr));

    var newline = try parseAndVerify(gpa, "func f(): Int64 {\n    let x = 1\n    - 2\n    return\n    x\n}\n");
    defer newline.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), newline.errors.items.len);
    try std.testing.expectEqual(@as(usize, 0), newline.root.countKind(.binary_expr));
    try std.testing.expectEqual(@as(usize, 1), newline.root.countKind(.return_expr));
    try std.testing.expectEqual(@as(usize, 1), newline.root.countKind(.unary_expr));
}

test "尾随闭包：调用、成员调用、可选链调用与 VArray 构造均可携带" {
    const gpa = std.testing.allocator;

    // 调用表达式携带尾随闭包时保留被调用者与原有实参
    var call = try parseAndVerify(gpa, "func g(a: Int64, fn: (Int64) -> Int64): Int64 { fn(a) }\nfunc t() { g(1) { i => i } }\n");
    defer call.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), call.errors.items.len);
    try std.testing.expectEqual(@as(usize, 1), call.root.countKind(.trailing_closure_expr));
    const call_wrapped = call.root.findFirst(.trailing_closure_expr).?.nthChildNode(0).?;
    try std.testing.expectEqual(SyntaxKind.call_expr, call_wrapped.kind);
    try std.testing.expectEqual(@as(usize, 1), call_wrapped.countKind(.func_arg));
    try std.testing.expectEqual(@as(usize, 1), call_wrapped.nthChildNode(0).?.countKind(.path_segment));

    const src =
        \\func f(fn: () -> Unit) {}
        \\struct S {
        \\    func sortBy(stable!: Bool, fn!: (Int64, Int64) -> Int64): Unit {}
        \\}
        \\func use(s: S, size: Int64) {
        \\    f {}
        \\    this.sortBy(stable: true) { lhs, rhs => lhs - rhs }
        \\    Array<Int64>(size) { i => i }
        \\    VArray<Int64, $2>(1, 2) { i => i }
        \\    s?.sortBy(stable: true) { lhs, rhs => lhs }
        \\}
        \\
    ;
    var res = try parseAndVerify(gpa, src);
    defer res.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), res.errors.items.len);
    try std.testing.expectEqual(@as(usize, 5), res.root.countKind(.trailing_closure_expr));

    // 非法 base 仍按尾随闭包解析，但在 base 表达式区间发射 trailing_closure_only_follow_name
    const rejected = [_][]const u8{
        "func f(): Unit {}\nfunc t() { f()() {} }\n",
        "func f(): Unit {}\nfunc t() { (f) {} }\n",
        "func f(): Unit {}\nfunc t() { let a = [f]\n    a[0] {} }\n",
        "func t() { 1 {} }\n",
    };
    for (rejected) |bad_src| {
        var bad = try parseAndVerify(gpa, bad_src);
        defer bad.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 1), bad.errors.items.len);
        try std.testing.expectEqual(ParseErrorCode.trailing_closure_only_follow_name, bad.errors.items[0].code);
        try std.testing.expectEqual(@as(usize, 1), bad.root.countKind(.trailing_closure_expr));
    }

    // 诊断定位在 base 表达式区间而非尾随闭包左花括号
    {
        const src_one = "func t() { 1 {} }\n";
        var bad = try parseAndVerify(gpa, src_one);
        defer bad.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 1), bad.errors.items.len);
        const base_start: u32 = @intCast(std.mem.indexOf(u8, src_one, "1 {}").?);
        try std.testing.expectEqual(base_start, bad.errors.items[0].range.start);
        try std.testing.expectEqual(base_start + 1, bad.errors.items[0].range.end);
    }
    {
        const src_paren = "func f(): Unit {}\nfunc t() { (f) {} }\n";
        var bad = try parseAndVerify(gpa, src_paren);
        defer bad.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 1), bad.errors.items.len);
        const base_start: u32 = @intCast(std.mem.indexOf(u8, src_paren, "(f) {}").?);
        try std.testing.expectEqual(base_start, bad.errors.items[0].range.start);
        try std.testing.expectEqual(base_start + 3, bad.errors.items[0].range.end);
    }

    // 数组字面量与宏展开表达式在编译器白名单内，可携带尾随闭包且不报错
    const extended_bases = [_][]const u8{
        "func t() { [f] {} }\n",
        "func t() { @M(1) {} }\n",
    };
    for (extended_bases) |good_src| {
        var good = try parseAndVerify(gpa, good_src);
        defer good.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 0), good.errors.items.len);
        try std.testing.expectEqual(@as(usize, 1), good.root.countKind(.trailing_closure_expr));
    }

    // `if`/`while`/`match`/`unsafe`/`synchronized`/`try`/`spawn` 自身的块不当作尾随闭包
    const own_blocks =
        \\func a() { if (true) { 1 } }
        \\func b() { while (false) { break } }
        \\func c(x: Int64) { match (x) { case _ => 0 } }
        \\func d() { unsafe { () } }
        \\func e(m: Int64) { synchronized (m) { () } }
        \\func f() { try { () } finally { () } }
        \\func g() { spawn { => () } }
        \\
    ;
    var own = try parseAndVerify(gpa, own_blocks);
    defer own.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), own.errors.items.len);
    try std.testing.expectEqual(@as(usize, 0), own.root.countKind(.trailing_closure_expr));
}

test "赋值左值、同一行语句分隔符与非名称被调用者的尾随闭包" {
    const gpa = std.testing.allocator;

    var bad = try parseAndVerify(gpa,
        \\func f() {
        \\    1 = 2
        \\    a + b = 0
        \\    _ += 1
        \\    (1, 2) = x
        \\}
        \\
    );
    defer bad.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 4), bad.errors.items.len);
    for (bad.errors.items) |e| try std.testing.expectEqual(ParseErrorCode.invalid_assignment_target, e.code);

    var good = try parseAndVerify(gpa,
        \\func f() {
        \\    a = 1
        \\    a.b = 1
        \\    g().b = 1
        \\    arr[0] = 1
        \\    (a, b) = x
        \\    (a, _) = x
        \\    a?.b = 1
        \\    a?[0] = 1
        \\    this.x = 1
        \\    _ = 1
        \\}
        \\
    );
    defer good.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), good.errors.items.len);

    var separators = try parseAndVerify(gpa, "func f() {\n    let a = 1 let b = 2\n    a b\n}\n");
    defer separators.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 2), separators.errors.items.len);

    var paren = try parseAndVerify(gpa, "func g(): Unit {}\nfunc f() { (g) {} }\n");
    defer paren.deinit(gpa);
    try std.testing.expect(paren.errors.items.len >= 1);
}

test "数量与形态约束：枚举、导入分组、模式、类型、扩展与 lambda 参数" {
    const gpa = std.testing.allocator;
    const cases = [_]struct { src: []const u8, errors: usize }{
        .{ .src = "enum E {}\n", .errors = 1 },
        .{ .src = "import std.{}\n", .errors = 1 },
        .{ .src = "import std.{ a.{b} }\n", .errors = 1 },
        .{ .src = "func f(x: Int64) { match (x) { case (1) => 0 case _ => 1 } }\n", .errors = 1 },
        .{ .src = "func f(x: Int64) { match (x) { case Some() => 0 case _ => 1 } }\n", .errors = 1 },
        .{ .src = "func f() { let 1 = 2 }\n", .errors = 1 },
        .{ .src = "func f() { for (1 in xs) {} }\n", .errors = 1 },
        .{ .src = "func f() { let () = g() }\n", .errors = 1 },
        .{ .src = "let a: (x: Int64) = (1)\n", .errors = 1 },
        .{ .src = "let a: (x: Int64, String) = (1, \"s\")\n", .errors = 1 },
        .{ .src = "let a: Array<Int64,> = []\n", .errors = 1 },
        .{ .src = "let a: Foo<Int64>.Bar = x\n", .errors = 1 },
        .{ .src = "extend (Int64, Int64) {}\n", .errors = 1 },
        .{ .src = "extend ?Int64 {}\n", .errors = 0 },
        .{ .src = "extend VArray<Int64, $2> {}\n", .errors = 1 },
        .{ .src = "extend This {}\n", .errors = 1 },
        .{ .src = "func f() { let g = { x!: Int64 => x } }\n", .errors = 1 },
        .{ .src = "func f() { let g = { x = 1 => x } }\n", .errors = 1 },
        .{ .src = "func f(x: Int64) { match (x) { } }\n", .errors = 1 },
        .{ .src = "func f(x: Int64) { match (x) { case 1 => } }\n", .errors = 1 },
        .{ .src = "func f() { try { } }\n", .errors = 1 },
        .{ .src = "func f() { try () { } }\n", .errors = 1 },
        .{ .src = "func f() { a[] }\n", .errors = 1 },
        .{ .src = "func f() { let t = (1,) }\n", .errors = 1 },
        .{ .src = "func f() { let s = \"${}\" }\n", .errors = 1 },
        .{ .src = "func f(a: Array<Int64>) { a[1..=] }\n", .errors = 1 },
        .{ .src = "func f(x: Option<Int64>) { match (x) { case Some<Int64>(v) => v case _ => 0 } }\n", .errors = 1 },
        .{ .src = "foreign var a: Int32 = 0\n", .errors = 1 },
        .{ .src = "foreign { var a: Int32 }\n", .errors = 1 },
        .{ .src = "foreign { class C {} }\n", .errors = 1 },
    };
    for (cases) |case| {
        var res = try parseAndVerify(gpa, case.src);
        defer res.deinit(gpa);
        try std.testing.expectEqual(case.errors, res.errors.items.len);
    }

    const legal = [_][]const u8{
        "class C {\n    public let x: Int64 = 1\n    private func f() {}\n}\n",
        "interface I {\n    func f(): Unit\n    mut prop p: Int64 { get() { 1 } }\n}\n",
        "extend Int64 <: I {\n    public func f() {}\n    mut prop p: Int64 { get() { 1 } }\n}\n",
        "foreign func f(): Unit\nforeign { @C func g(): Unit }\n",
        "foreign { func f(): Unit }\n",
        "let a: (x: Int64, y: Int64) = (1, 2)\nlet b: (Int64) = 1\nlet c: Foo.Bar<Int64> = x\n",
        "func f(x: Option<Int64>) { match (x) { case Option<Int64>.Some(v) => v case _ => 0 } }\n",
        "func f() { try (r = R()) { } }\nfunc g() { try { } finally { } }\n",
        "func f(a: Array<Int64>) { a[1..]\n a[..5]\n a[..] }\n",
    };
    for (legal) |src| {
        var res = try parseAndVerify(gpa, src);
        defer res.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 0), res.errors.items.len);
    }
}

test "换行后初始化器、语句宏调用与泛型实参内逗号的括号判定" {
    const gpa = std.testing.allocator;

    // `var x =` 换行后接无括号宏调用（声明输入）仍属于初始化表达式。
    var init_res = try parseAndVerify(gpa,
        \\var x =
        \\@M
        \\func f() {}
        \\
    );
    defer init_res.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), init_res.errors.items.len);
    try std.testing.expect(init_res.root.hasKind(.macro_expand_expr));

    // 语句位置非内置宏按表达式解析，但无括号声明输入缺类型/初始化时仍报解析错误。
    var var_res = try parseAndVerify(gpa,
        \\main() {
        \\    @X[0] var a
        \\}
        \\
    );
    defer var_res.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), var_res.errors.items.len);
    try std.testing.expectEqual(common.parse_error.ParseErrorCode.expected_one_of_type_or_initializer, var_res.errors.items[0].code);

    // 条件括号内泛型实参里的逗号不是元组顶层逗号；`??` 右侧元组正常解析。
    var coalesce_res = try parseAndVerify(gpa,
        \\main() {
        \\    if ((f<Int64, Int64>((Some((1, 1)))) ?? (0, 0)) == (1, 1)) {
        \\        return 0
        \\    }
        \\}
        \\
    );
    defer coalesce_res.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), coalesce_res.errors.items.len);
    try std.testing.expect(coalesce_res.root.hasKind(.binary_expr));
}

/// 测试钩子记录的一次跨行续接回调参数。
const TestNewlineCall = struct {
    file: common.FileId,
    first_nl_range: common.TextRange,
    hint_range: common.TextRange,
    prev_text: []const u8,
    next_text: []const u8,
};

/// 测试钩子记录的一次冗余修饰符回调参数。
const TestModifierCall = struct {
    file: common.FileId,
    decl_kind: common.SyntaxKind,
    scope: lint_hook.ModifierScope,
    owner_abstract: bool,
    modifiers: [8]common.Modifier = undefined,
    mod_ranges: [8]common.TextRange = undefined,
    modifier_count: usize = 0,
    decl_range: common.TextRange,
};

/// 测试用前端 lint 钩子桩：记录语法回调参数，供解析器钩子测试断言调用参数与次数。
const TestParserHook = struct {
    newline_calls: std.ArrayListUnmanaged(TestNewlineCall) = .empty,
    modifier_calls: std.ArrayListUnmanaged(TestModifierCall) = .empty,

    /// 释放回调记录列表与复制的源码文本。
    fn deinit(self: *TestParserHook) void {
        for (self.newline_calls.items) |call| {
            std.testing.allocator.free(call.prev_text);
            std.testing.allocator.free(call.next_text);
        }
        self.newline_calls.deinit(std.testing.allocator);
        self.modifier_calls.deinit(std.testing.allocator);
    }

    /// 记录一次跨行续接回调，深拷贝前后词法单元文本。
    fn onNewline(
        ctx: *anyopaque,
        file: common.FileId,
        first_nl_range: common.TextRange,
        hint_range: common.TextRange,
        prev_text: []const u8,
        next_text: []const u8,
    ) lint_hook.Error!void {
        const self: *TestParserHook = @ptrCast(@alignCast(ctx));
        const prev = std.testing.allocator.dupe(u8, prev_text) catch return error.OutOfMemory;
        errdefer std.testing.allocator.free(prev);
        const next = std.testing.allocator.dupe(u8, next_text) catch return error.OutOfMemory;
        errdefer std.testing.allocator.free(next);
        try self.newline_calls.append(std.testing.allocator, .{
            .file = file,
            .first_nl_range = first_nl_range,
            .hint_range = hint_range,
            .prev_text = prev,
            .next_text = next,
        });
    }

    /// 记录一次冗余修饰符回调，复制修饰符与区间列表前至多 8 项。
    fn onModifier(
        ctx: *anyopaque,
        file: common.FileId,
        decl_kind: common.SyntaxKind,
        modifier_scope: lint_hook.ModifierScope,
        owner_abstract: bool,
        modifiers: []const common.Modifier,
        mod_ranges: []const common.TextRange,
        decl_range: common.TextRange,
    ) lint_hook.Error!void {
        const self: *TestParserHook = @ptrCast(@alignCast(ctx));
        const count = @min(modifiers.len, 8);
        var call: TestModifierCall = .{
            .file = file,
            .decl_kind = decl_kind,
            .scope = modifier_scope,
            .owner_abstract = owner_abstract,
            .decl_range = decl_range,
        };
        for (0..count) |i| {
            call.modifiers[i] = modifiers[i];
            call.mod_ranges[i] = mod_ranges[i];
        }
        call.modifier_count = count;
        try self.modifier_calls.append(std.testing.allocator, call);
    }

    /// 构造绑定本测试桩的前端 lint 钩子。
    fn hook(self: *TestParserHook) lint_hook.LintHook {
        return .{
            .ctx = @ptrCast(self),
            .check_unsecure_unicode = onUnicodeInParserTest,
            .check_confusing_newline = onNewline,
            .check_redundant_modifier = onModifier,
        };
    }

    /// 词法回调在语法测试中不应被触发。
    fn onUnicodeInParserTest(_: *anyopaque, _: common.FileId, _: u21, _: common.TextRange) lint_hook.Error!void {}
};

/// 语法 lint 钩子测试结果：事件数与解析错误数。
const LintParseOutcome = struct {
    event_count: usize,
    error_count: usize,
};

/// 用测试钩子解析源码，所有回调记录写入 `state`。
fn parseWithHook(source: []const u8, state: *TestParserHook) !LintParseOutcome {
    var tokens: std.ArrayList(common.Token) = .empty;
    defer tokens.deinit(std.testing.allocator);
    var lex = try lexer.Lexer.newWithFeatures(source, common.features.default_set);
    while (true) {
        const tok = try lex.gen();
        try tokens.append(std.testing.allocator, tok);
        if (tok.tag == .end) break;
    }

    const file = common.FileId{ .index = 0, .generation = 0 };
    var p = Parser.newWithFeaturesAndLint(
        std.testing.allocator,
        source,
        tokens.items,
        common.features.default_set,
        state.hook(),
        file,
    );
    defer p.deinit();
    try p.parse();
    return .{
        .event_count = p.events.items.len,
        .error_count = p.errors.items.len,
    };
}

test "Parser confusing_newline 钩子在跨行续接处传入首个换行区间与提示区间" {
    {
        var state: TestParserHook = .{};
        defer state.deinit();
        _ = try parseWithHook("let x = 1\n+ 2\n", &state);
        try std.testing.expectEqual(@as(usize, 0), state.modifier_calls.items.len);
        try std.testing.expectEqual(@as(usize, 1), state.newline_calls.items.len);
        const call = state.newline_calls.items[0];
        try std.testing.expectEqual(common.FileId{ .index = 0, .generation = 0 }, call.file);
        try std.testing.expectEqual(common.TextRange{ .start = 9, .end = 10 }, call.first_nl_range);
        try std.testing.expectEqual(common.TextRange{ .start = 8, .end = 11 }, call.hint_range);
        try std.testing.expectEqualStrings("1", call.prev_text);
        try std.testing.expectEqualStrings("+", call.next_text);
    }

    {
        const return_src = "func f() {\n    return\n    1\n}\n";
        var state: TestParserHook = .{};
        defer state.deinit();
        _ = try parseWithHook(return_src, &state);
        try std.testing.expectEqual(@as(usize, 1), state.newline_calls.items.len);
        const return_pos = std.mem.indexOf(u8, return_src, "return").?;
        const return_nl = return_pos + "return".len;
        const one_pos = std.mem.indexOfPos(u8, return_src, return_nl + 1, "1").?;
        const call = state.newline_calls.items[0];
        try std.testing.expectEqual(common.TextRange{
            .start = @intCast(return_nl),
            .end = @intCast(return_nl + 1),
        }, call.first_nl_range);
        try std.testing.expectEqual(common.TextRange{
            .start = @intCast(return_pos),
            .end = @intCast(one_pos + 1),
        }, call.hint_range);
        try std.testing.expectEqualStrings("return", call.prev_text);
        try std.testing.expectEqualStrings("1", call.next_text);
    }

    // 声明边界终止的 `return`、跨行 `-` 与无表达式 `return` 均不触发钩子。
    const no_warning_cases = [_][]const u8{
        "func f() {\n    return\n}\n",
        "func f() {\n    return\n    let x = 1\n}\n",
        "func f() {\n    var a = 1\n    a\n    - 1\n}\n",
    };
    for (no_warning_cases) |src| {
        var state: TestParserHook = .{};
        defer state.deinit();
        _ = try parseWithHook(src, &state);
        try std.testing.expectEqual(@as(usize, 0), state.newline_calls.items.len);
    }
}

test "Parser redundant_modifier 钩子按声明类别、作用域与抽象性传入完整修饰符序列" {
    {
        const interface_src = "open interface A {\n}\n";
        var state: TestParserHook = .{};
        defer state.deinit();
        _ = try parseWithHook(interface_src, &state);
        try std.testing.expectEqual(@as(usize, 1), state.modifier_calls.items.len);
        const call = state.modifier_calls.items[0];
        try std.testing.expectEqual(common.SyntaxKind.interface_decl, call.decl_kind);
        try std.testing.expectEqual(lint_hook.ModifierScope.top_level, call.scope);
        try std.testing.expect(!call.owner_abstract);
        try std.testing.expectEqual(@as(usize, 1), call.modifier_count);
        try std.testing.expectEqual(common.Modifier.open, call.modifiers[0]);
        try std.testing.expectEqual(common.TextRange{ .start = 0, .end = 4 }, call.mod_ranges[0]);
        try std.testing.expectEqual(common.TextRange{ .start = 5, .end = 14 }, call.decl_range);
    }

    {
        const func_src = "public interface I1 {\n    public func foo(): Int64\n}\n";
        var state: TestParserHook = .{};
        defer state.deinit();
        _ = try parseWithHook(func_src, &state);
        try std.testing.expectEqual(@as(usize, 2), state.modifier_calls.items.len);
        const inner_public = std.mem.indexOfPos(u8, func_src, std.mem.indexOf(u8, func_src, "{").?, "public").?;
        const interface_kw = std.mem.indexOf(u8, func_src, "interface").?;
        const outer = state.modifier_calls.items[0];
        try std.testing.expectEqual(lint_hook.ModifierScope.top_level, outer.scope);
        try std.testing.expectEqual(common.SyntaxKind.interface_decl, outer.decl_kind);
        const inner = state.modifier_calls.items[1];
        try std.testing.expectEqual(common.SyntaxKind.func_decl, inner.decl_kind);
        try std.testing.expectEqual(lint_hook.ModifierScope.interface_body, inner.scope);
        try std.testing.expect(!inner.owner_abstract);
        try std.testing.expectEqual(@as(usize, 1), inner.modifier_count);
        try std.testing.expectEqual(common.Modifier.public, inner.modifiers[0]);
        try std.testing.expectEqual(common.TextRange{
            .start = @intCast(inner_public),
            .end = @intCast(inner_public + "public".len),
        }, inner.mod_ranges[0]);
        try std.testing.expectEqual(common.TextRange{
            .start = @intCast(interface_kw),
            .end = @intCast(interface_kw + "interface".len),
        }, inner.decl_range);
    }

    {
        const prop_src = "interface I {\n    public prop p: Int64\n}\n";
        var state: TestParserHook = .{};
        defer state.deinit();
        _ = try parseWithHook(prop_src, &state);
        try std.testing.expectEqual(@as(usize, 1), state.modifier_calls.items.len);
        const call = state.modifier_calls.items[0];
        try std.testing.expectEqual(common.SyntaxKind.prop_decl, call.decl_kind);
        try std.testing.expectEqual(lint_hook.ModifierScope.interface_body, call.scope);
        try std.testing.expectEqual(common.Modifier.public, call.modifiers[0]);
    }

    {
        const abstract_src = "abstract class A {\n    open abstract func f()\n}\n";
        var state: TestParserHook = .{};
        defer state.deinit();
        _ = try parseWithHook(abstract_src, &state);
        try std.testing.expectEqual(@as(usize, 2), state.modifier_calls.items.len);
        const top = state.modifier_calls.items[0];
        try std.testing.expectEqual(common.SyntaxKind.class_decl, top.decl_kind);
        try std.testing.expectEqual(lint_hook.ModifierScope.top_level, top.scope);
        const open_pos = std.mem.indexOf(u8, abstract_src, "open").?;
        const abstract_pos = std.mem.indexOfPos(u8, abstract_src, open_pos, "abstract").?;
        const inner = state.modifier_calls.items[1];
        try std.testing.expectEqual(common.SyntaxKind.func_decl, inner.decl_kind);
        try std.testing.expectEqual(lint_hook.ModifierScope.class_body, inner.scope);
        try std.testing.expect(inner.owner_abstract);
        try std.testing.expectEqual(@as(usize, 2), inner.modifier_count);
        try std.testing.expectEqual(common.Modifier.open, inner.modifiers[0]);
        try std.testing.expectEqual(common.Modifier.abstract, inner.modifiers[1]);
        try std.testing.expectEqual(common.TextRange{
            .start = @intCast(open_pos),
            .end = @intCast(open_pos + "open".len),
        }, inner.mod_ranges[0]);
        try std.testing.expectEqual(common.TextRange{
            .start = @intCast(abstract_pos),
            .end = @intCast(abstract_pos + "abstract".len),
        }, inner.mod_ranges[1]);
    }

    {
        const sealed_src = "public sealed class A {\n}\n";
        var state: TestParserHook = .{};
        defer state.deinit();
        _ = try parseWithHook(sealed_src, &state);
        try std.testing.expectEqual(@as(usize, 1), state.modifier_calls.items.len);
        const call = state.modifier_calls.items[0];
        try std.testing.expectEqual(common.SyntaxKind.class_decl, call.decl_kind);
        try std.testing.expectEqual(@as(usize, 2), call.modifier_count);
        try std.testing.expectEqual(common.Modifier.public, call.modifiers[0]);
        try std.testing.expectEqual(common.Modifier.sealed, call.modifiers[1]);
    }

    // 非抽象类体中的 abstract 不使 owner_abstract 为真，完整修饰符仍按源码顺序传入。
    {
        const non_abstract_src = "class A {\n    open abstract func f() {}\n}\n";
        var state: TestParserHook = .{};
        defer state.deinit();
        _ = try parseWithHook(non_abstract_src, &state);
        try std.testing.expectEqual(@as(usize, 1), state.modifier_calls.items.len);
        const call = state.modifier_calls.items[0];
        try std.testing.expectEqual(common.SyntaxKind.func_decl, call.decl_kind);
        try std.testing.expectEqual(lint_hook.ModifierScope.class_body, call.scope);
        try std.testing.expect(!call.owner_abstract);
        try std.testing.expectEqual(@as(usize, 2), call.modifier_count);
        try std.testing.expectEqual(common.Modifier.open, call.modifiers[0]);
        try std.testing.expectEqual(common.Modifier.abstract, call.modifiers[1]);
    }
}

test "Parser 语法 lint 钩子关闭与启用状态保持解析结果一致" {
    const source = "open interface A {\n    public func f()\n}\n";
    var tokens: std.ArrayList(common.Token) = .empty;
    defer tokens.deinit(std.testing.allocator);
    var lex = try lexer.Lexer.newWithFeatures(source, common.features.default_set);
    while (true) {
        const tok = try lex.gen();
        try tokens.append(std.testing.allocator, tok);
        if (tok.tag == .end) break;
    }

    var disabled = Parser.newWithFeatures(
        std.testing.allocator,
        source,
        tokens.items,
        common.features.default_set,
    );
    defer disabled.deinit();
    try std.testing.expect(disabled.lint_hook == null);
    try std.testing.expectEqual(common.FileId.invalid, disabled.file);
    try disabled.parse();

    var state: TestParserHook = .{};
    defer state.deinit();
    const enabled = try parseWithHook(source, &state);
    try std.testing.expectEqual(@as(usize, 2), state.modifier_calls.items.len);
    try std.testing.expectEqual(@as(usize, 0), state.newline_calls.items.len);
    try std.testing.expectEqual(disabled.events.items.len, enabled.event_count);
    try std.testing.expectEqual(disabled.errors.items.len, enabled.error_count);
}

test "Parser 乱序畸形 span 词法单元报 confused_newline 不越界且事件流保持平衡" {
    const gpa = std.testing.allocator;
    const source = "let x = a\n>>        ";
    const source_len: u32 = @intCast(source.len);
    const tokens = [_]common.Token{
        .{ .tag = .kw_let, .span = .{ .start = 0, .end = 3 } },
        .{ .tag = .identifier, .span = .{ .start = 4, .end = 5 } },
        .{ .tag = .assign, .span = .{ .start = 6, .end = 7 } },
        .{ .tag = .identifier, .span = .{ .start = 8, .end = 9 } },
        .{ .tag = .nl, .span = .{ .start = 9, .end = 10 } },
        // 首个 `>` 的 span 倒置（start > end），与后继 `>` 仍满足组合运算符的物理相邻判定，
        // 使首尾词法单元的安全区间乱序，覆盖 confusing_newline 文本切片边界。
        .{ .tag = .greater, .span = .{ .start = 18, .end = 10 } },
        .{ .tag = .greater, .span = .{ .start = 10, .end = 10 } },
        .{ .tag = .end, .span = .{ .start = source_len, .end = source_len } },
    };

    {
        var state: TestParserHook = .{};
        defer state.deinit();
        var parser = Parser.newWithFeaturesAndLint(
            gpa,
            source,
            tokens[0..],
            common.features.default_set,
            state.hook(),
            common.FileId.invalid,
        );
        defer parser.deinit();
        var res = try verifyParserEvents(gpa, &parser, source, false);
        defer res.deinit(gpa);
        try std.testing.expectEqual(@as(usize, 1), state.newline_calls.items.len);
        const call = state.newline_calls.items[0];
        try std.testing.expectEqual(common.TextRange{ .start = 9, .end = 10 }, call.first_nl_range);
        try std.testing.expectEqual(common.TextRange{ .start = 8, .end = 18 }, call.hint_range);
        try std.testing.expectEqualStrings("a", call.prev_text);
        try std.testing.expectEqualStrings("", call.next_text);
    }

    {
        var parser = Parser.newWithFeatures(
            gpa,
            source,
            tokens[0..],
            common.features.default_set,
        );
        defer parser.deinit();
        var res = try verifyParserEvents(gpa, &parser, source, false);
        defer res.deinit(gpa);
    }
}

test "Parser struct init 与主构造器按类体作用域上报冗余修饰符" {
    // 与 cjc 允许 struct 使用 init/主构造器修饰符的规则一致，解析器固定按类体作用域上报。
    // 注：该作用域类别不完全等同于「真实类体成员」，详见 `lint_hook.ModifierScope.class_body` 文档。
    const src =
        \\struct S {
        \\    public init() {}
        \\    public S() {}
        \\}
        \\
    ;
    var state: TestParserHook = .{};
    defer state.deinit();
    const outcome = try parseWithHook(src, &state);
    try std.testing.expectEqual(@as(usize, 0), outcome.error_count);
    try std.testing.expectEqual(@as(usize, 2), state.modifier_calls.items.len);

    const init_call = state.modifier_calls.items[0];
    try std.testing.expectEqual(common.SyntaxKind.init_decl, init_call.decl_kind);
    try std.testing.expectEqual(lint_hook.ModifierScope.class_body, init_call.scope);
    try std.testing.expectEqual(@as(usize, 1), init_call.modifier_count);
    try std.testing.expectEqual(common.Modifier.public, init_call.modifiers[0]);

    const ctor_call = state.modifier_calls.items[1];
    try std.testing.expectEqual(common.SyntaxKind.primary_ctor_decl, ctor_call.decl_kind);
    try std.testing.expectEqual(lint_hook.ModifierScope.class_body, ctor_call.scope);
    try std.testing.expectEqual(@as(usize, 1), ctor_call.modifier_count);
    try std.testing.expectEqual(common.Modifier.public, ctor_call.modifiers[0]);
}

test "Parser 冗余修饰符钩子区分抽象类真实成员与抽象类方法体内的局部声明" {
    {
        // 正例：抽象类真实成员函数仍按 class_body 且 owner_abstract 为真上报。
        const src = "abstract class A {\n    open abstract func f() {}\n}\n";
        var state: TestParserHook = .{};
        defer state.deinit();
        _ = try parseWithHook(src, &state);
        try std.testing.expectEqual(@as(usize, 2), state.modifier_calls.items.len);
        const member = state.modifier_calls.items[1];
        try std.testing.expectEqual(common.SyntaxKind.func_decl, member.decl_kind);
        try std.testing.expectEqual(lint_hook.ModifierScope.class_body, member.scope);
        try std.testing.expect(member.owner_abstract);
        try std.testing.expectEqual(@as(usize, 2), member.modifier_count);
    }

    {
        // 反例：抽象类方法体内的局部函数保留真实局部作用域，不受外层类 abstract 影响。
        const src = "abstract class A {\n    func f() {\n        open abstract func g() {}\n    }\n}\n";
        var state: TestParserHook = .{};
        defer state.deinit();
        _ = try parseWithHook(src, &state);
        try std.testing.expectEqual(@as(usize, 2), state.modifier_calls.items.len);
        const local_func = state.modifier_calls.items[1];
        try std.testing.expectEqual(common.SyntaxKind.func_decl, local_func.decl_kind);
        try std.testing.expectEqual(lint_hook.ModifierScope.other, local_func.scope);
        try std.testing.expect(!local_func.owner_abstract);
        try std.testing.expectEqual(@as(usize, 2), local_func.modifier_count);
        try std.testing.expectEqual(common.Modifier.open, local_func.modifiers[0]);
        try std.testing.expectEqual(common.Modifier.abstract, local_func.modifiers[1]);
    }

    {
        // 反例：带修饰符的局部变量同样不因节点解析容错映射而变成类体成员。
        const src = "abstract class A {\n    func f() {\n        public let x = 1\n    }\n}\n";
        var state: TestParserHook = .{};
        defer state.deinit();
        _ = try parseWithHook(src, &state);
        try std.testing.expectEqual(@as(usize, 2), state.modifier_calls.items.len);
        const local_var = state.modifier_calls.items[1];
        try std.testing.expectEqual(common.SyntaxKind.var_decl, local_var.decl_kind);
        try std.testing.expectEqual(lint_hook.ModifierScope.other, local_var.scope);
        try std.testing.expect(!local_var.owner_abstract);
        try std.testing.expectEqual(@as(usize, 1), local_var.modifier_count);
        try std.testing.expectEqual(common.Modifier.public, local_var.modifiers[0]);
    }
}

test "Parser.file 原样保存构造参数且钩子启用时写入回调" {
    const gpa = std.testing.allocator;
    const source = "open interface A {\n    public func f()\n}\n";
    var tokens: std.ArrayList(common.Token) = .empty;
    defer tokens.deinit(gpa);
    var lex = try lexer.Lexer.newWithFeatures(source, common.features.default_set);
    while (true) {
        const tok = try lex.gen();
        try tokens.append(gpa, tok);
        if (tok.tag == .end) break;
    }

    const file = common.FileId{ .index = 5, .generation = 3 };
    var disabled = Parser.newWithFeaturesAndLint(
        gpa,
        source,
        tokens.items,
        common.features.default_set,
        null,
        file,
    );
    defer disabled.deinit();
    try std.testing.expect(disabled.lint_hook == null);
    try std.testing.expectEqual(file, disabled.file);
    try disabled.parse();

    var state: TestParserHook = .{};
    defer state.deinit();
    var enabled = Parser.newWithFeaturesAndLint(
        gpa,
        source,
        tokens.items,
        common.features.default_set,
        state.hook(),
        file,
    );
    defer enabled.deinit();
    try std.testing.expectEqual(file, enabled.file);
    try enabled.parse();
    try std.testing.expectEqual(@as(usize, 2), state.modifier_calls.items.len);
    for (state.modifier_calls.items) |call| {
        try std.testing.expectEqual(file, call.file);
    }
}

test "Parser 修饰符单次分类保持标识符形态 common/specific 改写行为" {
    const gpa = std.testing.allocator;
    const source = "common func f() {}\nspecific func g() {}\n";
    var tokens: std.ArrayList(common.Token) = .empty;
    defer tokens.deinit(gpa);
    var lex = try lexer.Lexer.newWithFeatures(source, common.features.default_set);
    while (true) {
        const tok = try lex.gen();
        try tokens.append(gpa, tok);
        if (tok.tag == .end) break;
    }

    // 模拟外部传入的标识符形态上下文修饰符，覆盖解析器的改写路径。
    var common_start: u32 = 0;
    var specific_start: u32 = 0;
    for (tokens.items) |*tok| {
        if (tok.tag == .kw_common) {
            common_start = tok.span.start;
            tok.tag = .identifier;
        } else if (tok.tag == .kw_specific) {
            specific_start = tok.span.start;
            tok.tag = .identifier;
        }
    }

    var state: TestParserHook = .{};
    defer state.deinit();
    var parser = Parser.newWithFeaturesAndLint(
        gpa,
        source,
        tokens.items,
        common.features.default_set,
        state.hook(),
        common.FileId.invalid,
    );
    defer parser.deinit();
    try parser.parse();
    try std.testing.expectEqual(@as(usize, 0), parser.errors.items.len);
    try std.testing.expectEqual(@as(usize, 2), state.modifier_calls.items.len);
    try std.testing.expectEqual(common.SyntaxKind.func_decl, state.modifier_calls.items[0].decl_kind);
    try std.testing.expectEqual(common.Modifier.common, state.modifier_calls.items[0].modifiers[0]);
    try std.testing.expectEqual(common.SyntaxKind.func_decl, state.modifier_calls.items[1].decl_kind);
    try std.testing.expectEqual(common.Modifier.specific, state.modifier_calls.items[1].modifiers[0]);

    var saw_kw_common = false;
    var saw_kw_specific = false;
    for (parser.events.items) |ev| switch (ev) {
        .token => |tok| {
            if (tok.kind == .kw_common and tok.range.start == common_start) saw_kw_common = true;
            if (tok.kind == .kw_specific and tok.range.start == specific_start) saw_kw_specific = true;
        },
        else => {},
    };
    try std.testing.expect(saw_kw_common);
    try std.testing.expect(saw_kw_specific);
}

test "Parser 主构造器名 common/specific/late 不被当作修饰符" {
    const gpa = std.testing.allocator;
    const src =
        \\class C {
        \\    common() {}
        \\    specific() {}
        \\    late() {}
        \\}
        \\
    ;
    var r = try parseAndVerify(gpa, src);
    defer r.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), r.errors.items.len);
    try std.testing.expectEqual(@as(usize, 3), r.root.countKind(.primary_ctor_decl));

    // 三个名字都不应触发冗余修饰符回调（即没有被采集为修饰符）。
    var state: TestParserHook = .{};
    defer state.deinit();
    const outcome = try parseWithHook(src, &state);
    try std.testing.expectEqual(@as(usize, 0), outcome.error_count);
    try std.testing.expectEqual(@as(usize, 0), state.modifier_calls.items.len);
}
