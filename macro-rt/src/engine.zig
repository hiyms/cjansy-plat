// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! worker 池与展开调度。
//!
//! 会话是调度的最小单位：一个会话从开始到结束占用同一个 worker，嵌套调用在 worker 内按
//! post-order 顺序完成。每个 worker 由一个驱动线程持有，驱动线程从空闲会话队列取会话、
//! 写请求、读响应、完成票据。worker 进程常驻，宏包句柄按 `(worker, 宏包)` 缓存；连续空闲
//! 超过 `idle_timeout_ms` 的 worker 退出，池保留一个进程作为下限。
//!
//! 崩溃恢复以会话为粒度：读写出错、帧非法与超时都重建 worker 并整体重跑一次；钩子表版本
//! 不匹配属于装配错误，不重试。会话失败以 `SessionResult` 回报：根调用标记为 `.failed`，
//! 失败原因与 worker stderr 尾部放在诊断里，交给 `analysis` 呈现。

const std = @import("std");
const common = @import("common");
const types = @import("types.zig");
const wire = @import("wire.zig");
const process = @import("process.zig");
const sync = @import("sync.zig");

pub const Config = types.Config;
pub const Error = types.Error;
pub const ExpandMode = types.ExpandMode;
pub const Ticket = types.Ticket;
pub const Stats = types.Stats;
pub const SessionRequest = types.SessionRequest;
pub const SessionResult = types.SessionResult;
pub const MacroBinding = types.MacroBinding;
pub const MacroDiagnostic = types.MacroDiagnostic;
pub const CallOutcome = types.CallOutcome;

/// worker 与主进程共享的 `macro-shim` 钩子表版本。
pub const shim_abi_version: u32 = 1;

/// 会话在池内的状态。
const State = enum(u8) {
    /// 已入队，等待派发。
    queued,
    /// 已派发给某个驱动线程。
    running,
    /// 已产出结果。
    done,
    /// 调用方已取消。
    cancelled,
};

/// 一个展开会话。
const Session = struct {
    /// 票据标识。
    id: u64,
    /// 会话内存的分配器：请求副本、解码临时区与结果都用它，由调用方在取走结果后释放。
    alloc: std.mem.Allocator,
    /// 请求副本与解码临时区，票据被取走或取消时释放。
    arena: std.heap.ArenaAllocator,
    /// 请求副本。
    request: SessionRequest = undefined,
    /// 调度状态。
    state: std.atomic.Value(State) = .init(.queued),
    /// 是否已被驱动线程从队列取走（受引擎互斥量保护）。取消时据此划分销毁责任：
    /// `false` 时驱动线程从未持有该会话，由 `wait` 销毁；`true` 时由驱动线程在 `perform`
    /// 返回前销毁。
    dispatched: bool = false,
    /// 当前派发的驱动序号，用于取消时定位进程。
    worker_index: ?usize = null,
    /// 已尝试次数，最多两次（一次重试）。
    attempts: u8 = 0,
    /// 结果；`fatal` 为 `null` 时有效。
    result: ?SessionResult = null,
    /// 会话级错误：内存耗尽。
    fatal: ?Error = null,
};

/// 驱动线程独占的 worker 槽位。
const Driver = struct {
    thread: std.Thread = undefined,
    /// 该槽位当前运行的 worker 进程号。受引擎互斥量保护，取消时据此终止进程。
    pid: ?std.posix.pid_t = null,
};

/// 线程入口参数。
const DriverArgs = struct {
    engine: *Engine,
    index: usize,
};

/// 驱动线程取会话的结果。
const Work = union(enum) {
    session: *Session,
    /// 空闲超时且池中还有别的 worker，回收本槽位的进程。
    retire,
    /// 引擎关闭。
    stop,
};

