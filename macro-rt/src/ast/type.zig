// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 类型节点的编码。
//!
//! 类型列表中的逗号位置属于列表节点，编码每个元素时由调用方传入紧随其后的逗号位置，
//! 解码侧据此还原分隔符。

const std = @import("std");
const common = @import("common");
const ctx_mod = @import("ctx.zig");
const schema = @import("schema.zig");
const token = @import("token.zig");
const expr = @import("expr.zig");
const encode_mod = @import("encode.zig");

const Ctx = ctx_mod.Ctx;
const Sig = ctx_mod.Sig;
const ast = ctx_mod.ast;
const GreenNode = common.GreenNode;
const SyntaxKind = common.SyntaxKind;

/// 命名参数类型：`x: T` 中的名字与冒号位置。
pub const TypeName = struct {
    text: []const u8,
    colon: ?ast.Position = null,
};

/// 类型编码选项。
pub const Options = struct {
    /// 紧随该类型之后的逗号位置。
    comma: ?ast.Position = null,
    /// 紧随该类型之后的 `&` 位置。
    ///
    /// `class A <: B & C`、`enum E <: I1 & I2` 这类上界列表里的 `&` 记在前一个类型上
    /// （`Type::bitAndPos`），读端按 `TypeBase.bit_and_pos` 逐个还原。
    bit_and: ?ast.Position = null,
    /// 命名参数类型的名字与冒号；普通类型为 `null`。
    name: ?TypeName = null,
};

/// 判定该 CST 节点是否是类型。
pub fn isTypeKind(kind: SyntaxKind) bool {
    return switch (kind) {
        .primitive_type, .path_type, .paren_type, .tuple_type, .func_type, .option_type, .varray_type, .constant_type, .this_type => true,
        else => false,
    };
}

/// 根类型的 `ast_kind`。
pub fn astKindOf(ctx: *Ctx, sig: Sig) ?[]const u8 {
    _ = ctx;
    return switch (sig.node.kind) {
        .path_type => if (pathSegmentCount(sig.node) > 1) "qualified_type" else "ref_type",
        else => schema.astKind(sig.node.kind),
    };
}

