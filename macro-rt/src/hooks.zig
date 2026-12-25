// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 宏包调用的 16 个 `CJ_*` 钩子实现。
//!
//! 宏包里的 `std.ast` 通过 `macro-shim` 的转发表调用这些入口，`fptr` 是 worker 传入的
//! `*MacroContext`，`macro-shim` 原样转交，中间没有任何解引用。每个入口在使用上下文之前
//! 检查 `MacroContext.aborted`：调用超时后上下文被有意保留但已被会话驱动放弃，入口必须立即
//! 返回（可空返回 `null`、`0` 或 `false`），不能再读写上下文或为此浪费工作。签名与
//! `stdlib/libs/std/ast/native/ast_api.h`、`ffi.cj` 逐参数一致：
//!
//! - 返回 `ParseRes*` 的入口由 worker 用 libc `malloc` 分配，仓颉侧用 `LibC.free` 释放；
//!   `node` 是带 4 字节长度头的缓冲区，`errMsg` 是 NUL 结尾字符串。返回 `null` 表示内存不足。
//! - token 缓冲区有两种布局：纯 token 流 `[u32 count][token]*`（`Tokens.toBytes`）与带长度头
//!   `[u32 byteSize][u32 count][token]*`（`GetTokensBytesWithHead`）。`CJ_AST_Lex` 输出后者，
//!   其余入口输入前者。
//! - 词法分析用的 lexer 部分表由 worker 启动参数设定：worker 解析 `--features` 后调用
//!   [`setLexerFeatures`]，本进程内全部解析入口沿用该表。
//!
//! 签名与钩子表布局不在这里定义：`ffi-abi` 模块就是 `macro-shim/src/ffi_abi.zig`，转发层与
//! worker 共用同一份登记，这里只重导出 [`ParseRes`]、[`Hooks`] 与 [`shim_abi_version`]。

const std = @import("std");
const common = @import("common");
const frontend = @import("frontend");
const wire = @import("wire.zig");
const token_kind = @import("token_kind.zig");
const flatbuffers = @import("flatbuffers");
const ast = @import("ast/encode.zig");
const fragment = @import("fragment.zig");
const ffi_abi = @import("ffi-abi");

/// `ast_api.h` 的 `StdAst::ParseRes`，与 `macro-shim` 共用 `ffi_abi` 里的定义。
pub const ParseRes = ffi_abi.ParseRes;

/// `macro-shim` 的钩子表布局版本，取自与转发层共用的 ABI 定义。
pub const shim_abi_version: u32 = ffi_abi.shim_abi_version;

/// 本进程内生效的 feature 总表与由它派生的 lexer 部分表，由 worker 启动参数设定。
///
/// 钩子入口没有携带启用表的参数，因此启用表放在进程级：worker 启动时解析一次后不再改变。
var active_features: common.features.FeatureSet = common.features.default_set;
/// 由 `active_features` 派生的 lexer 部分表，随 setter 一次性算出，避免每次钩子调用重复过滤。
var active_lexer_features: common.features.PartTable = common.features.default_lexer_table;

/// 设置本进程生效的 feature 总表，并派生 lexer 部分表供词法分析使用。
///
/// 本函数只在 worker 启动时调用一次。
pub fn setFeatures(set: common.features.FeatureSet) void {
    active_features = set;
    active_lexer_features = set.part(.lexer);
}

/// `ITEM_TYPE_*`：子宏通过 `setItem` 发送的消息类型码，与 `ffi.cj` 一致。
pub const ItemKind = enum(u8) {
    string = 1,
    int64 = 2,
    boolean = 3,
    tokens = 4,
};

/// 一条子宏消息。值的所有权归 `MacroContext.arena`，`value` 指向该内存。
pub const Item = struct {
    /// 消息键，NUL 结尾。
    key: [:0]const u8,
    /// 值类型码。
    kind: ItemKind,
    /// 值的地址：字符串为 NUL 结尾字节，`int64` 为 8 字节，`boolean` 为 1 字节，
    /// `tokens` 为带 4 字节长度头的 token 流。
    value: *const anyopaque,
};

/// 一个子宏写回的全部消息。
///
/// 与参考实现 `MacroCall` 的调用树对应：每个节点带自己的 `setItem` 消息与自己的子节点，
/// `CJ_GetChildMessages` 递归整棵子树并按全名匹配（`MacroCall::TraverseMacroNode`）。
pub const ChildMessages = struct {
    /// 子宏全名（参考实现的 `GetFullName()`）。
    name: []const u8,
    /// 该子宏 `setItem` 记录的消息，按写入顺序。
    items: []const Item,
    /// 该子宏自身收到的子宏消息，与调用树的层级一致。
    children: []const ChildMessages = &.{},
};

/// 调用点位置，行列从 1 起，与仓颉 `Position` 一致。
pub const Position = struct {
    file_id: u32,
    line: i32,
    column: i32,
};

/// 一次宏体调用。
pub const Invocation = struct {
    /// 宏函数地址，签名见 `InvokeUtil.h` 的 `CommonFuncPtrT` / `AttrFuncPtrT`。
    func: *const anyopaque,
    /// 是否带属性参数：带属性的宏函数多收一对 `(attr, attrLen)`。
    is_attr: bool,
    /// 属性 token 流 `[count][tokens]`。
    attr_bytes: []const u8,
    /// 输入 token 流 `[count][tokens]`。
    input_bytes: []const u8,
    /// 宏体返回的 token 流 `[count][tokens]`，由任务体填入；`null` 表示宏体未返回值。
    raw_product: ?[*]const u8 = null,
};

/// 单次宏体调用的上下文。
pub const MacroContext = struct {
    /// 上下文内存，持有子消息键值与产物，生命周期覆盖整次调用。
    arena: std.mem.Allocator,
    /// 会话标识。
    session_id: u64,
    /// 宏包全名（`org::a.b.c`）。
    package: []const u8,
    /// 宏全名（`a.b.Foo`）。
    name: []const u8,
    /// 调用点所在文件的标识。
    file_id: u32,
    /// 调用点区间，覆盖 `@` 与输入。
    call_range: common.TextRange,
    /// 宏名标识符区间。
    ident_range: common.TextRange,
    /// 调用点起点位置（`@` 的位置，1 起）。
    ///
    /// 产物 token 位置按整次调用判定（cjc `IsTokenInCurFile`/`RefreshNewTokensPos`）：
    /// 全部产物 token 都属于调用点文件且位置有效时保留各自原位置，否则全部改写为它。
    begin: Position,
    /// 调用点终点位置（调用区间结束位置，1 起），`CJ_AST_DiagReport` 的区间校验上界。
    end: Position,
    /// 父宏调用全名链，由外到内。
    parents: []const []const u8,
    /// 宏体上报的诊断，由会话驱动收集。
    diagnostics: *std.ArrayListUnmanaged(wire.MacroDiagnostic),
    /// 本宏 `setItem` 记录的消息。
    items: std.ArrayListUnmanaged(Item) = .empty,
    /// 子宏写回的消息，按子宏全名归组。
    children: std.ArrayListUnmanaged(ChildMessages) = .empty,
    /// 调用产物 token；会话驱动在宏体返回后解码填入。
    product: []const wire.WireToken = &.{},
    /// 待执行的宏体调用；`null` 表示本上下文没有挂起调用。
    invocation: ?*Invocation = null,
    /// 会话驱动是否已放弃本上下文（宏体调用超时）。
    ///
    /// 超时后 `expandCall` 已经返回、上下文单元被故意泄漏，而 cjthread 仍在运行并会继续回调
    /// `CJ_*`。置位后全部钩子入口直接返回，不再读写上下文内存。写入发生在等待线程、读取发生
    /// 在 cjthread，因此只通过 `@atomicStore`/`@atomicLoad` 访问。
    aborted: bool = false,

    /// 释放上下文持有的列表缓冲（`arena` 释放时一并回收）。
    pub fn deinit(self: *MacroContext) void {
        self.items.deinit(self.arena);
        self.children.deinit(self.arena);
    }
};

/// `RunCJTask` 的任务体：按 `MacroContext.invocation` 调用宏函数，产物写回上下文。
///
/// 宏函数返回的缓冲区由仓颉侧 `malloc` 分配，所有权交给会话驱动，由它解码后 `free`。
pub fn invokeTask(args: ?*anyopaque) callconv(.c) ?*anyopaque {
    const ctx = contextOf(args) orelse return null;
    // 等待已超时：会话驱动不再需要产物，宏体也不再执行。
    if (contextAborted(ctx)) return null;
    const inv = ctx.invocation orelse return null;

    const AttrFunc = *const fn (?*const anyopaque, i64, ?*const anyopaque, i64, ?*anyopaque) callconv(.c) ?*anyopaque;
    const PlainFunc = *const fn (?*const anyopaque, i64, ?*anyopaque) callconv(.c) ?*anyopaque;

    var raw: ?*anyopaque = null;
    if (inv.is_attr) {
        const func: AttrFunc = @ptrCast(inv.func);
        raw = func(inv.attr_bytes.ptr, @intCast(inv.attr_bytes.len), inv.input_bytes.ptr, @intCast(inv.input_bytes.len), ctx);
    } else {
        const func: PlainFunc = @ptrCast(inv.func);
        raw = func(inv.input_bytes.ptr, @intCast(inv.input_bytes.len), ctx);
    }
    if (raw) |ptr| inv.raw_product = @ptrCast(ptr);
    return null;
}

