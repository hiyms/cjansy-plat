// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 声明描述的符号编码。
//!
//! 顶层文法：
//! - 变量、类、接口、结构、枚举、类型别名：`_C` `N` `<包名>` `<路径>` `<名字>` [`I` 类型实参] `E`
//! - 函数：`_C` `N` `<包名>` `<路径>` `<名字>` [`I` 类型实参] `H` [`<this-mode>`] `<参数类型>+`
//! - 默认参数初始化函数：`_C` `PI` `<包名>` `<路径>` `<参数函数名>` `H` [`<this-mode>`] `<参数类型>+`
//! - 扩展声明：`_C` `N` `<包名>` `<路径>` `X` `<被扩展类型>` `U` `<文件标识>` `K` `<序号>` [`I` 类型实参] `E`
//! - lambda：`_C` `N` `<包名>` `<路径>` `L` `<序号>` `E`
//! - 解构绑定：`_C` `N` `<包名>` `<路径>` [`U` `<文件标识>`] `0` `<序号>` `E`

const std = @import("std");
const consts = @import("consts.zig");
const mode = @import("mode.zig");
const number = @import("number.zig");
const ty = @import("ty.zig");
const compress = @import("compress.zig");

/// 编码可能产生的错误。
///
/// `MissingFileName` 表示 `Body.global_init` 的 `.file` 目标未给出 `Decl.file`。
pub const Error = ty.Error || error{MissingFileName};

/// 名字的编码方式。
pub const Name = union(enum) {
    /// 普通标识符。
    plain,
    /// 用尖括号包裹的编译器内部名，用于构造器与 `main` 函数。
    bracketed: struct {
        /// 是否在尖括号内追加 `static.` 前缀。
        static_prefix: bool = false,
    },
    /// 运算符，按运算符表编码为两个字符。
    operator,
    /// 属性取值器与赋值器。
    property_accessor: struct {
        property: []const u8,
        accessor: Accessor,
    },
    /// 默认参数初始化函数，标识符形如 `c.2`，只编码第一个点之前的部分。
    default_param,
};

/// 属性访问器的两种形态。
pub const Accessor = enum { get, set };

/// 扩展声明的描述。
pub const Extend = struct {
    /// 被扩展的类型。
    extended: Ty,
    /// 扩展声明所在文件名（含 `.cj`）。
    file: []const u8,
    /// 同一文件、同一被扩展类型内的序号。
    index: usize,
};

/// 嵌套路径中的一段。
pub const Segment = union(enum) {
    /// 类、接口、结构、枚举或内置类型。
    nominal: struct {
        identifier: []const u8,
        /// 该声明自身的类型参数。
        generics: []const Ty = &.{},
    },
    /// 全局变量。
    variable: []const u8,
    /// 函数，编码自身类型参数与参数类型。
    function: struct {
        identifier: []const u8,
        /// 作用域内同名局部函数的序号，`0` 表示首个，`null` 表示非局部函数。
        local_index: ?usize = null,
        generics: []const Ty = &.{},
        params: []const Ty = &.{},
    },
    /// 扩展声明：`full` 为 `true` 时编码文件标识与序号。
    extend: struct {
        extend: Extend,
        full: bool,
    },
    /// lambda 在其外层节点内的序号。
    lambda: usize,
    /// 解构绑定，`first_name` 为 `null` 表示全部子模式都是通配符。
    var_with_pattern: struct {
        first_name: ?[]const u8,
        index: usize,
    },
};

/// 初始化函数族的目标。
pub const InitTarget = enum {
    /// 包级初始化：`_CGP<包名><函数名>Hv`。
    package,
    /// 文件级初始化：`_CGF<包名>U<文件标识><函数名>Hv`。
    file,
    /// 全局变量初始化：`_CGV<包名><路径><变量名>Hv`。
    variable,
};

/// 初始化函数族的函数名。
pub const InitFunction = enum {
    /// `ii`
    init,
    /// `ir`
    init_reset,
    /// `if`
    init_flag_reset,
    /// `il`
    init_literal,
    /// `fi`
    imports_init,
    /// `fl`
    literal_imports_init,

    /// 取该函数的编码名。
    pub fn encode(self: InitFunction) []const u8 {
        return switch (self) {
            .init => "ii",
            .init_reset => "ir",
            .init_flag_reset => "if",
            .init_literal => "il",
            .imports_init => "fi",
            .literal_imports_init => "fl",
        };
    }
};

