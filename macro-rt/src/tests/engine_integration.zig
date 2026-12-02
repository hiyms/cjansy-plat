// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! `macro-rt` 引擎的集成检查程序，由 `zig build test` 以 `fixture-worker` 为对端执行。
//!
//! 覆盖：串行模式复用同一 worker、并行模式的 worker 数量、会话不跨 worker、崩溃注入后的
//! 一次重试、握手阶段失败的处置与计数、取消（未派发与已派发两条路径）与重复取票。检查失败
//! 时返回非零退出码。
//!
//! 用法：`engine-integration FIXTURE_EXE`

const std = @import("std");
const core = @import("macro-rt-core");
const linux = std.os.linux;

const fixture_marker = core.fixture_marker;

/// 与 `src/tools/fixture_worker.zig` 的 `fail_handshake_version` 一致：夹具收到该
/// `--toolchain-version` 时在首帧之前退出。
const fail_handshake_version = "fixture-fail-handshake";

/// 入口。
pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const argv = try init.minimal.args.toSlice(init.arena.allocator());
    if (argv.len < 2) {
        std.debug.print("用法：engine-integration FIXTURE_EXE\n", .{});
        return error.MissingArgument;
    }
    const fixture_exe = argv[1];

    try serialReusesOneWorker(gpa, fixture_exe);
    try parallelSpawnsRequestedWorkers(gpa, fixture_exe);
    try crashInjectedSessionRetriesOnce(gpa, fixture_exe);
    try repeatedCrashReportsFailure(gpa, fixture_exe);
    try handshakeFailureRetriesOnce(gpa, fixture_exe);
    try cancelReturnsCancelled(gpa, fixture_exe);
    try cancelledQueuedSessionIsReleased(gpa, init.io, fixture_exe);
    try cancelledDispatchedWaitReturnsCancelled(gpa, init.io, fixture_exe);
    try deinitWaitsForConcurrentWaiter(gpa, init.io, fixture_exe);
    try takenTicketIsUnknown(gpa, fixture_exe);

    std.debug.print("engine integration ok\n", .{});
}

/// 串行模式：多个会话复用同一个 worker 进程。
fn serialReusesOneWorker(gpa: std.mem.Allocator, fixture_exe: []const u8) !void {
    var engine = try newEngine(gpa, fixture_exe, .serial, 0);
    defer engine.deinit();

    var pids = std.AutoHashMapUnmanaged(i64, void){};
    defer pids.deinit(gpa);

    var round: usize = 0;
    while (round < 4) : (round += 1) {
        const result = try engine.expandBlocking(gpa, request("org::fixture.Basic"));
        defer core.engine.freeResult(gpa, result);
        if (result.calls.len != 1 or result.calls[0].status != .expanded) {
            return error.UnexpectedResult;
        }
        try pids.put(gpa, try parsePid(result.product_text), {});
    }
    if (pids.count() != 1) return error.UnexpectedResult;

    const stats = engine.stats();
    if (stats.workers_spawned != 1) return error.UnexpectedResult;
    if (stats.sessions_done != 4) return error.UnexpectedResult;
}

/// 并行模式：同时占用的慢会话迫使池拉起请求数量的 worker。
fn parallelSpawnsRequestedWorkers(gpa: std.mem.Allocator, fixture_exe: []const u8) !void {
    var engine = try newEngine(gpa, fixture_exe, .parallel, 2);
    defer engine.deinit();

    const first = try engine.submit(request("org::fixture.SlowA"));
    const second = try engine.submit(request("org::fixture.SlowB"));
    const first_result = try engine.wait(first);
    defer core.engine.freeResult(engine.gpa, first_result);
    const second_result = try engine.wait(second);
    defer core.engine.freeResult(engine.gpa, second_result);

    const first_pid = try parsePid(first_result.product_text);
    const second_pid = try parsePid(second_result.product_text);
    if (first_pid == second_pid) return error.UnexpectedResult;

    const stats = engine.stats();
    if (stats.workers_spawned != 2) return error.UnexpectedResult;
    if (stats.sessions_done != 2) return error.UnexpectedResult;
}