/// 钩子表布局：16 个 `CJ_*` 函数的实现地址，字段顺序与 `ast_api.h` 的声明顺序一致。
///
/// 布局定义在 `macro-shim/src/ffi_abi.zig`（`ffi-abi` 模块），转发层导出同布局的
/// `macro_shim_hooks`；worker 在 `dlopen` 之后把 `bound()` 的结果整体写入，转发层再逐个转交。
/// 两侧不各持一份，因此字段增删或换序只改那一处。
pub const Hooks = ffi_abi.Hooks;

/// 取出本模块 16 个钩子的地址表。
pub fn bound() Hooks {
    return .{
        .lex = @ptrCast(&CJ_AST_Lex),
        .parse_expr = @ptrCast(&CJ_AST_ParseExpr),
        .parse_decl = @ptrCast(&CJ_AST_ParseDecl),
        .parse_prop_member_decl = @ptrCast(&CJ_AST_ParsePropMemberDecl),
        .parse_primary_constructor = @ptrCast(&CJ_AST_ParsePrimaryConstructor),
        .parse_pattern = @ptrCast(&CJ_AST_ParsePattern),
        .parse_type = @ptrCast(&CJ_AST_ParseType),
        .parse_top_level = @ptrCast(&CJ_AST_ParseTopLevel),
        .parse_annotation_arguments = @ptrCast(&CJ_AST_ParseAnnotationArguments),
        .check_parent_context = @ptrCast(&CJ_CheckParentContext),
        .set_item_info = @ptrCast(&CJ_SetItemInfo),
        .get_child_messages = @ptrCast(&CJ_GetChildMessages),
        .check_add_space = @ptrCast(&CJ_CheckAddSpace),
        .diag_report = @ptrCast(&CJ_AST_DiagReport),
        .get_macro_position = @ptrCast(&CJ_GetMacroPosition),
        .float64_to_c_pointer = @ptrCast(&CJ_AST_Float64ToCPointer),
    };
}

/// `CJ_AST_DiagReport` 的成功返回码。
pub const diag_report_ok: u8 = 0;
/// `CJ_AST_DiagReport` 的区间越界返回码。
pub const diag_report_range_error: u8 = 1;
/// `CJ_AST_DiagReport` 的文件不符返回码。
pub const diag_report_file_id_error: u8 = 2;

/// 纯 token 流 `[u32 count][token]*` 的累计字节上限。
///
/// 宏体交回的缓冲区由 worker 与本模块分配，正常产物远小于该值；超过即判定非法，避免把
/// `pos` 推到缓冲区之外后越界读。
const max_token_buffer_bytes: usize = 64 << 20;

/// 单个 token 的最小线格式字节数：`kind` 2 + `value_len` 4 + 位置字段 14。
const min_token_bytes: usize = 20;

/// token 流的最大 token 数。
const max_token_count: u32 = 1 << 24;

/// 计算纯 token 流 `[u32 count][token]*` 的总字节数。
///
/// 宏体返回的缓冲区没有长度，只能按字段顺序走一遍。数量、单个 `value_len` 与累计字节数
/// 都不得超过上限；出现越界或数量异常时返回 `null`，调用方据此判定产物非法。
pub fn tokensByteLength(bytes: [*]const u8) ?usize {
    const count = std.mem.readInt(u32, bytes[0..4], .little);
    if (count > max_token_count) return null;
    var pos: usize = 4;
    var index: u32 = 0;
    while (index < count) : (index += 1) {
        // 剩余空间放不下一个最小 token 时不再读取字段。
        if (pos + min_token_bytes > max_token_buffer_bytes) return null;
        const kind = std.mem.readInt(u16, bytes[pos..][0..2], .little);
        const value_len = std.mem.readInt(u32, bytes[pos + 2 ..][0..4], .little);
        if (value_len > max_token_buffer_bytes) return null;
        pos += 6 + @as(usize, value_len) + 14;
        if (kind == token_kind.multiline_raw_string) pos += 2;
        if (pos > max_token_buffer_bytes) return null;
    }
    return pos;
}

fn contextOf(fptr: ?*anyopaque) ?*MacroContext {
    const raw = fptr orelse return null;
    return @ptrCast(@alignCast(raw));
}

/// 上下文是否已被会话驱动放弃（宏体调用超时）；置位后仍在运行的 cjthread 必须立即返回。
inline fn contextAborted(ctx: *const MacroContext) bool {
    return @atomicLoad(bool, &ctx.aborted, .acquire);
}

inline fn cStringSlice(p: ?[*:0]const u8) []const u8 {
    const s = p orelse return "";
    return std.mem.span(s);
}

fn decodeTokens(arena: std.mem.Allocator, bytes: ?[*]const u8) ![]wire.WireToken {
    const raw = bytes orelse return error.EmptyTokens;
    const len = tokensByteLength(raw) orelse return error.MalformedTokens;
    var dec = wire.Decoder.init(raw[0..len]);
    const tokens = try dec.getTokens(arena);
    try dec.finish();
    return tokens;
}

fn allocRes(node: ?[*]u8, message: ?[]const u8) ?*ParseRes {
    const res = std.heap.c_allocator.create(ParseRes) catch return null;
    var e_msg: ?[*:0]u8 = null;
    if (message) |text| {
        const buffer = std.heap.c_allocator.allocSentinel(u8, text.len, 0) catch {
            std.heap.c_allocator.destroy(res);
            return null;
        };
        @memcpy(buffer, text);
        e_msg = buffer.ptr;
    }
    res.* = .{ .node = node, .e_msg = e_msg };
    return res;
}

fn failureRes(message: []const u8) ?*ParseRes {
    return allocRes(null, message);
}

/// 解析类入口的公共实现：解码 token → 拼接文本 → 片段解析 → AST 编码。
fn parseFragment(
    kind: fragment.Kind,
    fptr: ?*anyopaque,
    tokens_bytes: ?[*]const u8,
    token_counter: ?*i64,
) ?*ParseRes {
    const arena = std.heap.c_allocator;
    var arena_state = std.heap.ArenaAllocator.init(arena);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const ctx = contextOf(fptr);
    // 上下文已放弃：宏体正在退出，不再为它做解析。
    if (ctx) |c| if (contextAborted(c)) return null;
    const file_id = if (ctx) |c| c.file_id else 0;
    const tokens = decodeTokens(alloc, tokens_bytes) catch return failureRes("Input tokens are empty or malformed.");
    const layout = fragment.layoutText(alloc, tokens) catch return null;

    var err_text: []const u8 = "";
    const result = (if (kind == .decl)
        fragment.parseWithCustomAnnotations(alloc, alloc, kind, layout.text, tokens, active_features, file_id, &err_text)
    else
        fragment.parse(alloc, alloc, kind, layout.text, tokens, active_features, file_id, &err_text)) catch |err| switch (err) {
        error.OutOfMemory => return null,
        error.ParseFailed => return failureRes(err_text),
        else => return failureRes(@errorName(err)),
    };

    var builder = flatbuffers.Builder.init(alloc) catch return null;
    defer builder.deinit();
    var encoder = ast.Ctx.init(alloc, &builder, layout.text, file_id);
    defer encoder.deinit();
    encoder.source_map = result.source_map;
    const encoded = ast.emit(&encoder, result.root_kind, .{
        .node = result.root,
        .start = result.root_start,
        .index = 0,
    }) catch |err| switch (err) {
        error.OutOfMemory => return null,
        else => return failureRes("Failed to encode the fragment AST."),
    };

    const out = std.heap.c_allocator.alloc(u8, encoded.len) catch return null;
    @memcpy(out, encoded);
    if (token_counter) |counter| counter.* = @intCast(result.processed_tokens);
    return allocRes(out.ptr, null);
}

