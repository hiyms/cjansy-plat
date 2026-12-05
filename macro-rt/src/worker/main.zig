// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! `macro-rt-worker`：宏展开工作进程。
//!
//! 启动后加载 CJ Runtime、向主进程发送握手帧，随后在通道上循环处理会话与退出帧。会话失败
//! 以 `session_done` 回报；协议错误与配置错误一律 `_exit`，由主进程按进程退出处理并重建 worker。
//!
//! 会话不设进程级计时器：编译器同样不设（`src/Macro/MacroEvaluationClient.cpp:60-75`），
//! 超时由主进程读通道失败处理，因此这里没有 `alarm`。
//!
//! 用法：`macro-rt-worker --channel-fd N --runtime-lib PATH --macro-lib NAME=PATH ...`

const std = @import("std");
const common = @import("common");
const core = @import("macro-rt-core");

const wire = core.wire;
const types = core.types;
const hooks = core.hooks;
const cj_runtime = core.cj_runtime;

/// worker 构建标识，随握手帧上报。
pub const build_id = "macro-rt-worker";

/// 协议错误、会话失败与配置错误的退出码。
///
/// `error.Timeout` 单独一个：主进程据此把「宏体调用超时」与「worker 协议错误」分开。
const exit_protocol_error: u8 = 70;
const exit_session_timeout: u8 = 71;
const exit_session_error: u8 = 72;
const exit_config_error: u8 = 73;

/// 命令行配置。
const Args = struct {
    channel_fd: ?std.posix.fd_t = null,
    runtime_lib: ?[]const u8 = null,
    macro_libs: std.ArrayListUnmanaged(types.MacroLibEntry) = .empty,
    call_timeout_ms: i64 = 10_000,
    toolchain_version: []const u8 = "",
    max_message_bytes: u32 = 64 * 1024 * 1024,
    /// 逗号分隔的启用 feature 列表；`null` 表示使用内置默认总表，重复出现时取最后一个。
    features: ?[]const u8 = null,
};

/// 入口。
pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const argv = try init.minimal.args.toSlice(init.arena.allocator());
    var args = Args{};
    parseArgs(gpa, argv, &args) catch |err| {
        // stderr 由主进程重定向到内存文件，启动失败的原因随诊断一起上报。
        std.debug.print(
            "macro-rt-worker: {s}\nusage: macro-rt-worker --channel-fd N --runtime-lib PATH --macro-lib NAME=PATH ...\n",
            .{@errorName(err)},
        );
        std.process.exit(exit_config_error);
    };
    defer args.macro_libs.deinit(gpa);

    const channel_fd = args.channel_fd orelse std.process.exit(exit_config_error);
    const runtime_lib = args.runtime_lib orelse std.process.exit(exit_config_error);

    const feature_set = resolveFeatures(args.features);
    hooks.setFeatures(feature_set);

    var runtime = cj_runtime.Runtime.open(runtime_lib) catch |err| {
        std.debug.print("macro-rt-worker: {s}: {s}\n", .{ runtime_lib, @errorName(err) });
        std.process.exit(exit_config_error);
    };
    defer runtime.deinit();
    // 与编译器 `CallRuntime` 相同的 `InitCJRuntime` 参数，`cjHeapSize`/`cjStackSize` 可覆盖堆与栈。
    const params = cj_runtime.paramFromEnv(init.environ_map);
    runtime.initialize(&params) catch |err| {
        std.debug.print("macro-rt-worker: {s}: {s}\n", .{ runtime_lib, @errorName(err) });
        std.process.exit(exit_config_error);
    };

    var worker = Worker{
        .gpa = gpa,
        .io = init.io,
        .arena_state = std.heap.ArenaAllocator.init(gpa),
        .channel = channel_fd,
        .encoder = wire.FrameEncoder.init(gpa),
        .driver = core.session.Session.init(gpa, &runtime, args.macro_libs.items, .{
            .call_timeout_ms = args.call_timeout_ms,
            .features = feature_set,
        }),
    };
    defer worker.deinit();
    worker.serve(.{
        .toolchain_version = args.toolchain_version,
        .max_message_bytes = args.max_message_bytes,
    }) catch |err| std.process.exit(exitCodeFor(err));
}

