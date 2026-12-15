// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

const std = @import("std");

/// 构建 `analysis` 语义分析与查询数据库库模块及其单元测试。
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const common_dep = b.dependency("common", .{
        .target = target,
        .optimize = optimize,
    });

    const frontend_dep = b.dependency("frontend", .{
        .target = target,
        .optimize = optimize,
    });

    const cjo_dep = b.dependency("cjo", .{
        .target = target,
        .optimize = optimize,
    });
    const cjo_mod = cjo_dep.module("cjo");

    const mod = b.addModule("analysis", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "common", .module = common_dep.module("common") },
            .{ .name = "frontend", .module = frontend_dep.module("frontend") },
            .{ .name = "cjo", .module = cjo_mod },
        },
    });

    const mod_tests = b.addTest(.{
        .root_module = mod,
    });
    const run_mod_tests = b.addRunArtifact(mod_tests);

    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_mod_tests.step);

    const check_obj = b.addObject(.{
        .name = "analysis_check",
        .root_module = mod,
    });
    const check_step = b.step("check", "Compile-check analysis module (supports wasm32-freestanding)");
    check_step.dependOn(&check_obj.step);

    // 原生适配层：`wasm32-freestanding` 不引入，宏调用在那里保持未展开。
    if (target.result.os.tag != .freestanding) {
        const macro_rt_dep = b.dependency("macro_rt", .{
            .target = target,
            .optimize = optimize,
        });
        const macro_mod = b.addModule("analysis_macro", .{
            .root_source_file = b.path("src/macro/native.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "analysis", .module = mod },
                .{ .name = "common", .module = common_dep.module("common") },
                .{ .name = "frontend", .module = frontend_dep.module("frontend") },
                .{ .name = "macro-rt", .module = macro_rt_dep.module("macro-rt") },
            },
        });

        const macro_tests = b.addTest(.{ .root_module = macro_mod });
        const run_macro_tests = b.addRunArtifact(macro_tests);
        test_step.dependOn(&run_macro_tests.step);

        const macro_check = b.addObject(.{
            .name = "analysis_macro_check",
            .root_module = macro_mod,
        });
        check_step.dependOn(&macro_check.step);

        // 包级检查工具：按目录登记源码，跑完整流水线并打印诊断。
        const tool_mod = b.createModule(.{
            .root_source_file = b.path("src/tools/project_check.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "analysis", .module = mod },
                .{ .name = "analysis_macro", .module = macro_mod },
                .{ .name = "common", .module = common_dep.module("common") },
                .{ .name = "frontend", .module = frontend_dep.module("frontend") },
            },
        });
        const tool = b.addExecutable(.{ .name = "project_check", .root_module = tool_mod });
        tool.root_module.link_libc = true;
        b.installArtifact(tool);

        // 预编译索引生成器：按 manifest 或单包参数写出索引文件。
        const preload_tool_mod = b.createModule(.{
            .root_source_file = b.path("src/tools/gen_preload.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "analysis", .module = mod },
                .{ .name = "analysis_macro", .module = macro_mod },
                .{ .name = "common", .module = common_dep.module("common") },
                .{ .name = "frontend", .module = frontend_dep.module("frontend") },
            },
        });
        const preload_tool = b.addExecutable(.{ .name = "gen_preload", .root_module = preload_tool_mod });
        preload_tool.root_module.link_libc = true;
        b.installArtifact(preload_tool);

        const preload_tool_tests = b.addTest(.{ .root_module = preload_tool_mod });
        const run_preload_tool_tests = b.addRunArtifact(preload_tool_tests);
        test_step.dependOn(&run_preload_tool_tests.step);
    }
}
