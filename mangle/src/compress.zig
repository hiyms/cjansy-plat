// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 符号名字压缩：把重复出现的名字片段替换为 `Y<序号编码>`。
//!
//! 压缩只作用于以 `_C` 开头、按嵌套声明文法编码的符号；全局初始化函数与已经压缩过的符号原样返回。

const std = @import("std");
const consts = @import("consts.zig");
const number = @import("number.zig");
const symbol_parse = @import("symbol_parse.zig");

/// 压缩可能产生的错误。
pub const Error = std.mem.Allocator.Error;

/// 内部压缩入口的返回值，显式标记切片所有权。
///
/// 指针内存约定：`owned` 为假时 `slice` 借用输入，调用方不得释放；`owned` 为真时
/// `slice` 由传入的 `alloc` 分配，调用方可用 `deinit` 释放。
pub const InResult = struct {
    /// 压缩结果；所有权由 `owned` 标记。
    slice: []const u8,
    /// 为真表示 `slice` 由 `alloc` 分配。
    owned: bool,

    /// 释放拥有所有权的切片；借用结果不做任何操作。
    ///
    /// 指针内存约定：`alloc` 必须与生成该结果时为同一分配器；只释放 `owned` 为真的切片。
    pub fn deinit(self: InResult, alloc: std.mem.Allocator) void {
        if (self.owned) alloc.free(self.slice);
    }
};

/// 路径实体的种类。
pub const EntityType = enum {
    name,
    package,
    anonymous,
    general_function,
    generic_function,
    generic_data,
    extend,
    lambda,
    error_entity_type,
};

/// 类型的种类。
pub const BaseType = enum {
    primitive_type,
    raw_array_type,
    varray_type,
    tuple_type,
    cpointer_type,
    cstring_type,
    generic_type,
    enum_type,
    struct_type,
    class_type,
    function_type,
    error_base_type,
};

/// 压缩过程中还原出的类型节点。
pub const CjType = struct {
    mangled_name: []const u8 = "",
    base: BaseType = .error_base_type,
    generic_tys: []const *CjType = &.{},
    pkg: []const u8 = "",
    name: []const u8 = "",
    ret: ?*const CjType = null,
    param_tys: []const *CjType = &.{},
    element_tys: []const *CjType = &.{},
    /// 数组与指针类型的元素类型，解析时直接保留，避免展开阶段重复解析。
    elem: ?*const CjType = null,
};

/// 压缩过程中还原出的路径实体。
pub const Entity = struct {
    mangled_name: []const u8,
    kind: EntityType,
    generic_tys: []const *CjType = &.{},
    param_tys: []const *CjType = &.{},
    extend_ty: ?*const CjType = null,
    file_id: []const u8 = "",
    local_id: []const u8 = "",
};

/// 压缩一个符号。
///
/// 指针内存约定：返回值由 `gpa` 分配，调用方负责释放。
pub fn compress(gpa: std.mem.Allocator, mangled: []const u8) Error![]const u8 {
    const result = try compressIn(gpa, mangled, false);
    if (result.owned) return result.slice;
    return gpa.dupe(u8, result.slice);
}

/// 用内部 `alloc` 压缩一个符号，返回带所有权标记的结果。
///
/// 指针内存约定：不需要压缩、无法识别声明前缀或 `is_type` 为真时返回 `owned = false` 的
/// **借用**结果（`slice` 指向 `mangled`）；需要压缩时 `owned = true`，`slice` 由 `alloc`
/// 分配，内部临时缓冲由实现自行释放，调用方只需通过 `InResult.deinit` 释放拥有所有权的切片。
pub fn compressIn(alloc: std.mem.Allocator, mangled: []const u8, is_type: bool) Error!InResult {
    const stripped = stripCangjieAt(mangled);
    if (stripped.len == 0 or is_type) return .{ .slice = mangled, .owned = false };
    if (!std.mem.startsWith(u8, stripped, consts.cangjie_prefix)) return .{ .slice = mangled, .owned = false };
    if (symbol_parse.isCompressed(stripped)) return .{ .slice = mangled, .owned = false };
    const body = stripped[consts.cangjie_prefix.len..];
    if (symbol_parse.isGlobalEncode(body)) return .{ .slice = mangled, .owned = false };

    // 解析与压缩过程产生大量仅本函数使用的临时节点，统一放在内部 arena 中，结束时一并释放。
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const work = arena.allocator();
    const base_prefix_len = mangled.len - body.len;
    var prefix_len = base_prefix_len;
    var compressed: std.ArrayListUnmanaged(u8) = .empty;
    var abandon_compression = false;
    if (symbol_parse.isDefaultParamFuncEncode(body)) {
        var entities: std.ArrayListUnmanaged(Entity) = .empty;
        var remaining: []const u8 = "";
        if (try tryParsePath(work, body[consts.func_para_init_prefix.len..], &entities, &remaining)) return .{ .slice = mangled, .owned = false };
        prefix_len += consts.func_para_init_prefix.len;
        abandon_compression = try spanningFuncTree(
            work,
            entities.items,
            remaining,
            &compressed,
            .default_param,
        ) == .abandon;
    } else if (std.mem.startsWith(u8, body, consts.nested_prefix)) {
        var entities: std.ArrayListUnmanaged(Entity) = .empty;
        var remaining: []const u8 = "";
        if (try tryParsePath(work, body[consts.nested_prefix.len..], &entities, &remaining)) return .{ .slice = mangled, .owned = false };
        prefix_len += consts.nested_prefix.len;
        const mode: SpanMode = if (symbol_parse.isVarDeclEncode(remaining)) .variable else .function;
        abandon_compression = try spanningFuncTree(work, entities.items, remaining, &compressed, mode) == .abandon;
    } else {
        return .{ .slice = mangled, .owned = false };
    }
    if (abandon_compression) return .{ .slice = mangled, .owned = false };

    const out = try work.alloc(u8, prefix_len + compressed.items.len);
    @memcpy(out[0..prefix_len], mangled[0..prefix_len]);
    @memcpy(out[prefix_len..], compressed.items);
    return .{ .slice = try alloc.dupe(u8, out), .owned = true };
}

