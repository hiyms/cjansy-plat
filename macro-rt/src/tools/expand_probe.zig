// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 端到端展开探针：对单个宏调用启动真实 worker 与真实宏包，打印产物文本与 token。
//!
//! 用法：`expand-probe --worker EXE --runtime-lib PATH --macro-lib NAME=PATH --name M --package PKG
//! [--attr TEXT] [--input TEXT] [--binding NAME=PKG ...] [--position expr|decl|param|annotation|variant]`
//!
//! 调用区间交给 worker 按根调用点改写，探针只提供宏名、所属包与输入 token 文本。输入里出现的
//! 嵌套宏调用由 `--binding` 给出各自的宏包；缺失时 worker 按未解析宏包报诊断。

const std = @import("std");
const common = @import("common");
const frontend = @import("frontend");
const core = @import("macro-rt-core");

const types = core.types;

/// 命令行配置。
const Args = struct {
    worker: []const u8 = "",
    runtime_lib: []const u8 = "",
    macro_libs: std.ArrayListUnmanaged(types.MacroLibEntry) = .empty,
    name: []const u8 = "",
    package: []const u8 = "",
    attr: []const u8 = "",
    input: []const u8 = "",
    bindings: std.ArrayListUnmanaged(types.MacroBinding) = .empty,
    position: types.CallPosition = .decl,
};

/// 入口。
pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const argv = try init.minimal.args.toSlice(init.arena.allocator());
    var args = Args{};
    defer args.macro_libs.deinit(gpa);
    defer args.bindings.deinit(gpa);
    try parseArgs(gpa, argv, &args);

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const attr_tokens = try lexTokens(arena, args.attr);
    var end: types.SourcePosition = .{ .line = 1, .column = 1 };
    const input_tokens = try lexTokensWithEnd(arena, args.input, &end);

    var engine = try core.engine.Engine.init(gpa, .{
        .runtime_lib = args.runtime_lib,
        .worker_exe = args.worker,
        .macro_libs = args.macro_libs.items,
        .expand_mode = .serial,
        .toolchain_version = "expand-probe",
        .session_timeout_ms = 30_000,
        .call_timeout_ms = 20_000,
    });
    defer engine.deinit();

    const result = try engine.expandBlocking(gpa, .{
        .file_id = 1,
        .root = .{
            .name = args.name,
            .package = args.package,
            .range = .{ .start = 0, .end = @intCast(args.input.len) },
            .ident_range = .{ .start = 0, .end = @intCast(args.name.len) },
            .has_bang = false,
            .has_attr = args.attr.len != 0,
            .has_paren_input = args.input.len != 0,
            .attr_tokens = attr_tokens,
            .input_tokens = input_tokens,
            .parents = &.{},
            .begin = .{ .line = 1, .column = 1 },
            .end = end,
            .position = args.position,
            .scope = .top_level,
        },
        .bindings = args.bindings.items,
    });
    defer core.engine.freeResult(gpa, result);

    if (result.calls.len != 0) {
        for (result.calls) |call| {
            std.debug.print("call {s} [{d}..{d}] {s}", .{
                call.name, call.range.start, call.range.end, @tagName(call.status),
            });
            if (call.reason) |reason| std.debug.print(" ({s})", .{reason});
            std.debug.print("\n", .{});
        }
    }
    std.debug.print("product_text=[{s}]\n", .{result.product_text});
    std.debug.print("root_tokens:\n", .{});
    for (result.root_tokens) |token| {
        std.debug.print("  {s} {s}\n", .{ @tagName(token.tag), token.value });
    }
    for (result.diagnostics) |diag| {
        std.debug.print("diag {s}: {s} ({s})\n", .{ @tagName(diag.severity), diag.message, diag.hint });
    }

    for (result.calls) |call| {
        if (call.status != .expanded) return error.ExpansionFailed;
    }
    if (result.diagnostics.len != 0) return error.HasDiagnostics;
}