/// 把 `--features` 的值解析为总表。
///
/// `null` 用内置默认总表；解析失败时打印失败文本并以 `exit_config_error` 退出，
/// 不在 worker 内做部分启用。
fn resolveFeatures(list: ?[]const u8) common.features.FeatureSet {
    const text = list orelse return common.features.default_set;
    const outcome = common.features.resolveList(text);
    switch (outcome) {
        .ok => |set| return set,
        .invalid_ref, .failure => {
            var buffer: [1024]u8 = undefined;
            var writer = std.Io.Writer.fixed(&buffer);
            common.features.writeOutcomeMessage(outcome, &writer) catch |err| {
                std.debug.print("macro-rt-worker: {s}\n", .{@errorName(err)});
                std.process.exit(exit_config_error);
            };
            std.debug.print("macro-rt-worker: {s}\n", .{writer.buffered()});
            std.process.exit(exit_config_error);
        },
    }
}

/// 把 worker 的失败映射成退出码：超时与协议错误分开，便于主进程区分处置。
fn exitCodeFor(err: anyerror) u8 {
    return switch (err) {
        error.Timeout => exit_session_timeout,
        error.ProtocolError, error.ChannelClosed, error.VersionMismatch => exit_protocol_error,
        else => exit_session_error,
    };
}

/// 解析命令行；缺少必要参数、缺少参数值或出现未知参数返回错误。
fn parseArgs(gpa: std.mem.Allocator, argv: []const []const u8, out: *Args) !void {
    var index: usize = 1;
    while (index < argv.len) {
        const arg = argv[index];
        if (std.mem.eql(u8, arg, "--channel-fd")) {
            out.channel_fd = try std.fmt.parseInt(std.posix.fd_t, try argumentValue(argv, index), 10);
        } else if (std.mem.eql(u8, arg, "--runtime-lib")) {
            out.runtime_lib = try argumentValue(argv, index);
        } else if (std.mem.eql(u8, arg, "--macro-lib")) {
            try out.macro_libs.append(gpa, try parseMacroLib(try argumentValue(argv, index)));
        } else if (std.mem.eql(u8, arg, "--call-timeout-ms")) {
            out.call_timeout_ms = try std.fmt.parseInt(i64, try argumentValue(argv, index), 10);
        } else if (std.mem.eql(u8, arg, "--toolchain-version")) {
            out.toolchain_version = try argumentValue(argv, index);
        } else if (std.mem.eql(u8, arg, "--max-message-bytes")) {
            out.max_message_bytes = try std.fmt.parseInt(u32, try argumentValue(argv, index), 10);
        } else if (std.mem.eql(u8, arg, "--features")) {
            out.features = try argumentValue(argv, index);
        } else {
            return error.UnknownArgument;
        }
        // 跳过参数名与它的值。
        index += 2;
    }
    if (out.channel_fd == null or out.runtime_lib == null) return error.MissingArgument;
}

/// 取 `--x` 之后的参数值；缺值返回 `error.MissingArgumentValue`。
///
/// 指针内存约定：返回值借用 `argv`，由调用方保持 `argv` 存活。
fn argumentValue(argv: []const []const u8, index: usize) ![]const u8 {
    if (index + 1 >= argv.len) return error.MissingArgumentValue;
    return argv[index + 1];
}

/// 解析 `NAME=PATH` 形式的宏包映射项。
fn parseMacroLib(text: []const u8) !types.MacroLibEntry {
    const separator = std.mem.indexOfScalar(u8, text, '=') orelse return error.InvalidMacroLib;
    if (separator == 0 or separator + 1 >= text.len) return error.InvalidMacroLib;
    return .{ .package = text[0..separator], .path = text[separator + 1 ..] };
}

/// 请求循环配置。
const ServeOptions = struct {
    toolchain_version: []const u8,
    max_message_bytes: u32,
};