/// 宏展开引擎：worker 池、票据表与调度状态。
pub const Engine = struct {
    gpa: std.mem.Allocator,
    config: Config,
    /// 子进程继承的环境变量。
    env: process.Environment,
    /// worker 命令行参数，`init` 时构造一次。
    worker_args: std.ArrayListUnmanaged([]const u8) = .empty,

    mutex: sync.Mutex = .init,
    cond: sync.Condition = .init,

    /// 空闲会话队列，存票据 id；`queue_head` 之前的项已经派发或取消。
    ///
    /// 队列不存会话指针：会话一旦被 `wait` 或驱动线程销毁，队列里就不会再留下可解引用的
    /// 地址；`nextWork` 一律按 id 查 `tickets`，查不到即跳过已释放的会话。
    queue: std.ArrayListUnmanaged(u64) = .empty,
    queue_head: usize = 0,
    /// 尚未取走的票据。
    tickets: std.AutoHashMapUnmanaged(u64, *Session) = .empty,
    /// 固定数量的驱动线程。
    drivers: []Driver = &.{},
    /// 存活 worker 进程数。
    live_workers: u32 = 0,
    /// 关闭标记。
    closing: bool = false,
    /// 正在执行中的对外调用数（`submit`/`wait`/`tryTake`/`cancel`/`stats`）。
    /// `deinit` 等它归零后才释放引擎内存。
    active_callers: usize = 0,
    next_id: u64 = 1,

    workers_spawned: u64 = 0,
    sessions_done: u64 = 0,
    sessions_failed: u64 = 0,
    sessions_retried: u64 = 0,

    /// 创建引擎并启动驱动线程。`config` 内的切片必须在引擎存活期间有效。
    pub fn init(gpa: std.mem.Allocator, config: Config) Error!*Engine {
        const engine = gpa.create(Engine) catch return error.OutOfMemory;
        errdefer gpa.destroy(engine);
        engine.* = .{
            .gpa = gpa,
            .config = config,
            .env = .{ .gpa = gpa },
        };

        engine.env = process.Environment.init(gpa) catch |err| return mapProcessError(err);
        errdefer engine.env.deinit();

        try engine.buildWorkerArgs();
        errdefer freeWorkerArgs(engine);

        const count = workerCount(config);
        engine.drivers = gpa.alloc(Driver, count) catch return error.OutOfMemory;
        errdefer gpa.free(engine.drivers);
        for (engine.drivers) |*driver| driver.* = .{};

        var started: usize = 0;
        while (started < count) : (started += 1) {
            engine.drivers[started].thread = std.Thread.spawn(
                .{},
                driveEntry,
                .{DriverArgs{ .engine = engine, .index = started }},
            ) catch {
                engine.stopStarted(started);
                return error.SpawnFailed;
            };
        }
        return engine;
    }

    /// 关闭引擎：取消未完成会话、终止 worker、等待对外调用退出，最后回收线程与内存。
    ///
    /// 调用约定：`deinit` 返回后 `self` 已被释放，任何后续调用都是使用错误。与 `deinit` 并发
    /// 进行中的 `submit`/`wait`/`tryTake`/`cancel`/`stats` 会被计数，`deinit` 等它们全部退出
    /// 之后才释放引擎内存；在 `deinit` 开始之后才进入的调用直接断言失败（见 `enter`）。
    pub fn deinit(self: *Engine) void {
        const io_instance = sync.io();
        self.mutex.lockUncancelable(io_instance);
        self.closing = true;
        var ticket_iterator = self.tickets.valueIterator();
        while (ticket_iterator.next()) |session_ptr| {
            const session = session_ptr.*;
            switch (session.state.load(.acquire)) {
                .queued => session.state.store(.cancelled, .release),
                .running => {
                    session.state.store(.cancelled, .release);
                    if (session.worker_index) |index| {
                        if (self.drivers[index].pid) |pid| process.kill(pid);
                    }
                },
                // 已完成的会话保持 `.done`：仍阻塞在 `wait`/`tryTake` 的线程可以取走结果并
                // 自行销毁会话，收尾阶段只销毁无人取走的票据。
                .done, .cancelled => {},
            }
        }
        self.cond.broadcast(io_instance);
        self.mutex.unlock(io_instance);

        for (self.drivers) |driver| driver.thread.join();

        self.mutex.lockUncancelable(io_instance);
        while (self.active_callers != 0) self.cond.waitUncancelable(io_instance, &self.mutex);
        var remaining = self.tickets.valueIterator();
        while (remaining.next()) |session_ptr| {
            self.destroySession(session_ptr.*, true);
        }
        self.mutex.unlock(io_instance);

        self.freeState();
    }

    /// 阻塞展开：等价于 `submit` 加 `wait`。结果内存用 `alloc` 分配，
    /// 调用方用 `freeResult(alloc, result)` 释放。
    ///
    /// 只登记一次活跃调用：两个步骤之间若被 `deinit` 切开，后一半会落在关闭之后。
    pub fn expandBlocking(self: *Engine, alloc: std.mem.Allocator, request: SessionRequest) Error!SessionResult {
        self.enter();
        defer self.exit();
        return self.waitSession(try self.submitWith(alloc, request));
    }

    /// 提交会话，立即返回票据。结果内存用引擎的分配器分配。
    pub fn submit(self: *Engine, request: SessionRequest) Error!Ticket {
        self.enter();
        defer self.exit();
        return self.submitWith(self.gpa, request);
    }

    /// 取走已完成的会话结果；未完成、已取消或会话级出错时返回 `null`。
    ///
    /// `null` 不代表会话失败，失败原因在 `wait` 返回值或结果诊断里。轮询调用方在拿到
    /// `null` 后应继续等待，避免遗漏已取消的票据。
    pub fn tryTake(self: *Engine, ticket: Ticket) ?SessionResult {
        self.enter();
        defer self.exit();
        const io_instance = sync.io();
        self.mutex.lockUncancelable(io_instance);
        defer self.mutex.unlock(io_instance);
        const session = self.tickets.get(ticket.id) orelse return null;
        if (session.state.load(.acquire) != .done) return null;
        if (session.fatal != null) return null;
        const result = session.result orelse return null;
        _ = self.tickets.remove(ticket.id);
        self.destroySession(session, false);
        return result;
    }

    /// 等待会话完成。返回结果的会话包括成功与宏体报告失败两种。
    ///
    /// 已取消的会话分两种：尚未被驱动线程取走时由本函数移除票据并销毁会话；已派发时销毁
    /// 交给驱动线程，本函数等驱动线程释放票据之后返回 `error.Cancelled`，因此调用方拿不到
    /// 指向仍在使用的会话的结论。
    pub fn wait(self: *Engine, ticket: Ticket) Error!SessionResult {
        self.enter();
        defer self.exit();
        return self.waitSession(ticket);
    }

    /// `wait` 的实现：不登记活跃调用，由已登记的调用方（`wait`/`expandBlocking`）调用。
    fn waitSession(self: *Engine, ticket: Ticket) Error!SessionResult {
        const io_instance = sync.io();
        self.mutex.lockUncancelable(io_instance);
        defer self.mutex.unlock(io_instance);
        while (true) {
            const session = self.tickets.get(ticket.id) orelse return error.UnknownTicket;
            switch (session.state.load(.acquire)) {
                .done => {
                    if (session.fatal) |err| {
                        _ = self.tickets.remove(ticket.id);
                        self.destroySession(session, true);
                        return err;
                    }
                    const result = session.result orelse return error.OutOfMemory;
                    _ = self.tickets.remove(ticket.id);
                    self.destroySession(session, false);
                    return result;
                },
                .cancelled => {
                    if (!session.dispatched) {
                        _ = self.tickets.remove(ticket.id);
                        self.destroySession(session, true);
                        return error.Cancelled;
                    }
                    // 已派发：会话仍被驱动线程引用，销毁由它在 `perform` 返回前完成。
                    while (self.tickets.contains(ticket.id)) {
                        self.cond.waitUncancelable(io_instance, &self.mutex);
                    }
                    return error.Cancelled;
                },
                else => self.cond.waitUncancelable(io_instance, &self.mutex),
            }
        }
    }

    /// 取消会话。入队未派发的会话直接标记完成；已派发的会话终止对应 worker，由驱动线程在
    /// `perform` 返回前移除票据并销毁会话。本函数不释放任何会话。
    pub fn cancel(self: *Engine, ticket: Ticket) void {
        self.enter();
        defer self.exit();
        const io_instance = sync.io();
        self.mutex.lockUncancelable(io_instance);
        defer self.mutex.unlock(io_instance);
        const session = self.tickets.get(ticket.id) orelse return;
        switch (session.state.load(.acquire)) {
            .queued => session.state.store(.cancelled, .release),
            .running => {
                session.state.store(.cancelled, .release);
                if (session.worker_index) |index| {
                    if (self.drivers[index].pid) |pid| process.kill(pid);
                }
            },
            .done, .cancelled => {},
        }
        self.cond.broadcast(io_instance);
    }

    /// 当前统计快照。
    pub fn stats(self: *Engine) Stats {
        self.enter();
        defer self.exit();
        const io_instance = sync.io();
        self.mutex.lockUncancelable(io_instance);
        defer self.mutex.unlock(io_instance);
        return .{
            .workers_live = self.live_workers,
            .workers_spawned = self.workers_spawned,
            .sessions_done = self.sessions_done,
            .sessions_failed = self.sessions_failed,
            .sessions_retried = self.sessions_retried,
        };
    }

    /// 登记一次对外调用，`deinit` 据此等待调用线程退出。
    ///
    /// `deinit` 开始之后仍在调用属于使用错误：引擎内存即将被释放，继续执行只会访问已释放的
    /// 票据表，因此在计数入口直接断言。
    fn enter(self: *Engine) void {
        const io_instance = sync.io();
        self.mutex.lockUncancelable(io_instance);
        std.debug.assert(!self.closing);
        self.active_callers += 1;
        self.mutex.unlock(io_instance);
    }

    /// 注销一次对外调用；关闭过程中唤醒等待计数归零的 `deinit`。
    fn exit(self: *Engine) void {
        const io_instance = sync.io();
        self.mutex.lockUncancelable(io_instance);
        self.active_callers -= 1;
        if (self.closing) self.cond.broadcast(io_instance);
        self.mutex.unlock(io_instance);
    }

    /// 提交会话并登记票据。
    ///
    /// 不登记活跃调用：由已登记的调用方（`submit`/`expandBlocking`）调用。
    /// 提交会话并登记票据，结果内存用调用方给出的 `alloc` 分配。
    ///
    /// 与 `submit` 的唯一区别是分配器：`submit` 用引擎分配器，本入口把会话与它的全部结果内存
    /// 都交给 `alloc`（典型用法是调用方自己的 arena，产物随一次重置一起归还）。
    ///
    /// 先连续提交同一顶层项的多个根、再逐个 `wait`（或 `tryTake`），即可让这些会话在各自
    /// worker 上并发执行（`DESIGN.md` §9）：每提交一个会话就唤醒一个空闲驱动线程，`wait` 只
    /// 阻塞在已提交的那一个票据上。
    ///
    /// 分配器约束：`alloc` 必须能承载来自多个线程的分配。会话被派发之后，驱动线程仍会用它
    /// 分配解码临时区与结果（`session.arena` 也以它为父分配器）；`std.heap.ArenaAllocator`
    /// 的分配接口本身线程安全，`reset`/`deinit` 不是——调用方只能在全部会话取完结果之后重置。
    pub fn submitWith(self: *Engine, alloc: std.mem.Allocator, request: SessionRequest) Error!Ticket {
        const session = alloc.create(Session) catch return error.OutOfMemory;
        session.* = .{
            .id = 0,
            .alloc = alloc,
            .arena = std.heap.ArenaAllocator.init(alloc),
        };
        errdefer {
            session.arena.deinit();
            alloc.destroy(session);
        }
        session.request = try copyRequest(session.arena.allocator(), request);

        const io_instance = sync.io();
        self.mutex.lockUncancelable(io_instance);
        defer self.mutex.unlock(io_instance);
        if (self.closing) return error.Cancelled;
        session.id = self.next_id;
        self.next_id += 1;
        self.tickets.put(self.gpa, session.id, session) catch return error.OutOfMemory;
        errdefer _ = self.tickets.remove(session.id);
        self.queue.append(self.gpa, session.id) catch return error.OutOfMemory;
        self.cond.signal(io_instance);
        return .{ .id = session.id };
    }

    /// 构造 worker 命令行参数。
    fn buildWorkerArgs(self: *Engine) Error!void {
        var list: std.ArrayListUnmanaged([]const u8) = .empty;
        errdefer {
            for (list.items) |arg| self.gpa.free(arg);
            list.deinit(self.gpa);
        }
        try appendArg(&list, self.gpa, "--channel-fd");
        try appendNumber(&list, self.gpa, process.channel_fd);
        try appendArg(&list, self.gpa, "--runtime-lib");
        try appendArg(&list, self.gpa, self.config.runtime_lib);
        for (self.config.macro_libs) |entry| {
            try appendArg(&list, self.gpa, "--macro-lib");
            try appendJoined(&list, self.gpa, entry.package, "=", entry.path);
        }
        try appendArg(&list, self.gpa, "--call-timeout-ms");
        try appendNumber(&list, self.gpa, self.config.call_timeout_ms);
        try appendArg(&list, self.gpa, "--toolchain-version");
        try appendArg(&list, self.gpa, self.config.toolchain_version);
        try appendArg(&list, self.gpa, "--max-message-bytes");
        try appendNumber(&list, self.gpa, self.config.max_message_bytes);
        if (self.config.features) |set| {
            try appendArg(&list, self.gpa, "--features");
            const text = try writeFeatureList(self.gpa, set);
            list.append(self.gpa, text) catch {
                self.gpa.free(text);
                return error.OutOfMemory;
            };
        }
        self.worker_args = list;
    }

    /// 释放线程、队列、票据表与参数表。
    fn freeState(self: *Engine) void {
        freeWorkerArgs(self);
        self.queue.deinit(self.gpa);
        self.tickets.deinit(self.gpa);
        if (self.drivers.len != 0) self.gpa.free(self.drivers);
        self.env.deinit();
        const gpa = self.gpa;
        gpa.destroy(self);
    }

    /// 线程创建失败时关闭已经启动的驱动线程。
    fn stopStarted(self: *Engine, started: usize) void {
        const io_instance = sync.io();
        self.mutex.lockUncancelable(io_instance);
        self.closing = true;
        self.cond.broadcast(io_instance);
        self.mutex.unlock(io_instance);
        for (self.drivers[0..started]) |driver| driver.thread.join();
    }

    /// 释放会话：可选释放结果内存。
    fn destroySession(self: *Engine, session: *Session, free_result: bool) void {
        _ = self;
        if (free_result) {
            if (session.result) |result| freeResult(session.alloc, result);
        }
        session.arena.deinit();
        session.alloc.destroy(session);
    }

    /// 驱动线程主体。
    fn drive(self: *Engine, index: usize) void {
        var encoder = wire.FrameEncoder.init(self.gpa);
        defer encoder.deinit();
        var child: ?process.Child = null;
        defer self.dropWorker(index, &child);

        while (true) {
            switch (self.nextWork(index, child != null)) {
                .stop => return,
                .retire => self.dropWorker(index, &child),
                .session => |session| self.perform(index, session, &child, &encoder),
            }
        }
    }

    /// 等待并取一个可派发的会话。
    ///
    /// 队列里只存票据 id：已被 `wait` 或驱动线程销毁的会话在 `tickets` 里查不到，直接跳过，
    /// 不会像保存裸指针时那样被派发到已释放的内存。
    fn nextWork(self: *Engine, index: usize, has_child: bool) Work {
        const io_instance = sync.io();
        self.mutex.lockUncancelable(io_instance);
        defer self.mutex.unlock(io_instance);
        while (true) {
            if (self.closing) return .stop;
            while (self.queue_head < self.queue.items.len) {
                const id = self.queue.items[self.queue_head];
                self.queue_head += 1;
                const session = self.tickets.get(id) orelse continue;
                if (session.state.load(.acquire) != .queued) continue;
                session.state.store(.running, .release);
                session.dispatched = true;
                session.worker_index = index;
                return .{ .session = session };
            }
            if (self.queue_head != 0) {
                self.queue.clearRetainingCapacity();
                self.queue_head = 0;
            }
            const can_retire = has_child and
                self.config.idle_timeout_ms != 0 and
                self.live_workers > 1;
            if (!can_retire) {
                self.cond.waitUncancelable(io_instance, &self.mutex);
                continue;
            }
            self.cond.waitTimeout(io_instance, &self.mutex, .{
                .duration = sync.duration(self.config.idle_timeout_ms),
            }) catch |err| switch (err) {
                error.Timeout => {
                    if (self.closing) return .stop;
                    if (self.live_workers > 1) return .retire;
                },
                error.Canceled => {},
            };
        }
    }

    /// 执行一个会话：必要时拉起 worker、握手、收发帧，失败时重建并重试一次。
    ///
    /// 返回前调用 `releaseDispatched` 归还会话：被取消的会话在这里移除票据并销毁，其余会话
    /// 已处于 `.done`，留给 `wait`/`tryTake` 取走。
    fn perform(
        self: *Engine,
        index: usize,
        session: *Session,
        child: *?process.Child,
        encoder: *wire.FrameEncoder,
    ) void {
        var attempt: u8 = 0;
        while (true) {
            attempt += 1;
            session.attempts = attempt;
            // 派发之后、拉起 worker 之前就被取消：不再为它启动进程。
            if (session.state.load(.acquire) == .cancelled) {
                _ = self.completeDispatched(session, null, null, false);
                return;
            }

            if (child.* == null) {
                const spawned = process.spawn(self.gpa, .{
                    .exe = self.config.worker_exe,
                    .args = self.worker_args.items,
                    .env = &self.env,
                }) catch |err| {
                    self.finishFailure(session, @errorName(mapProcessError(err)), "");
                    return;
                };
                child.* = spawned;
                self.noteSpawned(index, spawned.pid);
                switch (self.handshake(&child.*.?)) {
                    .ok => {},
                    .retry => |reason| {
                        if (self.retryOrFail(index, session, child, attempt, reason)) continue;
                        return;
                    },
                    .fail => |failure| {
                        self.finishFailure(session, failure.reason, failure.detail);
                        self.dropWorker(index, child);
                        return;
                    },
                }
            }

            encoder.reset();
            wire.encodeSession(encoder, session.id, session.request) catch |err| {
                self.finishFailure(session, @errorName(err), "");
                return;
            };
            const request_frame = encoder.end() catch |err| {
                self.finishFailure(session, @errorName(err), "");
                return;
            };
            child.*.?.writeAll(request_frame, self.config.session_timeout_ms) catch |err| {
                if (err == error.ChannelClosed and self.completeCleanExit(index, session, child)) return;
                if (self.retryOrFail(index, session, child, attempt, @errorName(err))) continue;
                return;
            };
            const response = child.*.?.readFrame(
                self.config.max_message_bytes,
                self.config.session_timeout_ms,
            ) catch |err| {
                if (err == error.ChannelClosed and self.completeCleanExit(index, session, child)) return;
                if (self.retryOrFail(index, session, child, attempt, @errorName(err))) continue;
                return;
            };
            if (response.kind != .session_done) {
                if (self.retryOrFail(index, session, child, attempt, "ProtocolError")) continue;
                return;
            }
            const arena = session.arena.allocator();
            const decoded = wire.decodeSessionDone(arena, response.body) catch |err| {
                if (self.retryOrFail(index, session, child, attempt, @errorName(err))) continue;
                return;
            };
            if (decoded.session_id != session.id) {
                if (self.retryOrFail(index, session, child, attempt, "ProtocolError")) continue;
                return;
            }
            if (decoded.status == .failed) {
                self.finishFailure(session, "SessionFailed", decoded.failure_reason);
                return;
            }
            const result = copyResult(session.alloc, decoded.result) catch {
                self.finishError(session, error.OutOfMemory);
                return;
            };
            self.finishResult(session, result, false);
            return;
        }
    }

    /// 通道关闭后检查 worker 是否以退出码 0 主动结束。宏体执行 `Process.current.exit(0)`
    /// （例如 `Assert.pass()`）会直接结束 worker 进程；按编译器进程内执行语义，整次编译随之
    /// 成功结束，不再重试也不生成失败诊断。返回 `true` 时会话已完成为 clean-exit 错误。
    fn completeCleanExit(
        self: *Engine,
        index: usize,
        session: *Session,
        child: *?process.Child,
    ) bool {
        const worker = if (child.*) |*w| w else return false;
        worker.reap(200);
        if (!worker.exited_cleanly) return false;
        self.finishError(session, error.WorkerExitedCleanly);
        self.dropWorker(index, child);
        return true;
    }

    /// 握手结果。
    const HandshakeOutcome = union(enum) {
        /// 握手完成。
        ok,
        /// 读失败、帧非法或首帧种类不对：与请求帧读写失败同一条处置路径，重建 worker 重跑。
        retry: []const u8,
        /// 装配错误：重跑一个同样的 worker 也不会变好，直接完成会话。
        fail: struct {
            /// 失败原因，写进 `CallOutcome.reason`。
            reason: []const u8,
            /// 附加信息，写进诊断的 `hint`。
            detail: []const u8,
        },
    };

    /// 读取并校验握手帧。
    ///
    /// 读失败、无法解码与首帧种类不符都是 worker 没有按协议活着，交给 `retryOrFail` 重跑一次；
    /// 钩子表版本与 `TokenTag` 数量不一致属于装配错误，不重试。
    fn handshake(self: *Engine, child: *process.Child) HandshakeOutcome {
        var arena_state = std.heap.ArenaAllocator.init(self.gpa);
        defer arena_state.deinit();
        const frame = child.readFrame(self.config.max_message_bytes, self.config.call_timeout_ms) catch |err| {
            return .{ .retry = @errorName(err) };
        };
        if (frame.kind != .hello) return .{ .retry = "HandshakeFailed" };
        const hello = wire.decodeHello(arena_state.allocator(), frame.body) catch |err| {
            return .{ .retry = @errorName(err) };
        };
        if (hello.shim_abi_version != shim_abi_version) {
            return .{ .fail = .{ .reason = "ShimAbiMismatch", .detail = "macro-shim 钩子表版本不一致" } };
        }
        if (hello.token_tag_count != tagCount()) {
            return .{ .fail = .{ .reason = "HandshakeFailed", .detail = "TokenTag 数量不一致" } };
        }
        return .ok;
    }

    /// worker 失败后的处置：重建进程并重试一次；第二次失败则完成会话并附带 stderr 尾部。
    ///
    /// 返回 `true` 表示可以重试当前会话。stderr 尾部在 worker 退出之后读取：崩溃文本是
    /// worker 退出前写入内存文件的，`shutdown` 之前的 `stderrTail` 往往读到空内容。
    /// 失败计数不在这里累加：`finishFailure` 产出的失败结果由 `finishResult` 统一计一次。
    fn retryOrFail(
        self: *Engine,
        index: usize,
        session: *Session,
        child: *?process.Child,
        attempt: u8,
        reason: []const u8,
    ) bool {
        var tail_buffer: [process.stderr_tail_capacity]u8 = undefined;
        const cancelled = session.state.load(.acquire) == .cancelled;
        const tail = self.closeWorker(index, child, &tail_buffer);
        if (cancelled) {
            _ = self.completeDispatched(session, null, null, false);
            return false;
        }
        if (attempt == 1) {
            self.noteSessionRetried();
            return true;
        }
        self.finishFailure(session, reason, tail);
        return false;
    }

    /// 记录 worker 已启动。
    fn noteSpawned(self: *Engine, index: usize, pid: std.posix.pid_t) void {
        const io_instance = sync.io();
        self.mutex.lockUncancelable(io_instance);
        defer self.mutex.unlock(io_instance);
        self.drivers[index].pid = pid;
        self.live_workers += 1;
        self.workers_spawned += 1;
    }

    /// 关闭并回收当前槽位的 worker 进程。
    fn dropWorker(self: *Engine, index: usize, child: *?process.Child) void {
        var empty: [0]u8 = undefined;
        _ = self.closeWorker(index, child, &empty);
    }

    /// 关闭并回收当前槽位的 worker 进程，返回它退出后 stderr 内存文件的尾部。
    ///
    /// 顺序是「先退出、再读」：`shutdown` 发送退出帧、关闭通道并 `reap`，子进程此前写入
    /// 内存文件的文本才是完整的；`deinit` 放到读取之后。没有 worker 时返回空切片。
    ///
    /// 指针内存约定：返回值借用 `tail_buffer`，在下一次写入前有效。
    fn closeWorker(
        self: *Engine,
        index: usize,
        child: *?process.Child,
        tail_buffer: []u8,
    ) []const u8 {
        const io_instance = sync.io();
        self.mutex.lockUncancelable(io_instance);
        if (self.drivers[index].pid != null) {
            self.drivers[index].pid = null;
            if (self.live_workers > 0) self.live_workers -= 1;
        }
        self.mutex.unlock(io_instance);

        if (child.*) |*worker| {
            worker.shutdown(self.config.shutdown_timeout_ms);
            const tail = worker.stderrTail(tail_buffer);
            worker.deinit();
            child.* = null;
            return tail;
        }
        return tail_buffer[0..0];
    }

    /// 驱动线程完成一次已派发会话的唯一出口。
    ///
    /// 取消分支在锁内摘除票据并广播，解锁后释放传入结果并销毁会话；返回后调用方不得再触碰
    /// `session`。完成分支置 `.done` 并广播，此后 `wait`/`tryTake` 独占会话，驱动线程同样
    /// 不再触碰它。
    const Completion = enum { published, cancelled_destroyed };

    fn completeDispatched(
        self: *Engine,
        session: *Session,
        result: ?SessionResult,
        fatal: ?Error,
        failed: bool,
    ) Completion {
        const io_instance = sync.io();
        self.mutex.lockUncancelable(io_instance);
        if (session.state.load(.acquire) == .cancelled) {
            if (self.tickets.get(session.id)) |mapped| {
                if (mapped == session) _ = self.tickets.remove(session.id);
            }
            self.cond.broadcast(io_instance);
            self.mutex.unlock(io_instance);
            if (result) |res| freeResult(session.alloc, res);
            self.destroySession(session, false);
            return .cancelled_destroyed;
        }
        session.state.store(.done, .release);
        session.result = result;
        session.fatal = fatal;
        session.worker_index = null;
        if (fatal != null) {
            // 会话级错误不计入完成/失败统计，与旧 finishError 一致。
        } else if (failed) {
            self.sessions_failed += 1;
        } else {
            self.sessions_done += 1;
        }
        self.cond.broadcast(io_instance);
        self.mutex.unlock(io_instance);
        return .published;
    }

    /// 保存会话结果，并按 `failed` 计入完成或失败统计（两者不重复计数）。
    fn finishResult(self: *Engine, session: *Session, result: SessionResult, failed: bool) void {
        _ = self.completeDispatched(session, result, null, failed);
    }

    /// 保存会话级错误。
    fn finishError(self: *Engine, session: *Session, err: Error) void {
        _ = self.completeDispatched(session, null, err, false);
    }

    /// 构造会话失败结果：根调用标记为失败，原因与附加信息放进诊断，并计入失败统计。
    fn finishFailure(self: *Engine, session: *Session, reason: []const u8, detail: []const u8) void {
        const result = buildFailureResult(session.alloc, session.request, reason, detail) catch {
            self.finishError(session, error.OutOfMemory);
            return;
        };
        self.finishResult(session, result, true);
    }

    /// 记录一次会话重试。
    fn noteSessionRetried(self: *Engine) void {
        const io_instance = sync.io();
        self.mutex.lockUncancelable(io_instance);
        defer self.mutex.unlock(io_instance);
        self.sessions_retried += 1;
    }
};

