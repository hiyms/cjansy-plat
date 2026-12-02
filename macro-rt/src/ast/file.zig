// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 文件级节点的编码：`File`、`PackageSpec`、`ImportSpec`、特性指令。

const std = @import("std");
const common = @import("common");
const ctx_mod = @import("ctx.zig");
const decl = @import("decl.zig");
const encode_mod = @import("encode.zig");

const Ctx = ctx_mod.Ctx;
const Sig = ctx_mod.Sig;
const ast = ctx_mod.ast;

/// 编码 `File`。
pub fn encodeFile(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.File {
    const package = ctx.findSig(sig.node, sig.start, .package_header);
    const features = ctx.findSig(sig.node, sig.start, .features_directive);

    var imports: std.ArrayListUnmanaged(ast.ImportSpec) = .empty;
    defer imports.deinit(ctx.gpa);
    var decls: std.ArrayListUnmanaged(ast.Decl) = .empty;
    defer decls.deinit(ctx.gpa);

    var cursor = sig.start;
    for (sig.node.children()) |child| {
        const child_sig: Sig = .{ .node = child, .start = cursor, .index = 0 };
        if (child.kind == .import_spec) {
            try imports.append(ctx.gpa, try encodeImport(ctx, child_sig));
        } else if (decl.isDeclKind(child.kind)) {
            try decls.append(ctx.gpa, try decl.encodeDecl(ctx, child_sig));
        }
        cursor += child.text_len;
    }

    const import_items = try ctx_mod.takeList(ctx, ast.ImportSpec, &imports);
    defer if (import_items) |slice| ctx.gpa.free(slice);
    const decl_items = try ctx_mod.takeList(ctx, ast.Decl, &decls);
    defer if (decl_items) |slice| ctx.gpa.free(slice);

    const base = try encode_mod.encodeNodeBase(ctx, "file", sig.start, sig.end());
    const package_spec = if (package) |p| try encodePackage(ctx, p) else null;
    const features_directive = if (features) |f| try encodeFeaturesDirective(ctx, f) else null;
    return ctx.builder.writeTable(ast.File, .{
        .base = base,
        .package = package_spec,
        .imports = import_items,
        .decls = decl_items,
        .feature = features_directive,
    });
}

fn encodePackage(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.PackageSpec {
    const kw = ctx.findSig(sig.node, sig.start, .kw_package);
    const name = ctx.findSig(sig.node, sig.start, .package_name);

    var paths: std.ArrayListUnmanaged([]const u8) = .empty;
    defer paths.deinit(ctx.gpa);
    var positions: std.ArrayListUnmanaged(ast.Position) = .empty;
    defer positions.deinit(ctx.gpa);
    var dots: std.ArrayListUnmanaged(ast.Position) = .empty;
    defer dots.deinit(ctx.gpa);

    if (name) |n| {
        var cursor = n.start;
        for (n.node.children()) |child| {
            if (child.kind == .identifier) {
                try paths.append(ctx.gpa, child.tokenText() orelse return error.MalformedNode);
                try positions.append(ctx.gpa, try ctx.pos(cursor));
            } else if (child.kind == .dot) {
                try dots.append(ctx.gpa, try ctx.pos(cursor));
            }
            cursor += child.text_len;
        }
    }

    const has_macro = ctx.findSig(sig.node, sig.start, .kw_macro) != null;
    const path_items = try ctx_mod.takeList(ctx, []const u8, &paths);
    defer if (path_items) |slice| ctx.gpa.free(slice);
    const position_items = try ctx_mod.takeList(ctx, ast.Position, &positions);
    defer if (position_items) |slice| ctx.gpa.free(slice);
    const dot_items = try ctx_mod.takeList(ctx, ast.Position, &dots);
    defer if (dot_items) |slice| ctx.gpa.free(slice);

    const base = try encode_mod.encodeNodeBase(ctx, "package_spec", sig.start, sig.end());
    return ctx.builder.writeTable(ast.PackageSpec, .{
        .base = base,
        .packagePos = if (kw) |p| try ctx.pos(p.start) else null,
        .prefixPaths = path_items,
        .prefixPoses = position_items,
        .prefixDotPoses = dot_items,
        .hasMacro = has_macro,
    });
}

fn encodeImport(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.ImportSpec {
    const kw = ctx.findSig(sig.node, sig.start, .kw_import);
    const content = ctx.findSig(sig.node, sig.start, .import_content) orelse return error.MalformedNode;
    const base = try encode_mod.encodeNodeBase(ctx, "import_spec", sig.start, sig.end());
    const import_content = try encodeImportContent(ctx, content);
    return ctx.builder.writeTable(ast.ImportSpec, .{
        .base = base,
        .importPos = if (kw) |p| try ctx.pos(p.start) else null,
        .content = import_content,
    });
}

fn encodeImportContent(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.ImportContent {
    var paths: std.ArrayListUnmanaged([]const u8) = .empty;
    defer paths.deinit(ctx.gpa);
    var positions: std.ArrayListUnmanaged(ast.Position) = .empty;
    defer positions.deinit(ctx.gpa);
    var dots: std.ArrayListUnmanaged(ast.Position) = .empty;
    defer dots.deinit(ctx.gpa);
    var identifier: ?[]const u8 = null;
    var identifier_pos: ?ast.Position = null;
    var as_pos: ?ast.Position = null;
    var as_identifier: ?[]const u8 = null;
    var as_identifier_pos: ?ast.Position = null;
    var left_curl: ?ast.Position = null;
    var right_curl: ?ast.Position = null;
    var comma_positions: std.ArrayListUnmanaged(ast.Position) = .empty;
    defer comma_positions.deinit(ctx.gpa);
    var items: std.ArrayListUnmanaged(ast.ImportContent) = .empty;
    defer items.deinit(ctx.gpa);
    var kind: ast.ImportKind = .IMPORT_SINGLE;
    var seen_as = false;
    var seen_identifier = false;

    var cursor = sig.start;
    for (sig.node.children()) |child| {
        const child_sig: Sig = .{ .node = child, .start = cursor, .index = 0 };
        if (child.kind == .identifier) {
            if (!seen_as and !seen_identifier) {
                identifier = child.tokenText() orelse return error.MalformedNode;
                identifier_pos = try ctx.pos(cursor);
                seen_identifier = true;
            } else if (seen_as) {
                as_identifier = child.tokenText() orelse return error.MalformedNode;
                as_identifier_pos = try ctx.pos(cursor);
                kind = .IMPORT_ALIAS;
            }
        } else if (child.kind == .kw_as) {
            seen_as = true;
            as_pos = try ctx.pos(cursor);
        } else if (child.kind == .dot) {
            try dots.append(ctx.gpa, try ctx.pos(cursor));
        } else if (child.kind == .mul) {
            kind = .IMPORT_ALL;
        } else if (child.kind == .l_curl) {
            left_curl = try ctx.pos(cursor);
            kind = .IMPORT_MULTI;
        } else if (child.kind == .r_curl) {
            right_curl = try ctx.pos(cursor);
        } else if (child.kind == .comma) {
            try comma_positions.append(ctx.gpa, try ctx.pos(cursor));
        } else if (child.kind == .import_content) {
            try items.append(ctx.gpa, try encodeImportContent(ctx, child_sig));
        } else if (child.kind == .path_segment) {
            if (ctx.findSig(child, cursor, .identifier)) |id| {
                try paths.append(ctx.gpa, id.node.tokenText() orelse return error.MalformedNode);
                try positions.append(ctx.gpa, try ctx.pos(id.start));
            }
        }
        cursor += child.text_len;
    }

    const path_items = try ctx_mod.takeList(ctx, []const u8, &paths);
    defer if (path_items) |slice| ctx.gpa.free(slice);
    const position_items = try ctx_mod.takeList(ctx, ast.Position, &positions);
    defer if (position_items) |slice| ctx.gpa.free(slice);
    const dot_items = try ctx_mod.takeList(ctx, ast.Position, &dots);
    defer if (dot_items) |slice| ctx.gpa.free(slice);
    const comma_items = try ctx_mod.takeList(ctx, ast.Position, &comma_positions);
    defer if (comma_items) |slice| ctx.gpa.free(slice);
    const item_list = try ctx_mod.takeList(ctx, ast.ImportContent, &items);
    defer if (item_list) |slice| ctx.gpa.free(slice);

    const base = try encode_mod.encodeNodeBase(ctx, "import_content", sig.start, sig.end());
    return ctx.builder.writeTable(ast.ImportContent, .{
        .base = base,
        .kind = kind,
        .prefixPaths = path_items,
        .prefixPoses = position_items,
        .prefixDotPoses = dot_items,
        .identifier = identifier,
        .identifierPos = identifier_pos,
        .asPos = as_pos,
        .asIdentifier = as_identifier,
        .asIdentifierPos = as_identifier_pos,
        .leftCurlPos = left_curl,
        .items = item_list,
        .commaPoses = comma_items,
        .rightCurlPos = right_curl,
    });
}

fn encodeFeaturesDirective(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.FeaturesDirective {
    const kw = ctx.findSig(sig.node, sig.start, .kw_features);
    const set = ctx.findSig(sig.node, sig.start, .features_set) orelse return error.MalformedNode;

    var annotations: std.ArrayListUnmanaged(ast.Annotation) = .empty;
    defer annotations.deinit(ctx.gpa);
    var cursor = sig.start;
    for (sig.node.children()) |child| {
        if (child.kind == .annotation) {
            try annotations.append(ctx.gpa, try decl.encodeAnnotation(ctx, .{ .node = child, .start = cursor, .index = 0 }));
        }
        cursor += child.text_len;
    }

    const annotation_items = try ctx_mod.takeList(ctx, ast.Annotation, &annotations);
    defer if (annotation_items) |slice| ctx.gpa.free(slice);

    const base = try encode_mod.encodeNodeBase(ctx, "features_directive", sig.start, sig.end());
    const features_set = try encodeFeaturesSet(ctx, set);
    return ctx.builder.writeTable(ast.FeaturesDirective, .{
        .base = base,
        .annotations = annotation_items,
        .featuresSet = features_set,
        .featuresPos = if (kw) |p| try ctx.pos(p.start) else null,
    });
}

fn encodeFeaturesSet(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.FeaturesSet {
    const l = ctx.findSig(sig.node, sig.start, .l_curl);
    const r = ctx.findSig(sig.node, sig.start, .r_curl);
    var ids: std.ArrayListUnmanaged(ast.FeatureId) = .empty;
    defer ids.deinit(ctx.gpa);
    var commas: std.ArrayListUnmanaged(ast.Position) = .empty;
    defer commas.deinit(ctx.gpa);
    var cursor = sig.start;
    for (sig.node.children()) |child| {
        if (child.kind == .feature_id) {
            try ids.append(ctx.gpa, try encodeFeatureId(ctx, .{ .node = child, .start = cursor, .index = 0 }));
        } else if (child.kind == .comma) {
            try commas.append(ctx.gpa, try ctx.pos(cursor));
        }
        cursor += child.text_len;
    }

    const id_items = try ctx_mod.takeList(ctx, ast.FeatureId, &ids);
    defer if (id_items) |slice| ctx.gpa.free(slice);
    const comma_items = try ctx_mod.takeList(ctx, ast.Position, &commas);
    defer if (comma_items) |slice| ctx.gpa.free(slice);

    const base = try encode_mod.encodeNodeBase(ctx, "features_set", sig.start, sig.end());
    return ctx.builder.writeTable(ast.FeaturesSet, .{
        .base = base,
        .lCurlPos = if (l) |p| try ctx.pos(p.start) else null,
        .content = id_items,
        .commaPoses = comma_items,
        .rCurlPos = if (r) |p| try ctx.pos(p.start) else null,
    });
}

fn encodeFeatureId(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.FeatureId {
    var names: std.ArrayListUnmanaged([]const u8) = .empty;
    defer names.deinit(ctx.gpa);
    var positions: std.ArrayListUnmanaged(ast.Position) = .empty;
    defer positions.deinit(ctx.gpa);
    var dots: std.ArrayListUnmanaged(ast.Position) = .empty;
    defer dots.deinit(ctx.gpa);
    var cursor = sig.start;
    for (sig.node.children()) |child| {
        if (child.kind == .identifier) {
            try names.append(ctx.gpa, child.tokenText() orelse return error.MalformedNode);
            try positions.append(ctx.gpa, try ctx.pos(cursor));
        } else if (child.kind == .dot) {
            try dots.append(ctx.gpa, try ctx.pos(cursor));
        }
        cursor += child.text_len;
    }

    const name_items = try ctx_mod.takeList(ctx, []const u8, &names);
    defer if (name_items) |slice| ctx.gpa.free(slice);
    const position_items = try ctx_mod.takeList(ctx, ast.Position, &positions);
    defer if (position_items) |slice| ctx.gpa.free(slice);
    const dot_items = try ctx_mod.takeList(ctx, ast.Position, &dots);
    defer if (dot_items) |slice| ctx.gpa.free(slice);

    const base = try encode_mod.encodeNodeBase(ctx, "feature_id", sig.start, sig.end());
    return ctx.builder.writeTable(ast.FeatureId, .{
        .base = base,
        .identifiers = name_items,
        .identPoses = position_items,
        .dotPoses = dot_items,
    });
}