/// 尾部的展开模式。
const SpanMode = enum { variable, function, default_param };

/// 尾部展开结果：`.completed` 表示保留压缩结果，`.abandon` 表示放弃压缩并返回原符号。
const SpanOutcome = enum { completed, abandon };

/// 去掉标识符前置的 `@`。
fn stripCangjieAt(identifier: []const u8) []const u8 {
    if (identifier.len != 0 and identifier[0] == consts.at_prefix[0]) return identifier[1..];
    return identifier;
}

/// 类型解析上下文。
const TypeParser = struct {
    alloc: std.mem.Allocator,
    text: []const u8,
    compressed: bool = false,

    /// 在 arena 中分配一个类型节点。
    fn makeType(self: *TypeParser, value: CjType) Error!*CjType {
        const node = try self.alloc.create(CjType);
        node.* = value;
        return node;
    }

    /// 取指定位置的字符；越界时返回 `0`，与编译器按位置读取字符的行为一致。
    fn charAt(self: *TypeParser, idx: usize) u8 {
        if (idx >= self.text.len) return 0;
        return self.text[idx];
    }

    /// 解析类型实参列表 `I <类型>+ E`。
    fn forwardGenericTypes(self: *TypeParser, tys: *std.ArrayListUnmanaged(*CjType), idx: usize) Error!usize {
        const next = try self.forwardTypes(tys, idx + 1);
        if (self.compressed) return idx;
        if (next < self.text.len and self.text[next] == consts.suffix[0]) return next + 1;
        return idx;
    }

    /// 解析用户定义类型 `CN<包名><名字>E` 或 `CN<包名><名字>I<类型>+E`。
    fn forwardClassType(
        self: *TypeParser,
        base: BaseType,
        tys: *std.ArrayListUnmanaged(*CjType),
        start: usize,
    ) Error!usize {
        _ = symbol_parse.forwardCompressed(self.text, start, &self.compressed);
        if (self.compressed) return start;
        const valid = start + consts.special_name_len < self.text.len and
            (self.text[start] == 'C' or self.text[start] == 'R' or self.text[start] == 'N') and
            self.text[start + 1] == consts.nested_prefix[0];
        if (!valid) {
            try tys.append(self.alloc, try self.makeType(.{ .base = .error_base_type }));
            return start;
        }
        var idx = start + consts.special_name_len;
        const pkg_start = idx;
        idx = symbol_parse.forwardPackageName(self.text, idx, &self.compressed);
        if (self.compressed) return start;
        const pkg = self.text[pkg_start..idx];
        const name_start = idx;
        idx = symbol_parse.forwardName(self.text, &self.compressed, idx);
        if (self.compressed) return start;
        const name = self.text[name_start..idx];

        var generic_tys: std.ArrayListUnmanaged(*CjType) = .empty;
        if (idx < self.text.len and self.text[idx] == consts.generic_prefix[0]) {
            const generic_end = try self.forwardGenericTypes(&generic_tys, idx);
            if (self.compressed) return start;
            if (idx != generic_end) {
                try tys.append(self.alloc, try self.makeType(.{
                    .mangled_name = self.text[start..generic_end],
                    .base = base,
                    .generic_tys = try generic_tys.toOwnedSlice(self.alloc),
                    .pkg = pkg,
                    .name = name,
                }));
                return generic_end;
            }
        } else if (idx < self.text.len and self.text[idx] == consts.suffix[0]) {
            try tys.append(self.alloc, try self.makeType(.{
                .mangled_name = self.text[start .. idx + 1],
                .base = base,
                .pkg = pkg,
                .name = name,
            }));
            return idx + 1;
        }
        try tys.append(self.alloc, try self.makeType(.{
            .base = .error_base_type,
            .pkg = pkg,
            .name = name,
        }));
        return start;
    }

    /// 解析函数类型 `F0|FC<返回类型><参数类型>*E`。
    fn forwardFunctionType(
        self: *TypeParser,
        tys: *std.ArrayListUnmanaged(*CjType),
        start: usize,
    ) Error!usize {
        _ = symbol_parse.forwardCompressed(self.text, start, &self.compressed);
        if (self.compressed) return start;
        var ret_tys: std.ArrayListUnmanaged(*CjType) = .empty;
        var param_tys: std.ArrayListUnmanaged(*CjType) = .empty;
        var idx = try self.forwardType(&ret_tys, start + consts.special_name_len);
        if (self.compressed) return start;
        idx = try self.forwardTypes(&param_tys, idx);
        if (self.compressed) return start;
        const ret = if (ret_tys.items.len != 0) ret_tys.items[0] else &CjType{ .base = .error_base_type };
        if (idx < self.text.len and self.text[idx] == consts.suffix[0]) {
            try tys.append(self.alloc, try self.makeType(.{
                .mangled_name = self.text[start .. idx + 1],
                .base = .function_type,
                .ret = ret,
                .param_tys = try param_tys.toOwnedSlice(self.alloc),
            }));
            return idx + 1;
        }
        try tys.append(self.alloc, try self.makeType(.{
            .base = .error_base_type,
            .ret = ret,
            .param_tys = param_tys.items,
        }));
        return start;
    }

    /// 解析元组类型 `T<个数编码><类型>*E`。
    fn forwardTupleType(
        self: *TypeParser,
        tys: *std.ArrayListUnmanaged(*CjType),
        start: usize,
    ) Error!usize {
        _ = symbol_parse.forwardCompressed(self.text, start, &self.compressed);
        if (self.compressed) return start;
        var element_tys: std.ArrayListUnmanaged(*CjType) = .empty;
        var idx = start + 1;
        if (idx < self.text.len) idx = symbol_parse.forwardNumber(self.text, idx);
        if (idx < self.text.len) {
            const end = try self.forwardTypes(&element_tys, idx);
            if (self.compressed) return start;
            if (idx != end and self.charAt(end) == consts.suffix[0]) {
                try tys.append(self.alloc, try self.makeType(.{
                    .mangled_name = self.text[start .. end + 1],
                    .base = .tuple_type,
                    .element_tys = try element_tys.toOwnedSlice(self.alloc),
                }));
                return end + 1;
            }
        }
        try tys.append(self.alloc, try self.makeType(.{ .base = .error_base_type, .element_tys = element_tys.items }));
        return start;
    }

    /// 解析指针类型 `P<类型>`，并把解析出的元素类型写入 `element`。
    fn forwardCPointer(self: *TypeParser, start: usize, element: *?*const CjType) Error!usize {
        _ = symbol_parse.forwardCompressed(self.text, start, &self.compressed);
        if (self.compressed) return start;
        var tys: std.ArrayListUnmanaged(*CjType) = .empty;
        const next = try self.forwardType(&tys, start + 1);
        if (tys.items.len != 0) element.* = tys.items[0];
        return next;
    }

    /// 解析原始数组与变长数组类型 `A|V<个数编码><类型>`，并把元素类型写入 `element`。
    fn forwardArrayType(self: *TypeParser, start: usize, element: *?*const CjType) Error!usize {
        _ = symbol_parse.forwardCompressed(self.text, start, &self.compressed);
        if (self.compressed) return start;
        var idx = start + 1;
        if (idx < self.text.len) idx = symbol_parse.forwardNumber(self.text, idx);
        if (idx < self.text.len) {
            var tys: std.ArrayListUnmanaged(*CjType) = .empty;
            const end = try self.forwardType(&tys, idx);
            if (self.compressed) return start;
            if (end != idx) {
                if (tys.items.len != 0) element.* = tys.items[0];
                return end;
            }
        }
        return start;
    }

    /// 解析一个类型，成功时把该类型追加到 `tys`，返回其后的位置。
    fn forwardType(self: *TypeParser, tys: *std.ArrayListUnmanaged(*CjType), start: usize) Error!usize {
        if (start >= self.text.len) return start;
        var base: BaseType = .error_base_type;
        var next = start;
        var finished = false;
        var elem: ?*const CjType = null;
        switch (self.text[start]) {
            'C' => {
                base = .class_type;
                next = try self.forwardClassType(base, tys, start);
                finished = true;
            },
            'R' => {
                base = .struct_type;
                next = try self.forwardClassType(base, tys, start);
                finished = true;
            },
            'N' => {
                base = .enum_type;
                next = try self.forwardClassType(base, tys, start);
                finished = true;
            },
            'F' => {
                if (start + 1 < self.text.len and
                    (self.text[start + 1] == '0' or self.text[start + 1] == 'C'))
                {
                    next = try self.forwardFunctionType(tys, start);
                    finished = true;
                }
            },
            'T' => {
                next = try self.forwardTupleType(tys, start);
                finished = true;
            },
            'P' => {
                base = .cpointer_type;
                next = try self.forwardCPointer(start, &elem);
            },
            'A' => {
                base = .raw_array_type;
                next = try self.forwardArrayType(start, &elem);
            },
            'V' => {
                base = .varray_type;
                next = try self.forwardArrayType(start, &elem);
            },
            'k' => {
                base = .cstring_type;
                next = start + 1;
            },
            'G' => {
                base = .generic_type;
                next = symbol_parse.forwardNumber(self.text, start + 1);
            },
            else => {
                if (symbol_parse.isPrimitiveType(self.text[start])) {
                    base = .primitive_type;
                    next = symbol_parse.forwardPrimitiveType(self.text, start);
                }
            },
        }
        if (finished) return next;
        if (self.compressed) return start;
        if (next != start) {
            if (isGeneralType(base)) {
                try tys.append(self.alloc, try self.makeType(.{
                    .mangled_name = self.text[start..next],
                    .base = base,
                    .elem = elem,
                }));
            }
            return next;
        }
        try tys.append(self.alloc, try self.makeType(.{ .base = base }));
        return start;
    }

    /// 解析连续多个类型。
    fn forwardTypes(self: *TypeParser, tys: *std.ArrayListUnmanaged(*CjType), start: usize) Error!usize {
        if (start >= self.text.len) return start;
        var idx = start;
        while (idx < self.text.len and self.text[idx] != consts.suffix[0]) {
            const next = try self.forwardType(tys, idx);
            if (next == idx or self.compressed) return next;
            idx = next;
        }
        return idx;
    }
};

