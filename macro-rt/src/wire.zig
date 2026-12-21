// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 进程间协议的帧格式与消息编解码。
//!
//! 帧格式：`u32 payload_len`（不含本字段）、`u16 message_kind`、`body[payload_len - 2]`。
//! 编码一律小端定长整数加长度前缀字节串。
//!
//! token 的线格式与 `std.ast` 的 `Tokens.toBytes`、`Token.toBytes` 一致：
//! `u32 count`，随后每个 token 为 `u16 kind`、`u32 value_len`、value 字节、
//! `u32 file_id`、`i32 line`、`i32 column`、`u16 is_single_quote`，
//! `MULTILINE_RAW_STRING` 额外带 `u16 delimiter_num`。

const std = @import("std");
const common = @import("common");
const token_kind = @import("token_kind.zig");
const types = @import("types.zig");

pub const WireToken = types.WireToken;
pub const CallSite = types.CallSite;
pub const SessionRequest = types.SessionRequest;
pub const MacroBinding = types.MacroBinding;
pub const SourcePosition = types.SourcePosition;
pub const SessionResult = types.SessionResult;
pub const MacroDiagnostic = types.MacroDiagnostic;
pub const CallOutcome = types.CallOutcome;
pub const CallPosition = types.CallPosition;
pub const CallScope = types.CallScope;

/// 协议消息种类。
pub const MessageKind = enum(u16) {
    /// worker 向主进程握手。
    hello = 1,
    /// 主进程向 worker 提交会话。
    session = 2,
    /// 主进程要求 worker 退出。
    shutdown = 3,
    /// worker 向主进程回报会话结果。
    session_done = 4,
};

/// 会话整体状态。
pub const SessionStatus = enum(u8) {
    completed = 0,
    failed = 1,
};

/// 编解码错误。
pub const WireError = error{
    /// 缓冲区剩余字节不足。
    Truncated,
    /// 长度字段超过 `u32` 上限或帧上限。
    TooLarge,
    /// 消息种类未定义。
    InvalidMessageKind,
    /// 枚举字段取值未定义。
    InvalidEnumValue,
    /// 字符串或切片长度字段与实际剩余字节不符。
    InvalidLength,
    OutOfMemory,
};

/// 握手消息。
pub const Hello = struct {
    /// worker 期望的 `macro-shim` 钩子表版本。
    shim_abi_version: u32,
    /// `common.TokenTag` 数量。
    token_tag_count: u16,
    /// worker 构建标识。
    build_id: []const u8,
    /// 工具链版本标识。
    toolchain_version: []const u8,
};

/// 单帧解析结果。
pub const Frame = struct {
    kind: MessageKind,
    body: []const u8,
};

/// 帧头字节数。
pub const frame_header_bytes: usize = 6;

/// 计算完整帧的字节数（含长度字段）。缓冲区不足 4 字节时返回 `null`。
pub fn frameTotalLength(bytes: []const u8) ?usize {
    if (bytes.len < 4) return null;
    const payload = std.mem.readInt(u32, bytes[0..4], .little);
    return 4 + @as(usize, payload);
}

/// 解析一帧。`bytes` 必须从帧起点开始并包含完整帧。
///
/// `max_bytes` 是单帧上限（含长度字段）。长度字段超过上限返回 `error.TooLarge`。
pub fn parseFrame(bytes: []const u8, max_bytes: u32) WireError!Frame {
    if (bytes.len < frame_header_bytes) return error.Truncated;
    const payload = std.mem.readInt(u32, bytes[0..4], .little);
    if (payload < 2) return error.InvalidLength;
    const total = 4 + @as(usize, payload);
    if (total > max_bytes) return error.TooLarge;
    if (bytes.len < total) return error.Truncated;
    const raw_kind = std.mem.readInt(u16, bytes[4..6], .little);
    const kind = std.enums.fromInt(MessageKind, raw_kind) orelse return error.InvalidMessageKind;
    return .{ .kind = kind, .body = bytes[frame_header_bytes..total] };
}