/// 声明体。
pub const Body = union(enum) {
    /// 无参数尾部，用于变量、类、接口、结构、枚举与类型别名。
    plain,
    /// 变量声明的兼容标签：编码结果与 `.plain` 完全相同，局部序号统一由 `Decl.local_index` 给出。
    variable: struct {},
    /// 函数声明。
    function: struct {
        /// `true` 表示默认参数初始化函数：`prefix` 的最后一段是所属函数，`identifier` 是参数函数
        /// 自身名字且 `name` 应为 `.default_param`。
        param_init: bool = false,
        /// 实例成员函数的 `this` 模态。
        this_modal: mode.Info = .{},
        params: []const Ty = &.{},
    },
    /// 扩展声明。
    extend: Extend,
    /// lambda 声明。
    lambda: usize,
    /// 解构绑定声明：`index` 为该文件中通配符绑定的序号。
    ///
    /// `global` 为真且 `Decl.file` 非空时，路径后会再追加一个文件标识（与编译器对私有全局绑定的
    /// 输出一致，形如 `_CN1aUtest$Utest$0_E`）。
    var_with_pattern: struct {
        index: usize,
        /// 全局绑定在路径后追加文件标识。
        global: bool = false,
    },
    /// 初始化函数族：包、文件与全局变量初始化函数。
    ///
    /// 包名使用不做 `org::` 处理的 `MangleUtils::GetOptPkgName` 形式；`.variable` 目标使用
    /// `Decl.prefix` 与 `Decl.identifier` 拼出变量路径；`.file` 目标使用 `Decl.file` 生成文件标识。
    global_init: struct {
        target: InitTarget,
        function: InitFunction,
    },
    /// 用户 `main` 入口函数，符号固定为 `user.main`。
    main_entry,
    /// 测试入口函数，符号固定为 `$test.entry`。
    test_entry,
    /// 符号就是 `identifier` 原文，不做任何编码（对应编译器的 `NO_MANGLE` 属性）。
    verbatim,
};

/// 类型描述的类型别名，避免与声明类型重名。
pub const Ty = ty.Type;

/// 一个声明的完整描述。
pub const Decl = struct {
    /// 声明所属完整包名。
    package: []const u8,
    /// 私有顶层声明所在文件名（含 `.cj`）；非私有声明为 `null`。
    ///
    /// 该文件名同时用作路径前的 `U` 文件标识与 `Body.global_init` 中 `.file` 目标的文件标识。
    file: ?[]const u8 = null,
    /// 由外到内的嵌套路径，不含声明自身。
    prefix: []const Segment = &.{},
    identifier: []const u8 = "",
    name: Name = .plain,
    /// 声明自身的类型参数。
    generics: []const Ty = &.{},
    /// 局部函数或局部变量在作用域内的序号，`null` 表示非局部声明。
    ///
    /// 对函数而言 `0` 表示首个同名局部函数（不编码序号），`index > 0` 时编码 `K<index-1>`；
    /// 对变量而言按 `K<index>` 编码，`0` 表示类、结构体或接口的成员变量。
    local_index: ?usize = null,
    body: Body = .plain,
};

/// 运算符到两字符编码的兼容别名，唯一定义在 `consts.operator_entries`。
pub const operator_entries = consts.operator_entries;

/// 取运算符对应的两字符编码；不在表内返回 `null`。兼容别名，实现见 `consts.operatorCode`。
pub const operatorCode = consts.operatorCode;