/// 词法分析入口：输出带长度头的 token 流，末尾包含 `END`。
///
/// 与参考实现一致，源码 `>>=` 紧跟 `>` 会被切成 `>>`（`RSHIFT`）与 `=>`，避免渲染出的文本被
/// 再次词法分析时重新合并（`>=` 紧跟 `>` 两侧都得到 `>` 与 `=>`）；宏展开中（`fptr != null`）
/// 所有 token 的位置改写成调用点起点。
pub export fn CJ_AST_Lex(fptr: ?*anyopaque, code: ?[*]const u8, code_len: i64) callconv(.c) ?*ParseRes {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();

    const ctx = contextOf(fptr);
    // 上下文已放弃：解析结果无人接收，交给调用方尽快返回。
    if (ctx) |c| if (contextAborted(c)) return null;

    const source: []const u8 = if (code) |ptr| blk: {
        if (code_len <= 0) break :blk "";
        break :blk ptr[0..@intCast(code_len)];
    } else "";

    var lexer = frontend.lexer.Lexer.newWithTable(source, active_lexer_features) catch
        return failureRes("Failed to lex the input: source is too large.");
    var raw: std.ArrayListUnmanaged(common.Token) = .empty;
    while (true) {
        const tok = lexer.gen() catch return failureRes("Failed to lex the input.");
        raw.append(alloc, tok) catch return null;
        if (tok.tag == .end) break;
    }

    var line_index: common.LineIndex = .{};
    defer line_index.deinit(alloc);
    var out: std.ArrayListUnmanaged(LexToken) = .empty;
    var illegal_error: ?[]const u8 = null;

    var index: usize = 0;
    while (index < raw.items.len) {
        const rest = raw.items[index..];
        // 源码 `>>=>`（`>>=` 紧跟 `>`）：参考实现 `TryCombineDoubleArrow` 切成 `>>`（`RSHIFT`）
        // 与 `=>`。前端词法把 `=`+`>` 合成单个 `double_arrow`，因此这里的序列是
        // `>` + `>` + `=>`；同理 `>=` 紧跟 `>`（源码 `>=>`）已经是 `>` + `=>`，无需改写。
        if (rest.len >= 3 and rest[0].tag == .greater and rest[1].tag == .greater and
            rest[2].tag == .double_arrow and
            isAdjacent(rest[0], rest[1]) and isAdjacent(rest[1], rest[2]))
        {
            tryAppendLexed(&out, alloc, ctx, source, &line_index, .greater, ">>", rest[0].span.start, token_kind.rshift) catch return null;
            tryAppendLexed(&out, alloc, ctx, source, &line_index, .double_arrow, "=>", rest[0].span.start + 2, null) catch return null;
            index += 3;
            continue;
        }
        const tok = raw.items[index];
        if (tok.tag == .illegal and illegal_error == null) {
            illegal_error = describeIllegal(alloc, source, &line_index, tok) catch null;
        }
        const value = tokenValue(source, tok);
        const position = tokenPosition(alloc, ctx, source, &line_index, tok.span.start);
        out.append(alloc, .{ .token = .{
            .tag = tok.tag,
            .value = value.text,
            .file_id = position.file_id,
            .line = position.line,
            .column = position.column,
            .is_single_quote = value.is_single_quote,
            .delimiter_num = value.delimiter_num,
        } }) catch return null;
        index += 1;
    }

    if (illegal_error) |message| return failureRes(message);

    var encoder = wire.FrameEncoder.init(alloc);
    defer encoder.deinit();
    putLexTokens(&encoder, out.items) catch return null;
    const body = encoder.buf.items;
    const total = 4 + body.len;
    if (total > std.math.maxInt(u32)) return failureRes("Token stream is too large.");
    const buffer = std.heap.c_allocator.alloc(u8, total) catch return null;
    std.mem.writeInt(u32, buffer[0..4], @intCast(total), .little);
    @memcpy(buffer[4..], body);
    return allocRes(buffer.ptr, null);
}

fn isAdjacent(a: common.Token, b: common.Token) bool {
    return a.span.end == b.span.start;
}

/// 词法输出项：标签用于渲染与空白判定，线格式数值另存。
///
/// `common.TokenTag` 没有 `>>`、`>>=`、`>=` 这类组合标签（见 `token_kind.zig` 模块文档），
/// 而参考实现 `CJ_AST_Lex` 在 `>>=`+`>` 处产出单个 `RSHIFT`。这类 token 的标签取 `greater`
/// （渲染与空白判定按 `>` 处理），写进线格式的数值由 `kind` 单独给出。
const LexToken = struct {
    token: wire.WireToken,
    /// 线格式数值；`null` 表示由 `token.tag` 经 `token_kind.toCj` 推导。
    kind: ?token_kind.CjKind = null,
};

/// 把词法结果写成 token 线格式：`u32 count` 加每个 token 的定长字段与 `value`。
///
/// 布局与 `wire.FrameEncoder.putTokens` 相同（见 `wire.zig` 模块文档），区别仅在
/// `LexToken.kind` 可以覆盖按标签推导的数值；测试「词法输出编码与 wire 的 token 编码一致」
/// 保证两者不漂移。
fn putLexTokens(encoder: *wire.FrameEncoder, tokens: []const LexToken) wire.WireError!void {
    if (tokens.len > std.math.maxInt(u32)) return error.TooLarge;
    try encoder.putU32(@intCast(tokens.len));
    for (tokens) |entry| {
        const tok = entry.token;
        const kind = entry.kind orelse token_kind.toCj(tok.tag);
        try encoder.putU16(kind);
        try encoder.putStr(tok.value);
        try encoder.putU32(tok.file_id);
        try encoder.putI32(tok.line);
        try encoder.putI32(tok.column);
        try encoder.putU16(if (tok.is_single_quote) 1 else 0);
        if (kind == token_kind.multiline_raw_string) try encoder.putU16(tok.delimiter_num);
    }
}

fn describeIllegal(
    alloc: std.mem.Allocator,
    source: []const u8,
    line_index: *common.LineIndex,
    tok: common.Token,
) ![]const u8 {
    const pos = line_index.positionOf(alloc, source, tok.span.start) catch return "Failed to lex the input.";
    return std.fmt.allocPrint(alloc, "Unexpected token at {d}:{d}\n", .{ pos.line + 1, pos.column + 1 });
}

/// token 位置：宏展开中统一改写为调用点起点，否则取词法器自身位置且文件标识为 0。
fn tokenPosition(
    alloc: std.mem.Allocator,
    ctx: ?*MacroContext,
    source: []const u8,
    line_index: *common.LineIndex,
    offset: u32,
) Position {
    if (ctx) |c| return c.begin;
    const pos = line_index.positionOf(alloc, source, offset) catch
        return .{ .file_id = 0, .line = 1, .column = 1 };
    return .{ .file_id = 0, .line = @intCast(pos.line + 1), .column = @intCast(pos.column + 1) };
}

/// 按仓颉 `Token` 的约定从源码中切出 `value`（字面量去掉定界符）：与主进程构造输入
/// token 共用 `common.token.value`，避免 J 字符串、字节字面量与 CRLF 换行在两侧出现分歧。
const tokenValue = common.token.value;

/// 追加一个词法输出项：位置由 `offset` 换算，线格式数值由 `kind` 覆盖（`null` 表示按标签推导）。
fn tryAppendLexed(
    out: *std.ArrayListUnmanaged(LexToken),
    alloc: std.mem.Allocator,
    ctx: ?*MacroContext,
    source: []const u8,
    line_index: *common.LineIndex,
    tag: common.TokenTag,
    value: []const u8,
    offset: u32,
    kind: ?token_kind.CjKind,
) std.mem.Allocator.Error!void {
    const position = tokenPosition(alloc, ctx, source, line_index, offset);
    try out.append(alloc, .{ .token = .{
        .tag = tag,
        .value = value,
        .file_id = position.file_id,
        .line = position.line,
        .column = position.column,
    }, .kind = kind });
}

/// `CJ_AST_ParseExpr`：表达式片段，成功时回写消费的 token 数。
pub export fn CJ_AST_ParseExpr(fptr: ?*anyopaque, tokens_bytes: ?[*]const u8, token_counter: ?*i64) callconv(.c) ?*ParseRes {
    return parseFragment(.expr, fptr, tokens_bytes, token_counter);
}

/// `CJ_AST_ParseDecl`：声明片段，成功时回写消费的 token 数。
pub export fn CJ_AST_ParseDecl(fptr: ?*anyopaque, tokens_bytes: ?[*]const u8, token_counter: ?*i64) callconv(.c) ?*ParseRes {
    return parseFragment(.decl, fptr, tokens_bytes, token_counter);
}

/// `CJ_AST_ParsePropMemberDecl`：属性访问器片段。
pub export fn CJ_AST_ParsePropMemberDecl(fptr: ?*anyopaque, tokens_bytes: ?[*]const u8) callconv(.c) ?*ParseRes {
    return parseFragment(.prop_member, fptr, tokens_bytes, null);
}

/// `CJ_AST_ParsePrimaryConstructor`：主构造器片段。
pub export fn CJ_AST_ParsePrimaryConstructor(fptr: ?*anyopaque, tokens_bytes: ?[*]const u8) callconv(.c) ?*ParseRes {
    return parseFragment(.primary_ctor, fptr, tokens_bytes, null);
}

/// `CJ_AST_ParsePattern`：模式片段，成功时回写消费的 token 数。
pub export fn CJ_AST_ParsePattern(fptr: ?*anyopaque, tokens_bytes: ?[*]const u8, token_counter: ?*i64) callconv(.c) ?*ParseRes {
    return parseFragment(.pattern, fptr, tokens_bytes, token_counter);
}

/// `CJ_AST_ParseType`：类型片段，成功时回写消费的 token 数。
pub export fn CJ_AST_ParseType(fptr: ?*anyopaque, tokens_bytes: ?[*]const u8, token_counter: ?*i64) callconv(.c) ?*ParseRes {
    return parseFragment(.type, fptr, tokens_bytes, token_counter);
}