/// 崩溃注入：第一次请求让 worker 退出，引擎重试一次后成功。
fn crashInjectedSessionRetriesOnce(gpa: std.mem.Allocator, fixture_exe: []const u8) !void {
    const name = "org::fixture.CrashFirstCase";
    try clearMarker(name);

    var engine = try newEngine(gpa, fixture_exe, .serial, 0);
    defer engine.deinit();

    const result = try engine.expandBlocking(gpa, request(name));
    defer core.engine.freeResult(gpa, result);
    if (result.calls.len != 1 or result.calls[0].status != .expanded) return error.UnexpectedResult;

    const stats = engine.stats();
    if (stats.sessions_retried != 1) return error.UnexpectedResult;
    if (stats.sessions_failed != 0) return error.UnexpectedResult;
    if (stats.workers_spawned != 2) return error.UnexpectedResult;
}

/// 持续崩溃：重试一次后仍失败，结果带诊断，且诊断的 `hint` 是 worker 退出前写到 stderr 的文本。
fn repeatedCrashReportsFailure(gpa: std.mem.Allocator, fixture_exe: []const u8) !void {
    var engine = try newEngine(gpa, fixture_exe, .serial, 0);
    defer engine.deinit();

    const result = try engine.expandBlocking(gpa, request("org::fixture.CrashAlwaysCase"));
    defer core.engine.freeResult(gpa, result);
    if (result.calls.len != 1 or result.calls[0].status != .failed) return error.UnexpectedResult;
    if (result.diagnostics.len != 1) return error.UnexpectedResult;
    if (result.diagnostics[0].file_id != 1) return error.UnexpectedResult;
    // worker 的 stderr 与 stdout 一起重定向到内存文件，且主进程在退出之后才读尾部。
    if (std.mem.indexOf(u8, result.diagnostics[0].hint, fixture_marker.crash_stderr_text) == null) {
        return error.MissingStderrTail;
    }

    const stats = engine.stats();
    if (stats.sessions_retried != 1) return error.UnexpectedResult;
    if (stats.sessions_failed != 1) return error.UnexpectedResult;
}

/// 握手阶段失败：worker 在首帧之前退出。该类失败与请求帧读写失败走同一条处置路径，
/// 重试一次后计入 `sessions_failed`，不计入 `sessions_done`。
fn handshakeFailureRetriesOnce(gpa: std.mem.Allocator, fixture_exe: []const u8) !void {
    var engine = try newEngineWithToolchain(gpa, fixture_exe, .serial, 0, fail_handshake_version);
    defer engine.deinit();

    const result = try engine.expandBlocking(gpa, request("org::fixture.HandshakeFail"));
    defer core.engine.freeResult(gpa, result);
    if (result.calls.len != 1 or result.calls[0].status != .failed) return error.UnexpectedResult;
    // 夹具没发送任何帧就退出，主进程在握手读帧时看到通道关闭。
    if (!std.mem.eql(u8, result.calls[0].reason.?, "ChannelClosed")) return error.UnexpectedResult;
    if (result.diagnostics.len != 1) return error.UnexpectedResult;
    // 失败诊断的提示来自 worker 的 stderr：夹具在退出前写了固定文本。
    if (std.mem.indexOf(u8, result.diagnostics[0].hint, fixture_marker.crash_stderr_text) == null) {
        return error.MissingStderrTail;
    }

    const stats = engine.stats();
    if (stats.sessions_retried != 1) return error.UnexpectedResult;
    if (stats.sessions_failed != 1) return error.UnexpectedResult;
    if (stats.sessions_done != 0) return error.UnexpectedResult;
    if (stats.workers_spawned != 2) return error.UnexpectedResult;
}

/// 取消：等待中的会话返回 `error.Cancelled`。
fn cancelReturnsCancelled(gpa: std.mem.Allocator, fixture_exe: []const u8) !void {
    var engine = try newEngine(gpa, fixture_exe, .serial, 0);
    defer engine.deinit();

    const ticket = try engine.submit(request("org::fixture.SlowCancel"));
    engine.cancel(ticket);
    const outcome = engine.wait(ticket);
    if (outcome) |_| return error.UnexpectedResult else |err| {
        if (err != error.Cancelled) return error.UnexpectedResult;
    }
}

