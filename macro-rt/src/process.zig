// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! worker 进程的创建、通道读写、退出处置与 stderr 收集。
//!
//! Linux 上进程创建直接使用系统调用：`socketpair` 建立双向通道，`fork` 后子进程把通道
//! 端点 `dup2` 到固定描述符、把 stdout 与 stderr 都 `dup2` 到同一个内存文件，再 `execve`；
//! 主进程用非阻塞读写配合 `poll` 施加超时，退出时 `waitpid` 回收。主进程侧因此不需要 libc。
//!
//! 其他平台没有对应的系统调用入口（Zig 标准库不再提供 `fork`、`execve`、`socketpair`
//! 的可移植封装），`spawn` 在这些平台返回 `error.SpawnFailed`。

const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const sync = @import("sync.zig");
const wire = @import("wire.zig");

/// 进程与通道操作的错误集合。
pub const Error = error{
    /// 无法建立通道或创建子进程。
    SpawnFailed,
    /// 通道对端关闭或读写出错。
    ChannelClosed,
    /// 在给定期限内没有完成读写。
    Timeout,
    /// 帧长度或消息种类非法。
    ProtocolError,
    /// 内存耗尽。
    OutOfMemory,
};

/// worker 侧使用的通道描述符。子进程在 `execve` 前把它固定到该值。
pub const channel_fd: std.posix.fd_t = 3;

/// stderr 环形缓冲保留的尾部字节数。
pub const stderr_tail_capacity: usize = 8 * 1024;

