// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Cangjie Runtime 动态库绑定。
//!
//! 只绑定 worker 需要的三个入口，签名照抄 `runtime/src/Cangjie.h`：`InitCJRuntime`、
//! `RunCJTask`、`ReleaseHandle`。缺失任一符号即视为运行时不可用，由调用方按装配错误处理。
//! 等待任务完成用自建的条件变量，参照编译器 `MacroEvaluationCJNative.cpp` 只用前两者；
//! `GetTaskRetWithTimeout` 不绑定（该符号的带超时等待在本 SDK 上会立即返回 `E_TIMEOUT`）。

const std = @import("std");
const sync = @import("sync.zig");

/// cjthread 句柄，对应 C 侧的 `CJThreadHandle`。
pub const CJThreadHandle = *anyopaque;

/// 提交给 cjthread 调度器的任务原型，对应 C 侧的 `CJTaskFunc`。
pub const TaskFunc = *const fn (?*anyopaque) callconv(.c) ?*anyopaque;

/// `HeapParam`，字段顺序与 `Cangjie.h` 一致。
///
/// 默认值照抄编译器 `src/Macro/InvokeUtilCJNative.cpp:CallRuntime` 的 `InitCJRuntime` 调用：
/// `regionSize` 与 `heapSize` 以 KB 计（`Cangjie.h:194-212`）。
pub const HeapParam = extern struct {
    /// 区域参考大小，单位 KB。
    regionSize: usize = region_size,
    /// 堆上限，单位 KB；环境变量 `cjHeapSize` 可覆盖。
    heapSize: usize = heap_size_default,
    exemptionThreshold: f64 = exemption_threshold,
    heapUtilization: f64 = heap_utilization,
    heapGrowth: f64 = heap_growth,
    /// 分配速率下界，单位 MB/s。
    allocationRate: f64 = allocation_rate,
    /// 分配等待上限，单位 ns。
    allocationWaitTime: usize = allocation_wait_time,
};

/// `GCParam`，字段顺序与 `Cangjie.h` 一致。
pub const GCParam = extern struct {
    /// GC 触发阈值，单位 KB。
    gcThreshold: usize = gc_threshold,
    garbageThreshold: f64 = garbage_threshold,
    /// GC 请求最小响应间隔，单位 ms。
    gcInterval: u64 = gc_interval,
    /// 后备 GC 间隔，单位 s。
    backupGCInterval: u64 = backup_gc_interval,
    gcThreads: i32 = gc_threads,
};

/// `LogParam`，字段顺序与 `Cangjie.h` 一致；`logLevel` 是 C 枚举 `RTLogLevel`，按 `int` 传递。
pub const LogParam = extern struct {
    logLevel: i32 = rtlog_fatal,
};

/// `ConcurrencyParam`，字段顺序与 `Cangjie.h` 一致。
///
/// 两个栈大小都照抄参考实现（`cangjie_compiler` 的 `InvokeUtil.h`）并以 KB 计：线程栈
/// 64 MB、cjthread 栈 4 MB（环境变量 `cjStackSize` 可覆盖后者）。宏体在 cjthread 里调用回我们的
/// 解析钩子，前端解析器按嵌套深度递归，栈太小会直接踩穿。
pub const ConcurrencyParam = extern struct {
    thStackSize: usize = stack_size,
    coStackSize: usize = co_stack_size_default,
    processorNum: u32 = processor_num,
};

/// `RuntimeParam`，字段顺序与 `Cangjie.h` 一致。
///
/// 各字段默认值是编译器宏求值用的参数，不是全零：全零时运行时按自己的默认值填充，
/// 与编译器跑同一个宏包时的堆、GC 与并发参数不同，宏展开的内存行为因此不可控。
pub const RuntimeParam = extern struct {
    heapParam: HeapParam = .{},
    gcParam: GCParam = .{},
    logParam: LogParam = .{},
    coParam: ConcurrencyParam = .{},
};