/// 通道上的帧循环。
const Worker = struct {
    gpa: std.mem.Allocator,
    /// 通道读写使用的 I/O 实例。
    io: std.Io,
    /// 单帧解码用的内存，每次读取前重置。
    arena_state: std.heap.ArenaAllocator,
    channel: std.posix.fd_t,
    encoder: wire.FrameEncoder,
    driver: core.session.Session,
    /// 帧读取缓冲，借用给 `wire.Frame.body`。
    read_buffer: std.ArrayListUnmanaged(u8) = .empty,

    fn deinit(self: *Worker) void {
        self.read_buffer.deinit(self.gpa);
        self.encoder.deinit();
        self.driver.deinit();
        self.arena_state.deinit();
        self.* = undefined;
    }

    /// 发送握手帧并循环处理请求，直到收到退出帧。
    fn serve(self: *Worker, options: ServeOptions) !void {
        try checkWireVersion();
        try self.sendHello(options);
        while (true) {
            const frame = try self.readFrame(options.max_message_bytes);
            switch (frame.kind) {
                .shutdown => return,
                .session => try self.handleSession(frame.body),
                else => return error.ProtocolError,
            }
        }
    }

    fn sendHello(self: *Worker, options: ServeOptions) !void {
        try wire.encodeHello(&self.encoder, .{
            .shim_abi_version = hooks.shim_abi_version,
            .token_tag_count = tokenTagCount(),
            .build_id = build_id,
            .toolchain_version = options.toolchain_version,
        });
        try self.writeAll(try self.encoder.end());
        self.encoder.reset();
    }

    /// 处理一个会话帧：解码请求、驱动展开、回报结果。
    ///
    /// 会话不设进程级计时器：超时由主进程的非阻塞读失败判定（见模块注释）。
    fn handleSession(self: *Worker, body: []const u8) !void {
        _ = self.arena_state.reset(.retain_capacity);
        const arena = self.arena_state.allocator();
        const decoded = wire.decodeSession(arena, body) catch return error.ProtocolError;

        const result = self.driver.run(decoded.session_id, decoded.request) catch |err| {
            if (err == error.Timeout) return error.Timeout;
            try self.sendFailure(decoded.session_id, @errorName(err));
            return;
        };
        self.encoder.reset();
        try wire.encodeSessionDone(&self.encoder, decoded.session_id, .completed, "", result);
        try self.writeAll(try self.encoder.end());
    }

    /// 回报会话失败；宏包装配错误与内存不足都走这条路径。
    fn sendFailure(self: *Worker, session_id: u64, reason: []const u8) !void {
        self.encoder.reset();
        try wire.encodeSessionDone(&self.encoder, session_id, .failed, reason, .{
            .root_tokens = &.{},
            .product_text = "",
            .product_events = &.{},
            .calls = &.{},
            .diagnostics = &.{},
        });
        try self.writeAll(try self.encoder.end());
    }

    /// 读一个完整帧。内容借用自 `read_buffer`，下一次读取前有效。
    fn readFrame(self: *Worker, max_bytes: u32) !wire.Frame {
        var header: [4]u8 = undefined;
        try self.readExact(&header);
        const payload = std.mem.readInt(u32, &header, .little);
        if (payload < 2) return error.ProtocolError;
        const total = 4 + @as(usize, payload);
        if (total > max_bytes) return error.ProtocolError;
        try self.read_buffer.ensureTotalCapacity(self.gpa, total);
        self.read_buffer.items.len = total;
        @memcpy(self.read_buffer.items[0..4], &header);
        try self.readExact(self.read_buffer.items[4..]);
        return wire.parseFrame(self.read_buffer.items, max_bytes) catch error.ProtocolError;
    }

    /// 通道描述符对应的 `Io.File`；通道是阻塞的 socketpair 端点。
    fn channelFile(self: *Worker) std.Io.File {
        return .{ .handle = self.channel, .flags = .{ .nonblocking = false } };
    }

    /// 读满 `buffer`；对端关闭或读写失败都按通道断开处理。
    fn readExact(self: *Worker, buffer: []u8) !void {
        const file = self.channelFile();
        var filled: usize = 0;
        while (filled < buffer.len) {
            const read = file.readStreaming(self.io, &.{buffer[filled..]}) catch return error.ChannelClosed;
            if (read == 0) return error.ChannelClosed;
            filled += read;
        }
    }

    fn writeAll(self: *Worker, bytes: []const u8) !void {
        const file = self.channelFile();
        file.writeStreamingAll(self.io, bytes) catch return error.ChannelClosed;
    }
};

