// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 包级检查工具：按目录登记仓颉源码，执行解析、声明检查、宏展开、名称消解与类型检查，以单一诊断流输出。
//!
//! 依赖包通过 `--external` 或 `--import-path` 登记为只读文件，被检查包用 `--root` 登记为工作区文件。
//! 退出码为是否存在 error 级诊断（0 或 1）。

const std = @import("std");
const common = @import("common");
const analysis = @import("analysis");
const native = @import("analysis_macro");

const Io = std.Io;

const usage =
    \\用法: project_check --root <目录> [选项]
    \\
    \\  --root <目录>                     被检查包源码目录，可重复
    \\  --external <目录>                 依赖包源码目录，登记为只读文件，可重复
    \\  --import-path <目录>              依赖包源码目录（同 --external，并记录模块依赖），可重复
    \\  --module-name <名称>              当前模块名称
    \\  --package <包名>                  目标包全名过滤
    \\  --output-type <exe|staticlib|dylib> 产出形态，默认 exe
    \\  --compile-macro                   宏包编译模式（跳过宏调用展开与 main 检查）
    \\  --cfg <key=value>                 @When 条件编译自定义键，可重复
    \\  --precompiled <文件>              预编译索引文件，作为只读 Provider 挂载，可重复
    \\  --cjo <文件>                     .cjo 依赖文件，作为只读 Provider 挂载，可重复
    \\  --cjo-dir <目录>                 递归收集目录下的 .cjo 依赖文件，可重复
    \\  --macro-lib <名称=路径>           宏包全名到动态库的映射，可重复
    \\  --runtime-lib <路径>              CJ Runtime 动态库
    \\  --worker <路径>                   macro-rt-worker 可执行文件
    \\  --only <子串>                     只对路径含该子串的文件输出诊断，可重复
    \\  --exclude <子串>                  跳过路径含该子串的文件（不再登记），可重复
    \\  --max-err <n>                     最多打印的 error 诊断条数，默认 200
    \\  --error-count-limit <all|n>       最多打印的 error 诊断条数（all 表示不限制）
    \\  --diagnostic-format <text|json>   诊断输出格式，默认 text
    \\  --experimental                    开启实验特性对应的 feature 组（不含 CJMP）
    \\  -g / --debug                      开启调试模式（对应 @When[debug]）
    \\  --no-prelude                      禁用隐式 std.core 预导入
    \\  --entry-file <路径>               入口 main 检查限定的源文件，可重复
    \\  -Woff <组>                        关闭指定告警组，可重复
    \\  --features <列表>                 启用的 feature，逗号分隔，整份列表替代默认表
    \\
;

const DiagFormat = enum { text, json };

const Options = struct {
    roots: std.ArrayListUnmanaged([]const u8) = .empty,
    externals: std.ArrayListUnmanaged([]const u8) = .empty,
    import_paths: std.ArrayListUnmanaged([]const u8) = .empty,
    module_name: ?[]const u8 = null,
    package_filter: ?[]const u8 = null,
    output_kind: analysis.OutputKind = .exe,
    compile_macro: bool = false,
    cfgs: std.ArrayListUnmanaged(analysis.platform.when_config.CustomKey) = .empty,
    precompiled: std.ArrayListUnmanaged([]const u8) = .empty,
    cjo_files: std.ArrayListUnmanaged([]const u8) = .empty,
    cjo_dirs: std.ArrayListUnmanaged([]const u8) = .empty,
    macro_libs: std.ArrayListUnmanaged(native.MacroLibEntry) = .empty,
    runtime_lib: ?[]const u8 = null,
    worker: ?[]const u8 = null,
    only: std.ArrayListUnmanaged([]const u8) = .empty,
    exclude: std.ArrayListUnmanaged([]const u8) = .empty,
    max_err: ?usize = 200,
    diag_format: DiagFormat = .text,
    experimental: bool = false,
    no_prelude: bool = false,
    /// 调试模式取值；`null` 表示未显式指定（默认 false）。
    debug: ?bool = null,
    /// 入口 main 存在性检查限定的源文件路径。
    entry_files: std.ArrayListUnmanaged([]const u8) = .empty,
    woff: std.ArrayListUnmanaged([]const u8) = .empty,
    /// 原始 feature 启用表文本（逗号分隔）；为 `null` 时使用默认表。
    features: ?[]const u8 = null,
};