/// 一个 worker 子进程及其主进程侧通道。
pub const Child = struct {
    pid: std.posix.pid_t,
    /// 主进程侧通道端点，非阻塞。
    channel: std.posix.fd_t,
    /// 子进程 stderr 写入的内存文件，主进程用 `pread` 读取尾部。
    stderr_file: std.posix.fd_t,
    gpa: std.mem.Allocator,
    /// 当前帧的读取缓冲。`readFrame` 返回值借用该缓冲，下次调用前有效。
    buffer: std.ArrayListUnmanaged(u8) = .empty,
    /// 是否已经回收：回收后不再重复 `waitpid`。
    reaped: bool = false,
    /// 回收时子进程是否以退出码 0 正常结束（未受信号终止）。
    exited_cleanly: bool = false,

    /// 释放缓冲与描述符。未回收的子进程由调用方先行 `reap`。
    pub fn deinit(self: *Child) void {
        self.buffer.deinit(self.gpa);
        closeFd(self.channel);
        closeFd(self.stderr_file);
        self.* = undefined;
    }

    /// 发送退出帧并等待子进程结束；超过 `timeout_ms` 仍未退出则强制终止。
    pub fn shutdown(self: *Child, timeout_ms: u32) void {
        self.writeShutdownFrame(timeout_ms);
        closeFd(self.channel);
        self.channel = -1;
        self.reap(timeout_ms);
    }

    /// 强制终止子进程并回收。
    pub fn terminate(self: *Child) void {
        kill(self.pid);
        self.reap(0);
    }

    /// 等待子进程退出；`timeout_ms` 内未退出则强制终止。
    ///
    /// 子进程退出的状态码不参与判定：会话失败原因由协议帧给出，异常退出（含被信号终止）
    /// 由读通道失败体现。
    pub fn reap(self: *Child, timeout_ms: u32) void {
        if (self.reaped) return;
        const deadline = deadlineAfter(timeout_ms);
        while (true) {
            var status: i32 = 0;
            const rc = linux.waitpid(self.pid, &status, linux.W.NOHANG);
            switch (linux.errno(rc)) {
                .SUCCESS => {
                    if (rc != 0) {
                        self.reaped = true;
                        self.exited_cleanly = exitedWithZero(status);
                        return;
                    }
                },
                .INTR => continue,
                .CHILD => {
                    self.reaped = true;
                    return;
                },
                else => {
                    self.reaped = true;
                    return;
                },
            }
            if (nowNanoseconds() >= deadline) {
                kill(self.pid);
                _ = linux.waitpid(self.pid, &status, 0);
                self.reaped = true;
                return;
            }
            sleepNanoseconds(1 * std.time.ns_per_ms);
        }
    }

    /// 写入整帧，超过 `timeout_ms` 返回 `error.Timeout`。
    pub fn writeAll(self: *Child, bytes: []const u8, timeout_ms: u32) Error!void {
        const deadline = deadlineAfter(timeout_ms);
        var written: usize = 0;
        while (written < bytes.len) {
            waitWritable(self.channel, deadline) catch |err| return err;
            const rc = linux.sendto(
                self.channel,
                bytes.ptr + written,
                bytes.len - written,
                linux.MSG.NOSIGNAL,
                null,
                0,
            );
            switch (linux.errno(rc)) {
                .SUCCESS => written += rc,
                .AGAIN, .INTR => {},
                else => return error.ChannelClosed,
            }
        }
    }

    /// 读取一整帧。返回值借用内部缓冲，下次调用 `readFrame` 前有效。
    pub fn readFrame(self: *Child, max_bytes: u32, timeout_ms: u32) Error!wire.Frame {
        self.buffer.clearRetainingCapacity();
        const deadline = deadlineAfter(timeout_ms);
        while (true) {
            if (self.buffer.items.len >= 4) {
                const payload = std.mem.readInt(u32, self.buffer.items[0..4], .little);
                if (payload < 2) return error.ProtocolError;
                const total = 4 + @as(usize, payload);
                if (total > max_bytes) return error.ProtocolError;
                if (self.buffer.items.len >= total) {
                    return wire.parseFrame(self.buffer.items[0..total], max_bytes) catch error.ProtocolError;
                }
                if (total > self.buffer.capacity) {
                    self.buffer.ensureTotalCapacity(self.gpa, total) catch return error.OutOfMemory;
                }
            }
            try waitReadable(self.channel, deadline);
            var scratch: [16 * 1024]u8 = undefined;
            const rc = linux.read(self.channel, &scratch, scratch.len);
            switch (linux.errno(rc)) {
                .SUCCESS => {
                    if (rc == 0) return error.ChannelClosed;
                    self.buffer.appendSlice(self.gpa, scratch[0..rc]) catch return error.OutOfMemory;
                },
                .AGAIN, .INTR => {},
                else => return error.ChannelClosed,
            }
        }
    }

    /// 读取 stderr 内存文件的尾部，写入 `out` 并返回有效切片。
    pub fn stderrTail(self: *Child, out: []u8) []const u8 {
        const size = linux.lseek(self.stderr_file, 0, linux.SEEK.END);
        if (@as(isize, @bitCast(size)) < 0) return out[0..0];
        const capacity: u64 = out.len;
        const start: u64 = if (size > capacity) size - capacity else 0;
        var filled: usize = 0;
        const wanted: usize = @intCast(size - start);
        while (filled < wanted) {
            const rc = linux.pread(
                self.stderr_file,
                out.ptr + filled,
                wanted - filled,
                @intCast(start + filled),
            );
            switch (linux.errno(rc)) {
                .SUCCESS => {
                    if (rc == 0) break;
                    filled += rc;
                },
                .INTR => {},
                else => break,
            }
        }
        return out[0..filled];
    }

    /// 发送退出帧，失败时静默：进程退出由 `reap` 兜底。
    fn writeShutdownFrame(self: *Child, timeout_ms: u32) void {
        if (self.channel < 0) return;
        var frame: [6]u8 = undefined;
        std.mem.writeInt(u32, frame[0..4], 2, .little);
        std.mem.writeInt(u16, frame[4..6], @backingInt(wire.MessageKind.shutdown), .little);
        self.writeAll(&frame, timeout_ms) catch {};
    }
};