/// 各条目在线格式中的最小编码字节数，用剩余字节数校验条目计数（见 `Decoder.checkCount`）。
///
/// 取值是逐字段累加的结果：token 为 `u16 kind` + `u32 value_len` + `u32 file_id` +
/// `i32 line` + `i32 column` + `u16 is_single_quote`（value 与 delimiter 可以为空）；
/// 事件为 1 字节（`finish_node` 只写一个 tag）；调用为 `u32` 名字长度 + 区间 8 字节 +
/// 状态与「是否有失败原因」各 1 字节；诊断为一个字节的级别 + `u32` 文件标识 + 两个位置
/// （各 8 字节）+ 两段字符串长度；候选宏包绑定与父调用链则分别是三段、一段长度前缀。
const token_min_bytes: usize = 20;
const event_min_bytes: usize = 1;
const call_min_bytes: usize = 14;
const diagnostic_min_bytes: usize = 29;
const binding_min_bytes: usize = 13;
const parent_min_bytes: usize = 4;

/// 帧编码器。先写入帧头，再追加消息体，最后回填长度。
pub const FrameEncoder = struct {
    gpa: std.mem.Allocator,
    buf: std.ArrayListUnmanaged(u8) = .empty,
    start: usize = 0,
    open: bool = false,

    /// 初始化空编码器。
    pub fn init(gpa: std.mem.Allocator) FrameEncoder {
        return .{ .gpa = gpa };
    }

    /// 释放缓冲区。
    pub fn deinit(self: *FrameEncoder) void {
        self.buf.deinit(self.gpa);
        self.* = undefined;
    }

    /// 开始一帧。
    pub fn begin(self: *FrameEncoder, kind: MessageKind) WireError!void {
        std.debug.assert(!self.open);
        self.start = self.buf.items.len;
        try self.rawInt(u32, 0);
        try self.rawInt(u16, @backingInt(kind));
        self.open = true;
    }

    /// 结束当前帧并回填长度，返回整帧切片（借用自内部缓冲区）。
    pub fn end(self: *FrameEncoder) WireError![]const u8 {
        std.debug.assert(self.open);
        const payload_len = self.buf.items.len - self.start - 4;
        if (payload_len > std.math.maxInt(u32)) return error.TooLarge;
        std.mem.writeInt(u32, self.buf.items[self.start..][0..4], @intCast(payload_len), .little);
        self.open = false;
        return self.buf.items[self.start..];
    }

    /// 清空缓冲区，供下一次复用。
    pub fn reset(self: *FrameEncoder) void {
        self.buf.clearRetainingCapacity();
        self.start = 0;
        self.open = false;
    }

    /// 写入 `u8`。
    pub fn putU8(self: *FrameEncoder, v: u8) WireError!void {
        try self.buf.append(self.gpa, v);
    }

    /// 写入 `u16`。
    pub fn putU16(self: *FrameEncoder, v: u16) WireError!void {
        try self.rawInt(u16, v);
    }

    /// 写入 `u32`。
    pub fn putU32(self: *FrameEncoder, v: u32) WireError!void {
        try self.rawInt(u32, v);
    }

    /// 写入 `u64`。
    pub fn putU64(self: *FrameEncoder, v: u64) WireError!void {
        try self.rawInt(u64, v);
    }

    /// 写入 `i32`。
    pub fn putI32(self: *FrameEncoder, v: i32) WireError!void {
        try self.rawInt(i32, v);
    }

    /// 写入布尔值，占一个字节。
    pub fn putBool(self: *FrameEncoder, v: bool) WireError!void {
        try self.putU8(if (v) 1 else 0);
    }

    /// 写入长度前缀字节串。
    pub fn putStr(self: *FrameEncoder, v: []const u8) WireError!void {
        if (v.len > std.math.maxInt(u32)) return error.TooLarge;
        try self.putU32(@intCast(v.len));
        try self.buf.appendSlice(self.gpa, v);
    }

    /// 写入区间。
    pub fn putRange(self: *FrameEncoder, r: common.TextRange) WireError!void {
        try self.putU32(r.start);
        try self.putU32(r.end);
    }

    /// 写入源码位置。
    pub fn putPosition(self: *FrameEncoder, pos: SourcePosition) WireError!void {
        try self.putI32(pos.line);
        try self.putI32(pos.column);
    }

    /// 写入 token 列表。
    pub fn putTokens(self: *FrameEncoder, toks: []const WireToken) WireError!void {
        if (toks.len > std.math.maxInt(u32)) return error.TooLarge;
        try self.putU32(@intCast(toks.len));
        for (toks) |t| {
            const kind = token_kind.toCj(t.tag);
            try self.putU16(kind);
            try self.putStr(t.value);
            try self.putU32(t.file_id);
            try self.putI32(t.line);
            try self.putI32(t.column);
            try self.putU16(if (t.is_single_quote) 1 else 0);
            if (kind == 150) try self.putU16(t.delimiter_num);
        }
    }

    /// 写入调用点。
    pub fn putCallSite(self: *FrameEncoder, site: CallSite) WireError!void {
        try self.putStr(site.name);
        try self.putStr(site.package);
        try self.putRange(site.range);
        try self.putRange(site.ident_range);
        try self.putBool(site.has_bang);
        try self.putBool(site.has_paren_input);
        try self.putBool(site.has_attr);
        try self.putTokens(site.attr_tokens);
        try self.putTokens(site.input_tokens);
        if (site.parents.len > std.math.maxInt(u32)) return error.TooLarge;
        try self.putU32(@intCast(site.parents.len));
        for (site.parents) |p| try self.putStr(p);
        try self.putU8(@backingInt(site.position));
        try self.putU8(@backingInt(site.scope));
        try self.putPosition(site.begin);
        try self.putPosition(site.end);
        try self.putStr(site.lib_path);
        try self.putStr(site.symbol_name);
        try self.putBool(site.adaptive_product);
    }

    fn rawInt(self: *FrameEncoder, comptime T: type, v: T) WireError!void {
        var bytes: [@sizeOf(T)]u8 = undefined;
        std.mem.writeInt(T, &bytes, v, .little);
        try self.buf.appendSlice(self.gpa, &bytes);
    }
};