const Collected = struct {
    path: []const u8,
    fid: common.FileId,
};

/// 诊断来源的阶段名，用于工具链输出。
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
        out.append(gpa, full) catch |err| {
            gpa.free(full);
            return err;
        };
    }
    std.mem.sort([]const u8, out.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);
    return out.toOwnedSlice(gpa);
}

/// 收集 `dir_path` 下全部 `.cjo` 文件的绝对路径。
fn collectCjoFiles(gpa: std.mem.Allocator, io: Io, dir_path: []const u8) ![]const []const u8 {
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
        if (!std.mem.endsWith(u8, entry.basename, ".cjo")) continue;
        const full = try std.fs.path.resolveAlloc(gpa, &.{ dir_path, entry.path });
        out.append(gpa, full) catch |err| {
            gpa.free(full);
            return err;
        };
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

/// 解析 `key=value` 形式的 `--cfg` 参数；允许逗号分隔多组键值。
fn parseCfgArg(
    gpa: std.mem.Allocator,
    opts: *Options,
    raw: []const u8,
) !void {
    var it = std.mem.splitScalar(u8, raw, ',');
    while (it.next()) |item| {
        const trimmed = std.mem.trim(u8, item, " \t");
        if (trimmed.len == 0) continue;
        if (std.mem.indexOfScalar(u8, trimmed, '=')) |eq| {
            const key = std.mem.trim(u8, trimmed[0..eq], " \t");
            const val = std.mem.trim(u8, trimmed[eq + 1 ..], " \t\"");
            if (key.len == 0) continue;
            if (std.mem.eql(u8, key, "debug")) {
                opts.debug = std.mem.eql(u8, val, "true") or std.mem.eql(u8, val, "1");
                continue;
            }
            try opts.cfgs.append(gpa, .{
                .name = try gpa.dupe(u8, key),
                .value = try gpa.dupe(u8, val),
            });
        } else {
            try opts.cfgs.append(gpa, .{
                .name = try gpa.dupe(u8, trimmed),
                .value = try gpa.dupe(u8, "true"),
            });
        }
    }
}

/// 解析 `--output-type` 的取值。
fn parseOutputKind(val: []const u8) !analysis.OutputKind {
    if (std.mem.eql(u8, val, "exe")) return .exe;
    if (std.mem.eql(u8, val, "staticlib") or std.mem.eql(u8, val, "dylib")) return .lib;
    return error.InvalidOutputType;
}

/// 解析 `--error-count-limit` 的取值。
fn parseErrorLimit(val: []const u8) !?usize {
    if (std.mem.eql(u8, val, "all")) return null;
    return try std.fmt.parseInt(usize, val, 10);
}

/// 解析 `--diagnostic-format` 的取值。
fn parseDiagFormat(val: []const u8) !DiagFormat {
    if (std.mem.eql(u8, val, "json")) return .json;
    if (std.mem.eql(u8, val, "text") or std.mem.eql(u8, val, "default") or std.mem.eql(u8, val, "noColor")) return .text;
    return error.InvalidDiagnosticFormat;
}

/// 提取 `--flag=value` 形式参数的后缀值。
fn optEqValue(arg: []const u8, prefix: []const u8) ?[]const u8 {
    if (std.mem.startsWith(u8, arg, prefix)) return arg[prefix.len..];
    return null;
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
        } else if (std.mem.eql(u8, arg, "--import-path")) {
            const value = args.next() orelse return error.MissingValue;
            try opts.import_paths.append(gpa, try gpa.dupe(u8, value));
        } else if (optEqValue(arg, "--import-path=")) |value| {
            try opts.import_paths.append(gpa, try gpa.dupe(u8, value));
        } else if (std.mem.eql(u8, arg, "--module-name")) {
            const value = args.next() orelse return error.MissingValue;
            opts.module_name = try gpa.dupe(u8, value);
        } else if (optEqValue(arg, "--module-name=")) |value| {
            opts.module_name = try gpa.dupe(u8, value);
        } else if (std.mem.eql(u8, arg, "--package") or std.mem.eql(u8, arg, "-p")) {
            const value = args.next() orelse return error.MissingValue;
            opts.package_filter = try gpa.dupe(u8, value);
        } else if (optEqValue(arg, "--package=")) |value| {
            opts.package_filter = try gpa.dupe(u8, value);
        } else if (std.mem.eql(u8, arg, "--output-type")) {
            const value = args.next() orelse return error.MissingValue;
            opts.output_kind = try parseOutputKind(value);
        } else if (optEqValue(arg, "--output-type=")) |value| {
            opts.output_kind = try parseOutputKind(value);
        } else if (std.mem.eql(u8, arg, "--compile-macro")) {
            opts.compile_macro = true;
            opts.output_kind = .macro_pkg;
        } else if (std.mem.eql(u8, arg, "--cfg")) {
            const value = args.next() orelse return error.MissingValue;
            try parseCfgArg(gpa, &opts, value);
        } else if (optEqValue(arg, "--cfg=")) |value| {
            try parseCfgArg(gpa, &opts, value);
        } else if (std.mem.eql(u8, arg, "-g") or std.mem.eql(u8, arg, "--debug")) {
            opts.debug = true;
        } else if (std.mem.eql(u8, arg, "--precompiled")) {
            const value = args.next() orelse return error.MissingValue;
            try opts.precompiled.append(gpa, try gpa.dupe(u8, value));
        } else if (std.mem.eql(u8, arg, "--cjo")) {
            const value = args.next() orelse return error.MissingValue;
            try opts.cjo_files.append(gpa, try gpa.dupe(u8, value));
        } else if (optEqValue(arg, "--cjo=")) |value| {
            try opts.cjo_files.append(gpa, try gpa.dupe(u8, value));
        } else if (std.mem.eql(u8, arg, "--cjo-dir")) {
            const value = args.next() orelse return error.MissingValue;
            try opts.cjo_dirs.append(gpa, try gpa.dupe(u8, value));
        } else if (optEqValue(arg, "--cjo-dir=")) |value| {
            try opts.cjo_dirs.append(gpa, try gpa.dupe(u8, value));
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
        } else if (std.mem.eql(u8, arg, "--error-count-limit")) {
            const value = args.next() orelse return error.MissingValue;
            opts.max_err = try parseErrorLimit(value);
        } else if (optEqValue(arg, "--error-count-limit=")) |value| {
            opts.max_err = try parseErrorLimit(value);
        } else if (std.mem.eql(u8, arg, "--diagnostic-format")) {
            const value = args.next() orelse return error.MissingValue;
            opts.diag_format = try parseDiagFormat(value);
        } else if (optEqValue(arg, "--diagnostic-format=")) |value| {
            opts.diag_format = try parseDiagFormat(value);
        } else if (std.mem.eql(u8, arg, "--experimental")) {
            opts.experimental = true;
        } else if (std.mem.eql(u8, arg, "--no-prelude")) {
            opts.no_prelude = true;
        } else if (std.mem.eql(u8, arg, "--entry-file")) {
            const value = args.next() orelse return error.MissingValue;
            try opts.entry_files.append(gpa, try gpa.dupe(u8, value));
        } else if (optEqValue(arg, "--entry-file=")) |value| {
            try opts.entry_files.append(gpa, try gpa.dupe(u8, value));
        } else if (std.mem.eql(u8, arg, "-Woff")) {
            const value = args.next() orelse return error.MissingValue;
            try opts.woff.append(gpa, try gpa.dupe(u8, value));
        } else if (optEqValue(arg, "-Woff=")) |value| {
            try opts.woff.append(gpa, try gpa.dupe(u8, value));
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

/// 从首个源码目录或当前工作目录读取默认 `cfg.toml`，将其中的自定义键值对加入 `opts.cfgs`。
fn loadDefaultCfgToml(gpa: std.mem.Allocator, io: Io, opts: *Options) !void {
    var content: ?[]const u8 = null;
    if (opts.roots.items.len > 0) {
        const path = try std.fmt.allocPrint(gpa, "{s}/cfg.toml", .{opts.roots.items[0]});
        content = Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(1024 * 1024)) catch null;
    }
    if (content == null) {
        content = Io.Dir.cwd().readFileAlloc(io, "cfg.toml", gpa, .limited(1024 * 1024)) catch null;
    }
    const text = content orelse return;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw_line| {
        var line = std.mem.trim(u8, raw_line, " \t\r");
        // 截断引号外的 `#` 注释。
        var in_quote = false;
        var esc = false;
        var cut: usize = line.len;
        for (line, 0..) |ch, idx| {
            if (esc) {
                esc = false;
                continue;
            }
            if (ch == '\\') {
                esc = true;
                continue;
            }
            if (ch == '"') {
                in_quote = !in_quote;
                continue;
            }
            if (ch == '#' and !in_quote) {
                cut = idx;
                break;
            }
        }
        line = std.mem.trim(u8, line[0..cut], " \t");
        if (line.len == 0) continue;
        const eq = std.mem.indexOfScalar(u8, line, '=') orelse continue;
        const key = std.mem.trim(u8, line[0..eq], " \t");
        var val = std.mem.trim(u8, line[eq + 1 ..], " \t");
        if (key.len == 0 or val.len < 2 or val[0] != '"' or val[val.len - 1] != '"') continue;
        val = val[1 .. val.len - 1];
        var out: std.ArrayListUnmanaged(u8) = .empty;
        var i: usize = 0;
        while (i < val.len) : (i += 1) {
            if (val[i] == '\\' and i + 1 < val.len and val[i + 1] == '"') {
                try out.append(gpa, '"');
                i += 1;
            } else {
                try out.append(gpa, val[i]);
            }
        }
        try opts.cfgs.append(gpa, .{
            .name = try gpa.dupe(u8, key),
            .value = try out.toOwnedSlice(gpa),
        });
    }
}

/// 判定告警是否被 `-Woff` 列表屏蔽。
fn isWarningSuppressed(woff: []const []const u8, diag: common.Diagnostic) bool {
    if (diag.severity != .warning) return false;
    for (woff) |group| {
        if (std.mem.eql(u8, group, "all")) return true;
        if (diag.id) |id_name| {
            if (std.mem.eql(u8, group, "deprecated") and std.mem.indexOf(u8, id_name, "deprecation") != null) return true;
            if (std.mem.eql(u8, group, id_name)) return true;
        }
    }
    return false;
}

/// 将字符串按 JSON 规则转义并写入 `writer`。
fn writeJsonString(writer: anytype, s: []const u8) !void {
    try writer.writeByte('"');
    for (s) |ch| {
        switch (ch) {
            '"' => try writer.writeAll("\\\""),
            '\\' => try writer.writeAll("\\\\"),
            '\n' => try writer.writeAll("\\n"),
            '\r' => try writer.writeAll("\\r"),
            '\t' => try writer.writeAll("\\t"),
            else => if (ch < 0x20) {
                try writer.print("\\u{x:0>4}", .{ch});
            } else {
                try writer.writeByte(ch);
            },
        }
    }
    try writer.writeByte('"');
}

/// 判定字符串列表是否包含指定值。
fn stringListContains(items: []const []const u8, value: []const u8) bool {
    for (items) |item| {
        if (std.mem.eql(u8, item, value)) return true;
    }
    return false;
}

/// 向字符串列表追加不重复的值。
fn appendStringUnique(alloc: std.mem.Allocator, list: *std.ArrayListUnmanaged([]const u8), value: []const u8) !void {
    if (stringListContains(list.items, value)) return;
    try list.append(alloc, value);
}

/// 读取单个设备 syscap JSON 文件中的 `SysCaps` 数组。
fn readSyscapFile(alloc: std.mem.Allocator, io: Io, path: []const u8) ![]const []const u8 {
    const text = try Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(64 * 1024 * 1024));
    const value = try std.json.parseFromSliceLeaky(std.json.Value, alloc, text, .{});
    if (value != .object) return &.{};
    const caps = value.object.get("SysCaps") orelse return &.{};
    if (caps != .array) return &.{};
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    for (caps.array.items) |item| {
        if (item != .string) continue;
        try appendStringUnique(alloc, &out, item.string);
    }
    return out.toOwnedSlice(alloc);
}