/// 子进程继承的环境变量。
///
/// Linux 主进程侧不链接 libc，环境块从 `/proc/self/environ` 读取；该文件不可读时按空
/// 环境处理。其他平台暂不支持进程创建，环境块保持为空。
pub const Environment = struct {
    gpa: std.mem.Allocator,
    /// `/proc/self/environ` 的原始内容，NUL 分隔并以 NUL 结尾。
    bytes: []u8 = &.{},
    /// 以 null 结尾的 `envp` 数组，元素指向 `bytes` 内部。
    pointers: []?[*:0]const u8 = &.{},

    /// 读取当前进程的环境块。返回的 `envp` 每次调用都指向同一批内存。
    pub fn init(gpa: std.mem.Allocator) Error!Environment {
        if (builtin.os.tag != .linux) return .{ .gpa = gpa };
        const path: [*:0]const u8 = "/proc/self/environ";
        const rc = linux.openat(linux.AT.FDCWD, path, .{ .CLOEXEC = true }, 0);
        if (linux.errno(rc) != .SUCCESS) return .{ .gpa = gpa };
        const fd: std.posix.fd_t = @intCast(rc);
        defer closeFd(fd);

        var bytes: std.ArrayListUnmanaged(u8) = .empty;
        errdefer bytes.deinit(gpa);
        var scratch: [4096]u8 = undefined;
        while (true) {
            const count = linux.read(fd, &scratch, scratch.len);
            switch (linux.errno(count)) {
                .SUCCESS => {
                    if (count == 0) break;
                    bytes.appendSlice(gpa, scratch[0..count]) catch return error.OutOfMemory;
                },
                .INTR => {},
                else => return .{ .gpa = gpa },
            }
        }
        if (bytes.items.len == 0) return .{ .gpa = gpa };
        if (bytes.items[bytes.items.len - 1] != 0) {
            bytes.append(gpa, 0) catch return error.OutOfMemory;
        }
        bytes.shrinkAndFree(gpa, bytes.items.len);
        const block = bytes.allocatedSlice();

        var pointers: std.ArrayListUnmanaged(?[*:0]const u8) = .empty;
        errdefer pointers.deinit(gpa);
        var start: usize = 0;
        while (start < block.len) {
            const end = std.mem.indexOfScalarPos(u8, block, start, 0) orelse block.len;
            if (end > start) {
                const entry: [*:0]const u8 = @ptrCast(block.ptr + start);
                pointers.append(gpa, entry) catch return error.OutOfMemory;
            }
            start = end + 1;
        }
        pointers.append(gpa, null) catch return error.OutOfMemory;
        pointers.shrinkAndFree(gpa, pointers.items.len);

        return .{
            .gpa = gpa,
            .bytes = block,
            .pointers = pointers.allocatedSlice(),
        };
    }

    /// 释放环境块。
    pub fn deinit(self: *Environment) void {
        if (self.bytes.len != 0) self.gpa.free(self.bytes);
        if (self.pointers.len != 0) self.gpa.free(self.pointers);
        self.* = .{ .gpa = self.gpa };
    }

    /// 传给 `execve` 的 `envp`。
    pub fn envp(self: *const Environment) [*:null]const ?[*:0]const u8 {
        if (self.pointers.len == 0) return @ptrCast(&empty_envp);
        return @ptrCast(self.pointers.ptr);
    }
};

/// 空环境块：只有一个 null 终止项。
var empty_envp: [1]?[*:0]const u8 = .{null};

/// 进程创建参数。
pub const SpawnOptions = struct {
    /// worker 可执行文件的绝对路径。
    exe: []const u8,
    /// `argv[0]` 之后的参数。
    args: []const []const u8 = &.{},
    /// 子进程继承的环境变量。
    env: *const Environment,
};

