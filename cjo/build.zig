// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

const std = @import("std");

/// 构建 `cjo` 解码库模块、绑定生成步骤、查看工具与单元测试。
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const zfbs_dep = b.dependency("zfbs", .{
        .target = target,
        .optimize = optimize,
    });
    const flatbuffers_mod = zfbs_dep.module("flatbuffers");

    const mod = b.addModule("cjo", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "flatbuffers", .module = flatbuffers_mod },
        },
    });

    const test_step = b.step("test", "Run tests");

    const mod_tests = b.addTest(.{ .root_module = mod });
    const run_mod_tests = b.addRunArtifact(mod_tests);
    test_step.dependOn(&run_mod_tests.step);

    const integration_mod = b.createModule(.{
        .root_source_file = b.path("tests/test.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "cjo", .module = mod },
        },
    });
    const integration_tests = b.addTest(.{ .root_module = integration_mod });
    const run_integration_tests = b.addRunArtifact(integration_tests);
    test_step.dependOn(&run_integration_tests.step);

    const check_obj = b.addObject(.{
        .name = "cjo_check",
        .root_module = mod,
    });
    const check_step = b.step("check", "Compile-check cjo module (supports wasm32-freestanding)");
    check_step.dependOn(&check_obj.step);

    addGenerateSteps(b, zfbs_dep);

    const tool_mod = b.createModule(.{
        .root_source_file = b.path("src/tools/cjo_info.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "cjo", .module = mod },
        },
    });
    const tool = b.addExecutable(.{ .name = "cjo_info", .root_module = tool_mod });
    b.installArtifact(tool);
}

const Generated = struct {
    bindings: std.Build.LazyPath,
    zon: std.Build.LazyPath,
};

/// 运行 `flatc` -> `zfbs-parse` -> `zfbs-generate` -> `zig fmt` 生成绑定。
fn generateBindings(b: *std.Build, zfbs: *std.Build.Dependency) Generated {
    const flatc = b.addSystemCommand(&.{ "flatc", "-b", "--schema", "--bfbs-comments", "--bfbs-builtins" });
    flatc.addArg("-o");
    const bfbs_dir = flatc.addOutputDirectoryArg("bfbs");
    flatc.addFileArg(b.path("schema/CjoFormat.fbs"));
    const bfbs = bfbs_dir.path(b, "CjoFormat.bfbs");

    const parse = b.addRunArtifact(b.addExecutable(.{ .name = "zfbs-parse", .root_module = zfbs.module("parse") }));
    parse.addFileArg(bfbs);
    const zon = parse.captureStdOut(.{ .basename = "CjoFormat.zon" });

    const generate = b.addRunArtifact(b.addExecutable(.{ .name = "zfbs-generate", .root_module = zfbs.module("generate") }));
    generate.addFileArg(zon);
    const raw_bindings = generate.captureStdOut(.{ .basename = "CjoFormat.zig" });

    const format = b.addSystemCommand(&.{ "zig", "fmt", "--stdin" });
    format.setStdIn(.{ .lazy_path = raw_bindings });
    const bindings = format.captureStdOut(.{ .basename = "CjoFormat.zig" });

    return .{ .bindings = bindings, .zon = zon };
}

/// 注册 `gen-cjo` 与 `gen-check` 步骤；默认测试不依赖 `flatc`。
fn addGenerateSteps(b: *std.Build, zfbs: *std.Build.Dependency) void {
    const generated = generateBindings(b, zfbs);

    const update = b.addUpdateSourceFiles();
    update.addCopyFileToSource(generated.bindings, "src/gen/CjoFormat.zig");
    update.addCopyFileToSource(generated.zon, "src/gen/CjoFormat.zon");
    const gen_step = b.step("gen-cjo", "由 schema 生成 flatbuffers 绑定");
    gen_step.dependOn(&update.step);

    const check_step = b.step("gen-check", "比对入库的生成物与 schema 是否一致");
    const diff_zig = b.addSystemCommand(&.{ "diff", "-u" });
    diff_zig.addFileArg(generated.bindings);
    diff_zig.addFileArg(b.path("src/gen/CjoFormat.zig"));
    check_step.dependOn(&diff_zig.step);
    const diff_zon = b.addSystemCommand(&.{ "diff", "-u" });
    diff_zon.addFileArg(generated.zon);
    diff_zon.addFileArg(b.path("src/gen/CjoFormat.zon"));
    check_step.dependOn(&diff_zon.step);
}
