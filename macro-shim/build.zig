// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

const std = @import("std");

/// 构建 `libcangjie-std-astFFI.a` 转发归档、单元测试与归档断言，并在提供 SDK 路径时
/// 重建 `libcangjie-std-ast.so`（替换 SDK 动态库中的 FFI 实现）。
///
/// 归档按 PIC 编译、不链接 libc，因为它的内容会进入共享库；模块不依赖任何其它
/// 仓库内模块，也不引用任何外部符号。
///
/// - `zig build test`：单元测试，并连带执行归档断言。
/// - `zig build assert`：对归档执行 `nm` 断言，仅在 Linux 目标上可用。
/// - `zig build relink -Dcangjie-sdk=<SDK 根目录>`：把 SDK 的 `libcangjie-std-ast.a`
///   与本归档重链接成 `libcangjie-std-ast.so`，宏包以 `-L<该产物目录>` 编译即可。
pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const mod = b.addModule("macro-shim", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .pic = true,
        .link_libc = false,
    });

    // `std.ast` 的 C ABI 单一来源（钩子表布局、`CJ_*` 签名、布局版本号）。`macro-rt` 以
    // `ffi-abi` 导入同一份定义，两侧不再各抄一份钩子表。
    _ = b.addModule("ffi-abi", .{
        .root_source_file = b.path("src/ffi_abi.zig"),
        .target = target,
        .optimize = optimize,
    });

    const lib = b.addLibrary(.{
        .name = "cangjie-std-astFFI",
        .linkage = .static,
        .root_module = mod,
    });
    b.installArtifact(lib);

    const mod_tests = b.addTest(.{
        .root_module = mod,
    });
    const run_mod_tests = b.addRunArtifact(mod_tests);

    const test_step = b.step("test", "运行转发层单元测试与归档断言");
    test_step.dependOn(&run_mod_tests.step);

    const assert_step = b.step("assert", "断言归档不含未定义符号且导出符号集合正确");
    if (target.result.os.tag == .linux) {
        const check_archive = b.addExecutable(.{
            .name = "check-shim-archive",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/tool/check_archive.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "macro-shim", .module = mod },
                },
            }),
        });
        const run_check = b.addRunArtifact(check_archive);
        run_check.addArtifactArg(lib);
        assert_step.dependOn(&run_check.step);
    }

    test_step.dependOn(assert_step);

    // 重建 `libcangjie-std-ast.so`：cjc 对共享库始终动态链接 std-ast，且 SDK 的 .so
    // 已把 FFI 实现隐藏，因此拦截点只能是替换这个 .so。链接材料全部来自 SDK，
    // 本仓库只提供 `CJ_*` 转发层。
    const relink_step = b.step("relink", "重建 libcangjie-std-ast.so（需要 -Dcangjie-sdk）");
    const sdk_root = b.option([]const u8, "cangjie-sdk", "Cangjie SDK 根目录（含 bin/cjc）");
    const runtime_lib = b.option([]const u8, "cangjie-runtime-lib", "Cangjie 运行时库目录，默认为 <SDK>/runtime/lib/linux_x86_64_cjnative");
    if (target.result.os.tag == .linux) {
        if (sdk_root) |sdk| {
            const lib_dir = b.fmt("{s}/lib/linux_x86_64_cjnative", .{sdk});
            const rt_dir = runtime_lib orelse b.fmt("{s}/runtime/lib/linux_x86_64_cjnative", .{sdk});

            const relink = b.addSystemCommand(&.{
                "cc",
                "-shared",
                "-o",
            });
            const out = relink.addOutputFileArg("libcangjie-std-ast.so");
            relink.addArg(b.pathJoin(&.{ lib_dir, "cjstart.o" }));
            relink.addArgs(&.{"-Wl,--whole-archive"});
            relink.addArg(b.pathJoin(&.{ lib_dir, "libcangjie-std-ast.a" }));
            relink.addFileArg(lib.getEmittedBin());
            relink.addArgs(&.{"-Wl,--no-whole-archive"});
            relink.addArgs(&.{"-Wl,-rpath,$ORIGIN"});
            // 与 SDK 的 `libcangjie-std-ast.so` 同名 SONAME：`LD_PRELOAD` 先行加载后，
            // SDK 自带宏包的 NEEDED 按 SONAME 命中本产物，不再加载 SDK 副本。
            relink.addArgs(&.{"-Wl,-soname,libcangjie-std-ast.so"});
            relink.addArgs(&.{ "-T", b.pathJoin(&.{ lib_dir, "cjld.shared.lds" }) });
            relink.addArgs(&.{ "-L", rt_dir, "-L", lib_dir });
            relink.addArgs(&.{
                "-lcangjie-std-core",
                "-lcangjie-std-collection",
                "-lcangjie-std-sort",
                "-lcangjie-runtime",
                "-lboundscheck",
                "-lstdc++",
                "-lgcc_s",
                "-lm",
                "-lc",
            });
            const install = b.addInstallFile(out, "lib/libcangjie-std-ast.so");
            relink_step.dependOn(&install.step);
        }
    }
}