/// 解析 `APILevel_syscap` 配置，计算各设备 syscap 交集与并集。
///
/// 未配置 `APILevel_syscap` 时返回未启用配置；配置存在但 JSON 结构不符或字段缺失时返回
/// `error.InvalidSyscapConfig`。`Modules` 下的全部模块按迭代顺序遍历，设备与 syscap
/// 去重后保持稳定顺序。
fn parseSyscapConfig(alloc: std.mem.Allocator, io: Io, cfgs: []const analysis.platform.when_config.CustomKey) !analysis.SyscapConfig {
    var config_path: ?[]const u8 = null;
    for (cfgs) |entry| {
        if (std.mem.eql(u8, entry.name, "APILevel_syscap")) config_path = entry.value;
    }
    const path = config_path orelse return .{};
    const text = try Io.Dir.cwd().readFileAlloc(io, path, alloc, .limited(64 * 1024 * 1024));
    const root = try std.json.parseFromSliceLeaky(std.json.Value, alloc, text, .{});
    if (root != .object) return error.InvalidSyscapConfig;
    const modules = root.object.get("Modules") orelse return error.InvalidSyscapConfig;
    if (modules != .object or modules.object.count() == 0) return error.InvalidSyscapConfig;

    var devices: std.ArrayListUnmanaged([]const []const u8) = .empty;
    var all_caps: std.ArrayListUnmanaged([]const u8) = .empty;
    var module_it = modules.object.iterator();
    while (module_it.next()) |module_entry| {
        if (module_entry.value_ptr.* != .object) return error.InvalidSyscapConfig;
        const device_caps = module_entry.value_ptr.object.get("deviceSysCap") orelse return error.InvalidSyscapConfig;
        if (device_caps != .object) return error.InvalidSyscapConfig;

        var dev_it = device_caps.object.iterator();
        while (dev_it.next()) |entry| {
            if (entry.value_ptr.* != .array) continue;
            var dev_caps: std.ArrayListUnmanaged([]const u8) = .empty;
            for (entry.value_ptr.array.items) |item| {
                if (item != .string) continue;
                const file_caps = readSyscapFile(alloc, io, item.string) catch continue;
                for (file_caps) |cap| {
                    try appendStringUnique(alloc, &dev_caps, cap);
                    try appendStringUnique(alloc, &all_caps, cap);
                }
            }
            try devices.append(alloc, try dev_caps.toOwnedSlice(alloc));
        }
    }
    var intersection: std.ArrayListUnmanaged([]const u8) = .empty;
    if (devices.items.len > 0) {
        outer: for (devices.items[0]) |cap| {
            for (devices.items[1..]) |dev| {
                if (!stringListContains(dev, cap)) continue :outer;
            }
            try appendStringUnique(alloc, &intersection, cap);
        }
    }
    return .{
        .enabled = all_caps.items.len > 0,
        .intersection = try intersection.toOwnedSlice(alloc),
        .union_set = try all_caps.toOwnedSlice(alloc),
    };
}