/// 解析命令行。
fn parseArgs(gpa: std.mem.Allocator, argv: []const []const u8, out: *Args) !void {
    var index: usize = 1;
    while (index < argv.len) : (index += 1) {
        const arg = argv[index];
        if (std.mem.eql(u8, arg, "--worker")) {
            index += 1;
            out.worker = argv[index];
        } else if (std.mem.eql(u8, arg, "--runtime-lib")) {
            index += 1;
            out.runtime_lib = argv[index];
        } else if (std.mem.eql(u8, arg, "--macro-lib")) {
            index += 1;
            const entry = argv[index];
            const sep = std.mem.indexOfScalar(u8, entry, '=') orelse return error.InvalidMacroLib;
            try out.macro_libs.append(gpa, .{
                .package = entry[0..sep],
                .path = entry[sep + 1 ..],
            });
        } else if (std.mem.eql(u8, arg, "--name")) {
            index += 1;
            out.name = argv[index];
        } else if (std.mem.eql(u8, arg, "--package")) {
            index += 1;
            out.package = argv[index];
        } else if (std.mem.eql(u8, arg, "--attr")) {
            index += 1;
            out.attr = argv[index];
        } else if (std.mem.eql(u8, arg, "--input")) {
            index += 1;
            out.input = argv[index];
        } else if (std.mem.eql(u8, arg, "--binding")) {
            index += 1;
            const entry = argv[index];
            const sep = std.mem.indexOfScalar(u8, entry, '=') orelse return error.InvalidBinding;
            try out.bindings.append(gpa, .{ .name = entry[0..sep], .package = entry[sep + 1 ..] });
        } else if (std.mem.eql(u8, arg, "--position")) {
            index += 1;
            const text = argv[index];
            out.position = if (std.mem.eql(u8, text, "expr"))
                .expr
            else if (std.mem.eql(u8, text, "decl"))
                .decl
            else if (std.mem.eql(u8, text, "param"))
                .param
            else if (std.mem.eql(u8, text, "annotation"))
                .annotation
            else if (std.mem.eql(u8, text, "variant"))
                .variant
            else
                return error.InvalidPosition;
        } else {
            return error.UnknownArgument;
        }
    }
    if (out.worker.len == 0 or out.runtime_lib.len == 0 or out.name.len == 0 or out.package.len == 0) {
        return error.MissingArgument;
    }
}

/// 把一段源码文本词法分析成线格式 token；空文本返回空切片。
///
/// 位置按文本自身行号换算（1 起），使宏体上报的诊断落在调用区间内。
fn lexTokens(alloc: std.mem.Allocator, text: []const u8) ![]const types.WireToken {
    var end: types.SourcePosition = .{ .line = 1, .column = 1 };
    return lexTokensWithEnd(alloc, text, &end);
}

/// 与 `lexTokens` 相同，并把文本末尾的 1 基行列写入 `end`（用作调用点终点）。
fn lexTokensWithEnd(alloc: std.mem.Allocator, text: []const u8, end: *types.SourcePosition) ![]const types.WireToken {
    if (text.len == 0) {
        end.* = .{ .line = 1, .column = 1 };
        return &.{};
    }
    var lex = try frontend.lexer.Lexer.new(text);
    var line_index: common.LineIndex = .{};
    defer line_index.deinit(alloc);
    const tail = try line_index.positionOf(alloc, text, @intCast(text.len));
    end.* = .{ .line = @intCast(tail.line + 1), .column = @intCast(tail.column + 1) };
    var out: std.ArrayListUnmanaged(types.WireToken) = .empty;
    while (true) {
        const token = try lex.gen();
        if (token.tag == .end) break;
        const position = try line_index.positionOf(alloc, text, token.span.start);
        const value = common.token.value(text, token);
        try out.append(alloc, .{
            .tag = token.tag,
            .value = value.text,
            .file_id = 1,
            .line = @intCast(position.line + 1),
            .column = @intCast(position.column + 1),
            .is_single_quote = value.is_single_quote,
            .delimiter_num = value.delimiter_num,
        });
    }
    return out.items;
}