/// 释放 `SessionResult` 及其全部切片。`alloc` 必须是分配结果时使用的分配器。
pub fn freeResult(alloc: std.mem.Allocator, result: SessionResult) void {
    for (result.root_tokens) |token| alloc.free(token.value);
    alloc.free(result.root_tokens);
    alloc.free(result.product_text);
    alloc.free(result.product_events);
    for (result.calls) |call| {
        alloc.free(call.name);
        if (call.reason) |reason| alloc.free(reason);
    }
    alloc.free(result.calls);
    for (result.diagnostics) |diagnostic| {
        alloc.free(diagnostic.message);
        alloc.free(diagnostic.hint);
    }
    alloc.free(result.diagnostics);
}

/// 计算 worker 数：串行模式固定一个；否则用 `max_workers`，为 0 时按 `cpu_count / 2`。
fn workerCount(config: Config) usize {
    if (config.expand_mode == .serial) return 1;
    if (config.max_workers != 0) return @intCast(config.max_workers);
    const cpus = std.Thread.getCpuCount() catch 2;
    return @max(1, cpus / 2);
}

/// worker 握手上报的 `common.TokenTag` 数量。
fn tagCount() u16 {
    return @intCast(std.enums.values(common.TokenTag).len);
}

/// 把进程层错误映射到对外错误集合。
fn mapProcessError(err: process.Error) Error {
    return switch (err) {
        error.SpawnFailed => error.SpawnFailed,
        error.ChannelClosed => error.WorkerCrashed,
        error.Timeout => error.Timeout,
        error.ProtocolError => error.ProtocolError,
        error.OutOfMemory => error.OutOfMemory,
    };
}