/// 消息体解码器。所有字符串都复制到传入的分配器。
pub const Decoder = struct {
    bytes: []const u8,
    pos: usize = 0,

    /// 初始化解码器。
    pub fn init(bytes: []const u8) Decoder {
        return .{ .bytes = bytes };
    }

    /// 剩余未读字节数。
    pub fn remaining(self: *const Decoder) usize {
        return self.bytes.len - self.pos;
    }

    /// 读取 `u8`。
    pub fn getU8(self: *Decoder) WireError!u8 {
        if (self.remaining() < 1) return error.Truncated;
        const v = self.bytes[self.pos];
        self.pos += 1;
        return v;
    }

    /// 读取 `u16`。
    pub fn getU16(self: *Decoder) WireError!u16 {
        return self.rawInt(u16);
    }

    /// 读取 `u32`。
    pub fn getU32(self: *Decoder) WireError!u32 {
        return self.rawInt(u32);
    }

    /// 读取 `u64`。
    pub fn getU64(self: *Decoder) WireError!u64 {
        return self.rawInt(u64);
    }

    /// 读取 `i32`。
    pub fn getI32(self: *Decoder) WireError!i32 {
        return self.rawInt(i32);
    }

    /// 读取布尔值。
    pub fn getBool(self: *Decoder) WireError!bool {
        return switch (try self.getU8()) {
            0 => false,
            1 => true,
            else => error.InvalidEnumValue,
        };
    }

    /// 读取长度前缀字节串并复制。
    pub fn getStr(self: *Decoder, alloc: std.mem.Allocator) WireError![]const u8 {
        const len = try self.getU32();
        if (self.remaining() < len) return error.Truncated;
        const out = try alloc.dupe(u8, self.bytes[self.pos..][0..len]);
        self.pos += len;
        return out;
    }

    /// 读取区间。
    pub fn getRange(self: *Decoder) WireError!common.TextRange {
        const start = try self.getU32();
        const end = try self.getU32();
        if (start > end) return error.InvalidLength;
        return .{ .start = start, .end = end };
    }

    /// 读取源码位置。
    pub fn getPosition(self: *Decoder) WireError!SourcePosition {
        const line = try self.getI32();
        const column = try self.getI32();
        return .{ .line = line, .column = column };
    }

    /// 读取 token 列表并复制。
    pub fn getTokens(self: *Decoder, alloc: std.mem.Allocator) WireError![]WireToken {
        const count = try self.getU32();
        try self.checkCount(count, token_min_bytes);
        const out = try alloc.alloc(WireToken, count);
        for (out) |*t| {
            const kind = try self.getU16();
            const tag = token_kind.fromCj(kind) orelse return error.InvalidEnumValue;
            const value = try self.getStr(alloc);
            const file_id = try self.getU32();
            const line = try self.getI32();
            const column = try self.getI32();
            const single = try self.getU16();
            if (single > 1) return error.InvalidEnumValue;
            var delimiter: u16 = 1;
            if (kind == 150) delimiter = try self.getU16();
            t.* = .{
                .tag = tag,
                .value = value,
                .file_id = file_id,
                .line = line,
                .column = column,
                .is_single_quote = single == 1,
                .delimiter_num = delimiter,
            };
        }
        return out;
    }

    /// 读取调用点并复制。
    pub fn getCallSite(self: *Decoder, alloc: std.mem.Allocator) WireError!CallSite {
        const name = try self.getStr(alloc);
        const package = try self.getStr(alloc);
        const range_ = try self.getRange();
        const ident_range = try self.getRange();
        const has_bang = try self.getBool();
        const has_paren_input = try self.getBool();
        const has_attr = try self.getBool();
        const attr_tokens = try self.getTokens(alloc);
        const input_tokens = try self.getTokens(alloc);
        const parent_count = try self.getU32();
        try self.checkCount(parent_count, parent_min_bytes);
        const parents = try alloc.alloc([]const u8, parent_count);
        for (parents) |*p| p.* = try self.getStr(alloc);
        const position = (std.enums.fromInt(CallPosition, try self.getU8()) orelse return error.InvalidEnumValue);
        const scope = (std.enums.fromInt(CallScope, try self.getU8()) orelse return error.InvalidEnumValue);
        const begin = try self.getPosition();
        const end = try self.getPosition();
        const lib_path = try self.getStr(alloc);
        const symbol_name = try self.getStr(alloc);
        const adaptive_product = try self.getBool();
        return .{
            .name = name,
            .package = package,
            .range = range_,
            .ident_range = ident_range,
            .has_bang = has_bang,
            .has_paren_input = has_paren_input,
            .has_attr = has_attr,
            .attr_tokens = attr_tokens,
            .input_tokens = input_tokens,
            .parents = parents,
            .position = position,
            .scope = scope,
            .begin = begin,
            .end = end,
            .lib_path = lib_path,
            .symbol_name = symbol_name,
            .adaptive_product = adaptive_product,
        };
    }

    /// 断言消息体已全部消费。
    pub fn finish(self: *const Decoder) WireError!void {
        if (self.pos != self.bytes.len) return error.InvalidLength;
    }

    /// 校验条目计数：剩余字节必须至少能够容纳 `min_bytes` 字节的 `count` 个条目。
    ///
    /// 只比 `count > remaining()` 多一道上界：`count` 决定 `alloc` 的元素数量，而每个元素
    /// 在线格式里至少占 `min_bytes` 字节（见各 `*_min_bytes` 常量）。不做这一步的话，一个
    /// 64MB 的帧可以要求 GB 级的分配。
    fn checkCount(self: *const Decoder, count: u32, min_bytes: usize) WireError!void {
        const wanted = std.math.mul(usize, count, min_bytes) catch return error.InvalidLength;
        if (wanted > self.remaining()) return error.InvalidLength;
    }

    fn rawInt(self: *Decoder, comptime T: type) WireError!T {
        if (self.remaining() < @sizeOf(T)) return error.Truncated;
        const v = std.mem.readInt(T, self.bytes[self.pos..][0..@sizeOf(T)], .little);
        self.pos += @sizeOf(T);
        return v;
    }
};