/// 声明编码器。
///
/// 内部持有一个 `arena`，全部返回的字符串都在其中分配，生命周期延续到 `deinit`；调用方不得单独释放。
pub const Mangler = struct {
    arena: std.heap.ArenaAllocator,
    generics: ty.Generics = .empty,

    /// 用外部分配器建立编码器。
    pub fn init(gpa: std.mem.Allocator) Mangler {
        return .{ .arena = std.heap.ArenaAllocator.init(gpa) };
    }

    /// 释放全部编码结果。
    pub fn deinit(self: *Mangler) void {
        self.generics = .empty;
        self.arena.deinit();
    }

    /// 取内部 arena 分配器。
    pub inline fn allocator(self: *Mangler) std.mem.Allocator {
        return self.arena.allocator();
    }

    /// 编码完整包名。
    ///
    /// 返回值生命周期与 `self` 相同。
    pub fn manglePackageName(self: *Mangler, package: []const u8) Error![]const u8 {
        return ty.manglePackageName(self.allocator(), package);
    }

    /// 编码一个类型。
    ///
    /// 类型参数按当前声明上下文查找：既可使用 `mangleDecl` 期间自动登记的上下文，
    /// 也可先用 `declareGeneric` 显式登记后再调用本方法。返回值生命周期与 `self` 相同。
    pub fn mangleType(self: *Mangler, value: *const Ty) Error![]const u8 {
        return ty.mangle(self.allocator(), value, &self.generics, .{});
    }

    /// 保存当前泛型上下文位置，供 `restoreGenerics` 恢复。
    pub fn genericMark(self: *Mangler) usize {
        return self.generics.items.len;
    }

    /// 把泛型上下文恢复到 `mark` 处登记的状态。
    pub fn restoreGenerics(self: *Mangler, mark: usize) void {
        self.generics.shrinkRetainingCapacity(mark);
    }

    /// 在当前泛型上下文中登记一个类型参数名并返回其序号。
    ///
    /// 名字会复制到内部 arena，调用方可在调用后释放或改写原切片。
    pub fn declareGeneric(self: *Mangler, name: []const u8) Error!usize {
        return ty.declareGeneric(&self.generics, self.allocator(), name);
    }

    /// 编码一个声明，返回未压缩的符号。
    ///
    /// 返回值生命周期与 `self` 相同。
    pub fn mangleDecl(self: *Mangler, decl: Decl) Error![]const u8 {
        const mark = self.generics.items.len;
        defer self.generics.shrinkRetainingCapacity(mark);

        var buf: std.ArrayListUnmanaged(u8) = .empty;
        switch (decl.body) {
            .main_entry => return self.allocator().dupe(u8, consts.user_main_mangled_name),
            .test_entry => return self.allocator().dupe(u8, "$test.entry"),
            .verbatim => return self.allocator().dupe(u8, decl.identifier),
            .global_init => |global_init| {
                const alloc = self.allocator();
                try buf.appendSlice(alloc, consts.cangjie_prefix);
                try buf.appendSlice(alloc, switch (global_init.target) {
                    .package => consts.global_package_init_prefix,
                    .file => consts.global_file_init_prefix,
                    .variable => consts.global_variable_init_prefix,
                });
                try buf.appendSlice(alloc, try ty.optPackageName(alloc, decl.package));
                switch (global_init.target) {
                    .package => {},
                    .file => {
                        const file_name = decl.file orelse return error.MissingFileName;
                        try buf.appendSlice(alloc, try number.fileMarkerWithPrefix(alloc, file_name));
                    },
                    .variable => {
                        if (decl.file) |file_name| {
                            try buf.appendSlice(alloc, try number.fileMarkerWithPrefix(alloc, file_name));
                        }
                        for (decl.prefix) |segment| try self.appendSegment(&buf, segment);
                        try buf.appendSlice(alloc, try ty.mangleName(alloc, decl.identifier));
                    },
                }
                try buf.appendSlice(alloc, global_init.function.encode());
                try buf.appendSlice(alloc, consts.func_param_type_prefix);
                try buf.appendSlice(alloc, consts.void_ty_suffix);
            },
            .function => |function| {
                try buf.appendSlice(self.allocator(), consts.cangjie_prefix);
                if (function.param_init) {
                    try buf.appendSlice(self.allocator(), consts.func_para_init_prefix);
                } else {
                    try buf.appendSlice(self.allocator(), consts.nested_prefix);
                }
                try self.appendPrefix(&buf, decl);
                try self.appendDeclName(&buf, decl);
                try self.appendFunctionLocalIndex(&buf, decl.local_index);
                try self.appendGenerics(&buf, decl.generics);
                try buf.appendSlice(self.allocator(), consts.func_param_type_prefix);
                const this_mode = try mode.thisMode(self.allocator(), function.this_modal);
                defer if (this_mode.len != 0) self.allocator().free(this_mode);
                try buf.appendSlice(self.allocator(), this_mode);
                try self.appendParams(&buf, function.params);
            },
            .plain, .variable => {
                try buf.appendSlice(self.allocator(), consts.cangjie_prefix);
                try buf.appendSlice(self.allocator(), consts.nested_prefix);
                try self.appendPrefix(&buf, decl);
                try self.appendDeclName(&buf, decl);
                try self.appendVariableLocalIndex(&buf, decl.local_index);
                try self.appendGenerics(&buf, decl.generics);
                try buf.appendSlice(self.allocator(), consts.suffix);
            },
            .extend => |extend| {
                try buf.appendSlice(self.allocator(), consts.cangjie_prefix);
                try buf.appendSlice(self.allocator(), consts.nested_prefix);
                try self.appendPrefix(&buf, decl);
                try self.appendExtendEntity(&buf, extend);
                try self.appendGenerics(&buf, decl.generics);
                try buf.appendSlice(self.allocator(), consts.suffix);
            },
            .lambda => |index| {
                try buf.appendSlice(self.allocator(), consts.cangjie_prefix);
                try buf.appendSlice(self.allocator(), consts.nested_prefix);
                try self.appendPrefix(&buf, decl);
                try buf.appendSlice(self.allocator(), consts.lambda_prefix);
                const encoded = try number.encodeSymbolNumber(self.allocator(), index);
                try buf.appendSlice(self.allocator(), encoded);
                try buf.appendSlice(self.allocator(), consts.suffix);
            },
            .var_with_pattern => |pattern| {
                try buf.appendSlice(self.allocator(), consts.cangjie_prefix);
                try buf.appendSlice(self.allocator(), consts.nested_prefix);
                try self.appendPrefix(&buf, decl);
                if (pattern.global) {
                    if (decl.file) |file_name| {
                        const marker = try number.fileMarkerWithPrefix(self.allocator(), file_name);
                        try buf.appendSlice(self.allocator(), marker);
                    }
                }
                try buf.appendSlice(self.allocator(), consts.anonymous_variable_prefix);
                const encoded = try number.encodeSymbolNumber(self.allocator(), pattern.index);
                try buf.appendSlice(self.allocator(), encoded);
                try buf.appendSlice(self.allocator(), consts.suffix);
            },
        }
        return buf.toOwnedSlice(self.allocator());
    }

    /// 编码一个声明并执行名字压缩，与编译器 `BaseMangler::Mangle` 的输出一致。
    ///
    /// `.verbatim` 声明（对应 `NO_MANGLE`）不做任何编码也不压缩，直接返回原文。
    /// 返回值生命周期与 `self` 相同。
    pub fn mangleSymbol(self: *Mangler, decl: Decl) Error![]const u8 {
        switch (decl.body) {
            .verbatim => return self.mangleDecl(decl),
            else => {},
        }
        const raw = try self.mangleDecl(decl);
        return compress.compress(self.allocator(), raw);
    }

    /// 追加包名、私有文件标识与嵌套路径。
    fn appendPrefix(self: *Mangler, buf: *std.ArrayListUnmanaged(u8), decl: Decl) Error!void {
        const alloc = self.allocator();
        const package = try ty.manglePackageName(alloc, decl.package);
        try buf.appendSlice(alloc, package);
        if (decl.file) |file_name| {
            const marker = try number.fileMarkerWithPrefix(alloc, file_name);
            try buf.appendSlice(alloc, marker);
        }
        for (decl.prefix) |segment| try self.appendSegment(buf, segment);
    }

    /// 追加声明自身的名字。
    fn appendDeclName(self: *Mangler, buf: *std.ArrayListUnmanaged(u8), decl: Decl) Error!void {
        const alloc = self.allocator();
        switch (decl.name) {
            .plain => try buf.appendSlice(alloc, try ty.mangleName(alloc, decl.identifier)),
            .bracketed => |bracketed| {
                const prefix = if (bracketed.static_prefix) "static." else "";
                const inner = try std.mem.concat(alloc, u8, &.{ "<", prefix, decl.identifier, ">" });
                try buf.appendSlice(alloc, try ty.mangleName(alloc, inner));
            },
            .operator => {
                if (operatorCode(decl.identifier)) |code| {
                    try buf.appendSlice(alloc, code);
                } else {
                    try buf.appendSlice(alloc, try ty.mangleName(alloc, decl.identifier));
                }
            },
            .property_accessor => |accessor| {
                try buf.appendSlice(alloc, try ty.mangleName(alloc, accessor.property));
                try buf.appendSlice(alloc, if (accessor.accessor == .get)
                    consts.prop_get_suffix
                else
                    consts.prop_set_suffix);
            },
            .default_param => {
                const dot = std.mem.indexOfScalar(u8, decl.identifier, '.') orelse decl.identifier.len;
                try buf.appendSlice(alloc, try ty.mangleName(alloc, decl.identifier[0..dot]));
            },
        }
    }

    /// 追加局部函数序号：`index > 0` 时编码 `K<index-1>`，与 `GetMangledLocalFuncIndex` 一致。
    fn appendFunctionLocalIndex(self: *Mangler, buf: *std.ArrayListUnmanaged(u8), index: ?usize) Error!void {
        const value = index orelse return;
        if (value == 0) return;
        const alloc = self.allocator();
        try buf.appendSlice(alloc, consts.count_prefix);
        try buf.appendSlice(alloc, try number.encodeSymbolNumber(alloc, value - 1));
    }

    /// 追加局部变量序号：按 `K<index>` 编码，`0` 表示类、结构体或接口的成员变量。
    fn appendVariableLocalIndex(self: *Mangler, buf: *std.ArrayListUnmanaged(u8), index: ?usize) Error!void {
        const value = index orelse return;
        const alloc = self.allocator();
        try buf.appendSlice(alloc, consts.count_prefix);
        try buf.appendSlice(alloc, try number.encodeSymbolNumber(alloc, value));
    }

    /// 追加嵌套路径中的一段。
    fn appendSegment(self: *Mangler, buf: *std.ArrayListUnmanaged(u8), segment: Segment) Error!void {
        const alloc = self.allocator();
        switch (segment) {
            .nominal => |nominal| {
                try buf.appendSlice(alloc, try ty.mangleName(alloc, nominal.identifier));
                if (nominal.generics.len != 0) {
                    try self.appendGenerics(buf, nominal.generics);
                    try buf.appendSlice(alloc, consts.suffix);
                }
            },
            .variable => |identifier| try buf.appendSlice(alloc, try ty.mangleName(alloc, identifier)),
            .function => |function| {
                try buf.appendSlice(alloc, try ty.mangleName(alloc, function.identifier));
                try self.appendFunctionLocalIndex(buf, function.local_index);
                try self.appendGenerics(buf, function.generics);
                try buf.appendSlice(alloc, consts.func_param_type_prefix);
                try self.appendParams(buf, function.params);
                try buf.appendSlice(alloc, consts.suffix);
            },
            .extend => |extend| {
                if (extend.full) {
                    try self.appendExtendEntity(buf, extend.extend);
                } else {
                    try buf.appendSlice(alloc, consts.extend_prefix);
                    try buf.appendSlice(alloc, try self.mangleTypeDeclared(&extend.extend.extended));
                }
            },
            .lambda => |index| {
                try buf.appendSlice(alloc, consts.lambda_prefix);
                const encoded = try number.encodeSymbolNumber(alloc, index);
                try buf.appendSlice(alloc, encoded);
            },
            .var_with_pattern => |pattern| {
                if (pattern.first_name) |name| {
                    try buf.appendSlice(alloc, try ty.mangleName(alloc, name));
                } else {
                    try buf.appendSlice(alloc, consts.anonymous_variable_prefix);
                    const encoded = try number.encodeSymbolNumber(alloc, pattern.index);
                    try buf.appendSlice(alloc, encoded);
                }
            },
        }
    }

    /// 追加扩展声明的实体描述：`X<类型>U<文件标识>K<序号>`。
    fn appendExtendEntity(self: *Mangler, buf: *std.ArrayListUnmanaged(u8), extend: Extend) Error!void {
        const alloc = self.allocator();
        try buf.appendSlice(alloc, consts.extend_prefix);
        try buf.appendSlice(alloc, try self.mangleTypeDeclared(&extend.extended));
        try buf.appendSlice(alloc, try number.fileMarkerWithPrefix(alloc, extend.file));
        try buf.appendSlice(alloc, consts.count_prefix);
        const encoded = try number.encodeSymbolNumber(alloc, extend.index);
        try buf.appendSlice(alloc, encoded);
    }

    /// 追加类型参数列表：为空时什么都不追加，否则追加 `I` 与逐个按声明登记的类型。
    fn appendGenerics(self: *Mangler, buf: *std.ArrayListUnmanaged(u8), generics: []const Ty) Error!void {
        if (generics.len == 0) return;
        const alloc = self.allocator();
        try buf.appendSlice(alloc, consts.generic_prefix);
        for (generics) |*generic| {
            const encoded = try ty.mangle(alloc, generic, &self.generics, .{ .declare = true });
            try buf.appendSlice(alloc, encoded);
        }
    }

    /// 追加函数参数类型列表，为空时追加 `v`。
    fn appendParams(self: *Mangler, buf: *std.ArrayListUnmanaged(u8), params: []const Ty) Error!void {
        const alloc = self.allocator();
        if (params.len == 0) {
            try buf.appendSlice(alloc, consts.void_ty_suffix);
            return;
        }
        for (params) |*param| {
            const encoded = try ty.mangle(alloc, param, &self.generics, .{});
            try buf.appendSlice(alloc, encoded);
        }
    }

    /// 编码一个把类型参数视为声明的类型。
    fn mangleTypeDeclared(self: *Mangler, value: *const Ty) Error![]const u8 {
        return ty.mangle(self.allocator(), value, &self.generics, .{ .declare = true });
    }
};

