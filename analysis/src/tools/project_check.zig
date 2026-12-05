// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 包级检查工具：按目录登记仓颉源码，跑解析、消解、类型检查与宏展开，打印诊断。
//!
//! 依赖包（如标准库源码）用 `--external` 登记为只读文件，被检查包用 `--root` 登记为工作区
//! 文件。`--macro-lib` 提供宏包动态库时通过 `analysis_macro` 走真实 worker 展开；不提供时
//! 宏调用保持未展开并各自产生诊断。
//!
//! 退出码为被检查文件里的 error 诊断条数的截断值（0 或 1）。

const std = @import("std");
const common = @import("common");
const analysis = @import("analysis");
const native = @import("analysis_macro");

const Io = std.Io;

const usage =
    \\用法: project_check --root <目录> [选项]
    \\
    \\  --root <目录>       被检查包源码目录，可重复
    \\  --external <目录>   依赖包源码目录，登记为只读文件，可重复
    \\  --macro-lib <名称=路径>  宏包全名到动态库的映射，可重复
    \\  --runtime-lib <路径>     CJ Runtime 动态库
    \\  --worker <路径>          macro-rt-worker 可执行文件
    \\  --only <子串>            只对路径含该子串的文件跑诊断，可重复
    \\  --exclude <子串>         跳过路径含该子串的文件（不再登记），可重复
    \\  --max-err <n>            最多打印的 error 诊断条数，默认 200
    \\  --features <列表>        启用的 feature，逗号分隔，整份列表替代默认表
    \\
;

const Options = struct {
    roots: std.ArrayListUnmanaged([]const u8) = .empty,
    externals: std.ArrayListUnmanaged([]const u8) = .empty,
    macro_libs: std.ArrayListUnmanaged(native.MacroLibEntry) = .empty,
    runtime_lib: ?[]const u8 = null,
    worker: ?[]const u8 = null,
    only: std.ArrayListUnmanaged([]const u8) = .empty,
    exclude: std.ArrayListUnmanaged([]const u8) = .empty,
    max_err: usize = 200,
    /// 原始 feature 启用表文本（逗号分隔）；为 `null` 时使用默认表。
    features: ?[]const u8 = null,
};

const Collected = struct {
    path: []const u8,
    fid: common.FileId,
};

/// 诊断来源的阶段名，用于对齐工具链的输出习惯。
fn phaseName(source: common.DiagnosticSource) []const u8 {
    return switch (source) {
        .lexer => "lexer",
        .parser => "parser",
        .name_res => "name_res",
        .typeck => "typeck",
        .linter => |name| name,
    };
}

/// 严重程度名称。
fn sevName(sev: common.Severity) []const u8 {
    return switch (sev) {
        .err => "err",
        .warning => "warn",
        .info => "info",
        .hint => "hint",
    };
}

/// 把可能相对的目录解析成绝对路径。
fn absoluteDir(gpa: std.mem.Allocator, io: Io, dir_path: []const u8) ![]const u8 {
    if (std.fs.path.isAbsolute(dir_path)) return gpa.dupe(u8, dir_path);
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try Io.Dir.cwd().realPath(io, &cwd_buf);
    return std.fs.path.resolveAlloc(gpa, &.{ cwd_buf[0..n], dir_path });
}

/// 收集 `dir_path` 下全部 `.cj` 文件的绝对路径。
fn collectSources(gpa: std.mem.Allocator, io: Io, dir_path: []const u8) ![]const []const u8 {
    var dir = try Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true });
    defer dir.close(io);

    var walker = try dir.walk(gpa);
    defer walker.deinit();

    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer {
        for (out.items) |item| gpa.free(item);
        out.deinit(gpa);
    }
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.basename, ".cj")) continue;
        const full = try std.fs.path.resolveAlloc(gpa, &.{ dir_path, entry.path });
        try out.append(gpa, full);
    }
    std.mem.sort([]const u8, out.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);
    return out.toOwnedSlice(gpa);
}