/// 编码握手消息体。
pub fn encodeHello(enc: *FrameEncoder, hello: Hello) WireError!void {
    try enc.begin(.hello);
    try enc.putU32(hello.shim_abi_version);
    try enc.putU16(hello.token_tag_count);
    try enc.putStr(hello.build_id);
    try enc.putStr(hello.toolchain_version);
}

/// 解码握手消息体。
pub fn decodeHello(alloc: std.mem.Allocator, body: []const u8) WireError!Hello {
    var dec = Decoder.init(body);
    const hello: Hello = .{
        .shim_abi_version = try dec.getU32(),
        .token_tag_count = try dec.getU16(),
        .build_id = try dec.getStr(alloc),
        .toolchain_version = try dec.getStr(alloc),
    };
    try dec.finish();
    return hello;
}

/// 编码会话请求体。
pub fn encodeSession(enc: *FrameEncoder, session_id: u64, request: SessionRequest) WireError!void {
    try enc.begin(.session);
    try enc.putU64(session_id);
    try enc.putU32(request.file_id);
    try enc.putStr(request.source_package);
    try enc.putStr(request.source_file);
    try enc.putCallSite(request.root);
    if (request.bindings.len > std.math.maxInt(u32)) return error.TooLarge;
    try enc.putU32(@intCast(request.bindings.len));
    for (request.bindings) |binding| {
        try enc.putStr(binding.name);
        try enc.putStr(binding.package);
        try enc.putStr(binding.lib_path);
        try enc.putStr(binding.symbol_name);
        try enc.putU8(binding.parameter_count);
    }
}

