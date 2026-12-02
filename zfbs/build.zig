// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

const std = @import("std");

/// 构建 vendored `zfbs`（flatbuffers schema 绑定生成器）的模块、命令行工具与单元测试。
///
/// 对外暴露三个模块：`flatbuffers`（运行时）、`parse`（`.bfbs` → `.zon`）、
/// `generate`（`.zon` → Zig 绑定），`macro-rt` 直接引用它们。
/// `test` 步骤不需要 flatc：`src/` 的三个模块各自作为测试根运行自己的单元测试，
/// 再加上 `tests/` 里的 golden 测试。
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const flatbuffers_mod = b.addModule("flatbuffers", .{
        .root_source_file = b.path("src/flatbuffers.zig"),
        .target = target,
        .optimize = optimize,
    });

    const parse_mod = b.addModule("parse", .{
        .root_source_file = b.path("src/parse.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "flatbuffers", .module = flatbuffers_mod }},
    });

    const generate_mod = b.addModule("generate", .{
        .root_source_file = b.path("src/generate.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "flatbuffers", .module = flatbuffers_mod }},
    });

    const test_step = b.step("test", "Run zfbs tests");

    // 每个模块单独作为一个测试根：`parse` 与 `generate` 共用 `src/reflection.zig`，
    // 把两者放进同一个编译单元会让该文件同时属于两个模块。golden 测试把 fixture
    // （`tests/golden.zon`、`tests/golden.zig`）放在 `src/` 之外，因此单列一个模块。
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = flatbuffers_mod })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = generate_mod })).step);

    const golden_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/golden_test.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "flatbuffers", .module = flatbuffers_mod },
                .{ .name = "generate", .module = generate_mod },
            },
        }),
    });
    test_step.dependOn(&b.addRunArtifact(golden_tests).step);

    // 命令行入口：`parse` 把 `.bfbs` 转成 `.zon`，`generate` 把 `.zon` 转成 Zig 绑定。
    const parse_exe = b.addExecutable(.{
        .name = "zfbs-parse",
        .root_module = parse_mod,
    });
    b.installArtifact(parse_exe);

    const generate_exe = b.addExecutable(.{
        .name = "zfbs-generate",
        .root_module = generate_mod,
    });
    b.installArtifact(generate_exe);
}