/// 把会话请求复制到会话内存。
fn copyRequest(alloc: std.mem.Allocator, request: SessionRequest) Error!SessionRequest {
    return .{
        .file_id = request.file_id,
        .source_package = try alloc.dupe(u8, request.source_package),
        .source_file = try alloc.dupe(u8, request.source_file),
        .root = try copyCallSite(alloc, request.root),
        .bindings = try copyBindings(alloc, request.bindings),
    };
}

/// 深拷贝宏名绑定表。
fn copyBindings(alloc: std.mem.Allocator, bindings: []const MacroBinding) Error![]MacroBinding {
    const out = try alloc.alloc(MacroBinding, bindings.len);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |binding| {
            alloc.free(binding.name);
            alloc.free(binding.package);
            alloc.free(binding.lib_path);
            alloc.free(binding.symbol_name);
        }
        alloc.free(out);
    }
    for (bindings, 0..) |binding, index| {
        out[index] = .{
            .name = try alloc.dupe(u8, binding.name),
            .package = try alloc.dupe(u8, binding.package),
            .lib_path = try alloc.dupe(u8, binding.lib_path),
            .symbol_name = try alloc.dupe(u8, binding.symbol_name),
            .parameter_count = binding.parameter_count,
        };
        filled = index + 1;
    }
    return out;
}

