// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 协议夹具进程，只用于 `macro-rt` 引擎的集成测试。
//!
//! 它按 `macro-rt` 的线格式完成握手与会话应答，不加载 CJ Runtime，也不执行宏体，因此可以
//! 精确控制会话结果、会话耗时与进程崩溃时机，用来验证池调度、会话归属与重试行为。
//!
//! 用法：`fixture-worker --channel-fd N <引擎下发的其余参数>`
//!
//! 其余 worker 参数（`--runtime-lib`、`--macro-lib`、`--features`、超时等）接受并忽略，只有
//! `--toolchain-version` 用来选择行为模式：夹具需要在收到任何会话之前就决定行为（例如在首帧
//! 之前退出），而引擎不提供额外的 worker 参数配置，只能靠已有的参数区分。会话级行为另由会话
//! 名决定（见 `crash_first_marker`、`crash_always_marker`、`slow_marker`）。

const std = @import("std");
const builtin = @import("builtin");
const common = @import("common");
const core = @import("macro-rt-core");

const wire = core.wire;
const linux = std.os.linux;
const fixture_marker = core.fixture_marker;

/// 会话名包含该子串时，第一次请求崩溃，之后正常应答。
const crash_first_marker = "CrashFirst";

/// 会话名包含该子串时，每次请求都崩溃。
const crash_always_marker = "CrashAlways";

/// 会话名包含该子串时，应答前等待一段时间，用来占住 worker。
const slow_marker = "Slow";

/// 慢会话的占用时长（毫秒）。
const slow_duration_ms = 150;

/// `--toolchain-version` 取该值时，worker 在发送握手帧之前直接退出（握手阶段失败注入）。
///
/// 集成检查用同一个字符串构造引擎配置：重试一次后仍握手失败，会话计入 `sessions_failed`。
pub const fail_handshake_version = "fixture-fail-handshake";

/// 崩溃前写到 stderr 的文本：验证 worker 的 stderr 进了内存文件且被主进程回收到诊断里。
const crash_stderr_text = fixture_marker.crash_stderr_text;

/// 命令行配置。
const Args = struct {
    channel_fd: ?std.posix.fd_t = null,
    /// 引擎下发的工具链标识；等于 `fail_handshake_version` 时进入握手失败注入模式。
    toolchain_version: []const u8 = "",
};

/// 入口。
pub fn main(init: std.process.Init) !void {
    if (builtin.os.tag != .linux) return error.Unsupported;
    const gpa = init.gpa;
    const argv = try init.minimal.args.toSlice(init.arena.allocator());
    const args = parseArgs(argv) catch return error.InvalidArgument;

    const channel = args.channel_fd orelse return error.MissingArgument;
    // 握手失败注入：首帧之前退出，主进程在握手阶段看到通道关闭。
    if (std.mem.eql(u8, args.toolchain_version, fail_handshake_version)) exitWithStderr();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    var encoder = wire.FrameEncoder.init(gpa);
    defer encoder.deinit();

    try sendHello(init.io, channel, &encoder);

    var read_buffer: std.ArrayListUnmanaged(u8) = .empty;
    defer read_buffer.deinit(gpa);
    while (true) {
        const frame = try readFrame(init.io, gpa, channel, &read_buffer, 64 * 1024 * 1024);
        switch (frame.kind) {
            .shutdown => return,
            .session => {
                _ = arena_state.reset(.retain_capacity);
                const arena = arena_state.allocator();
                const decoded = wire.decodeSession(arena, frame.body) catch return error.ProtocolError;
                try respond(init, arena, channel, &encoder, decoded.session_id, decoded.request);
            },
            else => return error.ProtocolError,
        }
    }
}

/// 解析命令行；缺少通道参数返回 `null`。
fn parseArgs(argv: []const []const u8) !Args {
    var args = Args{};
    var index: usize = 1;
    while (index < argv.len) : (index += 1) {
        const arg = argv[index];
        if (std.mem.eql(u8, arg, "--channel-fd")) {
            index += 1;
            args.channel_fd = try std.fmt.parseInt(std.posix.fd_t, argv[index], 10);
        } else if (std.mem.eql(u8, arg, "--toolchain-version")) {
            index += 1;
            args.toolchain_version = argv[index];
        } else if (std.mem.eql(u8, arg, "--runtime-lib") or
            std.mem.eql(u8, arg, "--macro-lib") or
            std.mem.eql(u8, arg, "--call-timeout-ms") or
            std.mem.eql(u8, arg, "--session-timeout-ms") or
            std.mem.eql(u8, arg, "--features") or
            std.mem.eql(u8, arg, "--max-message-bytes"))
        {
            index += 1;
        } else {
            return error.UnknownArgument;
        }
    }
    return args;
}

