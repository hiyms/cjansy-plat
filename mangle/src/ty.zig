// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 类型描述与类型编码。
//!
//! 类型编码文法（每种类型的模态后缀统一由 `mangle` 追加）：
//! - 原始类型：`n`/`u`/`c`/`b`/`Dh`/`f`/`d`/`a`/`s`/`i`/`l`/`q`/`h`/`t`/`j`/`m`/`r`
//! - 用户定义类型：`C|R|N` `N` `<包名>` [`U<文件标识>`] `<名字>` [`I` 类型实参] `E`
//! - 原始数组：`A` `<维度数-1>` `<元素类型>`
//! - 变长数组：`V` `<元素个数-1>` `<元素类型>`
//! - 元组：`T` `<元素个数-1>` `<元素类型>`+ `E`
//! - 指针：`P` `<元素类型>`
//! - C 字符串：`k`
//! - 函数：`F0|FC` `<返回类型或 v>` `<参数类型>`* `E`
//! - 类型参数：`G` `<类型参数序号编码>`

const std = @import("std");
const consts = @import("consts.zig");
const mode = @import("mode.zig");
const number = @import("number.zig");
const std_pkg = @import("std_pkg.zig");

/// 类型编码可能产生的错误。
pub const Error = std.mem.Allocator.Error || error{UndeclaredGenericParam};

/// 原始类型。
pub const Primitive = enum {
    nothing,
    unit,
    rune,
    boolean,
    float16,
    float32,
    float64,
    int8,
    int16,
    int32,
    int64,
    int_native,
    uint8,
    uint16,
    uint32,
    uint64,
    uint_native,

    /// 取该原始类型的编码字符。
    pub fn encode(self: Primitive) []const u8 {
        return switch (self) {
            .nothing => "n",
            .unit => "u",
            .rune => "c",
            .boolean => "b",
            .float16 => "Dh",
            .float32 => "f",
            .float64 => "d",
            .int8 => "a",
            .int16 => "s",
            .int32 => "i",
            .int64 => "l",
            .int_native => "q",
            .uint8 => "h",
            .uint16 => "t",
            .uint32 => "j",
            .uint64 => "m",
            .uint_native => "r",
        };
    }
};

/// 用户定义类型的种类前缀。
pub const NominalPrefix = enum {
    class,
    interface,
    struct_type,
    enum_type,

    /// 取该种类对应的类型前缀字符。
    pub fn encode(self: NominalPrefix) []const u8 {
        return switch (self) {
            .class, .interface => consts.type_class_prefix,
            .struct_type => consts.type_struct_prefix,
            .enum_type => consts.type_enum_prefix,
        };
    }
};

/// 用户定义类型的描述。
pub const Nominal = struct {
    prefix: NominalPrefix,
    /// 类型声明所在的完整包名。
    package: []const u8,
    /// 私有声明所在文件名（含 `.cj`）；非私有声明为 `null`。
    file: ?[]const u8 = null,
    identifier: []const u8,
    /// 声明带类型参数时编码 `I`，即使实参为空。
    generic: bool = false,
    args: []const Type = &.{},
};

/// 函数类型的描述。
pub const Func = struct {
    /// `true` 编码为 `FC`，`false` 编码为 `F0`。
    is_c: bool = false,
    /// 返回类型；`null` 编码为 `v`。
    ret: ?*const Type = null,
    params: []const Type = &.{},
};

/// 一个类型的完整描述。
pub const Type = struct {
    modal: mode.Info = .{},
    kind: Kind,

    /// 类型的具体形态。
    pub const Kind = union(enum) {
        primitive: Primitive,
        cstring,
        nominal: Nominal,
        raw_array: struct {
            /// 维度数，编码为维度数减一。
            dims: usize,
            elem: *const Type,
        },
        varray: struct {
            /// 元素个数，编码为元素个数减一。
            size: usize,
            elem: *const Type,
        },
        tuple: []const Type,
        cpointer: *const Type,
        func: Func,
        /// 类型参数，`name` 用于在类型参数声明列表中定位序号。
        generic_param: []const u8,
    };
};

/// 类型参数声明列表。
pub const Generics = std.ArrayListUnmanaged([]const u8);

/// 单个类型代码生成时的选项。
pub const Options = struct {
    /// `true` 表示类型参数作为声明登记并编码其序号；优先于 `collect_generic`。
    declare: bool = false,
    /// `true` 表示在已登记的类型参数中查找序号编码；仅当 `declare` 为假且该字段为假时按源码名字编码。
    collect_generic: bool = true,
};