/// 深拷贝调用点。
fn copyCallSite(alloc: std.mem.Allocator, site: types.CallSite) Error!types.CallSite {
    var out: types.CallSite = .{
        .name = try alloc.dupe(u8, site.name),
        .package = try alloc.dupe(u8, site.package),
        .range = site.range,
        .ident_range = site.ident_range,
        .has_bang = site.has_bang,
        .has_paren_input = site.has_paren_input,
        .has_attr = site.has_attr,
        .attr_tokens = &.{},
        .input_tokens = &.{},
        .parents = &.{},
        .position = site.position,
        .scope = site.scope,
        .begin = site.begin,
        .end = site.end,
        .lib_path = try alloc.dupe(u8, site.lib_path),
        .symbol_name = try alloc.dupe(u8, site.symbol_name),
        .adaptive_product = site.adaptive_product,
    };
    out.attr_tokens = try copyTokens(alloc, site.attr_tokens);
    out.input_tokens = try copyTokens(alloc, site.input_tokens);
    const parents = try alloc.alloc([]const u8, site.parents.len);
    out.parents = parents;
    for (site.parents, 0..) |parent, index| {
        parents[index] = try alloc.dupe(u8, parent);
    }
    return out;
}

/// 深拷贝词法单元列表。
fn copyTokens(alloc: std.mem.Allocator, tokens: []const types.WireToken) Error![]types.WireToken {
    const out = try alloc.alloc(types.WireToken, tokens.len);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |token| alloc.free(token.value);
        alloc.free(out);
    }
    for (tokens, 0..) |token, index| {
        out[index] = .{
            .tag = token.tag,
            .value = try alloc.dupe(u8, token.value),
            .file_id = token.file_id,
            .line = token.line,
            .column = token.column,
            .is_single_quote = token.is_single_quote,
            .delimiter_num = token.delimiter_num,
        };
        filled = index + 1;
    }
    return out;
}