/// 判断类型种类是否参与整体压缩登记。
fn isGeneralType(base: BaseType) bool {
    return switch (base) {
        .tuple_type, .function_type, .enum_type, .struct_type, .class_type => false,
        else => true,
    };
}

/// 判断实体是否在解析过程中已被追加。
fn isParsedEntity(kind: EntityType) bool {
    return switch (kind) {
        .name, .package, .anonymous, .lambda => true,
        else => false,
    };
}

/// 路径解析的一步结果。
const Step = struct {
    next: usize,
    kind: EntityType,
};

/// 解析路径中的一个泛型名字实体。
///
/// `idx` 为实体起始位置，`start` 为 `I` 的位置。
fn tryGenericPrefixPath(
    parser: *TypeParser,
    entities: *std.ArrayListUnmanaged(Entity),
    idx: usize,
    start: usize,
) Error!Step {
    const text = parser.text;
    var generic_tys: std.ArrayListUnmanaged(*CjType) = .empty;
    const next = try parser.forwardTypes(&generic_tys, start + 1);
    if (parser.compressed) return .{ .next = next, .kind = .error_entity_type };
    if (next < text.len and text[next] == consts.suffix[0]) {
        try entities.append(parser.alloc, .{
            .mangled_name = text[idx..next],
            .kind = .generic_data,
            .generic_tys = try generic_tys.toOwnedSlice(parser.alloc),
        });
        return .{ .next = next + 1, .kind = .generic_data };
    }
    if (next < text.len and text[next] == consts.func_param_type_prefix[0]) {
        var param_tys: std.ArrayListUnmanaged(*CjType) = .empty;
        const after_params = try parser.forwardTypes(&param_tys, next + 1);
        if (parser.compressed) return .{ .next = after_params, .kind = .error_entity_type };
        if (after_params < text.len and text[after_params] == consts.suffix[0]) {
            try entities.append(parser.alloc, .{
                .mangled_name = text[idx .. after_params + 1],
                .kind = .generic_function,
                .generic_tys = try generic_tys.toOwnedSlice(parser.alloc),
                .param_tys = try param_tys.toOwnedSlice(parser.alloc),
            });
            return .{ .next = after_params + 1, .kind = .generic_function };
        }
        return .{ .next = idx, .kind = .error_entity_type };
    }
    return .{ .next = idx, .kind = .error_entity_type };
}