/// 生成 `<长度><名字>` 形式的名字编码。
///
/// 指针内存约定：返回值由 `alloc` 分配，调用方负责释放。
pub fn mangleName(alloc: std.mem.Allocator, identifier: []const u8) Error![]const u8 {
    var buf: [20]u8 = undefined;
    const len_text = std.fmt.bufPrint(&buf, "{d}", .{identifier.len}) catch unreachable;
    var out = try alloc.alloc(u8, len_text.len + identifier.len);
    @memcpy(out[0..len_text.len], len_text);
    @memcpy(out[len_text.len..], identifier);
    return out;
}

/// 生成完整包名编码：`std` 包使用两字符短名，其余使用 `<长度><包名>`。
///
/// 包名中的 `org::pkg` 形式会去掉第二个冒号后参与编码。
///
/// 指针内存约定：返回值由 `alloc` 分配，调用方负责释放。
pub fn manglePackageName(alloc: std.mem.Allocator, package: []const u8) Error![]const u8 {
    var org: []const u8 = "";
    var rest: []const u8 = package;
    if (std.mem.indexOf(u8, package, "::")) |pos| {
        org = package[0 .. pos + 1];
        rest = package[pos + 2 ..];
    }
    if (std_pkg.shortName(rest)) |short| return alloc.dupe(u8, short);
    if (org.len == 0) return mangleName(alloc, rest);
    var joined = try alloc.alloc(u8, org.len + rest.len);
    defer alloc.free(joined);
    @memcpy(joined[0..org.len], org);
    @memcpy(joined[org.len..], rest);
    return mangleName(alloc, joined);
}

/// 生成不带 `org::` 处理的包名编码，对应编译器 `MangleUtils::GetOptPkgName`。
///
/// 初始化函数族使用这一形式：`org::pkg` 原样参与长度编码。
///
/// 指针内存约定：返回值由 `alloc` 分配，调用方负责释放。
pub fn optPackageName(alloc: std.mem.Allocator, package: []const u8) Error![]const u8 {
    if (std_pkg.shortName(package)) |short| return alloc.dupe(u8, short);
    return mangleName(alloc, package);
}

/// 在类型参数声明列表中按源码名字查找序号。
///
/// 序号按登记顺序从 0 起算；同一名字重复声明时取最近一次声明。
pub fn lookupGeneric(generics: *const Generics, name: []const u8) ?usize {
    const items = generics.items;
    var i = items.len;
    while (i > 0) {
        i -= 1;
        if (std.mem.eql(u8, items[i], name)) return i;
    }
    return null;
}

/// 登记一个类型参数名字并返回它的序号。
///
/// 名字会用 `alloc` 复制一份保存到 `generics`，调用方可在调用后释放或改写原切片；
/// 保存的名字归 `generics` 所有，不再使用时需释放（可配合 `deinitGenerics`）。
pub fn declareGeneric(generics: *Generics, alloc: std.mem.Allocator, name: []const u8) Error!usize {
    const index = generics.items.len;
    const owned = try alloc.dupe(u8, name);
    errdefer alloc.free(owned);
    try generics.append(alloc, owned);
    return index;
}

/// 释放由 `declareGeneric` 保存的全部名字与 `generics` 自身的列表存储。
pub fn deinitGenerics(generics: *Generics, alloc: std.mem.Allocator) void {
    for (generics.items) |name| alloc.free(name);
    generics.deinit(alloc);
}