/// 编码一个类型节点。
pub fn encodeType(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Type {
    return encodeTypeOpt(ctx, sig, .{});
}

/// 带选项编码一个类型节点。
pub fn encodeTypeOpt(ctx: *Ctx, sig: Sig, options: Options) ctx_mod.Error!ast.Type {
    const ast_kind = astKindOf(ctx, sig) orelse return error.MalformedNode;
    const base = try encodeTypeBase(ctx, ast_kind, sig, options);
    const variant: ast.AnyType = switch (sig.node.kind) {
        .primitive_type => .{ .PRIMITIVE_TYPE = try encodePrimitive(ctx, sig, options) },
        .path_type => return encodePath(ctx, sig, options),
        .paren_type => .{ .PAREN_TYPE = try encodeParen(ctx, sig) },
        .tuple_type => .{ .TUPLE_TYPE = try encodeTuple(ctx, sig) },
        .func_type => .{ .FUNC_TYPE = try encodeFunc(ctx, sig) },
        .option_type => .{ .OPTION_TYPE = try encodeOption(ctx, sig) },
        .varray_type => .{ .VARRAY_TYPE = try encodeVArray(ctx, sig) },
        .constant_type => .{ .CONSTANT_TYPE = try encodeConstant(ctx, sig) },
        .this_type => .{ .THIS_TYPE = try ctx.builder.writeTable(ast.ThisType, .{ .base = base }) },
        .func_param => {
            const named = try encodeNamedParam(ctx, sig, options);
            return named;
        },
        else => return error.MalformedNode,
    };
    return ctx.builder.writeTable(ast.Type, .{ .base = base, .type_type = variant });
}

/// 编码 `TypeBase`。
fn encodeTypeBase(ctx: *Ctx, ast_kind: []const u8, sig: Sig, options: Options) ctx_mod.Error!ast.TypeBase {
    const node_base = try encode_mod.encodeNodeBase(ctx, ast_kind, sig.start, sig.end());
    return ctx.builder.writeTable(ast.TypeBase, .{
        .base = node_base,
        .comma_pos = options.comma,
        .type_parameter_name = if (options.name) |name| name.text else null,
        .colon_pos = if (options.name) |name| name.colon else null,
        .bit_and_pos = options.bit_and,
    });
}

/// 类型实参列表的编码结果：左右尖括号位置与实参类型。
pub const TypeArguments = struct {
    /// 左尖括号位置。
    left: ?ast.Position = null,
    /// 实参类型列表。
    items: ?[]ast.Type = null,
    /// 右尖括号位置。
    right: ?ast.Position = null,

    /// 释放实参切片。
    pub fn deinit(self: TypeArguments, ctx: *Ctx) void {
        if (self.items) |slice| ctx.gpa.free(slice);
    }
};

/// 编码 `<T, U>` 形式的类型实参列表。
///
/// 列表分隔逗号记在前一个实参上（`ParseType.cpp` 的 `ret->types.back()->commaPos`），
/// 读端（`parse_expr.cj` 的 `generateRefExpr`）逐个实参读 `comma_pos` 拼出逗号。
/// 返回值里的 `items` 由 `ctx.gpa` 分配，调用方用 [`TypeArguments.deinit`] 释放。
pub fn encodeTypeArgumentList(ctx: *Ctx, list: Sig) ctx_mod.Error!TypeArguments {
    var out: TypeArguments = .{};
    var items: std.ArrayListUnmanaged(ast.Type) = .empty;
    defer items.deinit(ctx.gpa);
    var collected: std.ArrayListUnmanaged(ctx_mod.ListItem) = .empty;
    defer collected.deinit(ctx.gpa);
    try ctx.collectListItems(list.node, list.start, isTypeKind, null, &collected);
    for (collected.items) |item| {
        try items.append(ctx.gpa, try encodeTypeOpt(ctx, item.sig, .{ .comma = item.comma }));
    }
    if (ctx.findSig(list.node, list.start, .less)) |left| out.left = try ctx.pos(left.start);
    if (ctx.findSig(list.node, list.start, .greater)) |right| out.right = try ctx.pos(right.start);
    out.items = try ctx_mod.takeList(ctx, ast.Type, &items);
    return out;
}

fn encodePrimitive(ctx: *Ctx, sig: Sig, options: Options) ctx_mod.Error!ast.PrimitiveType {
    const text = try ctx.nodeText(sig.node, sig.start);
    const kind = primitiveKind(sig.node) orelse return error.MalformedNode;
    const base = try encodeTypeBase(ctx, "primitive_type", sig, options);
    return ctx.builder.writeTable(ast.PrimitiveType, .{
        .base = base,
        .type_str = text,
        .kind = @backingInt(kind),
    });
}

fn encodeParen(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.ParenType {
    const l_paren = ctx.findSig(sig.node, sig.start, .l_paren);
    const r_paren = ctx.findSig(sig.node, sig.start, .r_paren);
    const inner = firstTypeSig(ctx, sig) orelse return error.MalformedNode;
    const inner_type = try encodeType(ctx, inner);
    const base = try encodeTypeBase(ctx, "paren_type", sig, .{});
    return ctx.builder.writeTable(ast.ParenType, .{
        .base = base,
        .left_paren_pos = if (l_paren) |p| try ctx.pos(p.start) else null,
        .type = inner_type,
        .right_paren_pos = if (r_paren) |p| try ctx.pos(p.start) else null,
    });
}

fn encodeTuple(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.TupleType {
    const l_paren = ctx.findSig(sig.node, sig.start, .l_paren);
    const r_paren = ctx.findSig(sig.node, sig.start, .r_paren);

    var types: std.ArrayListUnmanaged(ast.Type) = .empty;
    defer types.deinit(ctx.gpa);
    var commas: std.ArrayListUnmanaged(ast.Position) = .empty;
    defer commas.deinit(ctx.gpa);

    var cursor = sig.start;
    var pending_comma: ?ast.Position = null;
    for (sig.node.children()) |child| {
        if (child.kind == .comma) {
            pending_comma = try ctx.pos(cursor);
        } else if (!ctx_mod.isTrivia(child.kind)) {
            const child_sig: Sig = .{ .node = child, .start = cursor, .index = 0 };
            if (isTypeKind(child.kind) or child.kind == .func_param) {
                try types.append(ctx.gpa, try encodeTypeOpt(ctx, child_sig, .{ .comma = pending_comma }));
                if (pending_comma) |p| {
                    try commas.append(ctx.gpa, p);
                    pending_comma = null;
                }
            }
        }
        cursor += child.text_len;
    }

    const items = try ctx_mod.takeList(ctx, ast.Type, &types);
    defer if (items) |slice| ctx.gpa.free(slice);
    const comma_items = try ctx_mod.takeList(ctx, ast.Position, &commas);
    defer if (comma_items) |slice| ctx.gpa.free(slice);

    const base = try encodeTypeBase(ctx, "tuple_type", sig, .{});
    return ctx.builder.writeTable(ast.TupleType, .{
        .base = base,
        .field_types = items,
        .left_paren_pos = if (l_paren) |p| try ctx.pos(p.start) else null,
        .right_paren_pos = if (r_paren) |p| try ctx.pos(p.start) else null,
        .comma_pos_vector = comma_items,
    });
}

fn encodeFunc(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.FuncType {
    const l_paren = ctx.findSig(sig.node, sig.start, .l_paren);
    const r_paren = ctx.findSig(sig.node, sig.start, .r_paren);
    const arrow = ctx.findSig(sig.node, sig.start, .arrow);

    var params: std.ArrayListUnmanaged(ast.Type) = .empty;
    defer params.deinit(ctx.gpa);
    var ret: ?ast.Type = null;
    var seen_arrow = false;
    var pending_comma: ?ast.Position = null;

    var cursor = sig.start;
    for (sig.node.children()) |child| {
        if (child.kind == .comma) {
            pending_comma = try ctx.pos(cursor);
        } else if (child.kind == .arrow) {
            seen_arrow = true;
            pending_comma = null;
        } else if (!ctx_mod.isTrivia(child.kind)) {
            const child_sig: Sig = .{ .node = child, .start = cursor, .index = 0 };
            if (seen_arrow) {
                if (isTypeKind(child.kind)) ret = try encodeType(ctx, child_sig);
            } else if (isTypeKind(child.kind) or child.kind == .func_param) {
                try params.append(ctx.gpa, try encodeTypeOpt(ctx, child_sig, .{ .comma = pending_comma }));
                pending_comma = null;
            }
        }
        cursor += child.text_len;
    }
    if (ret == null) return error.MalformedNode;

    const param_items = try ctx_mod.takeList(ctx, ast.Type, &params);
    defer if (param_items) |slice| ctx.gpa.free(slice);

    const base = try encodeTypeBase(ctx, "func_type", sig, .{});
    return ctx.builder.writeTable(ast.FuncType, .{
        .base = base,
        .left_paren_pos = if (l_paren) |p| try ctx.pos(p.start) else null,
        .param_types = param_items,
        .right_paren_pos = if (r_paren) |p| try ctx.pos(p.start) else null,
        .arrow_pos = if (arrow) |p| try ctx.pos(p.start) else null,
        .ret_type = ret,
    });
}

fn encodeOption(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.OptionType {
    var quests: std.ArrayListUnmanaged(ast.Position) = .empty;
    defer quests.deinit(ctx.gpa);
    var component: ?ast.Type = null;

    var cursor = sig.start;
    for (sig.node.children()) |child| {
        const child_sig: Sig = .{ .node = child, .start = cursor, .index = 0 };
        if (child.kind == .quest) {
            try quests.append(ctx.gpa, try ctx.pos(cursor));
        } else if (!ctx_mod.isTrivia(child.kind)) {
            if (isTypeKind(child.kind)) component = try encodeType(ctx, child_sig);
        }
        cursor += child.text_len;
    }
    if (component == null) return error.MalformedNode;

    const quest_items = try ctx_mod.takeList(ctx, ast.Position, &quests);
    defer if (quest_items) |slice| ctx.gpa.free(slice);

    const base = try encodeTypeBase(ctx, "option_type", sig, .{});
    return ctx.builder.writeTable(ast.OptionType, .{
        .base = base,
        .component_type = component,
        .quest_num = @intCast(quest_items.?.len),
        .quest_vector = quest_items,
    });
}

fn encodeVArray(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.VArrayType {
    const varray_pos = ctx.findSig(sig.node, sig.start, .kw_varray);
    const l_angle = ctx.findSig(sig.node, sig.start, .less);
    const r_angle = ctx.findSig(sig.node, sig.start, .greater);
    var type_arg: ?ast.Type = null;
    var constant: ?ast.Type = null;

    var cursor = sig.start;
    for (sig.node.children()) |child| {
        const child_sig: Sig = .{ .node = child, .start = cursor, .index = 0 };
        if (isTypeKind(child.kind)) {
            if (type_arg == null) type_arg = try encodeType(ctx, child_sig) else constant = try encodeType(ctx, child_sig);
        }
        cursor += child.text_len;
    }
    if (type_arg == null or constant == null) return error.MalformedNode;

    const base = try encodeTypeBase(ctx, "varray_type", sig, .{});
    return ctx.builder.writeTable(ast.VArrayType, .{
        .base = base,
        .varrayPos = if (varray_pos) |p| try ctx.pos(p.start) else null,
        .leftAnglePos = if (l_angle) |p| try ctx.pos(p.start) else null,
        .typeArgument = type_arg,
        .constantType = constant,
        .rightAnglePos = if (r_angle) |p| try ctx.pos(p.start) else null,
    });
}

fn encodeConstant(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.ConstantType {
    const dollar = ctx.findSig(sig.node, sig.start, .dollar);
    const value = expr.firstExprSig(ctx, sig) orelse return error.MalformedNode;
    const const_expr = try expr.encodeExpr(ctx, value);
    const base = try encodeTypeBase(ctx, "constant_type", sig, .{});
    return ctx.builder.writeTable(ast.ConstantType, .{
        .base = base,
        .constantExpr = const_expr,
        .dollarPos = if (dollar) |p| try ctx.pos(p.start) else null,
    });
}

/// `(x: T)` 形式的命名参数类型：名字与冒号写入 `TypeBase`，类型本身按普通类型编码。
fn encodeNamedParam(ctx: *Ctx, sig: Sig, options: Options) ctx_mod.Error!ast.Type {
    const ident = ctx.findSig(sig.node, sig.start, .identifier) orelse return error.MalformedNode;
    const colon = ctx.findSig(sig.node, sig.start, .colon);
    const type_sig = firstTypeSig(ctx, sig) orelse return error.MalformedNode;
    var opts = options;
    opts.name = .{
        .text = ident.node.tokenText() orelse return error.MalformedNode,
        .colon = if (colon) |p| try ctx.pos(p.start) else null,
    };
    return encodeTypeOpt(ctx, type_sig, opts);
}

/// 把类型节点编码为 `RefType`（`GenericConstraint.type` 的字段类型）。
pub fn encodeRefType(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.RefType {
    if (sig.node.kind != .path_type) return error.MalformedNode;
    const segment = nthPathSegment(ctx, sig.node, sig.start, 0) orelse return error.MalformedNode;
    const base = try encodeTypeBase(ctx, "ref_type", sig, .{});
    return encodeRefSegment(ctx, base, segment);
}

fn encodeRefSegment(ctx: *Ctx, base: ast.TypeBase, segment: Sig) ctx_mod.Error!ast.RefType {
    const ident = ctx.findSig(segment.node, segment.start, .identifier) orelse return error.MalformedNode;
    const args_sig = ctx.findSig(segment.node, segment.start, .type_argument_list);
    const args = if (args_sig) |list| try encodeTypeArgumentList(ctx, list) else TypeArguments{};
    defer args.deinit(ctx);
    const reference = try token.encodeReference(ctx, ident);
    return ctx.builder.writeTable(ast.RefType, .{
        .base = base,
        .ref = reference,
        .left_angle_pos = args.left,
        .type_arguments = args.items,
        .right_angle_pos = args.right,
    });
}

fn encodePath(ctx: *Ctx, sig: Sig, options: Options) ctx_mod.Error!ast.Type {
    const segments = pathSegmentCount(sig.node);
    if (segments == 0) return error.MalformedNode;

    var base: ?ast.Type = null;
    var index: usize = 0;
    while (index < segments) : (index += 1) {
        const segment = nthPathSegment(ctx, sig.node, sig.start, index) orelse return error.MalformedNode;
        const ident = ctx.findSig(segment.node, segment.start, .identifier) orelse return error.MalformedNode;
        const args_sig = ctx.findSig(segment.node, segment.start, .type_argument_list);
        const args = if (args_sig) |list| try encodeTypeArgumentList(ctx, list) else TypeArguments{};
        defer args.deinit(ctx);

        if (index == 0) {
            const ref = try token.encodeReference(ctx, ident);
            const segment_base = try encodeTypeBase(ctx, "ref_type", sig, options);
            const ref_type = try ctx.builder.writeTable(ast.RefType, .{
                .base = segment_base,
                .ref = ref,
                .left_angle_pos = args.left,
                .type_arguments = args.items,
                .right_angle_pos = args.right,
            });
            base = try ctx.builder.writeTable(ast.Type, .{ .base = segment_base, .type_type = .{ .REF_TYPE = ref_type } });
        } else {
            const previous = base orelse return error.MalformedNode;
            const dot = findDotBefore(ctx, sig.node, sig.start, segment.start);
            const segment_base = try encodeTypeBase(ctx, "qualified_type", sig, options);
            const qualified = try ctx.builder.writeTable(ast.QualifiedType, .{
                .base = segment_base,
                .base_type = previous,
                .dot_pos = dot,
                .field = ident.node.tokenText() orelse return error.MalformedNode,
                .field_pos = try ctx.pos(ident.start),
                .left_angle_pos = args.left,
                .type_arguments = args.items,
                .right_angle_pos = args.right,
            });
            base = try ctx.builder.writeTable(ast.Type, .{ .base = segment_base, .type_type = .{ .QUALIFIED_TYPE = qualified } });
        }
    }
    return base orelse error.MalformedNode;
}

fn pathSegmentCount(node: *const GreenNode) usize {
    var n: usize = 0;
    for (node.children()) |child| {
        if (child.kind == .path_segment) n += 1;
    }
    return n;
}

fn nthPathSegment(ctx: *Ctx, node: *const GreenNode, start: u32, n: usize) ?Sig {
    var cursor = start;
    var seen: usize = 0;
    for (node.children()) |child| {
        if (child.kind == .path_segment) {
            if (seen == n) return .{ .node = child, .start = cursor, .index = 0 };
            seen += 1;
        }
        cursor += child.text_len;
    }
    _ = ctx;
    return null;
}

fn findDotBefore(ctx: *Ctx, node: *const GreenNode, start: u32, target: u32) ?ast.Position {
    var cursor = start;
    for (node.children()) |child| {
        if (child.kind == .dot and cursor < target) return ctx.pos(cursor) catch null;
        cursor += child.text_len;
    }
    return null;
}

/// 首个非平凡类型子节点。
pub fn firstTypeSig(ctx: *Ctx, sig: Sig) ?Sig {
    _ = ctx;
    return ctx_mod.firstSig(sig, isTypeKind);
}

fn primitiveKind(node: *const GreenNode) ?schema.TypeKind {
    const kw = node.childOfKind(.kw_int8) orelse node.childOfKind(.kw_int16) orelse node.childOfKind(.kw_int32) orelse
        node.childOfKind(.kw_int64) orelse node.childOfKind(.kw_int_native) orelse node.childOfKind(.kw_uint8) orelse
        node.childOfKind(.kw_uint16) orelse node.childOfKind(.kw_uint32) orelse node.childOfKind(.kw_uint64) orelse
        node.childOfKind(.kw_uint_native) orelse node.childOfKind(.kw_float16) orelse node.childOfKind(.kw_float32) orelse
        node.childOfKind(.kw_float64) orelse node.childOfKind(.kw_rune) orelse node.childOfKind(.kw_bool) orelse
        node.childOfKind(.kw_nothing) orelse node.childOfKind(.kw_unit);
    const found = kw orelse return null;
    return switch (found.kind) {
        .kw_unit => .unit,
        .kw_int8 => .int8,
        .kw_int16 => .int16,
        .kw_int32 => .int32,
        .kw_int64 => .int64,
        .kw_int_native => .int_native,
        .kw_uint8 => .uint8,
        .kw_uint16 => .uint16,
        .kw_uint32 => .uint32,
        .kw_uint64 => .uint64,
        .kw_uint_native => .uint_native,
        .kw_float16 => .float16,
        .kw_float32 => .float32,
        .kw_float64 => .float64,
        .kw_rune => .rune,
        .kw_bool => .boolean,
        .kw_nothing => .nothing,
        else => null,
    };
}

test "原始类型编号" {
    try std.testing.expectEqual(@as(u16, 5), @backingInt(schema.TypeKind.int64));
    try std.testing.expectEqual(@as(u16, 19), @backingInt(schema.TypeKind.boolean));
}