/// 创建 worker 子进程并完成通道与非阻塞设置。握手帧由调用方读取。
pub fn spawn(gpa: std.mem.Allocator, options: SpawnOptions) Error!Child {
    if (builtin.os.tag != .linux) return error.SpawnFailed;

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var pair: [2]std.posix.fd_t = undefined;
    const pair_rc = linux.socketpair(
        linux.AF.UNIX,
        linux.SOCK.STREAM | linux.SOCK.CLOEXEC,
        0,
        &pair,
    );
    if (linux.errno(pair_rc) != .SUCCESS) return error.SpawnFailed;

    const stderr_rc = linux.memfd_create("macro-rt-stderr", linux.MFD.CLOEXEC);
    if (linux.errno(stderr_rc) != .SUCCESS) {
        closeFd(pair[0]);
        closeFd(pair[1]);
        return error.SpawnFailed;
    }
    const stderr_file: std.posix.fd_t = @intCast(stderr_rc);

    const exe_z = arena.dupeSentinel(u8, options.exe, 0) catch {
        closeFd(pair[0]);
        closeFd(pair[1]);
        closeFd(stderr_file);
        return error.OutOfMemory;
    };
    const argv = buildArgv(arena, options.exe, options.args) catch {
        closeFd(pair[0]);
        closeFd(pair[1]);
        closeFd(stderr_file);
        return error.OutOfMemory;
    };

    const pid_rc = linux.fork();
    if (@as(isize, @bitCast(pid_rc)) < 0) {
        closeFd(pair[0]);
        closeFd(pair[1]);
        closeFd(stderr_file);
        return error.SpawnFailed;
    }
    if (pid_rc == 0) {
        // 子进程：只做系统调用，不分配内存，不触碰父进程的锁。
        _ = linux.close(pair[0]);
        if (pair[1] != channel_fd) {
            _ = linux.dup2(pair[1], channel_fd);
            _ = linux.close(pair[1]);
        }

        // worker 的 stdout 与 stderr 都收进同一个内存文件：CJ Runtime 的日志走 stdout，
        // worker 自己的启动错误走 stderr，两者都不污染主进程的标准输出，且都随诊断上报。
        _ = linux.dup2(stderr_file, 1);
        _ = linux.dup2(stderr_file, 2);
        if (stderr_file != 1 and stderr_file != 2) {
            _ = linux.close(stderr_file);
        }
        _ = linux.execve(exe_z.ptr, @ptrCast(argv), options.env.envp());
        linux.exit(73);
    }

    // 父进程：只保留通道的父端与 stderr 文件。
    closeFd(pair[1]);
    setNonBlocking(pair[0]) catch {
        // 子进程已经 fork 出来但拿不到通道：必须回收，否则每次失败都留下一个僵尸。
        reapPid(@intCast(pid_rc));
        closeFd(pair[0]);
        closeFd(stderr_file);
        return error.SpawnFailed;
    };
    return .{
        .pid = @intCast(pid_rc),
        .channel = pair[0],
        .stderr_file = stderr_file,
        .gpa = gpa,
    };
}

/// 构造以 null 结尾的 `argv`：`argv[0]` 为可执行文件路径。
fn buildArgv(
    arena: std.mem.Allocator,
    exe: []const u8,
    args: []const []const u8,
) Error![]?[*:0]const u8 {
    const argv = arena.alloc(?[*:0]const u8, args.len + 2) catch return error.OutOfMemory;
    argv[0] = (arena.dupeSentinel(u8, exe, 0) catch return error.OutOfMemory).ptr;
    for (args, 0..) |arg, index| {
        argv[index + 1] = (arena.dupeSentinel(u8, arg, 0) catch return error.OutOfMemory).ptr;
    }
    argv[args.len + 1] = null;
    return argv;
}

/// 关闭描述符，忽略无效描述符与已经关闭的情况。
fn closeFd(fd: std.posix.fd_t) void {
    if (fd < 0) return;
    _ = linux.close(fd);
}

/// 把描述符设为非阻塞。
fn setNonBlocking(fd: std.posix.fd_t) Error!void {
    const rc = linux.fcntl(fd, linux.F.GETFL, 0);
    if (linux.errno(rc) != .SUCCESS) return error.SpawnFailed;
    const flags: u32 = @intCast(rc);
    const nonblock: u32 = @as(u32, @bitCast(linux.O{ .NONBLOCK = true }));
    const set_rc = linux.fcntl(fd, linux.F.SETFL, flags | nonblock);
    if (linux.errno(set_rc) != .SUCCESS) return error.SpawnFailed;
}

/// 向进程发送 `SIGKILL`。
pub fn kill(pid: std.posix.pid_t) void {
    _ = linux.kill(pid, .KILL);
}

/// 判断 `waitpid` 状态是否表示子进程正常退出且退出码为 0。
fn exitedWithZero(status: i32) bool {
    const low = status & 0x7f;
    return low == 0 and ((status >> 8) & 0xff) == 0;
}