/// 把类型压入 `buf`，返回追加的字节。
fn appendType(
    buf: *std.ArrayListUnmanaged(u8),
    alloc: std.mem.Allocator,
    ty: *const Type,
    generics: *Generics,
    options: Options,
) Error!void {
    switch (ty.kind) {
        .primitive => |primitive| try buf.appendSlice(alloc, primitive.encode()),
        .cstring => try buf.appendSlice(alloc, "k"),
        .nominal => |nominal| {
            try buf.appendSlice(alloc, nominal.prefix.encode());
            try buf.appendSlice(alloc, consts.nested_prefix);
            const package = try manglePackageName(alloc, nominal.package);
            defer alloc.free(package);
            try buf.appendSlice(alloc, package);
            if (nominal.file) |file_name| {
                try buf.appendSlice(alloc, consts.file_id_prefix);
                const marker = try number.fileMarker(alloc, file_name);
                defer alloc.free(marker);
                try buf.appendSlice(alloc, marker);
            }
            const identifier = try mangleName(alloc, nominal.identifier);
            defer alloc.free(identifier);
            try buf.appendSlice(alloc, identifier);
            if (nominal.generic) try buf.appendSlice(alloc, consts.generic_prefix);
            for (nominal.args) |*arg| try appendType(buf, alloc, arg, generics, options);
            try buf.appendSlice(alloc, consts.suffix);
        },
        .raw_array => |array| {
            try buf.appendSlice(alloc, consts.type_array_prefix);
            const count = try number.encodeSymbolNumber(alloc, array.dims);
            defer alloc.free(count);
            try buf.appendSlice(alloc, count);
            try appendType(buf, alloc, array.elem, generics, options);
        },
        .varray => |array| {
            try buf.appendSlice(alloc, consts.varray_prefix);
            const count = try number.encodeSymbolNumber(alloc, array.size);
            defer alloc.free(count);
            try buf.appendSlice(alloc, count);
            try appendType(buf, alloc, array.elem, generics, options);
        },
        .tuple => |elements| {
            try buf.appendSlice(alloc, consts.tuple_prefix);
            const count = try number.encodeSymbolNumber(alloc, elements.len);
            defer alloc.free(count);
            try buf.appendSlice(alloc, count);
            for (elements) |*element| try appendType(buf, alloc, element, generics, options);
            try buf.appendSlice(alloc, consts.suffix);
        },
        .cpointer => |elem| {
            try buf.appendSlice(alloc, consts.pointer_prefix);
            try appendType(buf, alloc, elem, generics, options);
        },
        .func => |func| {
            try buf.appendSlice(alloc, if (func.is_c) consts.cfunc_prefix else consts.general_func_prefix);
            if (func.ret) |ret| {
                try appendType(buf, alloc, ret, generics, options);
            } else {
                try buf.appendSlice(alloc, consts.void_ty_suffix);
            }
            for (func.params) |*param| try appendType(buf, alloc, param, generics, options);
            try buf.appendSlice(alloc, consts.suffix);
        },
        .generic_param => |name| {
            try buf.appendSlice(alloc, consts.generic_type_prefix);
            if (options.declare or options.collect_generic) {
                const index = if (options.declare)
                    try declareGeneric(generics, alloc, name)
                else
                    lookupGeneric(generics, name) orelse return error.UndeclaredGenericParam;
                const encoded = try number.encodeSymbolNumber(alloc, index);
                defer alloc.free(encoded);
                try buf.appendSlice(alloc, encoded);
            } else {
                const encoded = try mangleName(alloc, name);
                defer alloc.free(encoded);
                try buf.appendSlice(alloc, encoded);
            }
        },
    }

    const modal = try mode.typeMode(alloc, ty.modal);
    defer if (modal.len != 0) alloc.free(modal);
    try buf.appendSlice(alloc, modal);
}

/// 编码一个类型。
///
/// 类型参数序号依赖 `generics` 已登记的内容，同一份内容需要在编码一个声明的路径与参数列表时
/// 连续使用。
///
/// 指针内存约定：返回值由 `alloc` 分配，调用方负责释放。
pub fn mangle(
    alloc: std.mem.Allocator,
    ty: *const Type,
    generics: *Generics,
    options: Options,
) Error![]const u8 {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(alloc);
    try appendType(&buf, alloc, ty, generics, options);
    return buf.toOwnedSlice(alloc);
}

test "原始类型编码" {
    const gpa = std.testing.allocator;
    var generics: Generics = .empty;
    defer deinitGenerics(&generics, gpa);

    const int64_type = Type{ .kind = .{ .primitive = .int64 } };
    const encoded = try mangle(gpa, &int64_type, &generics, .{});
    defer gpa.free(encoded);
    try std.testing.expectEqualStrings("l", encoded);

    const float16_type = Type{ .kind = .{ .primitive = .float16 } };
    const float16_encoded = try mangle(gpa, &float16_type, &generics, .{});
    defer gpa.free(float16_encoded);
    try std.testing.expectEqualStrings("Dh", float16_encoded);
}