/// 参考实现 `cangjie_compiler/include/cangjie/Macro/InvokeUtil.h:36-52` 的运行时参数常量。
const region_size: usize = 64;
/// 堆上限默认值，单位 KB，即 1 GB。
const heap_size_default: usize = 1024 * 1024;
const exemption_threshold: f64 = 0.8;
const heap_utilization: f64 = 0.6;
const heap_growth: f64 = 0.15;
const allocation_rate: f64 = 10240;
const allocation_wait_time: usize = 1000;
const gc_threshold: usize = 20;
const garbage_threshold: f64 = 0.5;
const gc_interval: u64 = 150;
const backup_gc_interval: u64 = 240;
const gc_threads: i32 = 8;
const stack_size: usize = 64 * 1024;
const co_stack_size_default: usize = 4 * 1024;
const processor_num: u32 = 24;

/// `RTLogLevel::RTLOG_FATAL` 的枚举数值，取自运行时头文件 `runtime/src/Cangjie.h:175-184`
/// （`RTLOG_VERBOSE, RTLOG_DEBUG, RTLOG_INFO, RTLOG_REPORT, RTLOG_WARNING, RTLOG_ERROR,
/// RTLOG_FAIL, RTLOG_FATAL, RTLOG_OFF`）。编译器 `InvokeConfig.h` 的同名枚举少了 `RTLOG_REPORT`，
/// 数值与运行时差一，这里以运行时头文件为准。
const rtlog_fatal: i32 = 7;

/// 堆大小上限对应的环境变量名。
const env_heap_size = "cjHeapSize";
/// cjthread 栈大小对应的环境变量名。
const env_stack_size = "cjStackSize";
/// 堆下限，单位 KB，即 4 MB。
const min_heap_size: usize = 4 * 1024;
/// cjthread 栈下限，单位 KB，即 64 KB。
const min_stack_size: usize = 64;
/// cjthread 栈上限，单位 KB，即 1 GB。
const max_stack_size: usize = 1024 * 1024;

/// 按环境变量构造运行时初始化参数。
///
/// 只有 `cjHeapSize`（堆上限）与 `cjStackSize`（cjthread 栈）可配，解析规则照抄编译器
/// `GetSizeFromEnv`/`GetHeapSizeFromEnv`/`GetStackSizeFromEnv`
/// （`src/Macro/InvokeUtilCJNative.cpp:39-135`）：非法值回退默认值并在 stderr 打一行警告。
/// 其余字段取参考实现的常量。
pub fn paramFromEnv(env: *const std.process.Environ.Map) RuntimeParam {
    var param: RuntimeParam = .{};
    param.heapParam.heapSize = heapSizeFromEnv(env.get(env_heap_size));
    param.coParam.coStackSize = stackSizeFromEnv(env.get(env_stack_size));
    return param;
}

/// 解析 `\d+(kb|mb|gb)` 形式的配置值，返回以 KB 计的大小；格式非法返回 `null`。
///
/// 与 `GetSizeFromEnv` 一致：删除全部空格，末尾两位必须是单位（不区分大小写），
/// 单位之前只取前导数字（与 `std::stoi` 一样忽略数字之后的字符），非正数返回 0，
/// 溢出按非法处理。
fn parseSizeFromEnv(text: []const u8) ?usize {
    var buffer: [64]u8 = undefined;
    const stripped = stripSpaces(text, &buffer) orelse return null;
    if (stripped.len <= 2) return null;
    const unit = stripped[stripped.len - 2 ..];
    const multiplier: usize = if (std.ascii.eqlIgnoreCase(unit, "kb"))
        1
    else if (std.ascii.eqlIgnoreCase(unit, "mb"))
        1024
    else if (std.ascii.eqlIgnoreCase(unit, "gb"))
        1024 * 1024
    else
        return null;

    const number_text = stripped[0 .. stripped.len - 2];
    // 与 `std::stoi` 一样允许前导负号：非正数在后面统一返回 0。
    const negative = number_text.len != 0 and number_text[0] == '-';
    const first_digit: usize = if (negative) 1 else 0;
    var digits: usize = first_digit;
    while (digits < number_text.len and std.ascii.isDigit(number_text[digits])) digits += 1;
    if (digits == first_digit) return null;
    // `std::stoi` 在数值超出 `int` 范围时抛异常，`GetSizeFromEnv` 按非法值处理。
    const value = std.fmt.parseUnsigned(u32, number_text[first_digit..digits], 10) catch return null;
    if (value > std.math.maxInt(i32)) return null;
    if (value == 0 or negative) return 0;
    return std.math.mul(usize, value, multiplier) catch null;
}