/// `CJ_AST_ParseTopLevel`：整份文件片段。
pub export fn CJ_AST_ParseTopLevel(fptr: ?*anyopaque, tokens_bytes: ?[*]const u8) callconv(.c) ?*ParseRes {
    return parseFragment(.top_level, fptr, tokens_bytes, null);
}

/// `CJ_AST_ParseAnnotationArguments`：自定义注解实参片段；该入口没有调用点上下文。
pub export fn CJ_AST_ParseAnnotationArguments(tokens_bytes: ?[*]const u8) callconv(.c) ?*ParseRes {
    return parseFragment(.annotation_args, null, tokens_bytes, null);
}

/// `CJ_CheckParentContext`：按全名逐项比较父链；`report` 为真时把失败记入诊断。
pub export fn CJ_CheckParentContext(fptr: ?*anyopaque, parent: ?[*:0]const u8, report: bool) callconv(.c) bool {
    const ctx = contextOf(fptr) orelse return false;
    if (contextAborted(ctx)) return false;
    const name = cStringSlice(parent);
    for (ctx.parents) |candidate| {
        if (std.mem.eql(u8, candidate, name)) return true;
    }
    if (report) {
        const message = std.fmt.allocPrint(
            ctx.arena,
            "Parent macro context check failed for macro '{s}'.",
            .{name},
        ) catch return false;
        ctx.diagnostics.append(ctx.arena, .{
            .severity = .err,
            .file_id = ctx.file_id,
            .begin = .{ .line = ctx.begin.line, .column = ctx.begin.column },
            .end = .{ .line = ctx.end.line, .column = ctx.end.column },
            .message = message,
            .hint = "",
        }) catch return false;
    }
    return false;
}

/// `CJ_SetItemInfo`：记录子宏消息。
///
/// 所有权约定与参考实现 `MacroCall::SetItemMacroContext` 一致：`key` 与 `value` 由仓颉侧
/// （`ffi.cj` 的 `setItem`）用 `malloc` 分配，调用即把所有权交给宿主，调用方此后既不释放也
/// 不再读取。参考实现把这两个指针记进 `recordMacroInfo`，在整批宏求值结束时统一 `free`；
/// 本实现把内容复制进 `MacroContext.arena`（与父宏读取的消息同寿命）后立即 `free` 调用方
/// 缓冲，对调用方的约定相同，且不依赖宏求值的收尾时机。`tokens` 值按参考实现先 `free`
/// 再换成带 4 字节长度头的 arena 缓冲。
pub export fn CJ_SetItemInfo(fptr: ?*anyopaque, key: ?[*:0]const u8, value: ?*anyopaque, kind: u8) callconv(.c) void {
    // 任何返回路径都必须释放转交过来的缓冲，包括上下文缺失、已放弃与记录失败。
    defer releaseCallerBuffers(key, value);

    const ctx = contextOf(fptr) orelse return;
    if (contextAborted(ctx)) return;
    const kind_value = std.enums.fromInt(ItemKind, kind) orelse return;
    const key_text = ctx.arena.dupeSentinel(u8, cStringSlice(key), 0) catch return;

    const item: Item = switch (kind_value) {
        .string => blk: {
            const text = cStringSlice(@ptrCast(value));
            const copy = ctx.arena.dupeSentinel(u8, text, 0) catch return;
            break :blk .{ .key = key_text, .kind = .string, .value = @ptrCast(copy.ptr) };
        },
        .int64 => blk: {
            const raw: *const i64 = @ptrCast(@alignCast(value orelse return));
            const cell = ctx.arena.create(i64) catch return;
            cell.* = raw.*;
            break :blk .{ .key = key_text, .kind = .int64, .value = @ptrCast(cell) };
        },
        .boolean => blk: {
            const raw: *const bool = @ptrCast(@alignCast(value orelse return));
            const cell = ctx.arena.create(bool) catch return;
            cell.* = raw.*;
            break :blk .{ .key = key_text, .kind = .boolean, .value = @ptrCast(cell) };
        },
        .tokens => blk: {
            const raw: [*]const u8 = @ptrCast(value orelse return);
            const len = tokensByteLength(raw) orelse return;
            // `Tokens.toBytes()` 没有长度头，`Tokens(buf)` 需要长度头，因此补上。
            const total = 4 + len;
            if (total > std.math.maxInt(u32)) return;
            const buffer = ctx.arena.alloc(u8, total) catch return;
            std.mem.writeInt(u32, buffer[0..4], @intCast(total), .little);
            @memcpy(buffer[4..], raw[0..len]);
            break :blk .{ .key = key_text, .kind = .tokens, .value = @ptrCast(buffer.ptr) };
        },
    };
    ctx.items.append(ctx.arena, item) catch {};
}

/// 释放 `CJ_SetItemInfo` 接管过来的调用方缓冲；`null` 指针跳过。
fn releaseCallerBuffers(key: ?[*:0]const u8, value: ?*anyopaque) void {
    if (key) |ptr| std.c.free(@ptrCast(@constCast(ptr)));
    if (value) |ptr| std.c.free(ptr);
}

/// `CJ_GetChildMessages`：组装以空指针结尾的三层指针数组，返回值由调用方释放。
///
/// 外层是每段消息的 `void**` 数组，以 `null` 结尾；每段内部是 `[key, value, typeByte]` 三元组
/// 序列，同样以 `null` 结尾。段与外层用 libc `malloc` 分配，与仓颉侧的 `LibC.free` 对应。
///
/// 匹配规则与参考实现 `MacroCall::TraverseMacroNode` 一致：递归整棵子调用树，逐节点按全名
/// （`GetFullName()`）比较，命中的每个节点各自成为一段（自身在前，随后按子节点顺序深度优先）。
pub export fn CJ_GetChildMessages(fptr: ?*anyopaque, children: ?[*:0]const u8) callconv(.c) ?*?*?*anyopaque {
    const ctx = contextOf(fptr) orelse return null;
    if (contextAborted(ctx)) return null;
    const name = cStringSlice(children);

    var matched: std.ArrayListUnmanaged(ChildMessages) = .empty;
    defer matched.deinit(ctx.arena);
    collectChildMessages(ctx.arena, ctx.name, ctx.items.items, ctx.children.items, name, &matched) catch return null;
    if (matched.items.len == 0) return null;

    const outer = std.heap.c_allocator.alloc(?[*]?*anyopaque, matched.items.len + 1) catch return null;
    outer[matched.items.len] = null;
    for (matched.items, 0..) |entry, index| {
        const inner = std.heap.c_allocator.alloc(?*anyopaque, entry.items.len * 3 + 1) catch {
            // 已分配的段由仓颉侧在读到 `null` 后释放；这里只释放外层。
            std.heap.c_allocator.free(outer[0..index]);
            return null;
        };
        for (entry.items, 0..) |item, item_index| {
            const slot = item_index * 3;
            inner[slot] = @ptrCast(@constCast(item.key.ptr));
            inner[slot + 1] = @constCast(item.value);
            const type_cell = ctx.arena.create(u8) catch {
                std.heap.c_allocator.free(inner);
                std.heap.c_allocator.free(outer[0..index]);
                return null;
            };
            type_cell.* = @backingInt(item.kind);
            inner[slot + 2] = @ptrCast(type_cell);
        }
        inner[entry.items.len * 3] = null;
        outer[index] = inner.ptr;
    }
    return @ptrCast(outer.ptr);
}

/// 递归收集与 `name` 匹配的消息段。
///
/// `node_name` 与 `items` 是本节点的全名与 `setItem` 消息，`children` 是它的子节点；节点自身
/// 命中时先追加自己，再按顺序深度优先递归子节点，与参考实现 `TraverseMacroNode` 的顺序一致。
fn collectChildMessages(
    alloc: std.mem.Allocator,
    node_name: []const u8,
    items: []const Item,
    children: []const ChildMessages,
    name: []const u8,
    out: *std.ArrayListUnmanaged(ChildMessages),
) std.mem.Allocator.Error!void {
    if (std.mem.eql(u8, node_name, name)) {
        try out.append(alloc, .{ .name = node_name, .items = items, .children = children });
    }
    for (children) |child| {
        try collectChildMessages(alloc, child.name, child.items, child.children, name, out);
    }
}

/// `CJ_CheckAddSpace`：逐对判定是否补空格，末项固定为 `false`。
///
/// 仓颉侧（`tokens.cj` 的 `Tokens.toString`）用 `LibC.malloc` 分配标记数组后逐项读取，
/// 因此失败路径不能留下未初始化的值：解不出 token 流时按缓冲头部的数量把标记得写为
/// `false`。参考实现对空 token 流是显式断言（`CJC_ASSERT(tokens.size() != 0)`），
/// 这里同样断言。
pub export fn CJ_CheckAddSpace(tokens_bytes: ?[*]const u8, space_flag: ?[*]bool) callconv(.c) void {
    const flags = space_flag orelse return;
    var arena_state = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena_state.deinit();
    const tokens = decodeTokens(arena_state.allocator(), tokens_bytes) catch {
        if (tokens_bytes) |raw| {
            const count = std.mem.readInt(u32, raw[0..4], .little);
            @memset(flags[0..@min(count, max_token_count)], false);
        }
        return;
    };
    std.debug.assert(tokens.len != 0);
    if (tokens.len == 0) return;
    for (0..tokens.len - 1) |index| {
        flags[index] = fragment.needsSpace(tokens[index].tag, tokens[index + 1].tag);
    }
    flags[tokens.len - 1] = false;
}