/// 解析路径中的一个名字实体。
fn tryNamePrefixPath(
    parser: *TypeParser,
    entities: *std.ArrayListUnmanaged(Entity),
    idx: usize,
) Error!Step {
    const text = parser.text;
    var next = symbol_parse.forwardName(text, &parser.compressed, idx);
    if (parser.compressed) return .{ .next = next, .kind = .error_entity_type };
    const name_idx = next;
    if (next < text.len and text[next] == consts.count_prefix[0]) {
        next = symbol_parse.forwardNumber(text, next + 1);
    }
    if (next >= text.len) return .{ .next = next, .kind = .name };
    if (text[next] == consts.file_id_prefix[0]) {
        const file_end = symbol_parse.forwardFileNameNumber(text, name_idx + 1);
        if (file_end == name_idx + 1) return .{ .next = name_idx, .kind = .error_entity_type };
        return .{ .next = file_end, .kind = .package };
    }
    if (text[next] == consts.generic_prefix[0]) {
        return tryGenericPrefixPath(parser, entities, idx, next);
    }
    if (text[next] == consts.func_param_type_prefix[0]) {
        var param_tys: std.ArrayListUnmanaged(*CjType) = .empty;
        const after_params = try parser.forwardTypes(&param_tys, name_idx + 1);
        if (parser.compressed) return .{ .next = after_params, .kind = .error_entity_type };
        if (after_params < text.len and text[after_params] == consts.suffix[0]) {
            try entities.append(parser.alloc, .{
                .mangled_name = text[idx .. after_params + 1],
                .kind = .general_function,
                .param_tys = try param_tys.toOwnedSlice(parser.alloc),
            });
            return .{ .next = after_params + 1, .kind = .general_function };
        }
        return .{ .next = idx, .kind = .error_entity_type };
    }
    return .{ .next = name_idx, .kind = .name };
}

/// 解析路径中的一个 lambda 实体。
fn tryLambdaPath(mangled: []const u8, idx: usize) Step {
    const next = symbol_parse.forwardNumber(mangled, idx + 1);
    if (next + 1 == mangled.len and next < mangled.len and mangled[next] == consts.suffix[0]) {
        return .{ .next = idx, .kind = .error_entity_type };
    }
    if (next == idx + 1) return .{ .next = idx, .kind = .error_entity_type };
    return .{ .next = next, .kind = .lambda };
}