test "变量、类与函数的符号编码" {
    var mangler = Mangler.init(std.testing.allocator);
    defer mangler.deinit();

    const variable = try mangler.mangleDecl(.{
        .package = "default",
        .identifier = "global_a",
        .body = .{ .variable = .{} },
    });
    try std.testing.expectEqualStrings("_CN7default8global_aE", variable);

    const klass = try mangler.mangleDecl(.{
        .package = "default",
        .identifier = "Box",
    });
    try std.testing.expectEqualStrings("_CN7default3BoxE", klass);

    const touch = try mangler.mangleDecl(.{
        .package = "default",
        .prefix = &.{.{ .nominal = .{ .identifier = "Box" } }},
        .identifier = "touch",
        .body = .{ .function = .{ .this_modal = .{ .local = .full } } },
    });
    try std.testing.expectEqualStrings("_CN7default3Box5touchHWLEv", touch);
}

test "运算符、构造器与属性访问器编码" {
    var mangler = Mangler.init(std.testing.allocator);
    defer mangler.deinit();

    const call = try mangler.mangleDecl(.{
        .package = "default",
        .prefix = &.{.{ .nominal = .{ .identifier = "A" } }},
        .identifier = "()",
        .name = .operator,
        .body = .{ .function = .{} },
    });
    try std.testing.expectEqualStrings("_CN7default1AclHv", call);

    const init = try mangler.mangleDecl(.{
        .package = "default",
        .prefix = &.{.{ .nominal = .{ .identifier = "Box" } }},
        .identifier = "init",
        .name = .{ .bracketed = .{} },
        .body = .{ .function = .{ .this_modal = .{ .local = .full } } },
    });
    try std.testing.expectEqualStrings("_CN7default3Box6<init>HWLEv", init);

    const getter = try mangler.mangleDecl(.{
        .package = "default",
        .prefix = &.{.{ .nominal = .{ .identifier = "Box" } }},
        .name = .{ .property_accessor = .{ .property = "pA", .accessor = .get } },
        .body = .{ .function = .{} },
    });
    try std.testing.expectEqualStrings("_CN7default3Box2pApgHv", getter);
}