/// 解码会话请求体。
pub fn decodeSession(alloc: std.mem.Allocator, body: []const u8) WireError!struct { session_id: u64, request: SessionRequest } {
    var dec = Decoder.init(body);
    const session_id = try dec.getU64();
    const file_id = try dec.getU32();
    const source_package = try dec.getStr(alloc);
    const source_file = try dec.getStr(alloc);
    const root = try dec.getCallSite(alloc);
    const binding_count = try dec.getU32();
    try dec.checkCount(binding_count, binding_min_bytes);
    const bindings = try alloc.alloc(MacroBinding, binding_count);
    for (bindings) |*binding| {
        binding.name = try dec.getStr(alloc);
        binding.package = try dec.getStr(alloc);
        binding.lib_path = try dec.getStr(alloc);
        binding.symbol_name = try dec.getStr(alloc);
        binding.parameter_count = try dec.getU8();
    }
    try dec.finish();
    return .{ .session_id = session_id, .request = .{
        .file_id = file_id,
        .source_package = source_package,
        .source_file = source_file,
        .root = root,
        .bindings = bindings,
    } };
}

/// 编码退出消息体。
pub fn encodeShutdown(enc: *FrameEncoder) WireError!void {
    try enc.begin(.shutdown);
}

/// 编码会话结果体。
pub fn encodeSessionDone(enc: *FrameEncoder, session_id: u64, status: SessionStatus, failure_reason: []const u8, result: SessionResult) WireError!void {
    try enc.begin(.session_done);
    try enc.putU64(session_id);
    try enc.putU8(@backingInt(status));
    try enc.putStr(failure_reason);
    try enc.putTokens(result.root_tokens);
    try enc.putStr(result.product_text);
    if (result.product_events.len > std.math.maxInt(u32)) return error.TooLarge;
    try enc.putU32(@intCast(result.product_events.len));
    for (result.product_events) |ev| try encodeEvent(enc, ev);
    if (result.calls.len > std.math.maxInt(u32)) return error.TooLarge;
    try enc.putU32(@intCast(result.calls.len));
    for (result.calls) |call| {
        try enc.putStr(call.name);
        try enc.putRange(call.range);
        try enc.putU8(@backingInt(call.status));
        if (call.reason) |reason| {
            try enc.putBool(true);
            try enc.putStr(reason);
        } else {
            try enc.putBool(false);
        }
    }
    if (result.diagnostics.len > std.math.maxInt(u32)) return error.TooLarge;
    try enc.putU32(@intCast(result.diagnostics.len));
    for (result.diagnostics) |diag| {
        try enc.putU8(@backingInt(diag.severity));
        try enc.putU32(diag.file_id);
        try enc.putPosition(diag.begin);
        try enc.putPosition(diag.end);
        try enc.putStr(diag.message);
        try enc.putStr(diag.hint);
    }
}

/// 解码会话结果体。
pub fn decodeSessionDone(alloc: std.mem.Allocator, body: []const u8) WireError!struct {
    session_id: u64,
    status: SessionStatus,
    failure_reason: []const u8,
    result: SessionResult,
} {
    var dec = Decoder.init(body);
    const session_id = try dec.getU64();
    const status = (std.enums.fromInt(SessionStatus, try dec.getU8()) orelse return error.InvalidEnumValue);
    const failure_reason = try dec.getStr(alloc);
    const root_tokens = try dec.getTokens(alloc);
    const product_text = try dec.getStr(alloc);

    const event_count = try dec.getU32();
    try dec.checkCount(event_count, event_min_bytes);
    const events = try alloc.alloc(common.Event, event_count);
    for (events) |*ev| ev.* = try decodeEvent(&dec);

    const call_count = try dec.getU32();
    try dec.checkCount(call_count, call_min_bytes);
    const calls = try alloc.alloc(CallOutcome, call_count);
    for (calls) |*call| {
        const name = try dec.getStr(alloc);
        const range_ = try dec.getRange();
        const call_status = (std.enums.fromInt(@FieldType(CallOutcome, "status"), try dec.getU8()) orelse return error.InvalidEnumValue);
        const has_reason = try dec.getBool();
        call.* = .{
            .name = name,
            .range = range_,
            .status = call_status,
            .reason = if (has_reason) try dec.getStr(alloc) else null,
        };
    }

    const diag_count = try dec.getU32();
    try dec.checkCount(diag_count, diagnostic_min_bytes);
    const diagnostics = try alloc.alloc(MacroDiagnostic, diag_count);
    for (diagnostics) |*diag| {
        diag.severity = (std.enums.fromInt(common.Severity, try dec.getU8()) orelse return error.InvalidEnumValue);
        diag.file_id = try dec.getU32();
        diag.begin = try dec.getPosition();
        diag.end = try dec.getPosition();
        diag.message = try dec.getStr(alloc);
        diag.hint = try dec.getStr(alloc);
    }

    try dec.finish();
    return .{
        .session_id = session_id,
        .status = status,
        .failure_reason = failure_reason,
        .result = .{
            .root_tokens = root_tokens,
            .product_text = product_text,
            .product_events = events,
            .calls = calls,
            .diagnostics = diagnostics,
        },
    };
}

