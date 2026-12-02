// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

const std = @import("std");

/// 构建 `macro-rt` 库模块、`macro-rt-worker` 可执行文件与单元测试。
///
/// `macro-rt` 主进程侧在 Linux 上不链接 libc，worker 需要 `dlopen` 与 CJ Runtime，
/// 因此两者共用 `macro-rt-core` 私有模块，各自设置链接选项。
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
    // vendored 的 flatbuffers 生成器与运行时，作为正常依赖引用（不再用 `b.path("../zfbs/...")`）。
    const zfbs_dep = b.dependency("zfbs", .{
        .target = target,
        .optimize = optimize,
    });
    // `macro-shim` 只提供 ABI 定义模块（钩子表布局、`CJ_*` 签名、布局版本号），
    // 转发层产物作为依赖的安装步骤并不参与本仓库构建。
    const macro_shim_dep = b.dependency("macro_shim", .{
        .target = target,
        .optimize = optimize,
    });

    const common_mod = common_dep.module("common");
    const frontend_mod = frontend_dep.module("frontend");

    // 内置的 flatbuffers 运行时（`zfbs/src/flatbuffers.zig`），由 `src/ast/gen/StdAstFormat.zig` 使用。
    const flatbuffers_mod = zfbs_dep.module("flatbuffers");

    // `std.ast` 的 C ABI 定义：`src/hooks.zig` 从这里取 `ParseRes`、`Hooks` 与布局版本号。
    const ffi_abi_mod = macro_shim_dep.module("ffi-abi");

    const core = b.createModule(.{
        .root_source_file = b.path("src/core.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "common", .module = common_mod },
            .{ .name = "frontend", .module = frontend_mod },
            .{ .name = "flatbuffers", .module = flatbuffers_mod },
            .{ .name = "ffi-abi", .module = ffi_abi_mod },
        },
    });

    // `schema/StdAstFormat.fbs` 在模块根（`src/`）之外，`@embedFile` 不能跨越这个边界，
    // 因此用匿名导入把文件暴露给 `src/ast/schema.zig` 的摘要测试。
    addSchemaImport(core);

    // 命令行工具与绑定生成步骤：`gen-ast` 写源码树，`gen-check` 只比对。
    addGenerateStep(b, zfbs_dep);
    addGenCheckStep(b, zfbs_dep);

    // Linux 主进程侧不链接 libc：进程创建、通道与等待全部走系统调用。
    const main_no_libc = target.result.os.tag == .linux;
    const mod = b.addModule("macro-rt", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = if (main_no_libc) false else null,
        .imports = &.{
            .{ .name = "macro-rt-core", .module = core },
            .{ .name = "common", .module = common_mod },
            .{ .name = "frontend", .module = frontend_mod },
        },
    });

    // 测试目标单独建一份模块实例并链接 libc：`CJ_*` 钩子的返回值必须由 libc `malloc` 分配，
    // 主进程侧模块本身仍按平台决定是否链接 libc。匿名导入也要在这份实例上重注册。
    const core_tests_mod = b.createModule(.{
        .root_source_file = b.path("src/core.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "common", .module = common_mod },
            .{ .name = "frontend", .module = frontend_mod },
            .{ .name = "flatbuffers", .module = flatbuffers_mod },
            .{ .name = "ffi-abi", .module = ffi_abi_mod },
        },
    });
    addSchemaImport(core_tests_mod);
    const core_tests = b.addTest(.{ .root_module = core_tests_mod });
    const run_core_tests = b.addRunArtifact(core_tests);

    const mod_tests = b.addTest(.{
        .root_module = mod,
    });
    const run_mod_tests = b.addRunArtifact(mod_tests);

    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&run_core_tests.step);
    test_step.dependOn(&run_mod_tests.step);

    const check_obj = b.addObject(.{
        .name = "macro_rt_check",
        .root_module = mod,
    });
    const check_step = b.step("check", "Compile-check macro-rt module");
    check_step.dependOn(&check_obj.step);

    const ast_dump = b.addExecutable(.{
        .name = "ast-dump",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tools/ast_dump.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "macro-rt-core", .module = core },
                .{ .name = "common", .module = common_mod },
                .{ .name = "frontend", .module = frontend_mod },
            },
        }),
    });
    b.installArtifact(ast_dump);

    // 端到端展开探针：对单个宏调用启动真实 worker 与真实宏包，打印产物。
    const expand_probe = b.addExecutable(.{
        .name = "expand-probe",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tools/expand_probe.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "macro-rt-core", .module = core },
                .{ .name = "common", .module = common_mod },
                .{ .name = "frontend", .module = frontend_mod },
            },
        }),
    });
    b.installArtifact(expand_probe);

    // 运行时诊断：单独执行宏包全局初始化，区分调度问题与会话问题。
    const runtime_probe = b.addExecutable(.{
        .name = "runtime-probe",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tools/runtime_probe.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "macro-rt-core", .module = core },
                .{ .name = "common", .module = common_mod },
            },
        }),
    });
    b.installArtifact(runtime_probe);
    // worker 需要 `dlopen` 与 CJ Runtime，因此单独建模块并链接 libc；主进程侧的 `macro-rt`
    // 模块保持 Linux 上不链接 libc。
    const worker_mod = b.createModule(.{
        .root_source_file = b.path("src/worker/main.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "macro-rt-core", .module = core },
            .{ .name = "common", .module = common_mod },
            .{ .name = "frontend", .module = frontend_mod },
        },
    });

    const worker = b.addExecutable(.{
        .name = "macro-rt-worker",
        .root_module = worker_mod,
    });
    b.installArtifact(worker);

    // 引擎冒烟测试：用真实的 worker 验证进程创建、握手与会话帧链路。
    // 需要 CJ Runtime 动态库路径：`zig build smoke -Druntime-lib=PATH`。
    const smoke = b.addExecutable(.{
        .name = "engine-smoke",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tools/engine_smoke.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "macro-rt-core", .module = core },
                .{ .name = "common", .module = common_mod },
            },
        }),
    });
    const run_smoke = b.addRunArtifact(smoke);
    run_smoke.addArtifactArg(worker);
    run_smoke.addArg(b.option([]const u8, "runtime-lib", "CJ Runtime 动态库路径") orelse "");
    const smoke_step = b.step("smoke", "Run engine smoke test against macro-rt-worker");
    smoke_step.dependOn(&run_smoke.step);
    // 让 `check` 也编译进程创建与调度代码：模块入口的惰性分析不会触及它们。
    check_step.dependOn(&smoke.step);
    // worker 侧（钩子、片段解析、会话驱动）的单元测试与 `macro-rt-core` 分开，因为 `CJ_*`
    // 钩子的返回值必须由 libc `malloc` 分配。
    const worker_tests = b.addTest(.{
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/worker/main.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "macro-rt-core", .module = core },
                .{ .name = "common", .module = common_mod },
                .{ .name = "frontend", .module = frontend_mod },
            },
        }),
    });
    const run_worker_tests = b.addRunArtifact(worker_tests);
    test_step.dependOn(&run_worker_tests.step);

    // 协议夹具进程：只用于引擎集成检查，不安装到常规产物中。
    const fixture_mod = b.createModule(.{
        .root_source_file = b.path("src/tools/fixture_worker.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "macro-rt-core", .module = core },
            .{ .name = "common", .module = common_mod },
        },
    });
    const fixture = b.addExecutable(.{
        .name = "fixture-worker",
        .root_module = fixture_mod,
    });

    // 引擎集成检查：用夹具进程验证串行/并行 worker 数量、会话归属、崩溃重试、取消与取票。
    const integration = b.addExecutable(.{
        .name = "engine-integration",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/tests/engine_integration.zig"),
            .target = target,
            .optimize = optimize,
            .link_libc = true,
            .imports = &.{
                .{ .name = "macro-rt-core", .module = core },
                .{ .name = "common", .module = common_mod },
            },
        }),
    });
    const run_integration = b.addRunArtifact(integration);
    run_integration.addArtifactArg(fixture);
    if (target.result.os.tag == .linux) {
        test_step.dependOn(&run_integration.step);
    }
    check_step.dependOn(&integration.step);
    check_step.dependOn(&fixture.step);
}