/// 发送握手帧。`TokenTag` 数量取 `common` 的实际枚举项数，与主进程判定一致。
fn sendHello(io: std.Io, channel: std.posix.fd_t, encoder: *wire.FrameEncoder) !void {
    encoder.reset();
    try wire.encodeHello(encoder, .{
        .shim_abi_version = core.engine.shim_abi_version,
        .token_tag_count = @intCast(std.enums.values(common.TokenTag).len),
        .build_id = "fixture-worker",
        .toolchain_version = "fixture",
    });
    try writeAll(io, channel, try encoder.end());
}

/// 先把一行文本写到 stderr 再退出：stderr 由主进程重定向到内存文件，
/// 引擎在 worker 退出后读该文件尾部作为诊断的 `hint`。
fn exitWithStderr() noreturn {
    _ = linux.write(2, crash_stderr_text.ptr, crash_stderr_text.len);
    linux.exit(1);
}

/// 按会话名决定崩溃、延迟或正常应答。
fn respond(
    init: std.process.Init,
    arena: std.mem.Allocator,
    channel: std.posix.fd_t,
    encoder: *wire.FrameEncoder,
    session_id: u64,
    request: core.types.SessionRequest,
) !void {
    const root = request.root;
    if (std.mem.indexOf(u8, root.name, crash_always_marker) != null) {
        exitWithStderr();
    }
    if (std.mem.indexOf(u8, root.name, crash_first_marker) != null) {
        if (try claimMarker(arena, root.name)) exitWithStderr();
    }
    if (std.mem.indexOf(u8, root.name, slow_marker) != null) {
        const timeout: std.Io.Timeout = .{ .duration = .{
            .raw = std.Io.Duration.fromMilliseconds(slow_duration_ms),
            .clock = .awake,
        } };
        timeout.sleep(init.io) catch {};
    }

    const product_text = try std.fmt.allocPrint(arena, "fixture:{d}", .{linux.getpid()});
    const calls = try arena.alloc(core.types.CallOutcome, 1);
    calls[0] = .{
        .name = root.name,
        .range = root.range,
        .status = .expanded,
        .reason = null,
    };
    encoder.reset();
    try wire.encodeSessionDone(encoder, session_id, .completed, "", .{
        .root_tokens = root.input_tokens,
        .product_text = product_text,
        .product_events = &.{},
        .calls = calls,
        .diagnostics = &.{},
    });
    try writeAll(init.io, channel, try encoder.end());
}

/// 首次请求时创建标记文件并返回 `true`；标记已存在时返回 `false`。
///
/// 创建用 `O_EXCL`，两个夹具进程同时请求也不会互相覆盖。
fn claimMarker(arena: std.mem.Allocator, name: []const u8) !bool {
    var buffer: [256]u8 = undefined;
    const marker = try fixture_marker.path(&buffer, name);
    const path_z = try arena.dupeSentinel(u8, marker, 0);
    const rc = linux.openat(linux.AT.FDCWD, path_z.ptr, .{
        .ACCMODE = .WRONLY,
        .CREAT = true,
        .EXCL = true,
    }, 0o644);
    switch (linux.errno(rc)) {
        .SUCCESS => {
            _ = linux.close(@intCast(rc));
            return true;
        },
        .EXIST => return false,
        else => return false,
    }
}

/// 读取一个完整帧；返回值借用 `buffer`。
fn readFrame(
    io: std.Io,
    gpa: std.mem.Allocator,
    channel: std.posix.fd_t,
    buffer: *std.ArrayListUnmanaged(u8),
    max_bytes: u32,
) !wire.Frame {
    buffer.clearRetainingCapacity();
    while (true) {
        if (buffer.items.len >= 4) {
            const payload = std.mem.readInt(u32, buffer.items[0..4], .little);
            if (payload < 2) return error.ProtocolError;
            const total = 4 + @as(usize, payload);
            if (total > max_bytes) return error.ProtocolError;
            if (buffer.items.len >= total) {
                return wire.parseFrame(buffer.items[0..total], max_bytes) catch error.ProtocolError;
            }
            try buffer.ensureTotalCapacity(gpa, total);
        }
        var scratch: [16 * 1024]u8 = undefined;
        const file = std.Io.File{ .handle = channel, .flags = .{ .nonblocking = false } };
        const read = file.readStreaming(io, &.{&scratch}) catch return error.ChannelClosed;
        if (read == 0) return error.ChannelClosed;
        try buffer.appendSlice(gpa, scratch[0..read]);
    }
}

/// 写入整帧。
fn writeAll(io: std.Io, channel: std.posix.fd_t, bytes: []const u8) !void {
    const file = std.Io.File{ .handle = channel, .flags = .{ .nonblocking = false } };
    file.writeStreamingAll(io, bytes) catch return error.ChannelClosed;
}