/// 解析路径中的一个扩展实体。
fn tryExtendPath(
    parser: *TypeParser,
    entities: *std.ArrayListUnmanaged(Entity),
    idx: usize,
) Error!Step {
    const text = parser.text;
    var base_tys: std.ArrayListUnmanaged(*CjType) = .empty;
    var next = try parser.forwardType(&base_tys, idx + 1);
    if (parser.compressed) return .{ .next = next, .kind = .error_entity_type };
    const ty_end = next;
    const extend_ty = if (base_tys.items.len != 0) base_tys.items[0] else &CjType{ .base = .error_base_type };
    if (next < text.len and text[next] == consts.file_id_prefix[0]) {
        const file_start = next;
        next = symbol_parse.forwardFileNameNumber(text, next + 1);
        const file_id = text[file_start..next];
        if (next < text.len and text[next] == consts.count_prefix[0]) {
            const local_start = next;
            next = symbol_parse.forwardNumber(text, next);
            try entities.append(parser.alloc, .{
                .mangled_name = text[idx..next],
                .kind = .extend,
                .extend_ty = extend_ty,
                .file_id = file_id,
                .local_id = text[local_start..next],
            });
            return .{ .next = next, .kind = .extend };
        }
        return .{ .next = idx, .kind = .error_entity_type };
    }
    try entities.append(parser.alloc, .{
        .mangled_name = text[idx..ty_end],
        .kind = .extend,
        .extend_ty = extend_ty,
    });
    return .{ .next = ty_end, .kind = .extend };
}

/// 解析嵌套路径，把实体追加到 `entities`，未解析部分写入 `rest`。
///
/// 返回 `true` 表示路径中出现了已压缩引用，调用方应放弃压缩。
fn tryParsePath(
    alloc: std.mem.Allocator,
    mangled: []const u8,
    entities: *std.ArrayListUnmanaged(Entity),
    rest: *[]const u8,
) Error!bool {
    var parser = TypeParser{ .alloc = alloc, .text = mangled };
    var idx: usize = 0;
    while (idx < mangled.len) {
        const ch = mangled[idx];
        var step = Step{ .next = idx, .kind = .error_entity_type };
        if (ch == consts.anonymous_variable_prefix[0]) {
            const next = symbol_parse.forwardNumber(mangled, idx + 1);
            if (next != idx + 1) step = .{ .next = next, .kind = .anonymous };
        } else if (std.ascii.isDigit(ch) or symbol_parse.isOperatorName(mangled, idx) or
            symbol_parse.isPropName(mangled, idx))
        {
            step = try tryNamePrefixPath(&parser, entities, idx);
            if (parser.compressed) return true;
        } else if (ch == consts.extend_prefix[0]) {
            step = try tryExtendPath(&parser, entities, idx);
            if (parser.compressed) return true;
        } else if (ch == consts.lambda_prefix[0]) {
            step = tryLambdaPath(mangled, idx);
        } else if (symbol_parse.isStdPkgName(mangled, idx)) {
            const next = symbol_parse.forwardPackageName(mangled, idx, &parser.compressed);
            if (parser.compressed) return true;
            step = .{ .next = next, .kind = .package };
        }

        if (idx != step.next and step.kind != .error_entity_type) {
            if (isParsedEntity(step.kind)) {
                try entities.append(alloc, .{
                    .mangled_name = mangled[idx..step.next],
                    .kind = step.kind,
                });
            }
            idx = step.next;
        } else {
            break;
        }
    }
    if (idx < mangled.len) rest.* = mangled[idx..];
    return false;
}

/// 追加逐层压缩后的名字。
fn recursionHelper(
    alloc: std.mem.Allocator,
    name: []const u8,
    tree: *std.StringHashMapUnmanaged(usize),
    mid: *usize,
    compressed: *std.ArrayListUnmanaged(u8),
    is_replaced: bool,
    is_leaf: bool,
) Error!bool {
    if (name.len == 0) return false;
    if (tree.get(name)) |mapped| {
        if (!is_replaced) {
            const encoded = try number.encodeReferenceNumber(alloc, mapped);
            defer alloc.free(encoded);
            const cid_len = consts.compressed_prefix.len + encoded.len;
            if (name.len > cid_len) {
                try compressed.appendSlice(alloc, consts.compressed_prefix);
                try compressed.appendSlice(alloc, encoded);
            } else {
                try compressed.appendSlice(alloc, name);
            }
            return true;
        }
        return false;
    }
    try tree.put(alloc, name, mid.*);
    mid.* += 1;
    if (!is_replaced and is_leaf) try compressed.appendSlice(alloc, name);
    return false;
}

/// 追加一个函数实体，可按泛型函数形态处理类型实参。
fn recursionFuncEntity(
    alloc: std.mem.Allocator,
    entity: Entity,
    tree: *std.StringHashMapUnmanaged(usize),
    mid: *usize,
    compressed: *std.ArrayListUnmanaged(u8),
    is_generic: bool,
    is_replaced: bool,
) Error!void {
    var is_compressed = false;
    const name_end = symbol_parse.forwardName(entity.mangled_name, &is_compressed, 0);
    _ = try recursionHelper(alloc, entity.mangled_name[0..name_end], tree, mid, compressed, is_replaced, true);
    if (is_generic) {
        if (entity.generic_tys.len != 0) try compressed.appendSlice(alloc, consts.generic_prefix);
        for (entity.generic_tys) |generic| {
            try recursionType(alloc, generic, tree, mid, compressed, is_replaced);
        }
    }
    if (entity.param_tys.len != 0) try compressed.appendSlice(alloc, consts.func_param_type_prefix);
    for (entity.param_tys) |param| {
        try recursionType(alloc, param, tree, mid, compressed, is_replaced);
    }
    if (entity.param_tys.len != 0) try compressed.appendSlice(alloc, consts.suffix);
}

