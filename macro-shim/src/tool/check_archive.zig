// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 归档断言工具：对 `libcangjie-std-astFFI.a` 运行 `nm`，校验归档不引用任何外部
//! 符号，且导出符号集合恰好是 16 个 `CJ_*` 转发函数加上钩子表与 ABI 版本号。
//!
//! 期望集合取自 `ffi_abi`：那份登记逐条对应 `ffi.cj:17-50` 与 `ast_api.h`，是 shim 与
//! `macro-rt` 共用的 ABI 定义，因此它不是「shim 自己列出的符号」而是权威声明的手写镜像。
//!
//! 由 `zig build assert` 以归档路径为唯一参数调用，检查通过返回 0。

const std = @import("std");

const shim = @import("macro-shim");

/// `std.ast` 的 C ABI 单一来源。
const ffi_abi = shim.ffi_abi;

/// 归档必须导出的 `CJ_*` 符号。
///
/// [`ffi_abi.Entry`] 带 `type` 字段，只能以 comptime 值取出符号名，再在运行期做集合断言。
const function_symbols = blk: {
    var symbols: [ffi_abi.entries.len][]const u8 = undefined;
    for (ffi_abi.entries, 0..) |entry, index| symbols[index] = entry.symbol;
    break :blk symbols;
};

/// 断言入口：唯一参数是待检查的归档路径。
///
/// 返回进程退出码：检查通过为 0，断言失败为 1，并在标准错误上说明原因。
pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const io = init.io;

    var args = try init.minimal.args.iterateAllocator(gpa);
    defer args.deinit();
    _ = args.next(); // 跳过可执行文件名
    const archive = args.next() orelse {
        std.debug.print("usage: check-shim-archive <archive>\n", .{});
        return 1;
    };

    const undefined_output = runNm(gpa, io, &.{ "nm", "-u", archive }) catch return 1;
    defer gpa.free(undefined_output);
    if (hasUndefinedSymbol(undefined_output)) {
        std.debug.print("断言失败: nm -u {s} 的输出必须为空，实际为:\n{s}\n", .{ archive, undefined_output });
        return 1;
    }

    const defined_output = runNm(gpa, io, &.{ "nm", "--defined-only", "-g", archive }) catch return 1;
    defer gpa.free(defined_output);

    var expected = std.StringHashMap(void).init(gpa);
    defer expected.deinit();
    for (function_symbols) |symbol| try expected.put(symbol, {});
    for (ffi_abi.data_symbols) |name| try expected.put(name, {});

    var found: usize = 0;
    var lines = std.mem.tokenizeScalar(u8, defined_output, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;
        // 归档成员标题行形如 `libcangjie-std-astFFI.a(root.o):`。
        if (line[line.len - 1] == ':') continue;
        const symbol = symbolName(line) orelse {
            std.debug.print("断言失败: 无法解析 nm 输出行: {s}\n", .{line});
            return 1;
        };
        if (!expected.remove(symbol)) {
            std.debug.print("断言失败: 归档导出了预期之外的符号 {s}\n", .{symbol});
            return 1;
        }
        found += 1;
    }

    if (expected.count() != 0) {
        var missing = expected.keyIterator();
        while (missing.next()) |name| {
            std.debug.print("断言失败: 归档缺少导出符号 {s}\n", .{name.*});
        }
        return 1;
    }

    std.debug.print("归档断言通过: nm -u 输出为空，导出符号 {d} 个且集合匹配\n", .{found});
    return 0;
}

/// 判断 `nm -u` 的输出里是否出现了未定义符号行。
///
/// `nm` 会为每个归档成员打印一行标题（形如 `root.o:`），它不是符号行，必须跳过。
fn hasUndefinedSymbol(output: []const u8) bool {
    var lines = std.mem.tokenizeScalar(u8, output, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \t\r");
        if (line.len == 0) continue;
        if (line[line.len - 1] == ':') continue;
        return true;
    }
    return false;
}

/// 运行一条 `nm` 命令并返回其标准输出。
///
/// 命令无法运行或非零退出时打印原因并返回 `error.NmFailed`，返回值由调用者释放。
fn runNm(gpa: std.mem.Allocator, io: std.Io, argv: []const []const u8) error{NmFailed}![]u8 {
    const result = std.process.run(gpa, io, .{ .argv = argv }) catch |err| {
        std.debug.print("断言失败: 无法运行 `{s}`: {t}\n", .{ argv[0], err });
        return error.NmFailed;
    };
    defer gpa.free(result.stderr);
    if (!result.term.success()) {
        std.debug.print("断言失败: `{s} {s}` 失败 ({t}): {s}\n", .{ argv[0], argv[1], result.term, result.stderr });
        gpa.free(result.stdout);
        return error.NmFailed;
    }
    return result.stdout;
}

/// 从 `nm` 的一行输出里取出符号名。
///
/// 行格式为 `<地址> <类型> <名字>`，没有地址时只有 `<类型> <名字>`，因此取最后一段。
fn symbolName(line: []const u8) ?[]const u8 {
    var fields = std.mem.tokenizeAny(u8, line, " \t");
    var previous: ?[]const u8 = null;
    var last: ?[]const u8 = null;
    while (fields.next()) |field| {
        previous = last;
        last = field;
    }
    // 至少要有类型字母与名字两段，否则不认作符号行。
    if (previous == null or last == null) return null;
    return last;
}