fn encodeEvent(enc: *FrameEncoder, ev: common.Event) WireError!void {
    switch (ev) {
        .start_node => |kind| {
            try enc.putU8(0);
            try enc.putU16(@intCast(@backingInt(kind)));
        },
        .wrap_node => |kind| {
            try enc.putU8(1);
            try enc.putU16(@intCast(@backingInt(kind)));
        },
        .token => |tok| {
            try enc.putU8(2);
            try enc.putU16(@intCast(@backingInt(tok.kind)));
            try enc.putRange(tok.range);
        },
        .finish_node => try enc.putU8(3),
        .parse_error => |err| {
            try enc.putU8(4);
            try enc.putU8(@backingInt(err.code));
            try enc.putRange(err.range);
        },
    }
}

fn decodeEvent(dec: *Decoder) WireError!common.Event {
    return switch (try dec.getU8()) {
        0 => .{ .start_node = try decodeSyntaxKind(dec) },
        1 => .{ .wrap_node = try decodeSyntaxKind(dec) },
        2 => .{ .token = .{
            .kind = try decodeSyntaxKind(dec),
            .range = try dec.getRange(),
        } },
        3 => .finish_node,
        4 => .{ .parse_error = .{
            .code = (std.enums.fromInt(common.ParseErrorCode, try dec.getU8()) orelse return error.InvalidEnumValue),
            .range = try dec.getRange(),
        } },
        else => error.InvalidEnumValue,
    };
}

fn decodeSyntaxKind(dec: *Decoder) WireError!common.SyntaxKind {
    const raw = try dec.getU16();
    return (std.enums.fromInt(common.SyntaxKind, raw) orelse return error.InvalidEnumValue);
}

test "token 线格式往返" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    const toks = [_]WireToken{
        .{ .tag = .identifier, .value = "abc", .file_id = 7, .line = 3, .column = 5 },
        .{ .tag = .multiline_raw_string, .value = "###\"x\"###", .file_id = 7, .line = 3, .column = 9, .delimiter_num = 3 },
        .{ .tag = .string_literal, .value = "'a'", .is_single_quote = true },
        .{ .tag = .end, .value = "" },
    };

    var enc = FrameEncoder.init(gpa);
    defer enc.deinit();
    try enc.putTokens(&toks);
    const bytes = enc.buf.items;

    var dec = Decoder.init(bytes);
    const decoded = try dec.getTokens(arena.allocator());
    try dec.finish();
    try std.testing.expectEqual(toks.len, decoded.len);
    for (toks, decoded) |expected, actual| {
        try std.testing.expectEqual(expected.tag, actual.tag);
        try std.testing.expectEqualStrings(expected.value, actual.value);
        try std.testing.expectEqual(expected.file_id, actual.file_id);
        try std.testing.expectEqual(expected.line, actual.line);
        try std.testing.expectEqual(expected.column, actual.column);
        try std.testing.expectEqual(expected.is_single_quote, actual.is_single_quote);
        try std.testing.expectEqual(expected.delimiter_num, actual.delimiter_num);
    }
}