/// 追加一个路径实体。
fn recursionEntity(
    alloc: std.mem.Allocator,
    entity: Entity,
    tree: *std.StringHashMapUnmanaged(usize),
    mid: *usize,
    compressed: *std.ArrayListUnmanaged(u8),
) Error!void {
    if (entity.mangled_name.len == 0) return;
    var is_replaced = false;
    const ordered = entity.kind == .package or
        (@backingInt(entity.kind) >= @backingInt(EntityType.general_function) and
            @backingInt(entity.kind) <= @backingInt(EntityType.extend));
    if (ordered) {
        is_replaced = try recursionHelper(alloc, entity.mangled_name, tree, mid, compressed, false, false);
        if (is_replaced) return;
    }
    switch (entity.kind) {
        .name, .lambda, .anonymous => {
            _ = try recursionHelper(alloc, entity.mangled_name, tree, mid, compressed, false, true);
        },
        .package => {
            var is_compressed = false;
            const pkg_end = symbol_parse.forwardUnitPackageName(entity.mangled_name, 0, &is_compressed);
            _ = try recursionHelper(alloc, entity.mangled_name[0..pkg_end], tree, mid, compressed, is_replaced, true);
            _ = try recursionHelper(alloc, entity.mangled_name[pkg_end..], tree, mid, compressed, is_replaced, true);
        },
        .general_function => try recursionFuncEntity(alloc, entity, tree, mid, compressed, false, is_replaced),
        .generic_function => try recursionFuncEntity(alloc, entity, tree, mid, compressed, true, is_replaced),
        .generic_data => {
            var is_compressed = false;
            const name_end = symbol_parse.forwardName(entity.mangled_name, &is_compressed, 0);
            _ = try recursionHelper(
                alloc,
                entity.mangled_name[0..name_end],
                tree,
                mid,
                compressed,
                is_replaced,
                true,
            );
            if (entity.generic_tys.len != 0) try compressed.appendSlice(alloc, consts.generic_prefix);
            for (entity.generic_tys) |generic| {
                try recursionType(alloc, generic, tree, mid, compressed, is_replaced);
            }
            if (entity.generic_tys.len != 0) try compressed.appendSlice(alloc, consts.suffix);
        },
        .extend => {
            try compressed.appendSlice(alloc, consts.extend_prefix);
            if (entity.extend_ty) |extend_ty| {
                try recursionType(alloc, extend_ty, tree, mid, compressed, is_replaced);
            }
            _ = try recursionHelper(alloc, entity.file_id, tree, mid, compressed, is_replaced, true);
            _ = try recursionHelper(alloc, entity.local_id, tree, mid, compressed, is_replaced, true);
        },
        .error_entity_type => {
            _ = try recursionHelper(alloc, entity.mangled_name, tree, mid, compressed, false, true);
        },
    }
}

/// 追加一个类型。
fn recursionType(
    alloc: std.mem.Allocator,
    value: *const CjType,
    tree: *std.StringHashMapUnmanaged(usize),
    mid: *usize,
    compressed: *std.ArrayListUnmanaged(u8),
    is_replaced: bool,
) Error!void {
    if (is_replaced or value.mangled_name.len == 0) return;
    var replaced = is_replaced;
    const ordered = (@backingInt(value.base) >= @backingInt(BaseType.raw_array_type) and
        @backingInt(value.base) <= @backingInt(BaseType.cpointer_type)) or
        (@backingInt(value.base) >= @backingInt(BaseType.enum_type) and
            @backingInt(value.base) <= @backingInt(BaseType.function_type));
    if (ordered) {
        replaced = try recursionHelper(alloc, value.mangled_name, tree, mid, compressed, replaced, false);
        if (replaced) return;
    }
    switch (value.base) {
        .primitive_type => try compressed.appendSlice(alloc, value.mangled_name),
        .cstring_type, .generic_type => {
            _ = try recursionHelper(alloc, value.mangled_name, tree, mid, compressed, replaced, true);
        },
        .raw_array_type, .varray_type => {
            const idx = symbol_parse.forwardNumber(value.mangled_name, 1);
            try compressed.appendSlice(alloc, value.mangled_name[0..idx]);
            if (value.elem) |elem| try recursionType(alloc, elem, tree, mid, compressed, replaced);
        },
        .tuple_type => {
            const idx = symbol_parse.forwardNumber(value.mangled_name, 1);
            try compressed.appendSlice(alloc, value.mangled_name[0..idx]);
            for (value.element_tys) |element| {
                try recursionType(alloc, element, tree, mid, compressed, replaced);
            }
            try compressed.appendSlice(alloc, consts.suffix);
        },
        .cpointer_type => {
            try compressed.appendSlice(alloc, consts.pointer_prefix);
            if (value.elem) |elem| try recursionType(alloc, elem, tree, mid, compressed, replaced);
        },
        .enum_type, .struct_type, .class_type => {
            try compressed.appendSlice(alloc, value.mangled_name[0..consts.special_name_len]);
            var is_compressed = false;
            const pkg_end = symbol_parse.forwardPackageName(value.pkg, 0, &is_compressed);
            _ = try recursionHelper(alloc, value.pkg[0..pkg_end], tree, mid, compressed, replaced, true);
            if (pkg_end < value.pkg.len) {
                _ = try recursionHelper(alloc, value.pkg[pkg_end..], tree, mid, compressed, replaced, true);
            }
            _ = try recursionHelper(alloc, value.name, tree, mid, compressed, replaced, true);
            if (value.generic_tys.len != 0) try compressed.appendSlice(alloc, consts.generic_prefix);
            for (value.generic_tys) |generic| {
                try recursionType(alloc, generic, tree, mid, compressed, replaced);
            }
            if (!replaced) try compressed.appendSlice(alloc, consts.suffix);
        },
        .function_type => {
            try compressed.appendSlice(alloc, value.mangled_name[0..consts.special_name_len]);
            if (value.ret) |ret| try recursionType(alloc, ret, tree, mid, compressed, replaced);
            for (value.param_tys) |param| {
                try recursionType(alloc, param, tree, mid, compressed, replaced);
            }
            try compressed.appendSlice(alloc, consts.suffix);
        },
        .error_base_type => {
            _ = try recursionHelper(alloc, value.mangled_name, tree, mid, compressed, false, true);
        },
    }
}