/// 程序主入口。
pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const io = init.io;

    // 路径、源码文本与命令行字符串都被 Database 借用，整个运行期不释放。
    var run_arena = std.heap.ArenaAllocator.init(gpa);
    defer run_arena.deinit();
    const run = run_arena.allocator();

    var args = try init.minimal.args.iterateAllocator(run);
    _ = args.next();
    var opts = try parseArgs(run, io, &args);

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
    } else if (opts.experimental) {
        // `--experimental` 开启实验特性组，不开启 CJMP 相关特性。
        const outcome = common.features.resolveList("hw/rune_literal,hw/effect:1.0,opencj/global_embed_api,cjcj/cffi:1.0");
        if (outcome == .ok) feature_set = outcome.ok;
    }

    var macro_native: ?*native.Native = null;
    var db_config: analysis.DatabaseConfig = .{};
    db_config.features = feature_set;
    db_config.compile_macro = opts.compile_macro;
    db_config.target.implicit_prelude = !opts.no_prelude;
    db_config.module = .{
        .name = opts.module_name,
        .import_paths = opts.import_paths.items,
        .package = opts.package_filter,
        .output_kind = if (opts.compile_macro) .macro_pkg else opts.output_kind,
        .check_entry = true,
        .entry_files = opts.entry_files.items,
    };
    if (opts.cfgs.items.len > 0) {
        db_config.when.default.custom = opts.cfgs.items;
        db_config.syscap = try parseSyscapConfig(run, io, opts.cfgs.items);
    }
    // 未显式指定 `--cfg` 时，与 cjc 默认行为一致读取首个源码目录或当前目录下的 `cfg.toml`。
    if (opts.cfgs.items.len == 0) {
        try loadDefaultCfgToml(run, io, &opts);
        if (opts.cfgs.items.len > 0) {
            db_config.when.default.custom = opts.cfgs.items;
            db_config.syscap = try parseSyscapConfig(run, io, opts.cfgs.items);
        }
    }
    db_config.when.default.debug = opts.debug;
    if (!opts.compile_macro and opts.macro_libs.items.len > 0) {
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

    // 预编译索引必须先于 Database 构造；字节与 Chain 必须存活到 Database 释放之后。
    var preload_chain: ?*analysis.preload.Chain = null;
    if (opts.precompiled.items.len > 0) {
        const bundles = try run.alloc([]const u8, opts.precompiled.items.len);
        for (opts.precompiled.items, 0..) |path, i| {
            bundles[i] = try Io.Dir.cwd().readFileAlloc(io, path, run, .limited(std.math.maxInt(u32)));
        }
        const chain = try run.create(analysis.preload.Chain);
        chain.* = try analysis.preload.Chain.init(run, bundles);
        preload_chain = chain;
        db_config.preload_provider = chain.provider();
    }
    defer if (preload_chain) |chain| chain.deinit();

    // `.cjo` 依赖必须先于 Database 构造；Provider 与 Set 的生命周期覆盖 Database 全程。
    var cjo_set: ?*analysis.cjo.Set = null;
    var cjo_provider: ?*analysis.cjo.Provider = null;
    defer if (cjo_set) |set| set.deinit();
    defer if (cjo_provider) |provider| provider.deinit();
    if (opts.cjo_files.items.len > 0 or opts.cjo_dirs.items.len > 0) {
        var paths: std.ArrayListUnmanaged([]const u8) = .empty;
        for (opts.cjo_files.items) |path| try paths.append(run, try run.dupe(u8, path));
        for (opts.cjo_dirs.items) |raw_dir| {
            const dir_path = try absoluteDir(run, io, raw_dir);
            const found = try collectCjoFiles(run, io, dir_path);
            for (found) |path| try paths.append(run, path);
        }
        const bytes = try run.alloc([]const u8, paths.items.len);
        for (paths.items, 0..) |path, i| {
            bytes[i] = try Io.Dir.cwd().readFileAlloc(io, path, run, .limited(std.math.maxInt(u32)));
        }
        const set = try run.create(analysis.cjo.Set);
        const provider = try run.create(analysis.cjo.Provider);
        set.* = try analysis.cjo.Set.init(run, bytes, .{ .experimental = opts.experimental });
        provider.* = analysis.cjo.Provider.init(gpa, set, if (preload_chain) |chain| chain.provider() else null);
        cjo_set = set;
        cjo_provider = provider;
        db_config.preload_provider = provider.provider();
    }

    var db = try analysis.Database.init(gpa, db_config);
    defer db.deinit();

    // 依赖包先登记：包级消解要在被检查包构建前就能看到它们。
    for (opts.externals.items) |raw_dir| {
        const dir_path = try absoluteDir(run, io, raw_dir);
        const paths = collectSources(run, io, dir_path) catch continue;
        for (paths) |path| {
            const text = try Io.Dir.cwd().readFileAlloc(io, path, run, .limited(64 * 1024 * 1024));
            _ = try db.addExternalFile(path, text, .{});
        }
    }
    for (opts.import_paths.items) |raw_dir| {
        const dir_path = try absoluteDir(run, io, raw_dir);
        const paths = collectSources(run, io, dir_path) catch continue;
        for (paths) |path| {
            const text = try Io.Dir.cwd().readFileAlloc(io, path, run, .limited(64 * 1024 * 1024));
            _ = try db.addExternalFile(path, text, .{
                .requirePackageName = if (opts.module_name) |m| .{ .root_package = m } else null,
            });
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

    // 全部源码登记完成后，强制重建工作区包状态，去掉登记期间因依赖尚未登记而缓存的错误。
    {
        var rebuilt: std.AutoHashMapUnmanaged(analysis.PackageId, void) = .empty;
        defer rebuilt.deinit(gpa);
        for (targets.items) |target| {
            const pkg = db.packageOfFile(target.fid) catch continue;
            if (rebuilt.contains(pkg)) continue;
            try rebuilt.put(gpa, pkg, {});
            try db.invalidatePackageDecls(pkg);
        }
    }

    var total: usize = 0;
    var err_total: usize = 0;
    var printed_err: usize = 0;
    var json_buf: Io.Writer.Allocating = .init(gpa);
    defer json_buf.deinit();
    var json_count: usize = 0;

    if (opts.diag_format == .json) {
        try json_buf.writer.writeAll("{\"diagnostics\":[");
    }

    for (targets.items) |target| {
        if (!selected(opts.only.items, target.path)) continue;
        if (opts.package_filter) |pkg_filter| {
            const pkg_id = db.packageOfFile(target.fid) catch continue;
            if (!packageNameMatches(&db, pkg_id, pkg_filter)) continue;
        }
        const diags = try analysis.queries.allDiagnostics(&db, gpa, target.fid);
        defer gpa.free(diags);
        for (diags) |diag| {
            if (diag.severity != .err and diag.severity != .warning) continue;
            if (isWarningSuppressed(opts.woff.items, diag)) continue;
            total += 1;
            if (diag.severity == .err) {
                err_total += 1;
                if (opts.max_err) |limit| {
                    if (printed_err >= limit) continue;
                }
                printed_err += 1;
            }
            const offset_pos = db.positionOf(target.fid, diag.range.start) catch null;
            const line_1: u32 = if (offset_pos) |pos| @as(u32, pos.line + 1) else 0;
            const col_1: u32 = if (offset_pos) |pos| @as(u32, pos.column + 1) else 0;

            if (opts.diag_format == .json) {
                if (json_count > 0) try json_buf.writer.writeByte(',');
                json_count += 1;
                const cjc_id: ?[]const u8 = if (diag.id) |id_name|
                    if (analysis.diag.Specs.byName(id_name)) |sp| sp.cjc else null
                else
                    null;
                try json_buf.writer.writeAll("{\"id\":");
                if (diag.id) |id_name| try writeJsonString(&json_buf.writer, id_name) else try json_buf.writer.writeAll("null");
                try json_buf.writer.writeAll(",\"cjc\":");
                if (cjc_id) |cid| try writeJsonString(&json_buf.writer, cid) else try json_buf.writer.writeAll("null");
                try json_buf.writer.writeAll(",\"file\":");
                try writeJsonString(&json_buf.writer, target.path);
                try json_buf.writer.print(",\"range\":{{\"start\":{d},\"end\":{d},\"line\":{d},\"column\":{d}}},\"severity\":", .{
                    diag.range.start,
                    diag.range.end,
                    line_1,
                    col_1,
                });
                try writeJsonString(&json_buf.writer, sevName(diag.severity));
                try json_buf.writer.writeAll(",\"message\":");
                try writeJsonString(&json_buf.writer, diag.message);
                try json_buf.writer.writeAll(",\"related\":[");
                for (diag.related, 0..) |rel, ridx| {
                    if (ridx > 0) try json_buf.writer.writeByte(',');
                    const rfile = rel.file orelse target.fid;
                    const rpath = if (db.source.get(rfile)) |sf| sf.path orelse "<view>" else "<unknown>";
                    try json_buf.writer.writeAll("{\"file\":");
                    try writeJsonString(&json_buf.writer, rpath);
                    try json_buf.writer.print(",\"start\":{d},\"end\":{d},\"message\":", .{ rel.range.start, rel.range.end });
                    try writeJsonString(&json_buf.writer, rel.message);
                    try json_buf.writer.writeByte('}');
                }
                try json_buf.writer.writeAll("]}");
            } else {
                std.debug.print("{s}:{d}:{d}: {s} [{s}] {s}\n", .{
                    target.path,
                    line_1,
                    col_1,
                    sevName(diag.severity),
                    phaseName(diag.source),
                    diag.message,
                });
            }
        }
    }

    if (opts.diag_format == .json) {
        try json_buf.writer.print("],\"summary\":{{\"files\":{d},\"err\":{d},\"warn\":{d}}}}}\n", .{
            targets.items.len,
            err_total,
            total - err_total,
        });
        try Io.File.stdout().writeStreamingAll(io, json_buf.written());
        return if (err_total == 0) 0 else 1;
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

/// 判定 `pkg_id` 的点分全名是否等于 `expected`。
fn packageNameMatches(db: *analysis.Database, pkg_id: analysis.PackageId, expected: []const u8) bool {
    const info = db.pkg_interner.getPackage(pkg_id);
    var pos: usize = 0;
    for (info.segments, 0..) |seg, i| {
        if (i > 0) {
            if (pos >= expected.len or expected[pos] != '.') return false;
            pos += 1;
        }
        const text = db.strings.get(seg);
        if (pos + text.len > expected.len) return false;
        if (!std.mem.eql(u8, expected[pos .. pos + text.len], text)) return false;
        pos += text.len;
    }
    return pos == expected.len;
}

/// 路径是否命中排除子串列表。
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