test "用户定义类型、元组、数组与函数类型编码" {
    const gpa = std.testing.allocator;
    var generics: Generics = .empty;
    defer deinitGenerics(&generics, gpa);

    const int8_type = Type{ .kind = .{ .primitive = .int8 } };
    const int16_type = Type{ .kind = .{ .primitive = .int16 } };
    const int32_type = Type{ .kind = .{ .primitive = .int32 } };
    const int64_type = Type{ .kind = .{ .primitive = .int64 } };

    const alpha = Type{ .kind = .{ .nominal = .{
        .prefix = .class,
        .package = "a",
        .identifier = "Alpha",
    } } };
    const alpha_name = try mangle(gpa, &alpha, &generics, .{});
    defer gpa.free(alpha_name);
    try std.testing.expectEqualStrings("CN1a5AlphaE", alpha_name);

    const some = Type{ .kind = .{ .nominal = .{
        .prefix = .struct_type,
        .package = "a",
        .identifier = "SomeStruct",
    } } };
    const some_name = try mangle(gpa, &some, &generics, .{});
    defer gpa.free(some_name);
    try std.testing.expectEqualStrings("RN1a10SomeStructE", some_name);

    const tuple_elements = [_]Type{ int8_type, int16_type, int32_type };
    const tuple_type = Type{ .kind = .{ .tuple = &tuple_elements } };
    const tuple_name = try mangle(gpa, &tuple_type, &generics, .{});
    defer gpa.free(tuple_name);
    try std.testing.expectEqualStrings("T2_asiE", tuple_name);

    const nested_elements = [_]Type{ tuple_type, int64_type };
    const nested_type = Type{ .kind = .{ .tuple = &nested_elements } };
    const nested_name = try mangle(gpa, &nested_type, &generics, .{});
    defer gpa.free(nested_name);
    try std.testing.expectEqualStrings("T1_T2_asiElE", nested_name);

    const array_type = Type{ .kind = .{ .raw_array = .{ .dims = 3, .elem = &int8_type } } };
    const array_name = try mangle(gpa, &array_type, &generics, .{});
    defer gpa.free(array_name);
    try std.testing.expectEqualStrings("A2_a", array_name);

    const varray_type = Type{ .kind = .{ .varray = .{ .size = 4, .elem = &int64_type } } };
    const varray_name = try mangle(gpa, &varray_type, &generics, .{});
    defer gpa.free(varray_name);
    try std.testing.expectEqualStrings("V3_l", varray_name);

    const pointer_type = Type{ .kind = .{ .cpointer = &int64_type } };
    const pointer_name = try mangle(gpa, &pointer_type, &generics, .{});
    defer gpa.free(pointer_name);
    try std.testing.expectEqualStrings("Pl", pointer_name);

    const func_params = [_]Type{ int64_type, int64_type };
    const func_type = Type{ .kind = .{ .func = .{ .ret = &int64_type, .params = &func_params } } };
    const func_name = try mangle(gpa, &func_type, &generics, .{});
    defer gpa.free(func_name);
    try std.testing.expectEqualStrings("F0lllE", func_name);
}

test "类型模态后缀" {
    const gpa = std.testing.allocator;
    var generics: Generics = .empty;
    defer deinitGenerics(&generics, gpa);

    const int64_type = Type{ .modal = .{ .local = .full }, .kind = .{ .primitive = .int64 } };
    const encoded = try mangle(gpa, &int64_type, &generics, .{});
    defer gpa.free(encoded);
    try std.testing.expectEqualStrings("lQLE", encoded);

    const elements = [_]Type{int64_type};
    const tuple_type = Type{ .kind = .{ .tuple = &elements } };
    const tuple_name = try mangle(gpa, &tuple_type, &generics, .{});
    defer gpa.free(tuple_name);
    try std.testing.expectEqualStrings("T0_lQLEE", tuple_name);
}

test "类型参数查找序号与登记顺序一致" {
    const gpa = std.testing.allocator;
    var generics: Generics = .empty;
    defer deinitGenerics(&generics, gpa);

    try std.testing.expectEqual(@as(usize, 0), try declareGeneric(&generics, gpa, "T"));
    try std.testing.expectEqual(@as(usize, 1), try declareGeneric(&generics, gpa, "U"));
    try std.testing.expectEqual(@as(?usize, 0), lookupGeneric(&generics, "T"));
    try std.testing.expectEqual(@as(?usize, 1), lookupGeneric(&generics, "U"));
    try std.testing.expectEqual(@as(?usize, null), lookupGeneric(&generics, "V"));

    try std.testing.expectEqual(@as(usize, 2), try declareGeneric(&generics, gpa, "T"));
    try std.testing.expectEqual(@as(?usize, 2), lookupGeneric(&generics, "T"));
    try std.testing.expectEqual(@as(?usize, 1), lookupGeneric(&generics, "U"));
}

