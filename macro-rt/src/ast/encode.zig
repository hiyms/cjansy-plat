// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! `ASTFormat.Node` 编码入口。
//!
//! 片段解析入口决定根类别，`emit` 组装 `Node` 表并补上 4 字节长度头（值为头长加主体
//! 长度）。主体由内置的 flatbuffers 构建器生成，调用方负责释放返回的缓冲区。

const std = @import("std");
const common = @import("common");
const ctx_mod = @import("ctx.zig");
const expr = @import("expr.zig");
const decl = @import("decl.zig");
const type_mod = @import("type.zig");
const pattern = @import("pattern.zig");
const file_mod = @import("file.zig");

pub const Ctx = ctx_mod.Ctx;
pub const Sig = ctx_mod.Sig;
pub const Error = ctx_mod.Error;
pub const ast = ctx_mod.ast;

/// 根类别，对应片段解析入口。
pub const RootKind = enum { expr, decl, type, pattern, file, annotation };

/// 根据 CST 标签判定根类别。
pub fn categoryOf(kind: common.SyntaxKind) ?RootKind {
    if (expr.isExprKind(kind)) return .expr;
    if (decl.isDeclKind(kind)) return .decl;
    if (type_mod.isTypeKind(kind)) return .type;
    if (pattern.isPatternKind(kind)) return .pattern;
    return null;
}

/// 判定 CST 标签是否为声明。
pub fn isDeclKind(kind: common.SyntaxKind) bool {
    return decl.isDeclKind(kind);
}

/// 编码单个 `Node`（带 `base` 与 `root_type` 联合）。
pub fn encodeNodeOfSig(ctx: *Ctx, sig: Sig) Error!ast.Node {
    const kind = categoryOf(sig.node.kind) orelse return error.MalformedNode;
    return encodeNode(ctx, kind, sig);
}

/// 编码 `NodeBase`。
pub fn encodeNodeBase(ctx: *Ctx, ast_kind: []const u8, start: u32, end: u32) Error!ast.NodeBase {
    return ctx.builder.writeTable(ast.NodeBase, .{
        .begin = try ctx.pos(start),
        .end = try ctx.pos(end),
        .ast_kind = ast_kind,
    });
}

/// 编码根 `Node`。
pub fn encodeNode(ctx: *Ctx, root_kind: RootKind, sig: Sig) Error!ast.Node {
    const ast_kind = rootAstKind(ctx, root_kind, sig) orelse return error.MalformedNode;
    const base = try encodeNodeBase(ctx, ast_kind, sig.start, sig.end());
    const variant = try encodeRoot(ctx, root_kind, sig);
    return ctx.builder.writeTable(ast.Node, .{ .base = base, .root_type = variant });
}

/// 编码片段并返回带 4 字节长度头的缓冲区；调用方用 `gpa` 释放。
pub fn emit(ctx: *Ctx, root_kind: RootKind, sig: Sig) Error![]u8 {
    const root = try encodeNode(ctx, root_kind, sig);
    try ctx.builder.writeRoot(ast.Node, root);
    const body = try ctx.builder.writeAlloc(ctx.gpa);
    defer ctx.gpa.free(body);
    const out = try ctx.gpa.alloc(u8, 4 + body.len);
    std.mem.writeInt(u32, out[0..4], @intCast(out.len), .little);
    @memcpy(out[4..], body);
    return out;
}

fn encodeRoot(ctx: *Ctx, root_kind: RootKind, sig: Sig) Error!ast.AnyNode {
    return switch (root_kind) {
        .expr => .{ .EXPR = try expr.encodeExpr(ctx, sig) },
        .decl => .{ .DECL = try decl.encodeDecl(ctx, sig) },
        .type => .{ .TYPE = try type_mod.encodeType(ctx, sig) },
        .pattern => .{ .PATTERN = try pattern.encodePattern(ctx, sig) },
        .file => .{ .FILE = try file_mod.encodeFile(ctx, sig) },
        .annotation => .{ .ANNOTATION = try decl.encodeAnnotation(ctx, sig) },
    };
}

fn rootAstKind(ctx: *Ctx, root_kind: RootKind, sig: Sig) ?[]const u8 {
    return switch (root_kind) {
        .expr => expr.astKindOf(ctx, sig),
        .decl => decl.astKindOf(ctx, sig),
        .type => type_mod.astKindOf(ctx, sig),
        .pattern => pattern.astKindOf(ctx, sig),
        .file => "file",
        .annotation => "annotation",
    };
}