/// 删除空格写入 `out`；结果超过 `out` 的容量时返回 `null`（超长数值同样非法）。
fn stripSpaces(text: []const u8, out: []u8) ?[]const u8 {
    var length: usize = 0;
    for (text) |byte| {
        if (byte == ' ') continue;
        if (length == out.len) return null;
        out[length] = byte;
        length += 1;
    }
    return out[0..length];
}

/// 取堆上限；`null` 表示环境变量缺失，按默认值处理。
///
/// 非法格式与小于 4 MB 的值都回退默认值并打警告，与 `GetHeapSizeFromEnv` 一致。
fn heapSizeFromEnv(text: ?[]const u8) usize {
    const value = text orelse return heap_size_default;
    const size = parseSizeFromEnv(value) orelse {
        std.debug.print("unsupported cjHeapSize for macro, using 1GB as default size\n", .{});
        return heap_size_default;
    };
    if (size < min_heap_size) {
        std.debug.print("unsupported cjHeapSize for macro, must >= 4MB, using 1GB as default size\n", .{});
        return heap_size_default;
    }
    return size;
}

/// 取 cjthread 栈大小；`null` 表示环境变量缺失，按默认值处理。
///
/// 非法格式与超出 `[64KB, 1GB]` 的值都回退默认值并打警告，与 `GetStackSizeFromEnv` 一致。
fn stackSizeFromEnv(text: ?[]const u8) usize {
    const value = text orelse return co_stack_size_default;
    const size = parseSizeFromEnv(value) orelse {
        std.debug.print("unsupported cjStackSize for macro, using 4MB as default size\n", .{});
        return co_stack_size_default;
    };
    if (size < min_stack_size or size > max_stack_size) {
        std.debug.print(
            "unsupported cjStackSize for macro, the valid range is [64KB, 1GB], using 4MB as default size\n",
            .{},
        );
        return co_stack_size_default;
    }
    return size;
}

/// 绑定错误。
pub const Error = error{
    /// 动态库无法加载。
    OpenFailed,
    /// 动态库中缺少 `InitCJRuntime`。
    MissingInitCJRuntime,
    /// 动态库中缺少 `RunCJTask`。
    MissingRunCJTask,
    /// 动态库中缺少 `ReleaseHandle`。
    MissingReleaseHandle,
    /// `InitCJRuntime` 返回非 0。
    InitFailed,
    /// `RunCJTask` 未能创建 cjthread。
    TaskSpawnFailed,
    /// 等待任务完成超时。
    Timeout,
    /// 分配等待器失败。
    OutOfMemory,
};

const InitFn = *const fn (*const RuntimeParam) callconv(.c) i32;
const RunTaskFn = *const fn (TaskFunc, ?*anyopaque) callconv(.c) ?CJThreadHandle;
const ReleaseHandleFn = *const fn (CJThreadHandle) callconv(.c) void;