/// 把 `schema/StdAstFormat.fbs` 以匿名导入 `StdAstFormat.fbs` 挂到模块上。
///
/// schema 在模块根（`src/`）之外，`@embedFile` 不能跨越模块边界；
/// `src/ast/schema.zig` 的摘要测试靠这个导入在编译期拿到 `.fbs` 内容。
fn addSchemaImport(mod: *std.Build.Module) void {
    mod.addAnonymousImport("StdAstFormat.fbs", .{
        .root_source_file = mod.owner.path("schema/StdAstFormat.fbs"),
    });
}

/// 由 `schema/StdAstFormat.fbs` 生成的四个文件。
const Generated = struct {
    /// 经过 `zig fmt` 的 Zig 绑定。
    bindings: std.Build.LazyPath,
    /// `parse` 的产物（`types.Schema` 的 zon 序列化），`bindings` 从这里生成。
    zon: std.Build.LazyPath,
    /// `sha256sum` 的输出，可用 `sha256sum -c` 复核。
    sha256: std.Build.LazyPath,
    /// `pub const sha256 = "<hex>";`，供单元测试在编译期比对。
    digest: std.Build.LazyPath,
};

/// 跑完整条生成链路：`flatc` 产出 `.bfbs` → `zfbs-parse` 产出 `.zon` →
/// `zfbs-generate` 产出绑定 → `zig fmt` 规范化，同时计算 schema 摘要。
///
/// 全程写入构建缓存，不碰源码树；调用方决定是拷回源码（`gen-ast`）还是只比对（`gen-check`）。
fn generateBindings(b: *std.Build, zfbs: *std.Build.Dependency) Generated {
    const flatc = b.addSystemCommand(&.{ "flatc", "-b", "--schema", "--bfbs-comments", "--bfbs-builtins" });
    flatc.addArg("-o");
    const bfbs_dir = flatc.addOutputDirectoryArg("bfbs");
    flatc.addFileArg(b.path("schema/StdAstFormat.fbs"));
    const bfbs = bfbs_dir.path(b, "StdAstFormat.bfbs");

    const parse = b.addRunArtifact(b.addExecutable(.{ .name = "zfbs-parse", .root_module = zfbs.module("parse") }));
    parse.addFileArg(bfbs);
    const zon = parse.captureStdOut(.{ .basename = "StdAstFormat.zon" });

    const generate = b.addRunArtifact(b.addExecutable(.{ .name = "zfbs-generate", .root_module = zfbs.module("generate") }));
    generate.addFileArg(zon);
    const raw_bindings = generate.captureStdOut(.{ .basename = "StdAstFormat.zig" });

    // 生成器输出的排版不符合 `zig fmt`，统一格式化后再写入源码树，
    // 使 `zig fmt --check src` 无需排除生成目录。
    const format = b.addSystemCommand(&.{ "zig", "fmt", "--stdin" });
    format.setStdIn(.{ .lazy_path = raw_bindings });
    const bindings = format.captureStdOut(.{ .basename = "StdAstFormat.zig" });

    // 记录 schema 摘要，路径写成相对 `macro-rt`，便于检出后用 `sha256sum -c` 复核。
    const hash = b.addSystemCommand(&.{"sha256sum"});
    hash.setCwd(b.path("."));
    hash.addArg("schema/StdAstFormat.fbs");
    hash.addFileInput(b.path("schema/StdAstFormat.fbs"));
    const sha256 = hash.captureStdOut(.{ .basename = "schema.sha256" });

    // `schema_digest.zig` 与 `schema.sha256` 记录同一个摘要：前者是可供单元测试在编译期
    // 比对的 Zig 常量，后者保持 `sha256sum -c` 的复核方式。
    const digest = b.addSystemCommand(&.{"sh"});
    digest.addFileArg(b.path("tests/schema_digest.sh"));
    digest.addFileArg(sha256);
    const digest_source = digest.captureStdOut(.{ .basename = "schema_digest.zig" });

    return .{
        .bindings = bindings,
        .zon = zon,
        .sha256 = sha256,
        .digest = digest_source,
    };
}