/// 取消尚未派发的会话：`wait` 自己销毁会话，驱动线程随后从队列里只拿到一个已失效的票据 id。
///
/// 串行模式下 A 占住唯一的驱动线程，B 留在队列中；取消并取走 B 之后 A 才完成，驱动线程回到
/// `nextWork` 时 B 已经销毁——队列存票据 id 而不是会话指针，这条路径不再解引用已释放内存。
fn cancelledQueuedSessionIsReleased(gpa: std.mem.Allocator, io: std.Io, fixture_exe: []const u8) !void {
    var engine = try newEngine(gpa, fixture_exe, .serial, 0);
    defer engine.deinit();

    const running = try engine.submit(request("org::fixture.SlowA"));
    const queued = try engine.submit(request("org::fixture.QueuedCancel"));
    // 让驱动线程先取走 A 并阻塞在慢应答上，B 因此仍留在队列里。
    sleepMilliseconds(io, 30);

    engine.cancel(queued);
    const cancelled = engine.wait(queued);
    if (cancelled) |_| return error.UnexpectedResult else |err| {
        if (err != error.Cancelled) return error.UnexpectedResult;
    }

    const result = try engine.wait(running);
    defer core.engine.freeResult(gpa, result);
    if (result.calls.len != 1 or result.calls[0].status != .expanded) return error.UnexpectedResult;

    const stats = engine.stats();
    if (stats.sessions_done != 1) return error.UnexpectedResult;
    if (stats.sessions_failed != 0) return error.UnexpectedResult;
}

/// 取消已派发的会话：`wait` 等驱动线程释放票据之后返回 `error.Cancelled`。
///
/// `wait` 必须在 `cancel` 之前进入等待：驱动线程在会话被取消后很快回收 worker 并移除票据，
/// 而这里要验证的正是「已派发」路径的返回值。慢会话在应答前会休息 150ms，等待线程有足够
/// 窗口先进入等待。
fn cancelledDispatchedWaitReturnsCancelled(gpa: std.mem.Allocator, io: std.Io, fixture_exe: []const u8) !void {
    var engine = try newEngine(gpa, fixture_exe, .serial, 0);
    defer engine.deinit();

    const ticket = try engine.submit(request("org::fixture.SlowCancelDispatched"));
    // 等驱动线程把会话派发出去并阻塞在慢应答上。
    sleepMilliseconds(io, 30);

    const Waiter = struct {
        /// 在独立线程里等待票据，把结果留给主线程断言。
        fn run(target: *core.engine.Engine, target_ticket: core.types.Ticket, out: *?anyerror) void {
            out.* = if (target.wait(target_ticket)) |_| null else |err| err;
        }
    };
    var outcome: ?anyerror = null;
    const waiter = try std.Thread.spawn(.{}, Waiter.run, .{ engine, ticket, &outcome });
    // 让等待线程先阻塞在票据上，再取消：这样它必然能观察到 `.cancelled` 而不是票据已消失。
    sleepMilliseconds(io, 30);
    engine.cancel(ticket);
    waiter.join();

    if (outcome) |actual| {
        if (actual != error.Cancelled) return error.UnexpectedResult;
    } else return error.UnexpectedResult;
}

/// 关闭时仍有调用在等待：`deinit` 取消会话、join 驱动线程，等调用计数归零后才释放引擎，
/// 等待线程因此在引擎内存仍然有效时拿到 `error.Cancelled`。
fn deinitWaitsForConcurrentWaiter(gpa: std.mem.Allocator, io: std.Io, fixture_exe: []const u8) !void {
    const engine = try newEngine(gpa, fixture_exe, .serial, 0);
    // 这里不用 `defer`：引擎在本函数里已经关闭。
    const ticket = try engine.submit(request("org::fixture.SlowDeinit"));
    // 等驱动线程派发出去并阻塞在慢应答上。
    sleepMilliseconds(io, 30);

    const Waiter = struct {
        /// 在独立线程里等待票据，把结果留给主线程断言。
        fn run(target: *core.engine.Engine, target_ticket: core.types.Ticket, out: *?anyerror) void {
            out.* = if (target.wait(target_ticket)) |_| null else |err| err;
        }
    };
    var outcome: ?anyerror = null;
    const waiter = try std.Thread.spawn(.{}, Waiter.run, .{ engine, ticket, &outcome });
    // 让等待线程先阻塞在票据上，再关闭引擎。
    sleepMilliseconds(io, 30);
    engine.deinit();
    waiter.join();

    if (outcome) |actual| {
        if (actual != error.Cancelled) return error.UnexpectedResult;
    } else return error.UnexpectedResult;
}

