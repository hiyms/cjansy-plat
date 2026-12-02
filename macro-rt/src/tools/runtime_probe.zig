// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! worker 侧诊断工具：加载 CJ Runtime 与宏包，单独执行宏包的全局初始化函数。
//!
//! 用来区分「运行时/任务调度问题」与「会话协议问题」：init 正常完成而会话失败，说明问题在
//! `session.zig`；init 等不到完成，说明 `RunCJTask` 的用法与编译器不一致（编译器把
//! `ResetNotify` 传进去、用条件变量等回调，不调用 `GetTaskRetWithTimeout`）。
//!
//! 用法：`runtime-probe --runtime-lib PATH --macro-lib PATH --init-symbol NAME`

const std = @import("std");
const core = @import("macro-rt-core");

/// 入口。
pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const argv = try init.minimal.args.toSlice(init.arena.allocator());
    var runtime_lib: []const u8 = "";
    var macro_lib: []const u8 = "";
    var init_symbol: []const u8 = "";
    var index: usize = 1;
    while (index < argv.len) : (index += 1) {
        if (std.mem.eql(u8, argv[index], "--runtime-lib")) {
            index += 1;
            runtime_lib = argv[index];
        } else if (std.mem.eql(u8, argv[index], "--macro-lib")) {
            index += 1;
            macro_lib = argv[index];
        } else if (std.mem.eql(u8, argv[index], "--init-symbol")) {
            index += 1;
            init_symbol = argv[index];
        } else return error.UnknownArgument;
    }
    if (runtime_lib.len == 0 or macro_lib.len == 0 or init_symbol.len == 0) return error.MissingArgument;
    _ = gpa;

    var runtime = try core.cj_runtime.Runtime.open(runtime_lib);
    defer runtime.deinit();
    // 与 worker 相同的 `InitCJRuntime` 参数：`cjHeapSize`/`cjStackSize` 可覆盖堆与栈。
    const params = core.cj_runtime.paramFromEnv(init.environ_map);
    try runtime.initialize(&params);
    std.debug.print("runtime initialized\n", .{});

    if (std.mem.eql(u8, init_symbol, "--self-test")) {
        try selfTest(&runtime);
        return;
    }

    var lib = std.DynLib.open(macro_lib) catch return error.MacroLibOpenFailed;
    defer lib.close();
    const table = lib.lookup(*core.hooks.Hooks, "macro_shim_hooks") orelse return error.MissingHooks;
    table.* = core.hooks.bound();
    std.debug.print("hooks bound\n", .{});

    const reset = lib.lookup(*const anyopaque, try init_symbol_z(init_symbol)) orelse return error.MissingInit;
    const func: core.cj_runtime.TaskFunc = @ptrCast(reset);
    core.cj_runtime.runGlobalInit(&runtime, func, 30_000) catch |err| {
        std.debug.print("global init failed: {s}\n", .{@errorName(err)});
        return err;
    };
    std.debug.print("global init done\n", .{});
}

/// 自检：让运行时调度一个普通 C 函数，验证任务机制本身可用。
fn selfTest(runtime: *core.cj_runtime.Runtime) !void {
    const func: core.cj_runtime.TaskFunc = struct {
        fn run(arg: ?*anyopaque) callconv(.c) ?*anyopaque {
            const flag: *bool = @ptrCast(@alignCast(arg orelse return null));
            flag.* = true;
            return null;
        }
    }.run;
    var ran = false;
    const ret = core.cj_runtime.Waiter.run(runtime, func, &ran, 2_000) catch |err| {
        std.debug.print("self-test task failed: {s} ran={}\n", .{ @errorName(err), ran });
        return err;
    };
    std.debug.print("self-test done: ret={?*} ran={}\n", .{ ret, ran });
}

/// 把配置的符号名转成以 null 结尾的切片；名字很短，固定缓冲区足够。
fn init_symbol_z(name: []const u8) error{NameTooLong}![:0]const u8 {
    const buffer = struct {
        var storage: [128]u8 = undefined;
    };
    if (name.len + 1 > buffer.storage.len) return error.NameTooLong;
    @memcpy(buffer.storage[0..name.len], name);
    buffer.storage[name.len] = 0;
    return buffer.storage[0..name.len :0];
}