/// 深拷贝会话结果。
///
/// 逐项拷贝：任一项失败时 `errdefer` 只释放已完成的项，不会释放未初始化的数组元素。
fn copyResult(alloc: std.mem.Allocator, source: SessionResult) Error!SessionResult {
    var out: SessionResult = .{
        .root_tokens = &.{},
        .product_text = "",
        .product_events = &.{},
        .calls = &.{},
        .diagnostics = &.{},
    };
    errdefer freeResult(alloc, out);

    out.root_tokens = try copyTokens(alloc, source.root_tokens);
    out.product_text = try alloc.dupe(u8, source.product_text);
    out.product_events = try alloc.dupe(common.Event, source.product_events);
    out.calls = try copyCalls(alloc, source.calls);
    out.diagnostics = try copyDiagnostics(alloc, source.diagnostics);
    return out;
}

/// 深拷贝调用结果列表。
///
/// `filled` 记录已完整写入的项数，错误路径只释放这一段：先把整段未初始化数组挂到
/// 返回值上再逐项填写的写法，会在某一项失败时释放到未初始化的指针。
fn copyCalls(alloc: std.mem.Allocator, calls: []const CallOutcome) Error![]CallOutcome {
    const out = try alloc.alloc(CallOutcome, calls.len);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |call| {
            alloc.free(call.name);
            if (call.reason) |reason| alloc.free(reason);
        }
        alloc.free(out);
    }
    for (calls, 0..) |call, index| {
        const name = try alloc.dupe(u8, call.name);
        errdefer alloc.free(name);
        const reason: ?[]const u8 = if (call.reason) |text| try alloc.dupe(u8, text) else null;
        out[index] = .{
            .name = name,
            .range = call.range,
            .status = call.status,
            .reason = reason,
        };
        filled = index + 1;
    }
    return out;
}