/// 追加路径实体并展开尾部。
fn spanningFuncTree(
    alloc: std.mem.Allocator,
    entities: []const Entity,
    mangled: []const u8,
    compressed: *std.ArrayListUnmanaged(u8),
    mode: SpanMode,
) Error!SpanOutcome {
    var tree: std.StringHashMapUnmanaged(usize) = .empty;
    var mid: usize = 0;
    for (entities) |entity| try recursionEntity(alloc, entity, &tree, &mid, compressed);

    if (mode == .variable) {
        if (mangled.len == 0) return .completed;
        if (std.ascii.isDigit(mangled[0])) {
            var is_compressed = false;
            const idx = symbol_parse.forwardName(mangled, &is_compressed, 0);
            if (is_compressed) return .abandon;
            _ = try recursionHelper(alloc, mangled[0..idx], &tree, &mid, compressed, false, true);
            if (idx < mangled.len) try compressed.appendSlice(alloc, mangled[idx..]);
        } else {
            try compressed.appendSlice(alloc, mangled);
        }
        return .completed;
    }

    if (mode == .function and (mangled.len == 0 or mangled[0] == consts.lambda_prefix[0])) {
        try compressed.appendSlice(alloc, mangled);
        return .completed;
    }
    if (mangled.len == 0) return .completed;
    var is_compressed = false;
    var idx: usize = 0;
    if (std.ascii.isDigit(mangled[0]) or symbol_parse.isOperatorName(mangled, 0) or
        symbol_parse.isPropName(mangled, 0))
    {
        idx = symbol_parse.forwardName(mangled, &is_compressed, 0);
        if (is_compressed) return .abandon;
        if (idx != 0) {
            _ = try recursionHelper(alloc, mangled, &tree, &mid, compressed, true, true);
            _ = try recursionHelper(alloc, mangled[0..idx], &tree, &mid, compressed, false, true);
        }
        if (mode == .default_param) {
            if (try spanningFuncSubTree(alloc, &tree, mangled, compressed, &idx, &mid) == .abandon) return .abandon;
        }
    }
    if (mode == .function) {
        if (try spanningFuncSubTree(alloc, &tree, mangled, compressed, &idx, &mid) == .abandon) return .abandon;
    }
    if (idx < mangled.len) try compressed.appendSlice(alloc, mangled[idx..]);
    return .completed;
}

/// 追加函数声明尾部的类型实参与参数类型。
fn spanningFuncSubTree(
    alloc: std.mem.Allocator,
    tree: *std.StringHashMapUnmanaged(usize),
    mangled: []const u8,
    compressed: *std.ArrayListUnmanaged(u8),
    idx: *usize,
    mid: *usize,
) Error!SpanOutcome {
    var parser = TypeParser{ .alloc = alloc, .text = mangled };
    if (idx.* < mangled.len and mangled[idx.*] == consts.generic_prefix[0]) {
        try compressed.appendSlice(alloc, consts.generic_prefix);
        var generic_tys: std.ArrayListUnmanaged(*CjType) = .empty;
        const next = try parser.forwardTypes(&generic_tys, idx.* + 1);
        if (parser.compressed) return .abandon;
        if (next != idx.* + 1) idx.* = next;
        for (generic_tys.items) |generic| {
            try recursionType(alloc, generic, tree, mid, compressed, false);
        }
    }
    if (idx.* < mangled.len and mangled[idx.*] == consts.func_param_type_prefix[0]) {
        var param_tys: std.ArrayListUnmanaged(*CjType) = .empty;
        const next = try parser.forwardTypes(&param_tys, idx.* + 1);
        if (parser.compressed) return .abandon;
        if (next != idx.* + 1 and param_tys.items.len != 0) {
            try compressed.appendSlice(alloc, consts.func_param_type_prefix);
            for (param_tys.items) |param| {
                try recursionType(alloc, param, tree, mid, compressed, false);
            }
            idx.* = next;
        }
    }
    return .completed;
}