test "类型参数按源码名字编码时带长度前缀" {
    const gpa = std.testing.allocator;
    var generics: Generics = .empty;
    defer deinitGenerics(&generics, gpa);

    const generic_type = Type{ .kind = .{ .generic_param = "T" } };
    const encoded = try mangle(gpa, &generic_type, &generics, .{ .collect_generic = false });
    defer gpa.free(encoded);
    try std.testing.expectEqualStrings("G1T", encoded);
}

test "未声明的类型参数返回错误" {
    const gpa = std.testing.allocator;
    var generics: Generics = .empty;
    defer deinitGenerics(&generics, gpa);

    const generic_type = Type{ .kind = .{ .generic_param = "T" } };
    try std.testing.expectError(
        error.UndeclaredGenericParam,
        mangle(gpa, &generic_type, &generics, .{}),
    );
}

test "私有类型声明的文件标识" {
    const gpa = std.testing.allocator;
    var generics: Generics = .empty;
    defer deinitGenerics(&generics, gpa);

    const private_type = Type{ .kind = .{ .nominal = .{
        .prefix = .class,
        .package = "a",
        .file = "test.cj",
        .identifier = "Alpha",
    } } };
    const encoded = try mangle(gpa, &private_type, &generics, .{});
    defer gpa.free(encoded);
    try std.testing.expectEqualStrings("CN1aUtest$5AlphaE", encoded);
}

test "数组维度、数组长度与元组元素个数使用声明结构位序" {
    const gpa = std.testing.allocator;
    var generics: Generics = .empty;
    defer deinitGenerics(&generics, gpa);

    const int64_type = Type{ .kind = .{ .primitive = .int64 } };

    const array_type = Type{ .kind = .{ .raw_array = .{ .dims = 100, .elem = &int64_type } } };
    const array_name = try mangle(gpa, &array_type, &generics, .{});
    defer gpa.free(array_name);
    try std.testing.expectEqualStrings("Ab1_l", array_name);

    const varray_type = Type{ .kind = .{ .varray = .{ .size = 100, .elem = &int64_type } } };
    const varray_name = try mangle(gpa, &varray_type, &generics, .{});
    defer gpa.free(varray_name);
    try std.testing.expectEqualStrings("Vb1_l", varray_name);

    var elements: [63]Type = undefined;
    for (&elements) |*element| element.* = int64_type;
    const tuple_type = Type{ .kind = .{ .tuple = &elements } };
    const tuple_name = try mangle(gpa, &tuple_type, &generics, .{});
    defer gpa.free(tuple_name);

    var expected: std.ArrayListUnmanaged(u8) = .empty;
    defer expected.deinit(gpa);
    try expected.appendSlice(gpa, "T01_");
    for (0..elements.len) |_| try expected.append(gpa, 'l');
    try expected.append(gpa, 'E');
    try std.testing.expectEqualStrings(expected.items, tuple_name);
}

test "登记类型参数时复制名字并随列表释放" {
    const gpa = std.testing.allocator;
    var generics: Generics = .empty;
    defer deinitGenerics(&generics, gpa);

    const source = try gpa.dupe(u8, "T");
    defer gpa.free(source);
    try std.testing.expectEqual(@as(usize, 0), try declareGeneric(&generics, gpa, source));
    @memset(source, 'X');

    try std.testing.expectEqualStrings("T", generics.items[0]);
    try std.testing.expectEqual(@as(?usize, 0), lookupGeneric(&generics, "T"));
}

test "登记类型参数在追加失败时不泄漏已复制的名字" {
    const gpa = std.testing.allocator;
    var generics: Generics = .empty;
    defer generics.deinit(gpa);

    // 第一次分配复制名字，第二次分配由列表扩容触发并失败。
    var failing = std.testing.FailingAllocator.init(gpa, .{ .fail_index = 1 });
    try std.testing.expectError(error.OutOfMemory, declareGeneric(&generics, failing.allocator(), "T"));
    try std.testing.expectEqual(@as(usize, 0), generics.items.len);
}
