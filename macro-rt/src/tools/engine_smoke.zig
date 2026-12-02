// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 引擎冒烟测试：拉起真实 `macro-rt-worker`，完成握手与一个会话。
//!
//! 会话请求使用配置中没有的宏包，worker 会回报会话失败；因此该程序验证的是进程创建、
//! 握手校验、会话帧编解码与失败结果构造这条链路。完整语义展开由探针宏包对拍覆盖。
//!
//! `RUNTIME_LIB` 为空时 worker 在 `Runtime.open` 处退出，首帧之前就结束：引擎看到的是握手
//! 阶段失败，因此按崩溃恢复重试一次（多拉起一个 worker 并记一次重试），第二次仍失败才把会话
//! 计为失败。给出真实运行时库时握手成功，只有会话失败。
//!
//! 用法：`engine-smoke WORKER_EXE RUNTIME_LIB`

const std = @import("std");
const common = @import("common");
const core = @import("macro-rt-core");

/// 入口。
pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const argv = try init.minimal.args.toSlice(init.arena.allocator());
    if (argv.len < 3) {
        std.debug.print("用法：engine-smoke WORKER_EXE RUNTIME_LIB\n", .{});
        return error.MissingArgument;
    }
    const worker_exe = argv[1];
    const runtime_lib = argv[2];

    var engine = try core.engine.Engine.init(gpa, .{
        .runtime_lib = runtime_lib,
        .worker_exe = worker_exe,
        .macro_libs = &.{},
        .expand_mode = .serial,
        .toolchain_version = "smoke",
    });
    defer engine.deinit();

    const input_tokens = [_]core.types.WireToken{
        .{ .tag = .identifier, .value = "Demo" },
    };
    const result = try engine.expandBlocking(gpa, .{
        .file_id = 1,
        .root = .{
            .name = "org::demo.Demo",
            .package = "org::demo",
            .range = .{ .start = 0, .end = 12 },
            .ident_range = .{ .start = 1, .end = 5 },
            .has_bang = false,
            .has_paren_input = true,
            .attr_tokens = &.{},
            .input_tokens = &input_tokens,
            .parents = &.{},
            .position = .decl,
            .scope = .top_level,
        },
    });
    defer core.engine.freeResult(gpa, result);

    if (result.calls.len != 1) return error.UnexpectedResult;
    const call = result.calls[0];
    if (call.status != .failed) return error.UnexpectedResult;
    if (result.diagnostics.len != 1) return error.UnexpectedResult;
    if (result.diagnostics[0].file_id != 1) return error.UnexpectedResult;

    const stats = engine.stats();
    // 空运行时库：worker 首帧之前退出，握手阶段失败后重试一次，因此有两个 worker 与一次重试。
    const handshake_failed = runtime_lib.len == 0;
    const expected_spawned: u64 = if (handshake_failed) 2 else 1;
    const expected_retried: u64 = if (handshake_failed) 1 else 0;
    if (stats.workers_spawned != expected_spawned) return error.UnexpectedResult;
    if (stats.sessions_retried != expected_retried) return error.UnexpectedResult;
    if (stats.sessions_failed != 1) return error.UnexpectedResult;

    std.debug.print(
        "engine smoke ok: 失败原因={s} worker 启动={d} 会话失败={d}\n",
        .{ call.reason.?, stats.workers_spawned, stats.sessions_failed },
    );
}