test "泛型名字实体与嵌套类型名片段被压缩" {
    const gpa = std.testing.allocator;
    const raw = "_CN7default3BoxIG_E3fooHCN7default3BoxIG_EE";
    const compressed = try compress(gpa, raw);
    defer gpa.free(compressed);
    try std.testing.expectEqualStrings("_CN7default3BoxIG_E3fooHCNY_Y1_IG_EE", compressed);

    const restored = try @import("decompress.zig").decompress(gpa, compressed);
    defer gpa.free(restored);
    try std.testing.expectEqualStrings(raw, restored);
}

test "嵌套路径中的重复类型名被压缩" {
    const gpa = std.testing.allocator;
    const raw = "_CN1a3fooHCN1a5AlphaECN1a5AlphaECN1a5AlphaEE";
    const compressed = try compress(gpa, raw);
    defer gpa.free(compressed);
    try std.testing.expectEqualStrings("_CN1a3fooHCN1a5AlphaEY2_Y2_E", compressed);

    const restored = try @import("decompress.zig").decompress(gpa, compressed);
    defer gpa.free(restored);
    try std.testing.expectEqualStrings(raw, restored);
}

test "不含重复片段的名字保持原样" {
    const gpa = std.testing.allocator;
    const compressed = try compress(gpa, "_CN1a3fooHv");
    defer gpa.free(compressed);
    try std.testing.expectEqualStrings("_CN1a3fooHv", compressed);
}

test "全局初始化函数与已压缩符号不做压缩" {
    const gpa = std.testing.allocator;
    const global = try compress(gpa, "_CGV9pkg1.pkg28global_aHv");
    defer gpa.free(global);
    try std.testing.expectEqualStrings("_CGV9pkg1.pkg28global_aHv", global);

    const already = try compress(gpa, "_CNY0_1aHv");
    defer gpa.free(already);
    try std.testing.expectEqualStrings("_CNY0_1aHv", already);
}

test "扩展、lambda、匿名绑定与默认参数符号压缩与参考实现一致" {
    const gpa = std.testing.allocator;
    const cases = [_][]const u8{
        "_CN1aXCN1a5AlphaE5extraHv",
        "_CN1a3fooHlEL_E",
        "_CN1aUtest$0_E",
        "_CPI9pkg1.pkg212global_test3HlllE1cHll",
        "_CNat6String8toStringHv",
    };
    for (cases) |raw| {
        const compressed = try compress(gpa, raw);
        defer gpa.free(compressed);
        const restored = try @import("decompress.zig").decompress(gpa, compressed);
        defer gpa.free(restored);
        try std.testing.expectEqualStrings(raw, restored);
    }
}

test "超长长度前缀不触发整数溢出" {
    const gpa = std.testing.allocator;
    const cases = [_][]const u8{
        "_CN18446744073709551600E",
        "_CN1a3fooH18446744073709551600",
    };
    for (cases) |raw| {
        const compressed = try compress(gpa, raw);
        defer gpa.free(compressed);
        try std.testing.expectEqualStrings(raw, compressed);
    }
}

test "compressIn 返回带所有权标记的结果且 is_type 借用输入" {
    const gpa = std.testing.allocator;
    const raw = "_CN1a3fooHCN1a5AlphaECN1a5AlphaECN1a5AlphaEE";
    const compressed = try compressIn(gpa, raw, false);
    defer compressed.deinit(gpa);
    try std.testing.expect(compressed.owned);
    try std.testing.expectEqualStrings("_CN1a3fooHCN1a5AlphaEY2_Y2_E", compressed.slice);

    const borrowed = try compressIn(gpa, raw, true);
    try std.testing.expect(!borrowed.owned);
    try std.testing.expectEqual(raw.len, borrowed.slice.len);
    try std.testing.expectEqual(raw.ptr, borrowed.slice.ptr);
}

test "复合类型压缩与解压往返对称" {
    const gpa = std.testing.allocator;
    const decompress = @import("decompress.zig");
    const cases = [_][]const u8{
        "_CN1a3fooHT0_CN1a5AlphaEE",
        "_CN1a3fooHV3_CN1a5AlphaE",
        "_CN1a3fooHF0lCN1a5AlphaEE",
        "_CN1a3fooHCN1a5AlphaECN1a5AlphaE",
        "_CN1a3fooHA1_CN1a5AlphaECN1a5AlphaEE",
        "_CN1a3fooHPCN1a5AlphaECN1a5AlphaEE",
    };
    for (cases) |raw| {
        const compressed = try compress(gpa, raw);
        defer gpa.free(compressed);
        const restored = try decompress.decompress(gpa, compressed);
        defer gpa.free(restored);
        try std.testing.expectEqualStrings(raw, restored);
    }
}

test "数组与指针类型元素参与压缩并保持往返一致" {
    const gpa = std.testing.allocator;
    const decompress = @import("decompress.zig");
    const cases = [_][]const u8{
        "_CN1a6holderHA_CN1a5AlphaECN1a5AlphaEE",
        "_CN1a6holderHPCN1a5AlphaECN1a5AlphaEE",
    };
    for (cases) |raw| {
        const compressed = try compress(gpa, raw);
        defer gpa.free(compressed);
        try std.testing.expect(compressed.len < raw.len);
        const restored = try decompress.decompress(gpa, compressed);
        defer gpa.free(restored);
        try std.testing.expectEqualStrings(raw, restored);
    }
}