/// 已加载的 CJ Runtime 实例。
pub const Runtime = struct {
    lib: std.DynLib,
    init_fn: InitFn,
    run_task_fn: RunTaskFn,
    release_handle_fn: ReleaseHandleFn,

    /// 加载动态库并解析三个入口符号；缺任一个都返回对应的缺失错误。
    pub fn open(path: []const u8) Error!Runtime {
        var lib = std.DynLib.open(path) catch return error.OpenFailed;
        errdefer lib.close();
        return .{
            .lib = lib,
            .init_fn = lib.lookup(InitFn, "InitCJRuntime") orelse return error.MissingInitCJRuntime,
            .run_task_fn = lib.lookup(RunTaskFn, "RunCJTask") orelse return error.MissingRunCJTask,
            .release_handle_fn = lib.lookup(ReleaseHandleFn, "ReleaseHandle") orelse
                return error.MissingReleaseHandle,
        };
    }

    /// 关闭动态库。
    pub fn deinit(self: *Runtime) void {
        self.lib.close();
        self.* = undefined;
    }

    /// 初始化运行时实例。为 0 的字段由运行时按自己的默认值填充，`paramFromEnv` 产出的参数不含 0。
    pub fn initialize(self: *Runtime, params: *const RuntimeParam) Error!void {
        if (self.init_fn(params) != 0) return error.InitFailed;
    }

    /// 在 cjthread 上执行任务，返回的句柄必须由 `release` 释放。
    pub fn runTask(self: *Runtime, func: TaskFunc, args: ?*anyopaque) Error!CJThreadHandle {
        return self.run_task_fn(func, args) orelse error.TaskSpawnFailed;
    }

    /// 释放 cjthread 句柄。
    pub fn release(self: *Runtime, handle: CJThreadHandle) void {
        self.release_handle_fn(handle);
    }
};

/// 宏包全局初始化函数的完成回调参数，布局与编译器的 `ResetNotify` 一致
/// （`src/Macro/MacroEvaluationCJNative.cpp:27-33`）。
///
/// 编译器生成的 `global_init$_reset` C 入口把调用方传入的指针当作这个结构，返回前调用
/// `c_func(param)`。
const ResetNotify = extern struct {
    /// 初始化结束时调用的回调。
    c_func: *const fn (?*anyopaque) callconv(.c) void,
    /// 原样传给 `c_func` 的参数。
    param: ?*anyopaque,
};

/// 在 cjthread 上执行宏包的 `global_init$_reset` 并等待完成回调。
///
/// `func` 必须是编译器生成的 C 入口本身（签名 `void*(*)(void*)`），**不能**包一层本地蹦床：
/// 运行时的栈回溯（`StackManager::IsRuntimeFrame`）只把 `libcangjie-runtime.so`、`cjc`
/// 与解释器的地址范围当成 native 帧，宿主可执行文件里的帧会被当成 managed 帧并按 managed
/// 约定解析帧地址；一旦初始化过程构造仓颉异常对象（`FillInStackTrace`），解析就落到非法地址。
/// 函数指针直接交给 `RunCJTask` 时，蹦床位置由运行时自己的 `ExecuteCangjieStub` 占据，
/// 与编译器 `MacroEvaluation::InitGlobalVariable` 的调用形态一致。
///
/// 不需要返回值，因此不依赖 `GetTaskRetWithTimeout`；等待方式也与编译器相同：回调里唤醒
/// 自建的条件变量。超时返回 `error.Timeout`，此时任务仍在运行并引用等待器，等待器因此不释放
/// （由 worker 随后的 `_exit` 回收）。
///
/// 指针内存约定：`func` 由调用方保证在函数返回前有效（必是动态库里的静态函数）。
pub fn runGlobalInit(runtime: *Runtime, func: TaskFunc, timeout_ms: i64) Error!void {
    const done = std.heap.c_allocator.create(InitWaiter) catch return error.OutOfMemory;
    done.* = .{ .notify = .{ .c_func = &notifyInitFinished, .param = done } };
    const handle = runtime.runTask(func, &done.notify) catch {
        std.heap.c_allocator.destroy(done);
        return error.TaskSpawnFailed;
    };
    defer runtime.release(handle);

    const io_instance = sync.io();
    done.mutex.lockUncancelable(io_instance);
    while (!done.finished) {
        if (timeout_ms <= 0) {
            done.cond.waitUncancelable(io_instance, &done.mutex);
            continue;
        }
        done.cond.waitTimeout(io_instance, &done.mutex, .{
            .duration = sync.duration(timeout_ms),
        }) catch |err| switch (err) {
            error.Timeout => {
                done.mutex.unlock(io_instance);
                return error.Timeout;
            },
            error.Canceled => {},
        };
    }
    done.mutex.unlock(io_instance);
    std.heap.c_allocator.destroy(done);
}