/// 发送 `SIGKILL` 后同步 `waitpid` 回收子进程。
///
/// 用于异常路径（`spawn` 在 fork 之后失败）：此时还没有 `Child`，没有第二处回收点，
/// 只 kill 不 wait 会留下僵尸。
fn reapPid(pid: std.posix.pid_t) void {
    kill(pid);
    while (true) {
        var status: i32 = 0;
        const rc = linux.waitpid(pid, &status, 0);
        switch (linux.errno(rc)) {
            .INTR => continue,
            else => return,
        }
    }
}

/// 等待描述符可读。
fn waitReadable(fd: std.posix.fd_t, deadline: i96) Error!void {
    while (true) {
        var pfd = linux.pollfd{ .fd = fd, .events = linux.POLL.IN };
        _ = try pollUntil(&pfd, deadline);
        if (pfd.revents & linux.POLL.IN != 0) return;
        if (pfd.revents & (linux.POLL.ERR | linux.POLL.HUP | linux.POLL.NVAL) != 0) {
            return error.ChannelClosed;
        }
    }
}

/// 等待描述符可写。
fn waitWritable(fd: std.posix.fd_t, deadline: i96) Error!void {
    while (true) {
        var pfd = linux.pollfd{ .fd = fd, .events = linux.POLL.OUT };
        _ = try pollUntil(&pfd, deadline);
        if (pfd.revents & linux.POLL.OUT != 0) return;
        if (pfd.revents & (linux.POLL.ERR | linux.POLL.HUP | linux.POLL.NVAL) != 0) {
            return error.ChannelClosed;
        }
    }
}

/// 在期限内轮询一个描述符，返回就绪个数。
fn pollUntil(pfd: *linux.pollfd, deadline: i96) Error!usize {
    while (true) {
        const remaining = deadline - nowNanoseconds();
        if (remaining <= 0) return error.Timeout;
        const timeout_ms = @divTrunc(remaining + std.time.ns_per_ms - 1, std.time.ns_per_ms);
        const ms: i32 = @intCast(@min(timeout_ms, 60_000));
        const rc = linux.poll(@ptrCast(pfd), 1, ms);
        switch (linux.errno(rc)) {
            .SUCCESS => return rc,
            .INTR => continue,
            else => return error.ChannelClosed,
        }
    }
}

/// 当前单调时间（纳秒）。
fn nowNanoseconds() i96 {
    return std.Io.Clock.awake.now(sync.io()).nanoseconds;
}

/// 从现在起 `timeout_ms` 毫秒后的单调时间（纳秒）。
fn deadlineAfter(timeout_ms: u32) i96 {
    return nowNanoseconds() + @as(i96, timeout_ms) * std.time.ns_per_ms;
}

/// 睡眠指定纳秒数。用于回收进程时的短间隔等待。
fn sleepNanoseconds(nanoseconds: u64) void {
    const timeout: std.Io.Timeout = .{ .duration = .{
        .raw = std.Io.Duration.fromNanoseconds(@intCast(nanoseconds)),
        .clock = .awake,
    } };
    timeout.sleep(sync.io()) catch {};
}

test "环境块可构造出以 null 结尾的 envp" {
    var env = try Environment.init(std.testing.allocator);
    defer env.deinit();
    const envp = env.envp();
    var index: usize = 0;
    while (envp[index]) |entry| : (index += 1) {
        // 每一项形如 `KEY=VALUE`，不含内嵌 NUL。
        _ = entry;
    }
    try std.testing.expect(envp[index] == null);
}

test "非 Linux 平台创建进程返回 SpawnFailed" {
    if (builtin.os.tag == .linux) return;
    var env = try Environment.init(std.testing.allocator);
    defer env.deinit();
    try std.testing.expectError(error.SpawnFailed, spawn(std.testing.allocator, .{
        .exe = "/nonexistent",
        .env = &env,
    }));
}

test "轮询期限已过立即返回超时" {
    var pfd = linux.pollfd{ .fd = 0, .events = linux.POLL.IN };
    try std.testing.expectError(error.Timeout, pollUntil(&pfd, nowNanoseconds() - 1));
}