/// 以毫秒为单位睡眠，给驱动线程/等待线程留出确定的先后顺序。
fn sleepMilliseconds(io: std.Io, milliseconds: i64) void {
    const timeout: std.Io.Timeout = .{ .duration = .{
        .raw = std.Io.Duration.fromMilliseconds(milliseconds),
        .clock = .awake,
    } };
    timeout.sleep(io) catch {};
}

/// 重复取票：票据取走后再次等待返回 `error.UnknownTicket`。
fn takenTicketIsUnknown(gpa: std.mem.Allocator, fixture_exe: []const u8) !void {
    var engine = try newEngine(gpa, fixture_exe, .serial, 0);
    defer engine.deinit();

    const ticket = try engine.submit(request("org::fixture.Basic"));
    const result = try engine.wait(ticket);
    core.engine.freeResult(engine.gpa, result);
    const second = engine.wait(ticket);
    if (second) |_| return error.UnexpectedResult else |err| {
        if (err != error.UnknownTicket) return error.UnexpectedResult;
    }
}

/// 构造引擎；`fixture_exe` 作为 worker 可执行文件。
fn newEngine(
    gpa: std.mem.Allocator,
    fixture_exe: []const u8,
    mode: core.types.ExpandMode,
    max_workers: u32,
) !*core.engine.Engine {
    return newEngineWithToolchain(gpa, fixture_exe, mode, max_workers, "fixture");
}

/// 构造引擎并指定下发给 worker 的 `--toolchain-version`：夹具按该值选择行为模式。
fn newEngineWithToolchain(
    gpa: std.mem.Allocator,
    fixture_exe: []const u8,
    mode: core.types.ExpandMode,
    max_workers: u32,
    toolchain_version: []const u8,
) !*core.engine.Engine {
    return core.engine.Engine.init(gpa, .{
        .runtime_lib = "",
        .worker_exe = fixture_exe,
        .macro_libs = &.{},
        .expand_mode = mode,
        .toolchain_version = toolchain_version,
        .max_workers = max_workers,
        .idle_timeout_ms = 0,
        .call_timeout_ms = 5_000,
        .session_timeout_ms = 10_000,
        .shutdown_timeout_ms = 1_000,
    });
}

/// 构造一个根调用的会话请求。
fn request(name: []const u8) core.types.SessionRequest {
    return .{
        .file_id = 1,
        .root = .{
            .name = name,
            .package = "org::fixture",
            .range = .{ .start = 0, .end = 8 },
            .ident_range = .{ .start = 1, .end = 5 },
            .has_bang = false,
            .has_paren_input = true,
            .attr_tokens = &.{},
            .input_tokens = &.{},
            .parents = &.{},
            .position = .decl,
            .scope = .top_level,
        },
    };
}

/// 从 `fixture:<pid>` 形式的产物文本中取出进程号。
fn parsePid(text: []const u8) !i64 {
    const prefix = "fixture:";
    if (!std.mem.startsWith(u8, text, prefix)) return error.UnexpectedResult;
    return std.fmt.parseInt(i64, text[prefix.len..], 10) catch error.UnexpectedResult;
}

/// 删除会话对应的崩溃标记文件，让夹具进程重新崩溃一次。
fn clearMarker(name: []const u8) !void {
    var buffer: [256]u8 = undefined;
    const marker = try fixture_marker.path(&buffer, name);
    buffer[marker.len] = 0;
    _ = linux.unlink(@ptrCast(&buffer));
}