/// `CJ_AST_DiagReport`：按宏体给出的 token 计算位置区间，校验后记录诊断并回传。
///
/// 与参考实现 `ast_api.cpp` 的 `CJ_AST_DiagReport` 一致：区间取
/// `tokens[0].Begin() .. tokens.back().End()`，末尾 `NL` 回退到它的起点（避免诊断下划线被尾部
/// 换行拉长），仅在 tokens 非空时校验 `begin` 严格大于调用点起点且 `end` 不超过调用点终点。
/// 诊断本身保留宏体上报的位置区间，不再替换成宏名区间。
///
/// 偏离：tokens 为空时参考实现用「`@` 位置 .. 宏名末尾」，本模块只有宏名的字节区间而没有
/// 它的行列，因此退回调用点区间（`ctx.begin .. ctx.end`）。
pub export fn CJ_AST_DiagReport(
    fptr: ?*anyopaque,
    level: ?*const i32,
    tokens_bytes: ?[*]const u8,
    message: ?[*:0]const u8,
    hint: ?[*:0]const u8,
) callconv(.c) u8 {
    const ctx = contextOf(fptr) orelse return diag_report_ok;
    if (contextAborted(ctx)) return diag_report_ok;
    const severity: common.Severity = switch ((level orelse return diag_report_ok).*) {
        0 => .err,
        1 => .warning,
        else => return diag_report_ok,
    };

    var arena_state = std.heap.ArenaAllocator.init(std.heap.c_allocator);
    defer arena_state.deinit();
    const alloc = arena_state.allocator();
    const tokens = decodeTokens(alloc, tokens_bytes) catch return diag_report_range_error;

    var begin: wire.SourcePosition = .{ .line = ctx.begin.line, .column = ctx.begin.column };
    var end: wire.SourcePosition = .{ .line = ctx.end.line, .column = ctx.end.column };
    if (tokens.len != 0) {
        begin = .{ .line = tokens[0].line, .column = tokens[0].column };
        const last = tokens[tokens.len - 1];
        // 末尾 `NL` 的终点回退到它的起点：参考实现为避免诊断下划线被换行拉长而做的特例。
        end = if (last.tag == .nl)
            .{ .line = last.line, .column = last.column }
        else
            tokenEndPosition(alloc, last);
    }

    if (tokens.len != 0 and tokens[0].file_id != ctx.begin.file_id) return diag_report_file_id_error;
    if (tokens.len != 0) {
        const call_begin: wire.SourcePosition = .{ .line = ctx.begin.line, .column = ctx.begin.column };
        const call_end: wire.SourcePosition = .{ .line = ctx.end.line, .column = ctx.end.column };
        if (!positionLess(call_begin, begin) or positionLess(call_end, end)) return diag_report_range_error;
    }

    const message_copy = ctx.arena.dupe(u8, cStringSlice(message)) catch return diag_report_range_error;
    const hint_copy = ctx.arena.dupe(u8, cStringSlice(hint)) catch return diag_report_range_error;
    ctx.diagnostics.append(ctx.arena, .{
        .severity = severity,
        .file_id = ctx.file_id,
        .begin = begin,
        .end = end,
        .message = message_copy,
        .hint = hint_copy,
    }) catch return diag_report_range_error;
    return diag_report_ok;
}

/// token 终点位置：在起点上按 token 的源码文本宽度推进列。
///
/// 线格式只带 token 起点，终点按文本宽度推算；跨行的 token 实际会换行，这里仍只推进列。
fn tokenEndPosition(alloc: std.mem.Allocator, token: wire.WireToken) wire.SourcePosition {
    var text: std.ArrayListUnmanaged(u8) = .empty;
    defer text.deinit(alloc);
    fragment.appendTokenText(&text, alloc, token) catch {};
    return .{ .line = token.line, .column = token.column + @as(i32, @intCast(text.items.len)) };
}

fn positionLess(a: wire.SourcePosition, b: wire.SourcePosition) bool {
    if (a.line != b.line) return a.line < b.line;
    return a.column < b.column;
}

/// `CJ_GetMacroPosition`：回写调用点起点（`@` 的位置）。
pub export fn CJ_GetMacroPosition(fptr: ?*anyopaque, file_id: ?*u32, line: ?*i32, column: ?*i32) callconv(.c) void {
    const ctx = contextOf(fptr) orelse return;
    if (contextAborted(ctx)) return;
    if (file_id) |out| out.* = ctx.begin.file_id;
    if (line) |out| out.* = ctx.begin.line;
    if (column) |out| out.* = ctx.begin.column;
}

/// `CJ_AST_Float64ToCPointer`：把 `Float64` 格式化成 NUL 结尾文本。
///
/// 整数值按定点 1 位小数输出（`1.0`），其余按 16 位有效数字输出并去掉尾随零，与
/// `setprecision(1)` / `setprecision(16)` 的默认格式一致。
pub export fn CJ_AST_Float64ToCPointer(num: f64) callconv(.c) ?[*:0]u8 {
    var buffer: [400]u8 = undefined;
    const text = formatFloat64(&buffer, num) catch return null;
    const out = std.heap.c_allocator.allocSentinel(u8, text.len, 0) catch return null;
    @memcpy(out, text);
    return out.ptr;
}

fn formatFloat64(buffer: []u8, num: f64) ![]const u8 {
    if (!std.math.isFinite(num)) {
        return std.fmt.float.render(buffer, num, .{ .mode = .decimal });
    }
    if (@trunc(num) == num) {
        return std.fmt.float.render(buffer, num, .{ .mode = .decimal, .precision = 1 });
    }
    var fraction_digits: usize = 0;
    const magnitude = @floor(@log10(@abs(num)));
    const integer_digits = magnitude + 1;
    if (integer_digits < 16) fraction_digits = @intFromFloat(16 - integer_digits);
    const rendered = try std.fmt.float.render(buffer, num, .{ .mode = .decimal, .precision = fraction_digits });
    var end = rendered.len;
    if (std.mem.indexOfScalar(u8, rendered, '.') != null) {
        while (end > 1 and rendered[end - 1] == '0') end -= 1;
        if (end > 1 and rendered[end - 1] == '.') end -= 1;
    }
    return rendered[0..end];
}

test "CheckAddSpace 钩子按参考规则写入标记" {
    var encoder = wire.FrameEncoder.init(std.testing.allocator);
    defer encoder.deinit();
    const tokens = [_]wire.WireToken{
        .{ .tag = .identifier, .value = "a" },
        .{ .tag = .greater, .value = ">" },
        .{ .tag = .assign, .value = "=" },
        .{ .tag = .identifier, .value = "b" },
    };
    try encoder.putTokens(&tokens);
    var flags = [_]bool{ true, true, true, true };
    CJ_CheckAddSpace(encoder.buf.items.ptr, &flags);
    try std.testing.expectEqual(true, flags[0]);
    try std.testing.expectEqual(false, flags[1]);
    try std.testing.expectEqual(true, flags[2]);
    try std.testing.expectEqual(false, flags[3]);
}

test "词法钩子输出可被线格式解码" {
    const gpa = std.testing.allocator;
    const res = CJ_AST_Lex(null, "a >= 1", 6) orelse return error.OutOfMemory;
    defer std.heap.c_allocator.destroy(res);
    defer if (res.e_msg) |msg| std.heap.c_allocator.free(std.mem.span(msg));
    defer if (res.node) |node| {
        const total = std.mem.readInt(u32, node[0..4], .little);
        std.heap.c_allocator.free(node[0..total]);
    };
    try std.testing.expect(res.e_msg == null);
    const node = res.node.?;
    const total = std.mem.readInt(u32, node[0..4], .little);
    var decoder = wire.Decoder.init(node[4..total]);
    const tokens = try decoder.getTokens(gpa);
    defer {
        for (tokens) |tok| gpa.free(tok.value);
        gpa.free(tokens);
    }
    try decoder.finish();
    try std.testing.expectEqual(common.TokenTag.identifier, tokens[0].tag);
    try std.testing.expectEqualStrings("a", tokens[0].value);
    try std.testing.expectEqual(common.TokenTag.greater, tokens[1].tag);
    try std.testing.expectEqualStrings(">", tokens[1].value);
    try std.testing.expectEqual(common.TokenTag.assign, tokens[2].tag);
    try std.testing.expectEqualStrings("=", tokens[2].value);
    try std.testing.expectEqual(common.TokenTag.integer_literal, tokens[3].tag);
    try std.testing.expectEqual(common.TokenTag.end, tokens[4].tag);
}