/// 深拷贝诊断列表；与 `copyCalls` 一样按 `filled` 限制错误路径的释放范围。
fn copyDiagnostics(alloc: std.mem.Allocator, diagnostics: []const MacroDiagnostic) Error![]MacroDiagnostic {
    const out = try alloc.alloc(MacroDiagnostic, diagnostics.len);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |diagnostic| {
            alloc.free(diagnostic.message);
            alloc.free(diagnostic.hint);
        }
        alloc.free(out);
    }
    for (diagnostics, 0..) |diagnostic, index| {
        const message = try alloc.dupe(u8, diagnostic.message);
        errdefer alloc.free(message);
        const hint = try alloc.dupe(u8, diagnostic.hint);
        out[index] = .{
            .severity = diagnostic.severity,
            .file_id = diagnostic.file_id,
            .begin = diagnostic.begin,
            .end = diagnostic.end,
            .message = message,
            .hint = hint,
        };
        filled = index + 1;
    }
    return out;
}

/// 构造失败结果：根调用状态为 `.failed`，原因写入 `CallOutcome.reason` 与诊断。
fn buildFailureResult(
    alloc: std.mem.Allocator,
    request: SessionRequest,
    reason: []const u8,
    detail: []const u8,
) Error!SessionResult {
    const calls = try alloc.alloc(CallOutcome, 1);
    calls[0] = .{
        .name = try alloc.dupe(u8, request.root.name),
        .range = request.root.range,
        .status = .failed,
        .reason = try alloc.dupe(u8, reason),
    };
    const diagnostics = try alloc.alloc(MacroDiagnostic, 1);
    diagnostics[0] = .{
        .severity = .err,
        .file_id = request.file_id,
        .begin = request.root.begin,
        .end = request.root.end,
        .message = try alloc.dupe(u8, reason),
        .hint = try alloc.dupe(u8, detail),
    };
    return .{
        .root_tokens = &.{},
        .product_text = "",
        .product_events = &.{},
        .calls = calls,
        .diagnostics = diagnostics,
    };
}

/// 线程入口。
fn driveEntry(args: DriverArgs) void {
    args.engine.drive(args.index);
}

/// 追加一个参数副本。
fn appendArg(list: *std.ArrayListUnmanaged([]const u8), gpa: std.mem.Allocator, arg: []const u8) Error!void {
    const copy = gpa.dupe(u8, arg) catch return error.OutOfMemory;
    list.append(gpa, copy) catch {
        gpa.free(copy);
        return error.OutOfMemory;
    };
}

/// 以十进制追加一个整数参数。
fn appendNumber(list: *std.ArrayListUnmanaged([]const u8), gpa: std.mem.Allocator, value: anytype) Error!void {
    const text = std.fmt.allocPrint(gpa, "{d}", .{value}) catch return error.OutOfMemory;
    list.append(gpa, text) catch {
        gpa.free(text);
        return error.OutOfMemory;
    };
}

/// 追加三段拼接后的参数（`NAME=PATH` 形式）。
fn appendJoined(
    list: *std.ArrayListUnmanaged([]const u8),
    gpa: std.mem.Allocator,
    first: []const u8,
    separator: []const u8,
    second: []const u8,
) Error!void {
    const text = std.mem.concat(gpa, u8, &.{ first, separator, second }) catch return error.OutOfMemory;
    list.append(gpa, text) catch {
        gpa.free(text);
        return error.OutOfMemory;
    };
}

/// 把总表写成逗号分隔的规范文本，按 `common.features.Feature` 的枚举顺序输出。
///
/// 空总表得到空串，与未指定 `--features` 区分。返回值由 `gpa` 分配，空串不占内存，
/// 两者都由 `Engine.freeWorkerArgs` 统一释放。
fn writeFeatureList(gpa: std.mem.Allocator, set: common.features.FeatureSet) Error![]u8 {
    var buffer: std.Io.Writer.Allocating = .init(gpa);
    errdefer buffer.deinit();
    var first = true;
    for (std.enums.values(common.features.Feature)) |feature| {
        if (!set.contains(feature)) continue;
        if (!first) buffer.writer.writeByte(',') catch return error.OutOfMemory;
        first = false;
        common.features.writeFeature(feature, &buffer.writer) catch return error.OutOfMemory;
    }
    return buffer.toOwnedSlice() catch return error.OutOfMemory;
}