test "类型参数与参数列表编码" {
    var mangler = Mangler.init(std.testing.allocator);
    defer mangler.deinit();

    const generic_param = Ty{ .kind = .{ .generic_param = "T" } };
    const generics = [_]Ty{generic_param};
    const params = [_]Ty{generic_param};

    const symbol = try mangler.mangleDecl(.{
        .package = "a",
        .identifier = "foo",
        .generics = &generics,
        .body = .{ .function = .{ .params = &params } },
    });
    try std.testing.expectEqualStrings("_CN1a3fooIG_HG_", symbol);
}

test "扩展声明编码" {
    var mangler = Mangler.init(std.testing.allocator);
    defer mangler.deinit();

    const extended = Ty{ .kind = .{ .nominal = .{
        .prefix = .class,
        .package = "a",
        .identifier = "Alpha",
    } } };
    const symbol = try mangler.mangleDecl(.{
        .package = "a",
        .body = .{ .extend = .{
            .extended = extended,
            .file = "test.cj",
            .index = 0,
        } },
    });
    try std.testing.expectEqualStrings("_CN1aXCN1a5AlphaEUtest$K_E", symbol);
}

test "lambda 与解构绑定编码" {
    var mangler = Mangler.init(std.testing.allocator);
    defer mangler.deinit();

    const lambda = try mangler.mangleDecl(.{
        .package = "a",
        .prefix = &.{.{ .function = .{ .identifier = "foo" } }},
        .body = .{ .lambda = 3 },
    });
    try std.testing.expectEqualStrings("_CN1a3fooHvEL2_E", lambda);

    const public_global = try mangler.mangleDecl(.{
        .package = "a",
        .file = "test.cj",
        .body = .{ .var_with_pattern = .{ .index = 0, .global = true } },
    });
    try std.testing.expectEqualStrings("_CN1aUtest$Utest$0_E", public_global);

    const non_private_global = try mangler.mangleDecl(.{
        .package = "a",
        .body = .{ .var_with_pattern = .{ .index = 0, .global = true } },
    });
    try std.testing.expectEqualStrings("_CN1a0_E", non_private_global);
}