test "词法钩子把相邻的 >= > 输出为 > 与 =>" {
    const gpa = std.testing.allocator;
    const res = CJ_AST_Lex(null, "a>=>b", 5) orelse return error.OutOfMemory;
    defer std.heap.c_allocator.destroy(res);
    defer if (res.e_msg) |msg| std.heap.c_allocator.free(std.mem.span(msg));
    defer if (res.node) |node| {
        const total = std.mem.readInt(u32, node[0..4], .little);
        std.heap.c_allocator.free(node[0..total]);
    };
    const node = res.node.?;
    const total = std.mem.readInt(u32, node[0..4], .little);
    var decoder = wire.Decoder.init(node[4..total]);
    const tokens = try decoder.getTokens(gpa);
    defer {
        for (tokens) |tok| gpa.free(tok.value);
        gpa.free(tokens);
    }
    try std.testing.expectEqual(common.TokenTag.greater, tokens[1].tag);
    try std.testing.expectEqual(common.TokenTag.double_arrow, tokens[2].tag);
    try std.testing.expectEqualStrings("=>", tokens[2].value);
    try std.testing.expectEqual(common.TokenTag.identifier, tokens[3].tag);
}

/// 线格式 token 的数值与文本。
const RawLexed = struct {
    kind: token_kind.CjKind,
    value: []const u8,
};

/// 用 `CJ_AST_Lex` 词法分析一段源码，按线格式返回每个 token 的数值与文本。
///
/// 返回的文本由 `arena` 持有。不能经 `wire.Decoder.getTokens` 断言数值：`>>`（`RSHIFT`）
/// 与 `>`（`GT`）解码回 `common.TokenTag` 后都是 `greater`，只有线格式数值能区分。
fn lexRaw(arena: std.mem.Allocator, source: []const u8) ![]RawLexed {
    const res = CJ_AST_Lex(null, source.ptr, @intCast(source.len)) orelse return error.OutOfMemory;
    defer std.heap.c_allocator.destroy(res);
    defer if (res.e_msg) |msg| std.heap.c_allocator.free(std.mem.span(msg));
    defer if (res.node) |node| {
        const total = std.mem.readInt(u32, node[0..4], .little);
        std.heap.c_allocator.free(node[0..total]);
    };
    const node = res.node orelse return error.LexFailed;
    const total = std.mem.readInt(u32, node[0..4], .little);
    var decoder = wire.Decoder.init(node[4..total]);
    const count = try decoder.getU32();
    const out = try arena.alloc(RawLexed, count);
    for (out) |*item| {
        const kind = try decoder.getU16();
        item.* = .{ .kind = kind, .value = try decoder.getStr(arena) };
        _ = try decoder.getU32();
        _ = try decoder.getI32();
        _ = try decoder.getI32();
        const single = try decoder.getU16();
        try std.testing.expect(single <= 1);
        if (kind == token_kind.multiline_raw_string) _ = try decoder.getU16();
    }
    try decoder.finish();
    return out;
}

test "词法钩子把相邻的 >>= > 切成 >>（RSHIFT）与 =>" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();

    const lexed = try lexRaw(arena_state.allocator(), "a>>=>b");
    // `identifier`、`>>`（`RSHIFT`）、`=>`、`identifier`、`END`。
    try std.testing.expectEqual(@as(usize, 5), lexed.len);
    try std.testing.expectEqual(token_kind.toCj(.identifier), lexed[0].kind);
    try std.testing.expectEqual(token_kind.rshift, lexed[1].kind);
    try std.testing.expectEqualStrings(">>", lexed[1].value);
    try std.testing.expectEqual(token_kind.toCj(.double_arrow), lexed[2].kind);
    try std.testing.expectEqualStrings("=>", lexed[2].value);
    try std.testing.expectEqual(token_kind.toCj(.identifier), lexed[3].kind);
    try std.testing.expectEqualStrings("b", lexed[3].value);
    try std.testing.expectEqual(token_kind.toCj(.end), lexed[4].kind);
}

test "词法输出编码与 wire 的 token 编码一致" {
    const gpa = std.testing.allocator;
    const tokens = [_]wire.WireToken{
        .{ .tag = .identifier, .value = "a", .file_id = 3, .line = 2, .column = 5 },
        .{ .tag = .string_literal, .value = "x", .is_single_quote = true },
        .{ .tag = .multiline_raw_string, .value = "y", .delimiter_num = 3 },
    };
    var via_wire = wire.FrameEncoder.init(gpa);
    defer via_wire.deinit();
    try via_wire.putTokens(&tokens);

    const lexed = [_]LexToken{ .{ .token = tokens[0] }, .{ .token = tokens[1] }, .{ .token = tokens[2] } };
    var via_lex = wire.FrameEncoder.init(gpa);
    defer via_lex.deinit();
    try putLexTokens(&via_lex, &lexed);

    try std.testing.expectEqualSlices(u8, via_wire.buf.items, via_lex.buf.items);
}

test "多行字符串取值去掉三引号与首个换行并可由拼接还原" {
    const gpa = std.testing.allocator;
    const source = "\"\"\"\nabc\n\"\"\"";
    const value = tokenValue(source, .{ .tag = .multiline_string, .span = .{ .start = 0, .end = source.len } });
    try std.testing.expectEqualStrings("abc\n", value.text);
    try std.testing.expect(!value.is_single_quote);

    const tokens = [_]wire.WireToken{.{
        .tag = .multiline_string,
        .value = value.text,
        .is_single_quote = value.is_single_quote,
    }};
    var layout = try fragment.layoutText(gpa, &tokens);
    defer layout.deinit(gpa);
    try std.testing.expectEqualStrings("\"\"\"\nabc\n\"\"\"", layout.text);
}

test "单引号字符串与原始字符串取值规则" {
    const single = tokenValue("'a b'", .{ .tag = .string_literal, .span = .{ .start = 0, .end = 5 } });
    try std.testing.expectEqualStrings("a b", single.text);
    try std.testing.expect(single.is_single_quote);

    const raw = tokenValue("##\"x\"##", .{ .tag = .multiline_raw_string, .span = .{ .start = 0, .end = 7 } });
    try std.testing.expectEqualStrings("x", raw.text);
    try std.testing.expectEqual(@as(u16, 2), raw.delimiter_num);

    const byte = tokenValue("b'y'", .{ .tag = .rune_byte_literal, .span = .{ .start = 0, .end = 4 } });
    try std.testing.expectEqualStrings("b'y'", byte.text);
    try std.testing.expect(byte.is_single_quote);

    // J 字符串只存正文：仓颉侧 `tokenToString` 会补上 `J` 前缀与引号。
    const jstring = tokenValue("J\"a{b}c\"", .{ .tag = .jstring_literal, .span = .{ .start = 0, .end = 8 } });
    try std.testing.expectEqualStrings("a{b}c", jstring.text);
    try std.testing.expect(!jstring.is_single_quote);

    // CRLF 换行保留原文本，与 `common.token.value` 一致。
    const crlf = tokenValue("a\r\nb", .{ .tag = .nl, .span = .{ .start = 1, .end = 3 } });
    try std.testing.expectEqualStrings("\r\n", crlf.text);
}

test "DiagReport 的文件与区间错误码" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diagnostics: std.ArrayListUnmanaged(wire.MacroDiagnostic) = .empty;
    defer diagnostics.deinit(arena);
    var ctx: MacroContext = .{
        .arena = arena,
        .session_id = 1,
        .package = "p",
        .name = "p.M",
        .file_id = 5,
        .call_range = .{ .start = 10, .end = 20 },
        .ident_range = .{ .start = 11, .end = 12 },
        .begin = .{ .file_id = 5, .line = 2, .column = 4 },
        .end = .{ .file_id = 5, .line = 2, .column = 20 },
        .parents = &.{},
        .diagnostics = &diagnostics,
    };
    defer ctx.deinit();

    var encoder = wire.FrameEncoder.init(arena);
    defer encoder.deinit();
    // 区间起点必须严格大于调用点起点（参考实现 `range.begin <= callBegin` 即报错）。
    try encoder.putTokens(&[_]wire.WireToken{
        .{ .tag = .identifier, .value = "x", .file_id = 5, .line = 2, .column = 6 },
    });

    var level: i32 = 0;
    const ok = CJ_AST_DiagReport(&ctx, &level, encoder.buf.items.ptr, "boom", "fix");
    try std.testing.expectEqual(diag_report_ok, ok);
    try std.testing.expectEqual(@as(usize, 1), diagnostics.items.len);
    try std.testing.expectEqualStrings("boom", diagnostics.items[0].message);
    // 诊断保留宏体上报的位置区间：`x` 从第 6 列到第 7 列。
    try std.testing.expectEqual(@as(i32, 2), diagnostics.items[0].begin.line);
    try std.testing.expectEqual(@as(i32, 6), diagnostics.items[0].begin.column);
    try std.testing.expectEqual(@as(i32, 7), diagnostics.items[0].end.column);

    // 区间起点等于调用点起点：参考实现判为区间错误。
    encoder.reset();
    try encoder.putTokens(&[_]wire.WireToken{
        .{ .tag = .identifier, .value = "x", .file_id = 5, .line = 2, .column = 4 },
    });
    try std.testing.expectEqual(diag_report_range_error, CJ_AST_DiagReport(&ctx, &level, encoder.buf.items.ptr, "m", "h"));

    // 末尾 `NL` 的终点回退到它自己的起点，区间仍然合法。
    encoder.reset();
    try encoder.putTokens(&[_]wire.WireToken{
        .{ .tag = .identifier, .value = "x", .file_id = 5, .line = 2, .column = 6 },
        .{ .tag = .nl, .value = "\n", .file_id = 5, .line = 2, .column = 8 },
    });
    try std.testing.expectEqual(diag_report_ok, CJ_AST_DiagReport(&ctx, &level, encoder.buf.items.ptr, "m", "h"));
    try std.testing.expectEqual(@as(i32, 8), diagnostics.items[1].end.column);

    // 文件不符。
    encoder.reset();
    try encoder.putTokens(&[_]wire.WireToken{
        .{ .tag = .identifier, .value = "x", .file_id = 9, .line = 2, .column = 4 },
    });
    try std.testing.expectEqual(diag_report_file_id_error, CJ_AST_DiagReport(&ctx, &level, encoder.buf.items.ptr, "m", "h"));

    // 区间越界。
    encoder.reset();
    try encoder.putTokens(&[_]wire.WireToken{
        .{ .tag = .identifier, .value = "x", .file_id = 5, .line = 2, .column = 30 },
    });
    try std.testing.expectEqual(diag_report_range_error, CJ_AST_DiagReport(&ctx, &level, encoder.buf.items.ptr, "m", "h"));
}

