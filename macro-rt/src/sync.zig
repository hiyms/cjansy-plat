// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 引擎内部使用的互斥量、条件变量与单调时钟。
//!
//! 这些原语来自 `std.Io` 的 futex 实现。引擎不创建 `Io.Threaded` 实例：它的工作线程
//! 由引擎自己管理，`Io` 只用来做跨线程休眠与唤醒，因此使用静态初始化的单线程实例，
//! 该实例不创建线程、不安装信号处理函数，futex 调用在所有线程之间共享同一份系统接口。

const std = @import("std");

/// 静态初始化的单线程 `Io` 实例，只用于互斥量、条件变量与睡眠。
var instance: std.Io.Threaded = .init_single_threaded;

/// 返回共享的 `Io` 实例。
pub fn io() std.Io {
    return instance.io();
}

/// 互斥量：可跨线程使用。
pub const Mutex = std.Io.Mutex;

/// 条件变量：可跨线程使用。
pub const Condition = std.Io.Condition;

/// 以毫秒为单位的相对等待时长。
pub fn duration(milliseconds: i64) std.Io.Clock.Duration {
    return .{
        .raw = .fromMilliseconds(milliseconds),
        .clock = .awake,
    };
}

test "互斥量可跨线程加锁" {
    var mutex: Mutex = .init;
    const io_instance = io();
    mutex.lockUncancelable(io_instance);
    mutex.unlock(io_instance);
    try std.testing.expect(mutex.tryLock());
    mutex.unlock(io_instance);
}

test "条件变量在信号后返回" {
    var mutex: Mutex = .init;
    var cond: Condition = .init;
    const io_instance = io();
    const Helper = struct {
        fn run(target_mutex: *Mutex, target_cond: *Condition) void {
            const helper_io = io();
            target_mutex.lockUncancelable(helper_io);
            target_cond.signal(helper_io);
            target_mutex.unlock(helper_io);
        }
    };
    mutex.lockUncancelable(io_instance);
    const thread = try std.Thread.spawn(.{}, Helper.run, .{ &mutex, &cond });
    cond.waitUncancelable(io_instance, &mutex);
    mutex.unlock(io_instance);
    thread.join();
}

test "条件变量超时返回" {
    var mutex: Mutex = .init;
    var cond: Condition = .init;
    const io_instance = io();
    mutex.lockUncancelable(io_instance);
    defer mutex.unlock(io_instance);
    try std.testing.expectError(error.Timeout, cond.waitTimeout(io_instance, &mutex, .{
        .duration = duration(1),
    }));
}