/// 校验与主进程共享的常量没有漂移：钩子表版本固定为 1，`TokenKind` 数值表固定 165 项。
///
/// 握手帧上报的是 `common.TokenTag` 数量，主进程据此判断 worker 与自身的标签集合是否一致。
fn checkWireVersion() !void {
    if (hooks.shim_abi_version != 1) return error.VersionMismatch;
    if (core.token_kind.cj_kind_names.len != 165) return error.VersionMismatch;
}

/// 握手帧上报的 `common.TokenTag` 数量。
fn tokenTagCount() u16 {
    return std.enums.values(common.TokenTag).len;
}

test "宏包参数按等号切分" {
    const entry = try parseMacroLib("org::a.b=/opt/lib/libmacro_a.so");
    try std.testing.expectEqualStrings("org::a.b", entry.package);
    try std.testing.expectEqualStrings("/opt/lib/libmacro_a.so", entry.path);
    try std.testing.expectError(error.InvalidMacroLib, parseMacroLib("broken"));
    try std.testing.expectError(error.InvalidMacroLib, parseMacroLib("=path"));
}

test "命令行参数解析" {
    const gpa = std.testing.allocator;
    var args = Args{};
    defer args.macro_libs.deinit(gpa);
    const argv = [_][]const u8{
        "macro-rt-worker",
        "--channel-fd",
        "7",
        "--runtime-lib",
        "/opt/libcangjie-runtime.so",
        "--macro-lib",
        "a.b=/x/liba.so",
        "--macro-lib",
        "c.d=/x/libc.so",
        "--call-timeout-ms",
        "250",
        "--toolchain-version",
        "cjc-1.3",
        "--max-message-bytes",
        "1024",
        // `--features` 可出现多次，取最后一个值。
        "--features",
        "hw/rune_literal",
        "--features",
        "hw/effect:1.0",
    };
    try parseArgs(gpa, &argv, &args);
    try std.testing.expectEqual(@as(std.posix.fd_t, 7), args.channel_fd.?);
    try std.testing.expectEqualStrings("/opt/libcangjie-runtime.so", args.runtime_lib.?);
    try std.testing.expectEqual(@as(usize, 2), args.macro_libs.items.len);
    try std.testing.expectEqualStrings("c.d", args.macro_libs.items[1].package);
    try std.testing.expectEqual(@as(i64, 250), args.call_timeout_ms);
    try std.testing.expectEqualStrings("cjc-1.3", args.toolchain_version);
    try std.testing.expectEqual(@as(u32, 1024), args.max_message_bytes);
    try std.testing.expectEqualStrings("hw/effect:1.0", args.features.?);
}

test "缺少必要参数被拒绝" {
    const gpa = std.testing.allocator;
    var args = Args{};
    defer args.macro_libs.deinit(gpa);
    const argv = [_][]const u8{ "macro-rt-worker", "--channel-fd", "7" };
    try std.testing.expectError(error.MissingArgument, parseArgs(gpa, &argv, &args));
}

test "参数缺值被拒绝而不是越界" {
    const gpa = std.testing.allocator;
    var args = Args{};
    defer args.macro_libs.deinit(gpa);
    const missing_value = [_][]const u8{ "macro-rt-worker", "--runtime-lib" };
    try std.testing.expectError(error.MissingArgumentValue, parseArgs(gpa, &missing_value, &args));
    var args2 = Args{};
    defer args2.macro_libs.deinit(gpa);
    const missing_number = [_][]const u8{ "macro-rt-worker", "--channel-fd" };
    try std.testing.expectError(error.MissingArgumentValue, parseArgs(gpa, &missing_number, &args2));
    var args3 = Args{};
    defer args3.macro_libs.deinit(gpa);
    const bad_number = [_][]const u8{ "macro-rt-worker", "--channel-fd", "seven" };
    try std.testing.expectError(error.InvalidCharacter, parseArgs(gpa, &bad_number, &args3));
}

test "钩子表布局为 16 个函数指针" {
    try checkWireVersion();
    try std.testing.expectEqual(@as(usize, 16), @sizeOf(hooks.Hooks) / @sizeOf(*const anyopaque));
    // `common.TokenTag` 成员数；新增标签时同步更新，主进程据此判断两端标签集合一致。
    try std.testing.expectEqual(@as(u16, 161), tokenTagCount());
}