test "条目计数按最小编码长度校验" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    var enc = FrameEncoder.init(gpa);
    defer enc.deinit();
    // token 条目：一个 token 至少 20 字节，计数 3 需要 60 字节。
    try encodeTestSessionDonePrefix(&enc, 3);
    try enc.putU16(0);
    try enc.putStr("");
    try enc.putU32(0);
    try enc.putI32(0);
    try enc.putI32(0);
    try enc.putU16(0);
    const token_frame = try enc.end();
    const token_body = try parseFrame(token_frame, 1 << 20);
    try std.testing.expectError(
        error.InvalidLength,
        decodeSessionDone(arena.allocator(), token_body.body),
    );

    // 调用条目：一条调用至少 14 字节，计数 2 需要 28 字节。
    enc.reset();
    try encodeTestSessionDonePrefix(&enc, 0);
    try enc.putStr("");
    try enc.putU32(0);
    try enc.putU32(2);
    try enc.putStr("");
    try enc.putRange(.{ .start = 0, .end = 0 });
    try enc.putU8(0);
    try enc.putBool(false);
    const call_frame = try enc.end();
    const call_body = try parseFrame(call_frame, 1 << 20);
    try std.testing.expectError(
        error.InvalidLength,
        decodeSessionDone(arena.allocator(), call_body.body),
    );
}

/// 写入 `session_done` 的公共前缀：会话标识、完成状态与空的失败原因。
fn encodeTestSessionDonePrefix(enc: *FrameEncoder, token_count: u32) WireError!void {
    try enc.begin(.session_done);
    try enc.putU64(1);
    try enc.putU8(@backingInt(SessionStatus.completed));
    try enc.putStr("");
    try enc.putU32(token_count);
}

test "截断与超长帧被拒绝" {
    const gpa = std.testing.allocator;
    var enc = FrameEncoder.init(gpa);
    defer enc.deinit();
    try enc.begin(.shutdown);
    const frame = try enc.end();

    try std.testing.expectError(error.Truncated, parseFrame(frame[0..3], 1024));
    try std.testing.expectError(error.Truncated, parseFrame(frame[0 .. frame.len - 1], 1024));
    try std.testing.expectError(error.TooLarge, parseFrame(frame, 4));

    var bad: [16]u8 = undefined;
    @memcpy(bad[0..frame.len], frame);
    std.mem.writeInt(u16, bad[4..6], 99, .little);
    try std.testing.expectError(error.InvalidMessageKind, parseFrame(bad[0..frame.len], 1024));

    var short_payload: [16]u8 = undefined;
    @memcpy(short_payload[0..frame.len], frame);
    std.mem.writeInt(u32, short_payload[0..4], 1, .little);
    try std.testing.expectError(error.InvalidLength, parseFrame(short_payload[0..frame.len], 1024));
}

