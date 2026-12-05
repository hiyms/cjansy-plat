// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 把一段仓颉源码片段编码成 `ASTFormat.Node` 缓冲区，供 `flatc` 解码验证。
//!
//! 用法：`ast-dump --kind <expr|decl|type|pattern|file|annotation> --source <file> -o <out> [--file-id N] [--features LIST]`

const std = @import("std");
const common = @import("common");
const frontend = @import("frontend");
const core = @import("macro-rt-core");

pub fn main(init: std.process.Init) !void {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());

    var kind_name: []const u8 = "expr";
    var source_path: ?[]const u8 = null;
    var out_path: ?[]const u8 = null;
    var file_id: u32 = 1;
    var feature_list: ?[]const u8 = null;

    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (std.mem.eql(u8, arg, "--kind")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            kind_name = args[i];
        } else if (std.mem.eql(u8, arg, "--source")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            source_path = args[i];
        } else if (std.mem.eql(u8, arg, "-o")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            out_path = args[i];
        } else if (std.mem.eql(u8, arg, "--file-id")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            file_id = try std.fmt.parseInt(u32, args[i], 10);
        } else if (std.mem.eql(u8, arg, "--features")) {
            i += 1;
            if (i >= args.len) return error.MissingValue;
            feature_list = args[i];
        } else {
            return error.UnknownArgument;
        }
    }

    const kind: core.ast.RootKind = if (std.mem.eql(u8, kind_name, "expr"))
        .expr
    else if (std.mem.eql(u8, kind_name, "decl"))
        .decl
    else if (std.mem.eql(u8, kind_name, "type"))
        .type
    else if (std.mem.eql(u8, kind_name, "pattern"))
        .pattern
    else if (std.mem.eql(u8, kind_name, "file"))
        .file
    else if (std.mem.eql(u8, kind_name, "annotation"))
        .annotation
    else
        return error.UnknownKind;

    const path = source_path orelse return error.MissingSource;
    const out = out_path orelse return error.MissingOutput;

    const text = try std.Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(common.source.max_file_bytes));
    defer gpa.free(text);

    const feature_set = if (feature_list) |list| blk: {
        const outcome = common.features.resolveList(list);
        switch (outcome) {
            .ok => |set| break :blk set,
            .invalid_ref, .failure => {
                var message_buf: [1024]u8 = undefined;
                var message_writer = std.Io.Writer.fixed(&message_buf);
                try common.features.writeOutcomeMessage(outcome, &message_writer);
                std.debug.print("ast-dump: {s}\n", .{message_writer.buffered()});
                return error.InvalidFeatures;
            },
        }
    } else common.features.default_set;

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var tokens: std.ArrayListUnmanaged(common.Token) = .empty;
    defer tokens.deinit(gpa);
    var lex = try frontend.lexer.Lexer.newWithFeatures(text, feature_set);
    while (true) {
        const tok = try lex.gen();
        try tokens.append(gpa, tok);
        if (tok.tag == .end) break;
    }

    var parser = frontend.parser.Parser.newWithFeatures(gpa, text, tokens.items, feature_set);
    defer parser.deinit();
    switch (kind) {
        .expr => try frontend.parser.expr.parseExpr(&parser),
        .decl => try frontend.parser.decl.parseDecl(&parser, .top_level),
        .type => try frontend.parser.type_parser.parseType(&parser),
        .pattern => try frontend.parser.pattern.parsePattern(&parser, true),
        .file => try parser.parse(),
        .annotation => try frontend.parser.decl.parseAnnotation(&parser),
    }
    if (parser.errors.items.len > 0) {
        for (parser.errors.items) |err| {
            std.debug.print("parse error: {s} at {d}..{d}\n", .{ @tagName(err.code), err.range.start, err.range.end });
        }
        return error.ParseFailed;
    }

    var events: std.ArrayListUnmanaged(common.Event) = .empty;
    defer events.deinit(gpa);
    try events.append(gpa, .{ .start_node = .source_file });
    try events.appendSlice(gpa, parser.events.items);
    try events.append(gpa, .finish_node);

    const green = try frontend.treeBuild(gpa, arena, text, events.items);
    var root: ?*const common.GreenNode = null;
    var root_start: u32 = 0;
    if (kind == .file) {
        root = green.root;
    } else {
        var cursor: u32 = 0;
        for (green.root.children()) |child| {
            if (!core.ast_ctx.isTrivia(child.kind)) {
                root = child;
                root_start = cursor;
                break;
            }
            cursor += child.text_len;
        }
    }
    const root_node = root orelse return error.EmptySource;

    var builder = try core.flatbuffers.Builder.init(gpa);
    defer builder.deinit();
    var ctx = core.ast.Ctx.init(gpa, &builder, text, file_id);
    defer ctx.deinit();

    const buffer = try core.ast.emit(&ctx, kind, .{ .node = root_node, .start = root_start, .index = 0 });
    defer gpa.free(buffer);

    try std.Io.Dir.cwd().writeFile(io, .{ .sub_path = out, .data = buffer });
}
