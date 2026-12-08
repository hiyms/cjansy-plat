// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

const std = @import("std");

/// 构建 `lsp` 基础协议库模块及其单元测试。
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const zigjr_mod = b.addModule("zigjr", .{
        .root_source_file = b.path("vendor/zigjr/src/zigjr.zig"),
        .target = target,
        .optimize = optimize,
    });

    const mod = b.addModule("lsp", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "zigjr", .module = zigjr_mod },
        },
    });

    const mod_tests = b.addTest(.{
        .root_module = mod,
    });
    const run_mod_tests = b.addRunArtifact(mod_tests);

    const check_obj = b.addObject(.{
        .name = "lsp_check",
        .root_module = mod,
    });

    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_mod_tests.step);

    const check_step = b.step("check", "Compile-check lsp module (supports wasm32-freestanding)");
    check_step.dependOn(&check_obj.step);
}