test "父链匹配与 Float64 格式化" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diagnostics: std.ArrayListUnmanaged(wire.MacroDiagnostic) = .empty;
    defer diagnostics.deinit(arena);
    const parents = [_][]const u8{ "p.Outer", "p.Middle" };
    var ctx: MacroContext = .{
        .arena = arena,
        .session_id = 1,
        .package = "p",
        .name = "p.Inner",
        .file_id = 1,
        .call_range = .{ .start = 0, .end = 4 },
        .ident_range = .{ .start = 1, .end = 2 },
        .begin = .{ .file_id = 1, .line = 1, .column = 1 },
        .end = .{ .file_id = 1, .line = 1, .column = 8 },
        .parents = &parents,
        .diagnostics = &diagnostics,
    };
    defer ctx.deinit();

    try std.testing.expect(CJ_CheckParentContext(&ctx, "p.Middle", false));
    try std.testing.expect(!CJ_CheckParentContext(&ctx, "p.Other", true));
    try std.testing.expectEqual(@as(usize, 1), diagnostics.items.len);

    const whole = CJ_AST_Float64ToCPointer(1.0) orelse return error.OutOfMemory;
    defer std.heap.c_allocator.free(std.mem.span(whole));
    try std.testing.expectEqualStrings("1.0", std.mem.span(whole));

    const third = CJ_AST_Float64ToCPointer(1.0 / 3.0) orelse return error.OutOfMemory;
    defer std.heap.c_allocator.free(std.mem.span(third));
    try std.testing.expectEqualStrings("0.3333333333333333", std.mem.span(third));

    const half = CJ_AST_Float64ToCPointer(0.5) orelse return error.OutOfMemory;
    defer std.heap.c_allocator.free(std.mem.span(half));
    try std.testing.expectEqualStrings("0.5", std.mem.span(half));

    const negative = CJ_AST_Float64ToCPointer(-2.0) orelse return error.OutOfMemory;
    defer std.heap.c_allocator.free(std.mem.span(negative));
    try std.testing.expectEqualStrings("-2.0", std.mem.span(negative));
}

test "SetItemInfo 复制消息并由 GetChildMessages 组装" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diagnostics: std.ArrayListUnmanaged(wire.MacroDiagnostic) = .empty;
    defer diagnostics.deinit(arena);
    var ctx: MacroContext = .{
        .arena = arena,
        .session_id = 1,
        .package = "p",
        .name = "p.Outer",
        .file_id = 1,
        .call_range = .{ .start = 0, .end = 4 },
        .ident_range = .{ .start = 1, .end = 2 },
        .begin = .{ .file_id = 1, .line = 1, .column = 1 },
        .end = .{ .file_id = 1, .line = 1, .column = 8 },
        .parents = &.{},
        .diagnostics = &diagnostics,
    };
    defer ctx.deinit();

    // 子宏写回一条字符串消息。
    var child_items: std.ArrayListUnmanaged(Item) = .empty;
    const key = try arena.dupeSentinel(u8, "k", 0);
    const text = try arena.dupeSentinel(u8, "v", 0);
    try child_items.append(arena, .{ .key = key, .kind = .string, .value = text.ptr });
    try ctx.children.append(arena, .{ .name = "p.Inner", .items = child_items.items });

    const result = CJ_GetChildMessages(&ctx, "p.Inner") orelse return error.OutOfMemory;
    const outer: [*]?[*]?*anyopaque = @ptrCast(result);
    const inner = outer[0] orelse return error.MissingChildMessages;
    defer {
        std.heap.c_allocator.free(@as([*]?*anyopaque, @ptrCast(inner))[0..4]);
        std.heap.c_allocator.free(outer[0..2]);
    }
    try std.testing.expect(outer[1] == null);
    try std.testing.expect(inner[3] == null);
    try std.testing.expectEqualStrings("k", std.mem.span(@as([*:0]const u8, @ptrCast(inner[0].?))));
    try std.testing.expectEqualStrings("v", std.mem.span(@as([*:0]const u8, @ptrCast(inner[1].?))));
    try std.testing.expectEqual(@as(u8, 1), @as(*const u8, @ptrCast(@alignCast(inner[2].?))).*);

    // 无关的子宏名返回 null。
    try std.testing.expect(CJ_GetChildMessages(&ctx, "p.Missing") == null);
}

/// 用 libc `malloc` 分配一份 NUL 结尾文本，对应仓颉侧的 `LibC.mallocCString`。
fn mallocCString(text: []const u8) ![:0]u8 {
    const buffer = try std.heap.c_allocator.allocSentinel(u8, text.len, 0);
    @memcpy(buffer, text);
    return buffer;
}

test "SetItemInfo 接管调用方缓冲并复制出 arena 内容" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diagnostics: std.ArrayListUnmanaged(wire.MacroDiagnostic) = .empty;
    defer diagnostics.deinit(arena);
    var ctx: MacroContext = .{
        .arena = arena,
        .session_id = 1,
        .package = "p",
        .name = "p.Inner",
        .file_id = 1,
        .call_range = .{ .start = 0, .end = 4 },
        .ident_range = .{ .start = 1, .end = 2 },
        .begin = .{ .file_id = 1, .line = 1, .column = 1 },
        .end = .{ .file_id = 1, .line = 1, .column = 8 },
        .parents = &.{},
        .diagnostics = &diagnostics,
    };
    defer ctx.deinit();

    // 仓颉侧用 `malloc` 分配 key 与 value，调用后所有权交给钩子。
    const key = try mallocCString("k");
    const text = try mallocCString("v");
    CJ_SetItemInfo(&ctx, key.ptr, @ptrCast(text.ptr), @backingInt(ItemKind.string));
    try std.testing.expectEqual(@as(usize, 1), ctx.items.items.len);
    const string_item = ctx.items.items[0];
    try std.testing.expectEqual(ItemKind.string, string_item.kind);
    try std.testing.expectEqualStrings("k", string_item.key);
    try std.testing.expectEqualStrings("v", std.mem.span(@as([*:0]const u8, @ptrCast(string_item.value))));
    // 内容复制到 arena，不再指向调用方缓冲。
    try std.testing.expect(@intFromPtr(string_item.key.ptr) != @intFromPtr(key.ptr));
    try std.testing.expect(@intFromPtr(string_item.value) != @intFromPtr(text.ptr));

    const int_key = try mallocCString("n");
    const int_value = try std.heap.c_allocator.create(i64);
    int_value.* = 42;
    CJ_SetItemInfo(&ctx, int_key.ptr, @ptrCast(int_value), @backingInt(ItemKind.int64));
    try std.testing.expectEqual(@as(usize, 2), ctx.items.items.len);
    try std.testing.expectEqual(ItemKind.int64, ctx.items.items[1].kind);
    try std.testing.expectEqual(@as(i64, 42), @as(*const i64, @ptrCast(@alignCast(ctx.items.items[1].value))).*);

    // tokens 值：参考实现 `free(value)` 后换成带 4 字节长度头的缓冲。
    var encoder = wire.FrameEncoder.init(gpa);
    defer encoder.deinit();
    try encoder.putTokens(&[_]wire.WireToken{.{ .tag = .identifier, .value = "x" }});
    const tokens_key = try mallocCString("t");
    const tokens_value = try std.heap.c_allocator.dupe(u8, encoder.buf.items);
    CJ_SetItemInfo(&ctx, tokens_key.ptr, @ptrCast(tokens_value.ptr), @backingInt(ItemKind.tokens));
    try std.testing.expectEqual(@as(usize, 3), ctx.items.items.len);
    const tokens_item = ctx.items.items[2];
    try std.testing.expectEqual(ItemKind.tokens, tokens_item.kind);
    const buffer: [*]const u8 = @ptrCast(tokens_item.value);
    const total = std.mem.readInt(u32, buffer[0..4], .little);
    try std.testing.expectEqual(@as(u32, @intCast(4 + encoder.buf.items.len)), total);
    var decoder = wire.Decoder.init(buffer[4..total]);
    const decoded = try decoder.getTokens(gpa);
    defer {
        for (decoded) |tok| gpa.free(tok.value);
        gpa.free(decoded);
    }
    try decoder.finish();
    try std.testing.expectEqual(@as(usize, 1), decoded.len);
    try std.testing.expectEqualStrings("x", decoded[0].value);
}

