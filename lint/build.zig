// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

const std = @import("std");

/// 构建 `lint` 库模块、单元测试与集成回归测试。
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
    const analysis_dep = b.dependency("analysis", .{
        .target = target,
        .optimize = optimize,
    });

    const common_mod = common_dep.module("common");
    const common_io_mod = common_dep.module("common_io");
    const frontend_mod = frontend_dep.module("frontend");
    const analysis_mod = analysis_dep.module("analysis");

    const lint_mod = b.addModule("lint", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "common", .module = common_mod },
            .{ .name = "frontend", .module = frontend_mod },
            .{ .name = "analysis", .module = analysis_mod },
        },
    });

    const test_step = b.step("test", "Run tests");

    const mod_tests = b.addTest(.{
        .root_module = lint_mod,
    });
    const run_mod_tests = b.addRunArtifact(mod_tests);
    test_step.dependOn(&run_mod_tests.step);

    const regression_mod = b.createModule(.{
        .root_source_file = b.path("tests/regression.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "lint", .module = lint_mod },
            .{ .name = "common", .module = common_mod },
        },
    });
    const regression_tests = b.addTest(.{
        .root_module = regression_mod,
    });
    const run_regression_tests = b.addRunArtifact(regression_tests);
    test_step.dependOn(&run_regression_tests.step);

    const integration_mod = b.createModule(.{
        .root_source_file = b.path("tests/integration.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "lint", .module = lint_mod },
            .{ .name = "common", .module = common_mod },
            .{ .name = "frontend", .module = frontend_mod },
            .{ .name = "analysis", .module = analysis_mod },
        },
    });
    const integration_tests = b.addTest(.{
        .root_module = integration_mod,
    });
    const run_integration_tests = b.addRunArtifact(integration_tests);
    test_step.dependOn(&run_integration_tests.step);

    // 包级检查工具：上层工具同时依赖 analysis 与 lint，归属 lint 包以保持依赖方向 analysis <- lint。
    if (target.result.os.tag != .freestanding) {
        const analysis_macro_mod = analysis_dep.module("analysis_macro");
        const project_check_mod = b.createModule(.{
            .root_source_file = b.path("src/tools/project_check.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "analysis", .module = analysis_mod },
                .{ .name = "analysis_macro", .module = analysis_macro_mod },
                .{ .name = "common", .module = common_mod },
                .{ .name = "common_io", .module = common_io_mod },
                .{ .name = "frontend", .module = frontend_mod },
                .{ .name = "lint", .module = lint_mod },
            },
        });
        const project_check = b.addExecutable(.{ .name = "project_check", .root_module = project_check_mod });
        project_check.root_module.link_libc = true;
        b.installArtifact(project_check);

        const project_check_tests = b.addTest(.{ .root_module = project_check_mod });
        const run_project_check_tests = b.addRunArtifact(project_check_tests);
        test_step.dependOn(&run_project_check_tests.step);
    }

    // `check` 入口显式递归引用 `lint` 全部声明，避免 Zig 惰性分析只编译 root.zig 的模块声明而跳过函数体与类型错误。
    const check_mod = b.createModule(.{
        .root_source_file = b.path("src/check.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "lint", .module = lint_mod },
        },
    });
    const check_step = b.step("check", "Compile-check lint module (supports wasm32-freestanding)");
    const lint_check = b.addObject(.{
        .name = "lint_check",
        .root_module = check_mod,
    });
    check_step.dependOn(&lint_check.step);
}