test "与编译器一致的类型、泛型、私有与包名编码" {
    var mangler = Mangler.init(std.testing.allocator);
    defer mangler.deinit();

    const int8_type = Ty{ .kind = .{ .primitive = .int8 } };
    const int16_type = Ty{ .kind = .{ .primitive = .int16 } };
    const int32_type = Ty{ .kind = .{ .primitive = .int32 } };
    const int64_type = Ty{ .kind = .{ .primitive = .int64 } };
    const float16_type = Ty{ .kind = .{ .primitive = .float16 } };
    const bool_type = Ty{ .kind = .{ .primitive = .boolean } };
    const unit_type = Ty{ .kind = .{ .primitive = .unit } };
    const generic_t = Ty{ .kind = .{ .generic_param = "T" } };
    const generic_u = Ty{ .kind = .{ .generic_param = "U" } };
    const box_type = Ty{ .kind = .{ .nominal = .{
        .prefix = .class,
        .package = "default",
        .identifier = "Box",
    } } };
    const box_generic = Ty{ .kind = .{ .nominal = .{
        .prefix = .class,
        .package = "default",
        .identifier = "Box",
        .generic = true,
        .args = &.{generic_t},
    } } };

    const array_type = Ty{ .kind = .{ .raw_array = .{ .dims = 2, .elem = &int64_type } } };
    const varray_type = Ty{ .kind = .{ .varray = .{ .size = 4, .elem = &int32_type } } };
    const cpointer_type = Ty{ .kind = .{ .cpointer = &int8_type } };
    const cstring_type = Ty{ .kind = .{ .cstring = {} } };
    const tuple_elements = [_]Ty{ int8_type, int16_type, int32_type };
    const tuple_type = Ty{ .kind = .{ .tuple = &tuple_elements } };
    const func_params = [_]Ty{ int64_type, bool_type };
    const func_type = Ty{ .kind = .{ .func = .{ .ret = &int64_type, .params = &func_params } } };
    const cfunc_type = Ty{ .kind = .{ .func = .{ .is_c = true, .ret = &unit_type, .params = &func_params } } };

    const cases = [_]struct { decl: Decl, expected: []const u8 }{
        .{
            .decl = .{ .package = "default", .prefix = &.{.{ .nominal = .{ .identifier = "Box" } }}, .identifier = "==", .name = .operator, .body = .{ .function = .{ .params = &.{box_type} } } },
            .expected = "_CN7default3BoxeqHCN7default3BoxE",
        },
        .{
            .decl = .{ .package = "default", .identifier = "Box", .generics = &.{generic_t}, .body = .plain },
            .expected = "_CN7default3BoxIG_E",
        },
        .{
            .decl = .{
                .package = "default",
                .prefix = &.{.{ .nominal = .{ .identifier = "Box", .generics = &.{generic_t} } }},
                .identifier = "get",
                .body = .{ .function = .{ .params = &.{generic_t} } },
            },
            .expected = "_CN7default3BoxIG_E3getHG_",
        },
        .{
            .decl = .{
                .package = "default",
                .identifier = "wrap",
                .generics = &.{ generic_t, generic_u },
                .body = .{ .function = .{ .params = &.{ generic_t, generic_u, box_generic } } },
            },
            .expected = "_CN7default4wrapIG_G0_HG_G0_CN7default3BoxIG_E",
        },
        .{
            .decl = .{ .package = "default", .identifier = "types", .body = .{ .function = .{ .params = &.{
                int8_type,
                int16_type,
                int32_type,
                int64_type,
                float16_type,
                bool_type,
                array_type,
                varray_type,
                cpointer_type,
                cstring_type,
                tuple_type,
                func_type,
                cfunc_type,
            } } } },
            .expected = "_CN7default5typesHasilDhbA1_lV3_iPakT2_asiEF0llbEFCulbE",
        },
        .{
            .decl = .{ .package = "default", .identifier = "inner", .local_index = 2, .body = .{ .function = .{ .params = &.{int64_type} } } },
            .expected = "_CN7default5innerK0_Hl",
        },
        .{
            .decl = .{ .file = "test.cj", .package = "default", .identifier = "hidden", .body = .{ .variable = .{} } },
            .expected = "_CN7defaultUtest$6hiddenE",
        },
        .{
            .decl = .{ .file = "very_long_file_name.cj", .package = "default", .identifier = "hidden2", .body = .{ .variable = .{} } },
            .expected = "_CN7defaultU00000000m3v0C7hidden2E",
        },
        .{
            .decl = .{ .package = "com::pkga.b", .identifier = "thing", .body = .{ .variable = .{} } },
            .expected = "_CN10com:pkga.b5thingE",
        },
        .{
            .decl = .{ .package = "std.core", .prefix = &.{.{ .nominal = .{ .identifier = "String" } }}, .identifier = "toString", .body = .{ .function = .{} } },
            .expected = "_CNat6String8toStringHv",
        },
        .{
            .decl = .{ .package = "default", .identifier = "$mainInvoke", .body = .main_entry },
            .expected = "user.main",
        },
    };
    for (cases) |case| {
        const symbol = try mangler.mangleDecl(case.decl);
        try std.testing.expectEqualStrings(case.expected, symbol);
    }
}