test "解析钩子返回带长度头的 AST 缓冲区并回写消费的 token 数" {
    const gpa = std.testing.allocator;
    var encoder = wire.FrameEncoder.init(gpa);
    defer encoder.deinit();
    const tokens = [_]wire.WireToken{
        .{ .tag = .kw_func, .value = "func" },
        .{ .tag = .identifier, .value = "f" },
        .{ .tag = .l_paren, .value = "(" },
        .{ .tag = .r_paren, .value = ")" },
        .{ .tag = .l_curl, .value = "{" },
        .{ .tag = .r_curl, .value = "}" },
    };
    try encoder.putTokens(&tokens);

    var counter: i64 = -1;
    const res = CJ_AST_ParseDecl(null, encoder.buf.items.ptr, &counter) orelse return error.OutOfMemory;
    defer std.heap.c_allocator.destroy(res);
    defer if (res.e_msg) |msg| std.heap.c_allocator.free(std.mem.span(msg));
    defer if (res.node) |node| {
        const total = std.mem.readInt(u32, node[0..4], .little);
        std.heap.c_allocator.free(node[0..total]);
    };
    try std.testing.expect(res.e_msg == null);
    const node = res.node.?;
    const total = std.mem.readInt(u32, node[0..4], .little);
    try std.testing.expect(total > 4);
    try std.testing.expectEqual(@as(i64, 6), counter);
}

test "类型解析钩子接受不带上下文的调用点" {
    const gpa = std.testing.allocator;
    var encoder = wire.FrameEncoder.init(gpa);
    defer encoder.deinit();
    try encoder.putTokens(&[_]wire.WireToken{.{ .tag = .kw_int64, .value = "Int64" }});

    var counter: i64 = -1;
    const res = CJ_AST_ParseType(null, encoder.buf.items.ptr, &counter) orelse return error.OutOfMemory;
    defer std.heap.c_allocator.destroy(res);
    defer if (res.e_msg) |msg| std.heap.c_allocator.free(std.mem.span(msg));
    defer if (res.node) |node| {
        const total = std.mem.readInt(u32, node[0..4], .little);
        std.heap.c_allocator.free(node[0..total]);
    };
    try std.testing.expect(res.e_msg == null);
    try std.testing.expectEqual(@as(i64, 1), counter);
}

test "非法片段返回错误文本而不是节点" {
    const gpa = std.testing.allocator;
    var encoder = wire.FrameEncoder.init(gpa);
    defer encoder.deinit();
    try encoder.putTokens(&[_]wire.WireToken{
        .{ .tag = .add, .value = "+" },
        .{ .tag = .integer_literal, .value = "1" },
    });

    const res = CJ_AST_ParseExpr(null, encoder.buf.items.ptr, null) orelse return error.OutOfMemory;
    defer std.heap.c_allocator.destroy(res);
    defer if (res.e_msg) |msg| std.heap.c_allocator.free(std.mem.span(msg));
    try std.testing.expect(res.node == null);
    try std.testing.expect(res.e_msg != null);
    try std.testing.expect(std.mem.span(res.e_msg.?).len > 0);
}

// 用真实词法结果调用解析钩子，帮助定位 "Failed to parse decl" 这类输入。
test "声明解析钩子接受主构造器类声明的词法 token" {
    const gpa = std.testing.allocator;
    const src = "public class Point {\n    public Point(public var x: Int64, public var y: Int64) {}\n}\n";
    var lex = try frontend.lexer.Lexer.new(src);
    var toks: std.ArrayListUnmanaged(common.Token) = .empty;
    defer toks.deinit(gpa);
    while (true) {
        const tok = try lex.gen();
        try toks.append(gpa, tok);
        if (tok.tag == .end) break;
    }

    var encoder = wire.FrameEncoder.init(gpa);
    defer encoder.deinit();
    const wt = try gpa.alloc(wire.WireToken, toks.items.len);
    defer gpa.free(wt);
    for (toks.items, 0..) |tok, i| wt[i] = .{ .tag = tok.tag, .value = src[tok.span.start..tok.span.end] };
    try encoder.putTokens(wt);

    const res = CJ_AST_ParseDecl(null, encoder.buf.items.ptr, null) orelse return error.OutOfMemory;
    defer std.heap.c_allocator.destroy(res);
    defer if (res.e_msg) |msg| std.heap.c_allocator.free(std.mem.span(msg));
    defer if (res.node) |node| {
        const total = std.mem.readInt(u32, node[0..4], .little);
        std.heap.c_allocator.free(node[0..total]);
    };
    if (res.e_msg) |msg| {
        std.debug.print("parse decl failed: {s}\n", .{std.mem.span(msg)});
    }
    try std.testing.expect(res.e_msg == null);
}

test "GetChildMessages 递归子调用树并按全名匹配" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var diagnostics: std.ArrayListUnmanaged(wire.MacroDiagnostic) = .empty;
    defer diagnostics.deinit(arena);

    const outer_key = try arena.dupeSentinel(u8, "outer", 0);
    const outer_value = try arena.dupeSentinel(u8, "o", 0);
    const outer_items = [_]Item{.{ .key = outer_key, .kind = .string, .value = outer_value.ptr }};

    const deep_key = try arena.dupeSentinel(u8, "deep", 0);
    const deep_value = try arena.dupeSentinel(u8, "d", 0);
    const deep_items = [_]Item{.{ .key = deep_key, .kind = .string, .value = deep_value.ptr }};

    const near_key = try arena.dupeSentinel(u8, "near", 0);
    const near_value = try arena.dupeSentinel(u8, "n", 0);
    const near_items = [_]Item{.{ .key = near_key, .kind = .string, .value = near_value.ptr }};

    // 调用树：`p.Outer(p.Middle(p.Inner), p.Inner)`。
    const grandchild = [_]ChildMessages{.{ .name = "p.Inner", .items = &deep_items }};
    const children = [_]ChildMessages{
        .{ .name = "p.Middle", .items = &.{}, .children = &grandchild },
        .{ .name = "p.Inner", .items = &near_items },
    };

    var ctx: MacroContext = .{
        .arena = arena,
        .session_id = 1,
        .package = "p",
        .name = "p.Outer",
        .file_id = 1,
        .call_range = .{ .start = 0, .end = 4 },
        .ident_range = .{ .start = 1, .end = 2 },
        .begin = .{ .file_id = 1, .line = 1, .column = 1 },
        .end = .{ .file_id = 1, .line = 1, .column = 8 },
        .parents = &.{},
        .diagnostics = &diagnostics,
        .children = .empty,
    };
    try ctx.items.appendSlice(arena, &outer_items);
    try ctx.children.appendSlice(arena, &children);
    defer ctx.deinit();

    // 孙辈与直接子调用各成一段，按调用树顺序（先 `p.Middle` 的子树，后直接子调用）。
    const result = CJ_GetChildMessages(&ctx, "p.Inner") orelse return error.OutOfMemory;
    const outer: [*]?[*]?*anyopaque = @ptrCast(result);
    try std.testing.expect(outer[2] == null);
    try std.testing.expect(outer[0] != null);
    try std.testing.expect(outer[1] != null);
    const first: [*]?*anyopaque = @ptrCast(outer[0].?);
    const second: [*]?*anyopaque = @ptrCast(outer[1].?);
    try std.testing.expectEqualStrings("deep", std.mem.span(@as([*:0]const u8, @ptrCast(first[0].?))));
    try std.testing.expect(first[3] == null);
    try std.testing.expectEqualStrings("near", std.mem.span(@as([*:0]const u8, @ptrCast(second[0].?))));
    try std.testing.expect(second[3] == null);
    std.heap.c_allocator.free(first[0..4]);
    std.heap.c_allocator.free(second[0..4]);
    std.heap.c_allocator.free(outer[0..3]);

    // 参考实现把当前节点自身也纳入遍历。
    const self_result = CJ_GetChildMessages(&ctx, "p.Outer") orelse return error.OutOfMemory;
    const self_outer: [*]?[*]?*anyopaque = @ptrCast(self_result);
    try std.testing.expect(self_outer[1] == null);
    const self_first: [*]?*anyopaque = @ptrCast(self_outer[0].?);
    try std.testing.expectEqualStrings("outer", std.mem.span(@as([*:0]const u8, @ptrCast(self_first[0].?))));
    std.heap.c_allocator.free(self_first[0..4]);
    std.heap.c_allocator.free(self_outer[0..2]);

    // 未出现在子树里的全名返回 null。
    try std.testing.expect(CJ_GetChildMessages(&ctx, "p.Missing") == null);
}