/// 全局初始化等待器：`ResetNotify` 后面跟上回调要唤醒的条件变量。
const InitWaiter = struct {
    /// 传给 C 入口的完成回调参数，必须是第一个字段。
    notify: ResetNotify,
    mutex: sync.Mutex = .init,
    cond: sync.Condition = .init,
    finished: bool = false,
};

/// `global_init$_reset` 的完成回调：置位并唤醒等待者。
fn notifyInitFinished(param: ?*anyopaque) callconv(.c) void {
    const done: *InitWaiter = @ptrCast(@alignCast(param orelse return));
    const io_instance = sync.io();
    done.mutex.lockUncancelable(io_instance);
    done.finished = true;
    done.cond.broadcast(io_instance);
    done.mutex.unlock(io_instance);
}

/// 一次 cjthread 任务等待。
///
/// `RunCJTask` 提交一个自己的蹦床，蹦床执行目标函数后带结果唤醒等待者，返回值因此不经由
/// `GetTaskRetWithTimeout`。注意蹦床会出现在 cjthread 的栈上，而运行时的回溯不把宿主可执行
/// 文件里的帧当成 native 帧（见 `runGlobalInit`）；宏体自己不记录调用栈，但宏包全局初始化
/// 会构造 `global_out_of_memory_error` 等带栈的仓颉异常对象，因此初始化走 `runGlobalInit`。
pub const Waiter = struct {
    mutex: sync.Mutex = .init,
    cond: sync.Condition = .init,
    done: bool = false,
    result: ?*anyopaque = null,
    func: TaskFunc,
    arg: ?*anyopaque,

    /// 提交任务并等待完成；`timeout_ms <= 0` 时无限等待。
    ///
    /// 超时返回 `error.Timeout`。此时任务仍在运行并引用等待器，因此不释放等待器：worker
    /// 在会话超时后立即 `_exit`，进程级回收即可。
    pub fn run(runtime: *Runtime, func: TaskFunc, arg: ?*anyopaque, timeout_ms: i64) Error!?*anyopaque {
        const waiter = std.heap.c_allocator.create(Waiter) catch return error.OutOfMemory;
        waiter.* = .{ .func = func, .arg = arg };
        const handle = runtime.runTask(trampoline, waiter) catch {
            std.heap.c_allocator.destroy(waiter);
            return error.TaskSpawnFailed;
        };
        defer runtime.release(handle);

        const io_instance = sync.io();
        waiter.mutex.lockUncancelable(io_instance);
        while (!waiter.done) {
            if (timeout_ms <= 0) {
                waiter.cond.waitUncancelable(io_instance, &waiter.mutex);
                continue;
            }
            waiter.cond.waitTimeout(io_instance, &waiter.mutex, .{
                .duration = sync.duration(timeout_ms),
            }) catch |err| switch (err) {
                error.Timeout => {
                    waiter.mutex.unlock(io_instance);
                    return error.Timeout;
                },
                error.Canceled => {},
            };
        }
        const result = waiter.result;
        waiter.mutex.unlock(io_instance);
        std.heap.c_allocator.destroy(waiter);
        return result;
    }

    /// cjthread 入口：执行目标函数后唤醒等待者。
    fn trampoline(state: ?*anyopaque) callconv(.c) ?*anyopaque {
        const waiter: *Waiter = @ptrCast(@alignCast(state orelse return null));
        const result = waiter.func(waiter.arg);
        const io_instance = sync.io();
        waiter.mutex.lockUncancelable(io_instance);
        waiter.result = result;
        waiter.done = true;
        waiter.cond.broadcast(io_instance);
        waiter.mutex.unlock(io_instance);
        return result;
    }
};

test "加载不存在的动态库返回明确错误" {
    try std.testing.expectError(error.OpenFailed, Runtime.open("/nonexistent/libcangjie-runtime.so"));
}

test "缺失符号返回明确错误" {
    // libc 一定有，且一定没有 CJ Runtime 的入口符号。
    try std.testing.expectError(error.MissingInitCJRuntime, Runtime.open("libc.so.6"));
}