/// 注册 `gen-ast` 步骤：把生成物写回 `src/ast/gen/`。
///
/// 只在 schema 变更后才需要运行，默认构建不依赖 flatc。生成物入库：
/// `StdAstFormat.{zig,zon}`、`schema.sha256`（`sha256sum -c` 用）与 `schema_digest.zig`
/// （`pub const sha256 = "<hex>";`，由 `src/ast/schema.zig` 的单元测试与编译期计算的摘要比对）。
fn addGenerateStep(b: *std.Build, zfbs: *std.Build.Dependency) void {
    const generated = generateBindings(b, zfbs);

    const update = b.addUpdateSourceFiles();
    update.addCopyFileToSource(generated.bindings, "src/ast/gen/StdAstFormat.zig");
    update.addCopyFileToSource(generated.zon, "src/ast/gen/StdAstFormat.zon");
    update.addCopyFileToSource(generated.sha256, "src/ast/gen/schema.sha256");
    update.addCopyFileToSource(generated.digest, "src/ast/gen/schema_digest.zig");

    const step = b.step("gen-ast", "由 schema 生成 flatbuffers 绑定");
    step.dependOn(&update.step);
}

/// 注册 `gen-check` 步骤：重新生成绑定到构建缓存，与入库文件逐字节比较，不改写源码。
///
/// 需要 flatc；`test` 步骤不依赖它，因此默认测试在缺少 flatc 的机器上仍可运行。
fn addGenCheckStep(b: *std.Build, zfbs: *std.Build.Dependency) void {
    const generated = generateBindings(b, zfbs);

    const step = b.step("gen-check", "比对入库的生成物与 schema 是否一致");
    step.dependOn(compareWithCheckedIn(b, generated.bindings, "src/ast/gen/StdAstFormat.zig"));
    step.dependOn(compareWithCheckedIn(b, generated.zon, "src/ast/gen/StdAstFormat.zon"));
    step.dependOn(compareWithCheckedIn(b, generated.sha256, "src/ast/gen/schema.sha256"));
    step.dependOn(compareWithCheckedIn(b, generated.digest, "src/ast/gen/schema_digest.zig"));
}

/// 用 `tests/gen_check.sh` 比较生成物与入库文件；不一致时脚本打印 diff 并以非零退出。
fn compareWithCheckedIn(
    b: *std.Build,
    generated: std.Build.LazyPath,
    checked_in: []const u8,
) *std.Build.Step {
    const compare = b.addSystemCommand(&.{"sh"});
    compare.addFileArg(b.path("tests/gen_check.sh"));
    compare.addFileArg(generated);
    compare.addFileArg(b.path(checked_in));
    return &compare.step;
}