test "多类型参数编码与解析往返一致" {
    const gpa = std.testing.allocator;
    var mangler = Mangler.init(gpa);
    defer mangler.deinit();

    const generic_t = Ty{ .kind = .{ .generic_param = "T" } };
    const generic_u = Ty{ .kind = .{ .generic_param = "U" } };
    const box_t = Ty{ .kind = .{ .nominal = .{
        .prefix = .class,
        .package = "default",
        .identifier = "Box",
        .generic = true,
        .args = &.{generic_t},
    } } };
    const symbol = try mangler.mangleDecl(.{
        .package = "default",
        .identifier = "wrap",
        .generics = &.{ generic_t, generic_u },
        .body = .{ .function = .{ .params = &.{ generic_t, generic_u, box_t } } },
    });
    try std.testing.expectEqualStrings(
        "_CN7default4wrapIG_G0_HG_G0_CN7default3BoxIG_E",
        symbol,
    );

    const demangler = @import("demangler.zig");
    var result = try demangler.demangleWithOptions(gpa, symbol, .{ .generics = &.{ "T", "U" } });
    defer result.deinit();
    try std.testing.expect(result.is_valid);
    try std.testing.expectEqualStrings("default", result.package);
    try std.testing.expectEqualStrings(
        "wrap<T,U>(T, U, default::Box<T>)",
        result.full_name,
    );
}

test "默认参数初始化函数编码" {
    var mangler = Mangler.init(std.testing.allocator);
    defer mangler.deinit();

    const int64_type = Ty{ .kind = .{ .primitive = .int64 } };
    const symbol = try mangler.mangleDecl(.{
        .package = "pkg1.pkg2",
        .prefix = &.{.{ .function = .{ .identifier = "global_test3", .params = &.{ int64_type, int64_type, int64_type } } }},
        .identifier = "c.2",
        .name = .default_param,
        .body = .{ .function = .{ .param_init = true, .params = &.{ int64_type, int64_type } } },
    });
    try std.testing.expectEqualStrings("_CPI9pkg1.pkg212global_test3HlllE1cHll", symbol);
}

test "符号压缩后与编译器输出一致" {
    var mangler = Mangler.init(std.testing.allocator);
    defer mangler.deinit();

    const generic_t = Ty{ .kind = .{ .generic_param = "T" } };
    const generics = [_]Ty{generic_t};
    const parameters = [_]Ty{generic_t};
    const compressed = try mangler.mangleSymbol(.{
        .package = "default",
        .identifier = "wrap",
        .generics = &generics,
        .body = .{ .function = .{ .params = &parameters } },
    });
    try std.testing.expectEqualStrings("_CN7default4wrapIG_HG_", compressed);
}

test "未知运算符回退到普通标识符编码" {
    var mangler = Mangler.init(std.testing.allocator);
    defer mangler.deinit();

    const symbol = try mangler.mangleDecl(.{
        .package = "a",
        .identifier = "<<<",
        .name = .operator,
        .body = .{ .function = .{} },
    });
    try std.testing.expectEqualStrings("_CN1a3<<<Hv", symbol);
}

test "静态构造器与入口函数编码" {
    var mangler = Mangler.init(std.testing.allocator);
    defer mangler.deinit();

    const static_init = try mangler.mangleDecl(.{
        .package = "a",
        .prefix = &.{.{ .nominal = .{ .identifier = "Box" } }},
        .identifier = "init",
        .name = .{ .bracketed = .{ .static_prefix = true } },
        .body = .{ .function = .{} },
    });
    try std.testing.expectEqualStrings("_CN1a3Box13<static.init>Hv", static_init);

    const test_entry = try mangler.mangleDecl(.{
        .package = "a",
        .identifier = "$test.entry",
        .body = .test_entry,
    });
    try std.testing.expectEqualStrings("$test.entry", test_entry);

    const verbatim = try mangler.mangleDecl(.{
        .package = "a",
        .identifier = "raw_symbol",
        .body = .verbatim,
    });
    try std.testing.expectEqualStrings("raw_symbol", verbatim);
}

test "初始化函数族编码" {
    var mangler = Mangler.init(std.testing.allocator);
    defer mangler.deinit();

    const variable = try mangler.mangleDecl(.{
        .package = "pkg1.pkg2",
        .identifier = "global_a",
        .body = .{ .global_init = .{ .target = .variable, .function = .init } },
    });
    try std.testing.expectEqualStrings("_CGV9pkg1.pkg28global_aiiHv", variable);

    const cases = [_]struct { function: InitFunction, expected: []const u8 }{
        .{ .function = .init, .expected = "_CGPadiiHv" },
        .{ .function = .init_flag_reset, .expected = "_CGPadifHv" },
    };
    for (cases) |case| {
        const symbol = try mangler.mangleDecl(.{
            .package = "std.deriving",
            .body = .{ .global_init = .{ .target = .package, .function = case.function } },
        });
        try std.testing.expectEqualStrings(case.expected, symbol);
    }

    const file_init = try mangler.mangleDecl(.{
        .package = "pkg1.pkg2",
        .file = "test.cj",
        .body = .{ .global_init = .{ .target = .file, .function = .init_literal } },
    });
    try std.testing.expectEqualStrings("_CGF9pkg1.pkg2Utest$ilHv", file_init);

    try std.testing.expectError(error.MissingFileName, mangler.mangleDecl(.{
        .package = "pkg1.pkg2",
        .body = .{ .global_init = .{ .target = .file, .function = .init } },
    }));
}