test "运行时参数取参考实现的常量" {
    const params: RuntimeParam = .{};
    try std.testing.expectEqual(@as(usize, 64), params.heapParam.regionSize);
    try std.testing.expectEqual(@as(usize, 1024 * 1024), params.heapParam.heapSize);
    try std.testing.expectEqual(@as(usize, 64 * 1024), params.coParam.thStackSize);
    try std.testing.expectEqual(@as(usize, 4 * 1024), params.coParam.coStackSize);
    try std.testing.expectEqual(@as(u32, 24), params.coParam.processorNum);
    try std.testing.expectEqual(@as(i32, 7), params.logParam.logLevel);
    try std.testing.expectEqual(@as(i32, 8), params.gcParam.gcThreads);
    try std.testing.expectEqual(@as(u64, 150), params.gcParam.gcInterval);
}

test "环境变量大小按编译器规则解析" {
    const t = std.testing;
    try t.expectEqual(@as(?usize, 16), parseSizeFromEnv("16kb"));
    try t.expectEqual(@as(?usize, 16), parseSizeFromEnv("16KB"));
    try t.expectEqual(@as(?usize, 4096), parseSizeFromEnv("4mb"));
    try t.expectEqual(@as(?usize, 1024 * 1024), parseSizeFromEnv("1gb"));
    // 空格被删除。
    try t.expectEqual(@as(?usize, 512), parseSizeFromEnv(" 512 kb "));
    // 数字之后的其它字符与 `std::stoi` 一样被忽略。
    try t.expectEqual(@as(?usize, 12), parseSizeFromEnv("12ab kb"));
    // 非正数返回 0，交给区间检查回退默认值。
    try t.expectEqual(@as(?usize, 0), parseSizeFromEnv("0kb"));
    try t.expectEqual(@as(?usize, 0), parseSizeFromEnv("-1kb"));
    // 缺少单位、单位非法、没有数字、超出 int 范围都按非法处理。
    try t.expectEqual(@as(?usize, null), parseSizeFromEnv("16"));
    try t.expectEqual(@as(?usize, null), parseSizeFromEnv("16xx"));
    try t.expectEqual(@as(?usize, null), parseSizeFromEnv("kb"));
    try t.expectEqual(@as(?usize, null), parseSizeFromEnv("-kb"));
    try t.expectEqual(@as(?usize, null), parseSizeFromEnv("99999999999999999999gb"));
}

test "堆与栈环境变量越界时回退默认值" {
    const t = std.testing;
    // 缺失时取默认值。
    try t.expectEqual(heap_size_default, heapSizeFromEnv(null));
    try t.expectEqual(co_stack_size_default, stackSizeFromEnv(null));
    // 合法值。
    try t.expectEqual(@as(usize, 16 * 1024), heapSizeFromEnv("16mb"));
    try t.expectEqual(@as(usize, 128), stackSizeFromEnv("128kb"));
    // 堆小于 4MB 与栈越界都回退默认值。
    try t.expectEqual(heap_size_default, heapSizeFromEnv("3mb"));
    try t.expectEqual(heap_size_default, heapSizeFromEnv("oops"));
    try t.expectEqual(co_stack_size_default, stackSizeFromEnv("32kb"));
    try t.expectEqual(co_stack_size_default, stackSizeFromEnv("2gb"));
}

test "paramFromEnv 只用环境变量覆盖堆与栈" {
    var env = std.process.Environ.Map.init(std.testing.allocator);
    defer env.deinit();
    try env.put(env_heap_size, "16MB");
    try env.put(env_stack_size, "128kb");
    const param = paramFromEnv(&env);
    try std.testing.expectEqual(@as(usize, 16 * 1024), param.heapParam.heapSize);
    try std.testing.expectEqual(@as(usize, 128), param.coParam.coStackSize);
    // 其它字段保持默认值。
    try std.testing.expectEqual(@as(usize, 64), param.heapParam.regionSize);
    try std.testing.expectEqual(@as(usize, 64 * 1024), param.coParam.thStackSize);
    try std.testing.expectEqual(@as(u32, 24), param.coParam.processorNum);
}