/// 解析 `名称=路径` 形式的宏包映射。
fn parseMacroLib(gpa: std.mem.Allocator, spec: []const u8) !native.MacroLibEntry {
    const eq = std.mem.indexOfScalar(u8, spec, '=') orelse return error.MalformedMacroLib;
    if (eq == 0 or eq + 1 == spec.len) return error.MalformedMacroLib;
    return .{
        .package = try gpa.dupe(u8, spec[0..eq]),
        .path = try gpa.dupe(u8, spec[eq + 1 ..]),
    };
}

/// 解析命令行。
fn parseArgs(gpa: std.mem.Allocator, io: Io, args: anytype) !Options {
    var opts: Options = .{};
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            try Io.File.stdout().writeStreamingAll(io, usage);
            std.process.exit(0);
        } else if (std.mem.eql(u8, arg, "--root")) {
            const value = args.next() orelse return error.MissingValue;
            try opts.roots.append(gpa, try gpa.dupe(u8, value));
        } else if (std.mem.eql(u8, arg, "--external")) {
            const value = args.next() orelse return error.MissingValue;
            try opts.externals.append(gpa, try gpa.dupe(u8, value));
        } else if (std.mem.eql(u8, arg, "--macro-lib")) {
            const value = args.next() orelse return error.MissingValue;
            try opts.macro_libs.append(gpa, try parseMacroLib(gpa, value));
        } else if (std.mem.eql(u8, arg, "--runtime-lib")) {
            opts.runtime_lib = try gpa.dupe(u8, args.next() orelse return error.MissingValue);
        } else if (std.mem.eql(u8, arg, "--worker")) {
            opts.worker = try gpa.dupe(u8, args.next() orelse return error.MissingValue);
        } else if (std.mem.eql(u8, arg, "--exclude")) {
            const value = args.next() orelse return error.MissingValue;
            try opts.exclude.append(gpa, try gpa.dupe(u8, value));
        } else if (std.mem.eql(u8, arg, "--only")) {
            const value = args.next() orelse return error.MissingValue;
            try opts.only.append(gpa, try gpa.dupe(u8, value));
        } else if (std.mem.eql(u8, arg, "--max-err")) {
            const value = args.next() orelse return error.MissingValue;
            opts.max_err = try std.fmt.parseInt(usize, value, 10);
        } else if (std.mem.eql(u8, arg, "--features")) {
            const value = args.next() orelse return error.MissingValue;
            opts.features = try gpa.dupe(u8, value);
        } else {
            std.debug.print("未知参数: {s}\n{s}", .{ arg, usage });
            return error.UnknownArgument;
        }
    }
    if (opts.roots.items.len == 0) return error.MissingRoot;
    return opts;
}

pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const io = init.io;

    // 路径、源码文本与命令行字符串都被 Database 借用，整个运行期不释放。
    var run_arena = std.heap.ArenaAllocator.init(gpa);
    defer run_arena.deinit();
    const run = run_arena.allocator();

    var args = try init.minimal.args.iterateAllocator(run);
    _ = args.next();
    const opts = try parseArgs(run, io, &args);

    var feature_set: ?common.features.FeatureSet = null;
    if (opts.features) |list| {
        const outcome = common.features.resolveList(list);
        feature_set = switch (outcome) {
            .ok => |set| set,
            .invalid_ref, .failure => {
                var message: Io.Writer.Allocating = .init(gpa);
                defer message.deinit();
                try common.features.writeOutcomeMessage(outcome, &message.writer);
                std.debug.print("error: {s}\n", .{message.written()});
                return 1;
            },
        };
    }

    var macro_native: ?*native.Native = null;
    var db_config: analysis.DatabaseConfig = .{};
    db_config.features = feature_set;
    if (opts.macro_libs.items.len > 0) {
        const runtime_lib = opts.runtime_lib orelse return error.MissingRuntimeLib;
        const worker = opts.worker orelse return error.MissingWorker;
        macro_native = try native.Native.init(gpa, .{
            .runtime_lib = runtime_lib,
            .worker_exe = worker,
            .macro_libs = opts.macro_libs.items,
            .features = feature_set,
        });
        db_config.macro = macro_native.?.asProvider();
    }
    defer if (macro_native) |n| n.deinit();

    var db = try analysis.Database.init(gpa, db_config);
    defer db.deinit();

    // 依赖包先登记：包级消解要在被检查包构建前就能看到它们。
    for (opts.externals.items) |raw_dir| {
        const dir_path = try absoluteDir(run, io, raw_dir);
        const paths = try collectSources(run, io, dir_path);
        for (paths) |path| {
            const text = try Io.Dir.cwd().readFileAlloc(io, path, run, .limited(64 * 1024 * 1024));
            _ = try db.addExternalFile(path, text, .{});
        }
    }

    var targets: std.ArrayListUnmanaged(Collected) = .empty;
    for (opts.roots.items) |raw_dir| {
        const dir_path = try absoluteDir(run, io, raw_dir);
        const paths = try collectSources(run, io, dir_path);
        for (paths) |path| {
            if (excluded(opts.exclude.items, path)) continue;
            const text = try Io.Dir.cwd().readFileAlloc(io, path, run, .limited(64 * 1024 * 1024));
            const fid = try db.addWorkspaceFile(path, text, .{});
            try targets.append(run, .{ .path = path, .fid = fid });
        }
    }

    var total: usize = 0;
    var err_total: usize = 0;
    var printed_err: usize = 0;
    for (targets.items) |target| {
        if (!selected(opts.only.items, target.path)) continue;
        const diags = try analysis.queries.allDiagnostics(&db, gpa, target.fid);
        defer gpa.free(diags);
        for (diags) |diag| {
            if (diag.severity != .err and diag.severity != .warning) continue;
            total += 1;
            if (diag.severity == .err) {
                err_total += 1;
                if (printed_err >= opts.max_err) continue;
                printed_err += 1;
            }
            // `db.positionOf` 返回 0 基行列；`路径:行:列` 按编辑器与工具链的 1 基习惯输出。
            // 换算失败时打 `0:0` 表示位置未知。
            const offset_pos = db.positionOf(target.fid, diag.range.start) catch null;
            std.debug.print("{s}:{d}:{d}: {s} [{s}] {s}\n", .{
                target.path,
                if (offset_pos) |pos| @as(u32, pos.line + 1) else 0,
                if (offset_pos) |pos| @as(u32, pos.column + 1) else 0,
                sevName(diag.severity),
                phaseName(diag.source),
                diag.message,
            });
        }
    }

    // 合成源：打印每个展开产物的字数与首行，用于确认宏确实产出了内容。
    var expanded: usize = 0;
    var it = db.source.iterator();
    while (it.next()) |entry| {
        const origin = db.source.expansionOrigin(entry.id) orelse continue;
        if (!isTarget(targets.items, origin.file)) continue;
        const text = db.source.content(entry.id) catch continue;
        expanded += 1;
        const head_end = std.mem.indexOfScalar(u8, text, '\n') orelse text.len;
        std.debug.print("EXPAND {s} bytes={d} head={s}\n", .{ targetPath(targets.items, origin.file), text.len, text[0..head_end] });
    }

    std.debug.print(
        "SUMMARY files={d} err={d} warn={d} expansions={d}\n",
        .{ targets.items.len, err_total, total - err_total, expanded },
    );
    return if (err_total == 0) 0 else 1;
}

/// 路径是否命中排除列表。
fn excluded(filters: []const []const u8, path: []const u8) bool {
    for (filters) |filter| {
        if (std.mem.indexOf(u8, path, filter) != null) return true;
    }
    return false;
}

/// 路径是否命中 `--only` 过滤；未指定时全部命中。
fn selected(filters: []const []const u8, path: []const u8) bool {
    if (filters.len == 0) return true;
    for (filters) |filter| {
        if (std.mem.indexOf(u8, path, filter) != null) return true;
    }
    return false;
}

/// 文件是否属于被检查集合。
fn isTarget(targets: []const Collected, fid: common.FileId) bool {
    for (targets) |t| {
        if (common.FileId.eql(t.fid, fid)) return true;
    }
    return false;
}

/// 被检查文件对应的路径。
fn targetPath(targets: []const Collected, fid: common.FileId) []const u8 {
    for (targets) |t| {
        if (common.FileId.eql(t.fid, fid)) return t.path;
    }
    return "<unknown>";
}