test "会话请求与会话结果往返" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();

    const attr = [_]WireToken{.{ .tag = .identifier, .value = "Derive" }};
    const input = [_]WireToken{.{ .tag = .identifier, .value = "ToString" }};
    const parents = [_][]const u8{ "a.b.Outer", "a.b.Inner" };
    const bindings = [_]MacroBinding{
        .{ .name = "a.b.Foo", .package = "org::a.b", .lib_path = "/opt/macros/liba.so" },
        .{ .name = "a.b.Inner", .package = "org::a.inner" },
    };
    const request: SessionRequest = .{
        .file_id = 42,
        .root = .{
            .name = "a.b.Foo",
            .package = "org::a.b",
            .range = .{ .start = 10, .end = 30 },
            .ident_range = .{ .start = 11, .end = 18 },
            .has_bang = true,
            .has_paren_input = true,
            .has_attr = true,
            .attr_tokens = &attr,
            .input_tokens = &input,
            .parents = &parents,
            .position = .decl,
            .scope = .class_body,
            .begin = .{ .line = 3, .column = 5 },
            .end = .{ .line = 3, .column = 25 },
            .lib_path = "/opt/macros/liba.so",
        },
        .bindings = &bindings,
    };

    var enc = FrameEncoder.init(gpa);
    defer enc.deinit();
    try encodeSession(&enc, 9, request);
    const frame = try enc.end();
    const parsed = try parseFrame(frame, 1024);
    try std.testing.expectEqual(MessageKind.session, parsed.kind);
    const decoded = try decodeSession(arena.allocator(), parsed.body);
    try std.testing.expectEqual(@as(u64, 9), decoded.session_id);
    try std.testing.expectEqual(request.file_id, decoded.request.file_id);
    try std.testing.expectEqualStrings("a.b.Foo", decoded.request.root.name);
    try std.testing.expectEqualStrings("org::a.b", decoded.request.root.package);
    try std.testing.expectEqual(request.root.range, decoded.request.root.range);
    try std.testing.expectEqual(request.root.ident_range, decoded.request.root.ident_range);
    try std.testing.expect(decoded.request.root.has_bang);
    try std.testing.expect(decoded.request.root.has_attr);
    try std.testing.expectEqual(CallPosition.decl, decoded.request.root.position);
    try std.testing.expectEqual(CallScope.class_body, decoded.request.root.scope);
    try std.testing.expectEqual(SourcePosition{ .line = 3, .column = 5 }, decoded.request.root.begin);
    try std.testing.expectEqual(SourcePosition{ .line = 3, .column = 25 }, decoded.request.root.end);
    try std.testing.expectEqualStrings("/opt/macros/liba.so", decoded.request.root.lib_path);
    try std.testing.expectEqual(@as(usize, 2), decoded.request.root.parents.len);
    try std.testing.expectEqualStrings("a.b.Outer", decoded.request.root.parents[0]);
    try std.testing.expectEqualStrings("ToString", decoded.request.root.input_tokens[0].value);
    try std.testing.expectEqual(@as(usize, 2), decoded.request.bindings.len);
    try std.testing.expectEqualStrings("a.b.Foo", decoded.request.bindings[0].name);
    try std.testing.expectEqualStrings("org::a.b", decoded.request.bindings[0].package);
    try std.testing.expectEqualStrings("/opt/macros/liba.so", decoded.request.bindings[0].lib_path);
    try std.testing.expectEqualStrings("a.b.Inner", decoded.request.bindings[1].name);
    try std.testing.expectEqualStrings("", decoded.request.bindings[1].lib_path);

    const events = [_]common.Event{
        .{ .start_node = .source_file },
        .{ .token = .{ .kind = .identifier, .range = .{ .start = 0, .end = 3 } } },
        .{ .wrap_node = .binary_expr },
        .finish_node,
        .{ .parse_error = .{ .code = .expected_expression, .range = .{ .start = 4, .end = 5 } } },
    };
    const calls = [_]CallOutcome{
        .{ .name = "a.b.Foo", .range = .{ .start = 1, .end = 2 }, .status = .expanded },
        .{ .name = "a.b.Bar", .range = .{ .start = 3, .end = 4 }, .status = .failed, .reason = "bad input" },
    };
    const diags = [_]MacroDiagnostic{.{
        .severity = .err,
        .file_id = 42,
        .begin = .{ .line = 3, .column = 6 },
        .end = .{ .line = 3, .column = 7 },
        .message = "boom",
        .hint = "fix it",
    }};
    const result: SessionResult = .{
        .root_tokens = &input,
        .product_text = "func f() {}",
        .product_events = &events,
        .calls = &calls,
        .diagnostics = &diags,
    };

    enc.reset();
    try encodeSessionDone(&enc, 9, .completed, "", result);
    const done_frame = try enc.end();
    const done_parsed = try parseFrame(done_frame, 4096);
    try std.testing.expectEqual(MessageKind.session_done, done_parsed.kind);
    const done = try decodeSessionDone(arena.allocator(), done_parsed.body);
    try std.testing.expectEqual(SessionStatus.completed, done.status);
    try std.testing.expectEqualStrings("func f() {}", done.result.product_text);
    try std.testing.expectEqual(events.len, done.result.product_events.len);
    try std.testing.expectEqual(common.SyntaxKind.binary_expr, done.result.product_events[2].wrap_node);
    try std.testing.expectEqual(@as(usize, 2), done.result.calls.len);
    try std.testing.expectEqualStrings("bad input", done.result.calls[1].reason.?);
    try std.testing.expectEqual(@as(usize, 1), done.result.diagnostics.len);
    try std.testing.expectEqualStrings("boom", done.result.diagnostics[0].message);
    try std.testing.expectEqual(SourcePosition{ .line = 3, .column = 6 }, done.result.diagnostics[0].begin);
    try std.testing.expectEqual(SourcePosition{ .line = 3, .column = 7 }, done.result.diagnostics[0].end);
}

test "握手往返" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var enc = FrameEncoder.init(gpa);
    defer enc.deinit();
    try encodeHello(&enc, .{
        .shim_abi_version = 1,
        .token_tag_count = 168,
        .build_id = "zig-0.17",
        .toolchain_version = "cjc-1.3.0",
    });
    const frame = try enc.end();
    const parsed = try parseFrame(frame, 1024);
    const hello = try decodeHello(arena.allocator(), parsed.body);
    try std.testing.expectEqual(@as(u32, 1), hello.shim_abi_version);
    try std.testing.expectEqual(@as(u16, 168), hello.token_tag_count);
    try std.testing.expectEqualStrings("cjc-1.3.0", hello.toolchain_version);
}