/// 释放 worker 参数表。
fn freeWorkerArgs(engine: *Engine) void {
    for (engine.worker_args.items) |arg| engine.gpa.free(arg);
    engine.worker_args.deinit(engine.gpa);
}

test "worker 数按模式与上限计算" {
    const base: Config = .{
        .runtime_lib = "/x",
        .worker_exe = "/y",
        .macro_libs = &.{},
        .expand_mode = .serial,
        .toolchain_version = "t",
    };
    try std.testing.expectEqual(@as(usize, 1), workerCount(base));
    var parallel = base;
    parallel.expand_mode = .parallel;
    parallel.max_workers = 3;
    try std.testing.expectEqual(@as(usize, 3), workerCount(parallel));
    parallel.max_workers = 0;
    try std.testing.expect(workerCount(parallel) >= 1);
}

test "features 非空时生成逗号分隔的 --features 参数" {
    const gpa = std.testing.allocator;
    const effect_set: common.features.FeatureSet = switch (common.features.resolveList("hw/effect:1.0")) {
        .ok => |set| set,
        .invalid_ref, .failure => return error.UnexpectedFeatureOutcome,
    };
    var engine: Engine = .{
        .gpa = gpa,
        .config = .{
            .runtime_lib = "/x",
            .worker_exe = "/y",
            .macro_libs = &.{},
            .expand_mode = .serial,
            .toolchain_version = "t",
            .features = effect_set,
        },
        .env = .{ .gpa = gpa },
    };
    defer freeWorkerArgs(&engine);
    try engine.buildWorkerArgs();
    try std.testing.expectEqualStrings("hw/effect:1.0", workerArgValue(&engine, "--features").?);
}

test "空总表下发空的 --features 参数值" {
    const gpa = std.testing.allocator;
    var engine: Engine = .{
        .gpa = gpa,
        .config = .{
            .runtime_lib = "/x",
            .worker_exe = "/y",
            .macro_libs = &.{},
            .expand_mode = .serial,
            .toolchain_version = "t",
            .features = .{},
        },
        .env = .{ .gpa = gpa },
    };
    defer freeWorkerArgs(&engine);
    try engine.buildWorkerArgs();
    try std.testing.expectEqualStrings("", workerArgValue(&engine, "--features").?);
}

test "features 为 null 时不下发 --features 参数" {
    const gpa = std.testing.allocator;
    var engine: Engine = .{
        .gpa = gpa,
        .config = .{
            .runtime_lib = "/x",
            .worker_exe = "/y",
            .macro_libs = &.{},
            .expand_mode = .serial,
            .toolchain_version = "t",
        },
        .env = .{ .gpa = gpa },
    };
    defer freeWorkerArgs(&engine);
    try engine.buildWorkerArgs();
    try std.testing.expect(workerArgValue(&engine, "--features") == null);
}

/// 取 worker 参数表里 `name` 之后的值；`name` 不在表里或它位于末尾时返回 `null`。
fn workerArgValue(engine: *const Engine, name: []const u8) ?[]const u8 {
    for (engine.worker_args.items, 0..) |arg, index| {
        if (!std.mem.eql(u8, arg, name)) continue;
        if (index + 1 >= engine.worker_args.items.len) return null;
        return engine.worker_args.items[index + 1];
    }
    return null;
}

test "失败结果的根调用标记为失败" {
    const alloc = std.testing.allocator;
    const request: SessionRequest = .{
        .file_id = 7,
        .root = .{
            .name = "a.b.Derive",
            .package = "a.b",
            .range = .{ .start = 10, .end = 20 },
            .ident_range = .{ .start = 11, .end = 12 },
            .has_bang = false,
            .has_paren_input = true,
            .attr_tokens = &.{},
            .input_tokens = &.{},
            .parents = &.{},
            .position = .decl,
            .scope = .top_level,
            .begin = .{ .line = 2, .column = 3 },
            .end = .{ .line = 2, .column = 13 },
        },
    };
    const result = try buildFailureResult(alloc, request, "WorkerCrashed", "段错误");
    defer freeResult(alloc, result);
    try std.testing.expectEqual(@as(usize, 1), result.calls.len);
    try std.testing.expectEqualStrings("a.b.Derive", result.calls[0].name);
    try std.testing.expectEqualStrings("WorkerCrashed", result.calls[0].reason.?);
    try std.testing.expectEqual(@as(usize, 1), result.diagnostics.len);
    try std.testing.expectEqual(@as(u32, 7), result.diagnostics[0].file_id);
    try std.testing.expectEqual(@as(i32, 2), result.diagnostics[0].begin.line);
    try std.testing.expectEqual(@as(i32, 13), result.diagnostics[0].end.column);
    try std.testing.expectEqualStrings("段错误", result.diagnostics[0].hint);
}

test "结果深拷贝与原结果解耦" {
    const alloc = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(alloc);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const token_list = try arena.alloc(types.WireToken, 1);
    token_list[0] = .{ .tag = .identifier, .value = try arena.dupe(u8, "x") };
    const call_list = try arena.alloc(CallOutcome, 1);
    call_list[0] = .{
        .name = try arena.dupe(u8, "a.b.M"),
        .range = .{ .start = 0, .end = 1 },
        .status = .expanded,
        .reason = null,
    };
    const source: SessionResult = .{
        .root_tokens = token_list,
        .product_text = try arena.dupe(u8, "let x = 1"),
        .product_events = &.{},
        .calls = call_list,
        .diagnostics = &.{},
    };

    const copied = try copyResult(alloc, source);
    defer freeResult(alloc, copied);
    try std.testing.expectEqualStrings("x", copied.root_tokens[0].value);
    try std.testing.expectEqualStrings("let x = 1", copied.product_text);
    try std.testing.expectEqualStrings("a.b.M", copied.calls[0].name);
    try std.testing.expect(copied.calls[0].reason == null);
}