test "扩展声明作为路径段编码" {
    var mangler = Mangler.init(std.testing.allocator);
    defer mangler.deinit();

    const alpha = Ty{ .kind = .{ .nominal = .{
        .prefix = .class,
        .package = "a",
        .identifier = "Alpha",
    } } };
    const symbol = try mangler.mangleDecl(.{
        .package = "a",
        .prefix = &.{.{ .extend = .{ .extend = .{ .extended = alpha, .file = "test.cj", .index = 0 }, .full = false } }},
        .identifier = "extra",
        .body = .{ .function = .{} },
    });
    try std.testing.expectEqualStrings("_CN1aXCN1a5AlphaE5extraHv", symbol);
}

test "路径段编码：类型声明、lambda 与解构绑定" {
    var mangler = Mangler.init(std.testing.allocator);
    defer mangler.deinit();

    const nominal_segment = try mangler.mangleDecl(.{
        .package = "a",
        .prefix = &.{.{ .nominal = .{ .identifier = "Box" } }},
        .identifier = "inner",
        .body = .{ .function = .{} },
    });
    try std.testing.expectEqualStrings("_CN1a3Box5innerHv", nominal_segment);

    const lambda_segment = try mangler.mangleDecl(.{
        .package = "a",
        .prefix = &.{.{ .lambda = 2 }},
        .identifier = "inner",
        .body = .{ .function = .{} },
    });
    try std.testing.expectEqualStrings("_CN1aL1_5innerHv", lambda_segment);

    const pattern_segment = try mangler.mangleDecl(.{
        .package = "a",
        .prefix = &.{.{ .var_with_pattern = .{ .first_name = "x", .index = 0 } }},
        .identifier = "inner",
        .body = .{ .function = .{} },
    });
    try std.testing.expectEqualStrings("_CN1a1x5innerHv", pattern_segment);

    const anonymous_segment = try mangler.mangleDecl(.{
        .package = "a",
        .prefix = &.{.{ .var_with_pattern = .{ .first_name = null, .index = 1 } }},
        .identifier = "inner",
        .body = .{ .function = .{} },
    });
    try std.testing.expectEqualStrings("_CN1a00_5innerHv", anonymous_segment);
}

test "局部函数与局部变量使用统一字段各自编码序号" {
    var mangler = Mangler.init(std.testing.allocator);
    defer mangler.deinit();

    const local_func = try mangler.mangleDecl(.{
        .package = "a",
        .identifier = "inner",
        .local_index = 2,
        .body = .{ .function = .{} },
    });
    try std.testing.expectEqualStrings("_CN1a5innerK0_Hv", local_func);

    const member = try mangler.mangleDecl(.{
        .package = "a",
        .prefix = &.{.{ .nominal = .{ .identifier = "Box" } }},
        .identifier = "field",
        .local_index = 0,
        .body = .{ .variable = .{} },
    });
    try std.testing.expectEqualStrings("_CN1a3Box5fieldK_E", member);

    const local_var = try mangler.mangleDecl(.{
        .package = "a",
        .prefix = &.{.{ .nominal = .{ .identifier = "Box" } }},
        .identifier = "field2",
        .local_index = 1,
        .body = .{ .variable = .{} },
    });
    try std.testing.expectEqualStrings("_CN1a3Box6field2K0_E", local_var);
}

test "verbatim 声明跳过名字压缩" {
    var mangler = Mangler.init(std.testing.allocator);
    defer mangler.deinit();

    const raw = "_CN1a3fooHCN1a5AlphaECN1a5AlphaECN1a5AlphaEE";
    const decl = Decl{ .package = "default", .identifier = raw, .body = .verbatim };
    try std.testing.expectEqualStrings(raw, try mangler.mangleDecl(decl));
    try std.testing.expectEqualStrings(raw, try mangler.mangleSymbol(decl));
}

test "外部登记的泛型上下文可供 mangleType 使用" {
    var mangler = Mangler.init(std.testing.allocator);
    defer mangler.deinit();

    const generic_t = Ty{ .kind = .{ .generic_param = "T" } };
    const generic_u = Ty{ .kind = .{ .generic_param = "U" } };
    try std.testing.expectError(error.UndeclaredGenericParam, mangler.mangleType(&generic_t));

    const outer_mark = mangler.genericMark();
    try std.testing.expectEqual(@as(usize, 0), try mangler.declareGeneric("T"));
    try std.testing.expectEqualStrings("G_", try mangler.mangleType(&generic_t));

    const inner_mark = mangler.genericMark();
    try std.testing.expectEqual(@as(usize, 1), try mangler.declareGeneric("U"));
    try std.testing.expectEqualStrings("G0_", try mangler.mangleType(&generic_u));

    mangler.restoreGenerics(inner_mark);
    try std.testing.expectEqualStrings("G_", try mangler.mangleType(&generic_t));
    try std.testing.expectError(error.UndeclaredGenericParam, mangler.mangleType(&generic_u));

    mangler.restoreGenerics(outer_mark);
    try std.testing.expectError(error.UndeclaredGenericParam, mangler.mangleType(&generic_t));
}
