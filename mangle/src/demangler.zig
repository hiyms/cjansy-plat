// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 符号解析与渲染：把 `_C...` 形式的符号还原为包名、作用域路径、参数类型与返回类型。

const std = @import("std");
const consts = @import("consts.zig");
const decompress = @import("decompress.zig");
const mode = @import("mode.zig");
const number = @import("number.zig");
const std_pkg = @import("std_pkg.zig");

/// 解析可能产生的错误。
pub const Error = std.mem.Allocator.Error || error{InvalidManglingNumber};

/// 包级初始化函数在完整符号中的前缀。
const global_package_init_prefix = "_CGP";
/// 文件级初始化函数在完整符号中的前缀。
const global_file_init_prefix = "_CGF";
/// 默认参数初始化函数在完整符号中的前缀。
const func_para_init_prefix = "_CPI";
/// 原始数组维度数上限。维度数由符号里的序号解码，与符号长度无关，超过该上限时按非法符号拒绝。
const max_raw_array_dims: usize = 1024;

/// 解析结果描述的种类。
pub const Kind = enum {
    name,
    primitive,
    cstring,
    class_type,
    struct_type,
    /// 兼容保留；当前解析器不产出该种类（`C` 前缀统一解析为 `.class_type`）。
    interface,
    enum_type,
    raw_array,
    varray,
    tuple,
    cpointer,
    function,
    common_decl,
    function_decl,
    function_parameter_types,
    lambda_function,
    generic_types,
    /// 泛型约束渲染种类；仅用于调用方手工构造 `Info`，解析器不会产出。
    generic_constraints,
    wrapped_function,
};

/// 一次解析得到的完整信息。
///
/// 字符串切片位于建立它的 `Demangler` 的 arena 中或为编译期常量，生命周期至少覆盖
/// `Demangler.deinit`；渲染方法用传入的 `alloc` 分配新字符串。
pub const Info = struct {
    kind: Kind = .name,
    pkg_name: []const u8 = "",
    /// 类型实参列表，或函数声明的参数类型列表。
    args: []const u8 = "",
    generic_constraints: []const u8 = "",
    generic_types: []const u8 = "",
    /// 最内层函数的参数类型列表，用于嵌套局部函数链。
    function_parameter_types: []const u8 = "",
    /// 标识符，或函数类型的返回类型。
    demangled: []const u8 = "",
    is_private_declaration: bool = false,
    valid: bool = true,

    /// 判断该结果是否按函数渲染。
    pub fn isFunctionLike(self: Info) bool {
        return switch (self.kind) {
            .function_decl, .lambda_function, .function, .wrapped_function => true,
            else => false,
        };
    }

    /// 取不含尖括号的标识符。
    pub fn identifier(self: Info) []const u8 {
        if (self.demangled.len > 2 and self.demangled[0] == '<' and
            std.mem.endsWith(u8, self.demangled, ">"))
        {
            return self.demangled[1 .. self.demangled.len - 1];
        }
        return self.demangled;
    }

    /// 取返回类型。
    pub fn returnType(self: Info) []const u8 {
        return self.demangled;
    }

    /// 渲染完整名字。
    ///
    /// 指针内存约定：返回值由 `alloc` 分配，调用方负责释放。
    pub fn fullName(self: Info, alloc: std.mem.Allocator, scope_res: []const u8, args_num: usize) Error![]const u8 {
        switch (self.kind) {
            .function => return self.functionName(alloc),
            .generic_constraints => return self.genericConstraintsName(alloc),
            else => {},
        }
        var out: std.ArrayListUnmanaged(u8) = .empty;
        errdefer out.deinit(alloc);
        const name = self.identifier();
        if (!self.isFunctionLike() and self.kind != .common_decl) {
            if (self.pkg_name.len != 0 and name.len != 0) {
                try out.appendSlice(alloc, self.pkg_name);
                try out.appendSlice(alloc, scope_res);
                try out.appendSlice(alloc, name);
            } else {
                try out.appendSlice(alloc, self.pkg_name);
                try out.appendSlice(alloc, name);
            }
        } else {
            try out.appendSlice(alloc, name);
        }
        try out.appendSlice(alloc, self.generic_types);
        const arg_types = try self.argTypesName(alloc, args_num);
        defer alloc.free(arg_types);
        try out.appendSlice(alloc, arg_types);
        try out.appendSlice(alloc, self.generic_constraints);
        return out.toOwnedSlice(alloc);
    }

    /// 用默认作用域分隔符与零个实参渲染完整名字。
    ///
    /// 指针内存约定：返回值由 `alloc` 分配，调用方负责释放。
    pub fn fullNameDefault(self: Info, alloc: std.mem.Allocator) Error![]const u8 {
        return self.fullName(alloc, "::", 0);
    }

    /// 渲染类型实参列表或函数参数列表。
    ///
    /// `args_num` 非零时按变长数组形态渲染 `<元素类型,$个数>`。
    ///
    /// 指针内存约定：返回值由 `alloc` 分配，调用方负责释放。
    pub fn argTypesName(self: Info, alloc: std.mem.Allocator, args_num: usize) Error![]const u8 {
        if (self.args.len == 0) {
            return alloc.dupe(u8, if (self.isFunctionLike()) "()" else "");
        }
        var out: std.ArrayListUnmanaged(u8) = .empty;
        errdefer out.deinit(alloc);
        if (self.isFunctionLike()) {
            try out.append(alloc, '(');
            try out.appendSlice(alloc, self.args);
            try out.append(alloc, ')');
            return out.toOwnedSlice(alloc);
        }
        try out.append(alloc, '<');
        try out.appendSlice(alloc, self.args);
        if (args_num != 0) {
            const digits = try std.fmt.allocPrint(alloc, ",${d}", .{args_num});
            defer alloc.free(digits);
            try out.appendSlice(alloc, digits);
        }
        try out.append(alloc, '>');
        return out.toOwnedSlice(alloc);
    }

    /// 渲染函数类型。
    ///
    /// 指针内存约定：返回值由 `alloc` 分配，调用方负责释放。
    fn functionName(self: Info, alloc: std.mem.Allocator) Error![]const u8 {
        const arg_types = try self.argTypesName(alloc, 0);
        defer alloc.free(arg_types);
        var name: std.ArrayListUnmanaged(u8) = .empty;
        // `toOwnedSlice` 成功后清空列表，因此单次 defer 同时覆盖提前返回与后续错误路径。
        defer name.deinit(alloc);
        try name.appendSlice(alloc, arg_types);
        try name.appendSlice(alloc, " -> ");
        try name.appendSlice(alloc, self.returnType());
        if (self.generic_constraints.len == 0) return name.toOwnedSlice(alloc);
        var out: std.ArrayListUnmanaged(u8) = .empty;
        errdefer out.deinit(alloc);
        try out.append(alloc, '(');
        try out.appendSlice(alloc, name.items);
        try out.append(alloc, ')');
        try out.appendSlice(alloc, self.generic_constraints);
        return out.toOwnedSlice(alloc);
    }

    /// 渲染泛型约束名。
    ///
    /// 指针内存约定：返回值由 `alloc` 分配，调用方负责释放。
    fn genericConstraintsName(self: Info, alloc: std.mem.Allocator) Error![]const u8 {
        const replaced = try replaceAll(alloc, self.args, ",", " &");
        defer alloc.free(replaced);
        return std.mem.concat(alloc, u8, &.{ ", ", self.demangled, " <: ", replaced });
    }
};

/// 解析选项。
pub const Options = struct {
    /// 作用域分隔符；`initWith` 会把它复制到解析器 arena，调用方可在建立解析器后释放或改写。
    scope_res: []const u8 = "::",
    /// 是否去掉符号开头的 `_`。
    strip_underscore: bool = false,
    /// 类型参数名字表；给出时 `G<序号>` 渲染为表中的名字，缺省渲染为 `T<序号>`。
    /// 该切片借用调用方内存，生命周期需覆盖整个解析过程；解析结果中的名字会复制到 arena。
    generics: ?[]const []const u8 = null,
};

/// 符号解析器。
///
/// 内部持有 `arena`，解析器返回的切片位于其中或为编译期常量，生命周期至少延续到 `deinit`。
pub const Demangler = struct {
    arena: std.heap.ArenaAllocator,
    /// 当前解析的符号，指向 arena 内保存的输入副本。
    mangled: []const u8,
    index: usize = 0,
    valid: bool = true,
    scope_res: []const u8,
    generics: ?[]const []const u8,
    dump: Info,

    /// 用外部分配器建立解析器，作用域分隔符为 `::`。
    pub fn init(gpa: std.mem.Allocator, mangled: []const u8) Error!Demangler {
        return initWith(gpa, mangled, .{});
    }

    /// 用外部分配器与选项建立解析器。
    ///
    /// 输入的符号与 `options.scope_res` 都会复制到内部 arena，调用方可在 `initWith` 返回后立即释放或改写
    /// 这两个缓冲区；`options.generics` 仍借用调用方内存。
    pub fn initWith(gpa: std.mem.Allocator, mangled: []const u8, options: Options) Error!Demangler {
        var self = Demangler{
            .arena = std.heap.ArenaAllocator.init(gpa),
            .mangled = "",
            .scope_res = "",
            .generics = options.generics,
            .dump = .{ .valid = false },
        };
        errdefer self.arena.deinit();
        const owned = try self.allocator().dupe(u8, mangled);
        self.mangled = if (options.strip_underscore and owned.len != 0 and owned[0] == '_')
            owned[1..]
        else
            owned;
        self.scope_res = try self.allocator().dupe(u8, options.scope_res);
        self.dump.demangled = self.mangled;
        return self;
    }

    /// 释放全部解析结果。
    pub fn deinit(self: *Demangler) void {
        self.arena.deinit();
    }

    /// 取内部 arena 分配器。
    pub inline fn allocator(self: *Demangler) std.mem.Allocator {
        return self.arena.allocator();
    }

    /// 取作用域分隔符。
    ///
    /// 返回值位于 `self` 的 arena 中（`initWith` 已复制选项），生命周期与 `self` 相同。
    pub fn scopeResolution(self: *Demangler) []const u8 {
        return self.scope_res;
    }

    /// 解析符号，返回结构化结果。
    ///
    /// 指针内存约定：`Info` 内的切片位于 `self` 的 arena 中或为编译期常量，生命周期至少覆盖 `deinit`。
    pub fn demangle(self: *Demangler) Error!Info {
        return self.demangleImpl(false);
    }

    /// 按类型解析符号。
    ///
    /// 指针内存约定：`Info` 内的切片位于 `self` 的 arena 中或为编译期常量，生命周期至少覆盖 `deinit`。
    pub fn demangleType(self: *Demangler) Error!Info {
        return self.demangleImpl(true);
    }

    /// 只解析包名部分，供局部解析步骤单独使用。
    ///
    /// 指针内存约定：`Info` 内的切片位于 `self` 的 arena 中或为编译期常量，生命周期至少覆盖 `deinit`。
    pub fn demanglePackageName(self: *Demangler) Error!Info {
        return self.parsePackageName();
    }

    /// 解析并渲染限定名 `包名.标识符`。
    ///
    /// 指针内存约定：返回值位于 `self` 的 arena 中或为编译期常量，生命周期至少覆盖 `deinit`。
    pub fn demangleQualifiedName(self: *Demangler) Error![]const u8 {
        const info = try self.demangleType();
        const name = info.identifier();
        if (info.pkg_name.len == 0) return name;
        return std.mem.concat(self.allocator(), u8, &.{ info.pkg_name, ".", name });
    }

    /// 解析类类型并返回其标识符。
    ///
    /// 指针内存约定：返回值位于 `self` 的 arena 中或为编译期常量，生命周期至少覆盖 `deinit`。
    pub fn demangleClassType(self: *Demangler) Error![]const u8 {
        const info = try self.demangleClass(.class_type);
        return info.identifier();
    }

    /// 解析入口。
    fn demangleImpl(self: *Demangler, is_type: bool) Error!Info {
        if (is_type) {
            if (!self.isQualifiedType()) return self.reject("invalid mangling name");
            return self.demangleNextUnit("invalid mangling name");
        }
        if (self.mangled.len == 0) return self.reject("invalid mangling name");
        // 解析器 arena 拥有解压缩结果；借用输入时输入本身已由 `initWith` 复制到 arena。
        const decompressed = try decompress.decompressIn(self.allocator(), self.mangled, false);
        self.mangled = decompressed.slice;
        if (self.isGlobalInit()) return self.demangleGlobalInit();
        if (self.isParamInit()) return self.demangleParamInit();
        if (self.isInnerFunction()) return self.demangleInnerFunction();
        if (self.isCFunctionWrapper()) {
            return .{
                .kind = .name,
                .demangled = self.mangled[0 .. self.mangled.len - consts.cfunction_wrapper_suffix.len],
                .valid = self.valid,
            };
        }
        if (self.isWrappedFunction()) return self.demangleWrappedFunction();
        return self.demangleDecl();
    }

    /// 取当前字符，不推进位置。
    fn peek(self: *Demangler) ?u8 {
        if (self.index >= self.mangled.len) return null;
        return self.mangled[self.index];
    }

    /// 取当前字符；已到符号末尾时返回 `0`，与编译器按位置读取字符的行为一致。
    fn currentChar(self: *Demangler) u8 {
        if (self.index >= self.mangled.len) return 0;
        return self.mangled[self.index];
    }

    /// 取当前字符并推进位置。
    fn getChar(self: *Demangler) ?u8 {
        const ch = self.peek() orelse return null;
        self.index += 1;
        return ch;
    }

    /// 跳过一个必须匹配的字符。
    fn skipChar(self: *Demangler, ch: u8) Error!void {
        if (self.index >= self.mangled.len) {
            _ = self.reject(consts.message_length_exceeded);
            return;
        }
        if (self.mangled[self.index] != ch) {
            const reason = try std.fmt.allocPrint(self.allocator(), "should be the character: {c}", .{ch});
            _ = self.reject(reason);
            return;
        }
        self.index += 1;
    }

    /// 匹配时跳过一个字符。
    fn skipOptionalChar(self: *Demangler, ch: u8) void {
        if (self.index >= self.mangled.len) return;
        if (self.mangled[self.index] == ch) self.index += 1;
    }

    /// 判断从当前位置开始是否匹配给定模式。
    fn matchForward(self: *Demangler, pattern: []const u8) bool {
        const max_len = self.mangled.len - self.index;
        const len = @min(pattern.len, max_len);
        return std.mem.eql(u8, self.mangled[self.index .. self.index + len], pattern);
    }

    /// 逐字符跳过给定模式，任一字符不匹配即终止。
    fn skipString(self: *Demangler, pattern: []const u8) Error!void {
        for (pattern) |ch| {
            try self.skipChar(ch);
            if (!self.valid) return;
        }
    }

    /// 判断当前位置是否是模态前导字符。
    fn isModeLeader(self: *Demangler) bool {
        const ch = self.peek() orelse return false;
        return ch == consts.type_mode_prefix[0] or ch == consts.this_mode_prefix[0];
    }

    /// 判断当前位置是否是 `this` 模态前导字符。
    fn isThisMode(self: *Demangler) bool {
        const ch = self.peek() orelse return false;
        return ch == consts.this_mode_prefix[0];
    }

    /// 解析 `<mode-set>`，返回渲染后的模态文本。
    fn demangleModeSet(self: *Demangler) Error![]const u8 {
        if (!self.isModeLeader()) return "";
        var out: std.ArrayListUnmanaged(u8) = .empty;
        try out.appendSlice(self.allocator(), " @");
        self.index += 1;
        while (self.index < self.mangled.len) {
            const ch = self.mangled[self.index];
            if (ch == consts.suffix[0]) {
                self.index += 1;
                return out.toOwnedSlice(self.allocator());
            }
            switch (ch) {
                'L' => try out.appendSlice(self.allocator(), " local!"),
                'l' => try out.appendSlice(self.allocator(), " local?"),
                else => {
                    _ = self.reject("invalid modal encoding");
                    return "";
                },
            }
            self.index += 1;
        }
        _ = self.reject("unterminated modal encoding");
        return "";
    }

    /// 当前位置存在模态时把它追加到 `info.generic_constraints`。
    fn appendModeTypeIfExists(self: *Demangler, info: *Info) Error!void {
        if (!self.isModeLeader()) return;
        const modal = try self.demangleModeSet();
        info.generic_constraints = try std.mem.concat(self.allocator(), u8, &.{ info.generic_constraints, modal });
    }

    /// 记录解析失败并返回整体失败结果。
    ///
    /// 返回结果中的切片指向 arena 内的输入副本或已分配文本，不借用调用方缓冲区。
    fn reject(self: *Demangler, reason: []const u8) Info {
        _ = reason;
        if (self.index == self.mangled.len and !self.valid) return self.dump;
        self.valid = false;
        self.index = self.mangled.len;
        return self.dump;
    }

    /// 解析下一个单元，失败时整体拒绝。
    fn demangleNextUnit(self: *Demangler, message: []const u8) Error!Info {
        const info = try self.demangleByPrefix();
        if (!self.valid) {
            const reason = try std.mem.concat(self.allocator(), u8, &.{ "Demangle next token error: ", message });
            return self.reject(reason);
        }
        return info;
    }

    /// 解析数字长度。
    ///
    /// 只在没有数字时把 `valid` 置为假，不覆盖此前已记录的非法状态。
    fn demangleLength(self: *Demangler) Error!usize {
        if (self.index >= self.mangled.len) {
            _ = self.reject(consts.message_length_exceeded);
            return 0;
        }
        if (self.mangled[self.index] == '0') {
            self.index += 1;
            return 0;
        }
        const start = self.index;
        var has_digits = false;
        while (self.index < self.mangled.len and std.ascii.isDigit(self.mangled[self.index])) {
            self.index += 1;
            has_digits = true;
        }
        if (!has_digits) {
            self.valid = false;
            return 0;
        }
        const value = std.fmt.parseInt(usize, self.mangled[start..self.index], 10) catch return 0;
        if (value > std.math.maxInt(u32)) return 0;
        return value;
    }

    /// 解析 `<长度><名字>`，长度不能为零。
    fn demangleStringName(self: *Demangler) Error![]const u8 {
        const length = try self.demangleLength();
        if (length == 0) {
            _ = self.reject("previous number should be non-zero");
            return "";
        }
        if (length > self.mangled.len - self.index) {
            _ = self.reject("previous number is greater than the string size");
            return "";
        }
        const name = self.mangled[self.index .. self.index + length];
        self.index += length;
        return name;
    }

    /// 解析属性访问器标记 `ps`/`pg`。
    fn demangleProp(self: *Demangler) Error![]const u8 {
        const prop = if (std.mem.eql(
            u8,
            self.mangled[self.index .. self.index + consts.special_name_len],
            consts.prop_set_suffix,
        )) "::set" else "::get";
        self.index += consts.special_name_len;
        return prop;
    }

    /// 解析 base62 序号编码。
    ///
    /// 数值求解复用 `number.decodeManglingNumberEncoded`，溢出时按无符号整数回绕。
    fn demangleManglingNumber(self: *Demangler) Error!usize {
        const start = self.index;
        while (true) {
            const ch = self.getChar() orelse {
                _ = self.reject("mangling number has no termination symbol");
                return 0;
            };
            if (ch == consts.wildcard_prefix[0]) break;
        }
        const encoded = self.mangled[start..self.index];
        return number.decodeManglingNumberEncoded(encoded) orelse {
            _ = self.reject("mangling number has invalid character");
            return 0;
        };
    }

    /// 解析文件名标识的数字部分。
    fn demangleFileNameNumber(self: *Demangler) Error!void {
        var content: std.ArrayListUnmanaged(u8) = .empty;
        while (true) {
            if (content.items.len == consts.file_hash_len) break;
            const ch = self.getChar() orelse {
                _ = self.reject("mangling number has no termination symbol");
                return;
            };
            if (ch == consts.mangle_end) return;
            try content.append(self.allocator(), ch);
        }
        for (content.items) |ch| {
            if (!number.isBase62Char(ch)) {
                _ = self.reject("mangling number has invalid character");
                return;
            }
        }
    }

    /// 判断当前位置是否是文件标识起始。
    fn isFileName(self: *Demangler) bool {
        const ch = self.peek() orelse return false;
        return ch == consts.file_id_prefix[0];
    }

    /// 跳过文件标识。
    fn demangleFileName(self: *Demangler) Error!void {
        try self.skipChar(consts.file_id_prefix[0]);
        try self.demangleFileNameNumber();
    }

    /// 跳过局部序号 `K<number>`。
    fn skipLocalCounter(self: *Demangler) Error!void {
        const ch = self.peek() orelse return;
        if (ch != consts.count_prefix[0]) return;
        try self.skipChar(consts.count_prefix[0]);
        _ = try self.demangleManglingNumber();
    }

    /// 判断尾部是否是全局初始化函数。
    fn isGlobalInit(self: *Demangler) bool {
        return self.matchForward(global_package_init_prefix) or
            self.matchForward(global_file_init_prefix);
    }

    /// 判断尾部是否是默认参数初始化函数。
    fn isParamInit(self: *Demangler) bool {
        return self.matchForward(func_para_init_prefix);
    }

    /// 判断是否是内部函数（lambda），名字形如 `<包名>$lambda.<序号>`。
    ///
    /// 包名与 `$lambda.` 之后的序号都必须非空，避免把截断输入误判成内部函数。
    fn isInnerFunction(self: *Demangler) bool {
        const prefix_index = std.mem.indexOf(u8, self.mangled, consts.inner_function_prefix) orelse return false;
        return prefix_index > 0 and
            prefix_index + consts.inner_function_prefix.len < self.mangled.len;
    }

    /// 判断是否是 C 函数包装：只匹配以 `$real` 结尾的符号，避免误截断名字中间含该字样的声明。
    fn isCFunctionWrapper(self: *Demangler) bool {
        return self.mangled.len > consts.cfunction_wrapper_suffix.len and
            std.mem.endsWith(u8, self.mangled, consts.cfunction_wrapper_suffix);
    }

    /// 判断是否是编译期包装函数。
    fn isWrappedFunction(self: *Demangler) bool {
        return std.mem.startsWith(u8, self.mangled, consts.wrapped_function_prefix);
    }

    /// 判断当前位置是否是可解析的限定类型。
    fn isQualifiedType(self: *Demangler) bool {
        if (self.index >= self.mangled.len) return false;
        const ch = self.mangled[self.index];
        if (self.index + 1 < self.mangled.len) {
            const next = self.mangled[self.index + 1];
            if ((ch == 'D' and next == 'h') or (ch == 'F' and next == '0') or (ch == 'F' and next == 'C')) {
                return true;
            }
        }
        if (primitiveName(ch) != null) return true;
        for ([_]u8{ 'C', 'R', 'F', 'N', 'T', 'P', 'A', 'k', 'V', 'G' }) |prefix| {
            if (ch == prefix) return true;
        }
        return false;
    }

    /// 判断当前位置是否是嵌套声明起始。
    fn isDecl(self: *Demangler) bool {
        return self.matchForward(consts.nested_prefix);
    }

    /// 判断是否已到符号末尾。
    fn isNotEndOfMangledName(self: *Demangler) bool {
        return self.index < self.mangled.len and self.mangled[self.index] != consts.suffix[0];
    }

    /// 判断当前位置是否是属性访问器标记。
    fn isProp(self: *Demangler) bool {
        if (self.index + 1 < self.mangled.len) {
            const current = self.mangled[self.index .. self.index + consts.special_name_len];
            return std.mem.eql(u8, current, consts.prop_set_suffix) or
                std.mem.eql(u8, current, consts.prop_get_suffix);
        }
        return false;
    }

    /// 判断当前位置是否是运算符名字。
    fn isOperatorName(self: *Demangler) bool {
        const id = self.index + consts.special_name_len;
        if (id < self.mangled.len and
            consts.operatorSymbol(self.mangled[self.index .. self.index + consts.special_name_len]) != null)
        {
            const ch = self.mangled[id];
            return ch == consts.generic_prefix[0] or ch == consts.func_param_type_prefix[0] or
                ch == consts.count_prefix[0];
        }
        return false;
    }

    /// 判断当前位置是否是默认参数初始化函数的标识符起始。
    fn isMaybeDefaultFuncParamFunction(self: *Demangler) bool {
        const ch = self.peek() orelse return false;
        return ch == '$';
    }

    /// 解析包名。
    fn parsePackageName(self: *Demangler) Error!Info {
        if (self.index >= self.mangled.len) {
            _ = self.reject(consts.message_length_exceeded);
            return .{ .kind = .common_decl };
        }
        var pkg: []const u8 = "";
        var mapped = false;
        if (self.index + consts.special_name_len <= self.mangled.len) {
            if (std_pkg.longName(self.mangled[self.index .. self.index + consts.special_name_len])) |name| {
                pkg = name;
                self.index += consts.special_name_len;
                mapped = true;
            }
        }
        if (!mapped and !std.ascii.isDigit(self.mangled[self.index])) {
            _ = self.reject("should be a number");
            return .{ .kind = .common_decl };
        }
        if (self.currentChar() == '0') {
            self.index += 1;
            return .{ .kind = .common_decl };
        }
        var info = Info{ .kind = .common_decl };
        if (pkg.len == 0) {
            pkg = try self.demangleStringName();
            if (std.mem.indexOfScalar(u8, pkg, ':')) |pos| {
                if (pkg.len - pos > 1) {
                    const doubled = try std.mem.concat(self.allocator(), u8, &.{
                        pkg[0..pos], ":", pkg[pos..],
                    });
                    pkg = doubled;
                }
            }
        }
        if (self.isFileName()) {
            info.is_private_declaration = true;
            try self.demangleFileName();
        }
        info.pkg_name = try replaceAll(self.allocator(), pkg, "$", "/");
        return info;
    }

    /// 解析全局初始化函数。
    fn demangleGlobalInit(self: *Demangler) Error!Info {
        var prefix: []const u8 = "";
        if (self.matchForward(global_package_init_prefix)) {
            try self.skipString(global_package_init_prefix);
            const pkg = try self.parsePackageName();
            prefix = try std.mem.concat(self.allocator(), u8, &.{ pkg.pkg_name, "::package" });
        } else if (self.matchForward(global_file_init_prefix)) {
            try self.skipString(global_file_init_prefix);
            const pkg = try self.parsePackageName();
            prefix = try std.mem.concat(self.allocator(), u8, &.{ pkg.pkg_name, "::file" });
        } else {
            return self.reject("invalid global init function");
        }
        const suffixes = [_]struct { text: []const u8, name: []const u8 }{
            .{ .text = "irHv", .name = "_global_reset" },
            .{ .text = "ifHv", .name = "_global_flag_reset" },
            .{ .text = "ilHv", .name = "_global_init_literal" },
            .{ .text = "fiHv", .name = "_global_init_imports" },
            .{ .text = "flHv", .name = "_global_init_import_literal" },
        };
        for (&suffixes) |*suffix| {
            if (std.mem.endsWith(u8, self.mangled, suffix.text)) {
                return .{
                    .kind = .name,
                    .demangled = try std.mem.concat(self.allocator(), u8, &.{ prefix, suffix.name }),
                    .valid = self.valid,
                };
            }
        }
        if (!std.mem.endsWith(u8, self.mangled, "iiHv")) {
            return self.reject("global init function should end with iiHv");
        }
        return .{
            .kind = .name,
            .demangled = try std.mem.concat(self.allocator(), u8, &.{ prefix, "_global_init" }),
            .valid = self.valid,
        };
    }

    /// 解析默认参数初始化函数。
    fn demangleParamInit(self: *Demangler) Error!Info {
        try self.skipString(func_para_init_prefix);
        var info = Info{ .kind = .common_decl };
        const pkg = try self.parsePackageName();
        info.pkg_name = pkg.pkg_name;
        info.is_private_declaration = pkg.is_private_declaration;
        const nested = try self.demangleNestedDecls(false, true);
        info.demangled = nested.demangled;
        info.kind = nested.kind;
        info.args = nested.args;
        if (!self.valid or info.demangled.len == 0) return self.reject("");
        if (info.kind == .function_decl) info.args = nested.function_parameter_types;
        return info;
    }

    /// 解析全局初始化函数的包名部分以外的声明。
    fn demangleDecl(self: *Demangler) Error!Info {
        try self.skipString(consts.cangjie_prefix);
        if (!self.valid) return self.reject("");
        var info = try self.demangleCommonDecl(false);
        if (info.kind == .lambda_function) return info;
        if (!self.valid or self.index >= self.mangled.len) return info;
        if (self.mangled[self.index] == consts.suffix[0]) return info;
        info.kind = .function_decl;
        info.args = try self.demangleArgTypes(", ", null);
        if (!self.valid) return self.reject("");
        if (self.isMaybeDefaultFuncParamFunction()) {
            const param = try self.demangleDefaultParamFunction();
            if (!self.valid) return self.reject("");
            const owner = try info.fullName(self.allocator(), self.scope_res, 0);
            info.demangled = try std.mem.concat(self.allocator(), u8, &.{ owner, self.scope_res, param.demangled });
            info.args = param.args;
        }
        return info;
    }

    /// 解析嵌套声明（包名之后的路径与名字）。
    fn demangleCommonDecl(self: *Demangler, is_class: bool) Error!Info {
        var is_global_variable_init_prefix = false;
        if (self.index < self.mangled.len and self.mangled[self.index] == consts.nested_prefix[0]) {
            try self.skipString(consts.nested_prefix);
        } else {
            try self.skipString(consts.global_variable_init_prefix);
            is_global_variable_init_prefix = true;
        }
        if (!self.valid) return self.reject("");
        var info = Info{ .kind = .common_decl };
        const pkg = try self.parsePackageName();
        info.pkg_name = pkg.pkg_name;
        info.is_private_declaration = pkg.is_private_declaration;
        const nested = try self.demangleNestedDecls(is_class, false);
        info.demangled = nested.demangled;
        info.kind = nested.kind;
        info.args = nested.args;
        if (!self.valid or info.demangled.len == 0) return self.reject("");
        if (info.kind == .function_decl) info.args = nested.function_parameter_types;
        if (is_global_variable_init_prefix) info.kind = .common_decl;
        return info;
    }

    /// 解析嵌套路径的每一段。
    fn demangleNestedDecls(self: *Demangler, is_class: bool, is_param_init: bool) Error!Info {
        const alloc = self.allocator();
        var segments: std.ArrayListUnmanaged([]const u8) = .empty;
        var type_kind: Kind = .common_decl;
        var last = Info{};
        while (self.isNotEndOfMangledName()) {
            type_kind = .common_decl;
            if (self.mangled[self.index] == consts.lambda_prefix[0]) {
                self.index += 1;
                const lambda_id = try std.fmt.allocPrint(alloc, "{d}", .{try self.demangleManglingNumber()});
                try segments.append(alloc, try std.mem.concat(alloc, u8, &.{ "lambda.", lambda_id }));
                type_kind = .lambda_function;
                continue;
            }
            if (self.mangled[self.index] == consts.extend_prefix[0]) {
                self.index += 1;
                if (!self.isQualifiedType()) return self.reject("invalid mangling name");
                const extended = try self.demangleNextUnit("invalid mangling name");
                try segments.append(alloc, extended.identifier());
                if (self.isFileName()) try self.demangleFileName();
                try self.skipLocalCounter();
                continue;
            }
            var current: Info = undefined;
            if (self.isOperatorName()) {
                current = .{
                    .kind = .name,
                    .demangled = consts.operatorSymbol(self.mangled[self.index .. self.index + consts.special_name_len]).?,
                    .valid = self.valid,
                };
                self.index += consts.special_name_len;
            } else {
                const name = try self.demangleStringName();
                current = .{ .kind = .name, .demangled = name, .valid = self.valid };
                if (self.isProp()) {
                    current.demangled = try std.mem.concat(alloc, u8, &.{ current.demangled, try self.demangleProp() });
                }
            }
            if (self.index >= self.mangled.len) {
                try segments.append(alloc, try current.fullName(alloc, self.scope_res, 0));
                break;
            }
            try self.skipLocalCounter();
            if (!self.valid) return self.reject("mangle name is invalid");
            if (self.currentChar() == consts.generic_prefix[0]) {
                try self.skipChar(consts.generic_prefix[0]);
                const generic = try self.demangleGenericTypes(false);
                current.generic_types = try generic.fullName(alloc, self.scope_res, 0);
                if (!is_class) self.skipOptionalChar(consts.suffix[0]);
            }
            if (self.peek()) |ch| {
                if (ch == consts.func_param_type_prefix[0]) {
                    try self.skipChar(consts.func_param_type_prefix[0]);
                    type_kind = .function_decl;
                    const params = try self.demangleFunctionParameterTypes();
                    current.function_parameter_types = params.args;
                    self.skipOptionalChar(consts.suffix[0]);
                    try self.appendModeTypeIfExists(&current);
                }
            }
            var rendered = try current.fullName(alloc, self.scope_res, 0);
            if (is_param_init and self.isNotEndOfMangledName() and current.function_parameter_types.len > 0) {
                rendered = try std.mem.concat(alloc, u8, &.{
                    rendered, "(", current.function_parameter_types, ")",
                });
            }
            try segments.append(alloc, rendered);
            last = current;
        }
        var result: std.ArrayListUnmanaged(u8) = .empty;
        for (segments.items, 0..) |segment, i| {
            if (i != 0) try result.appendSlice(alloc, self.scope_res);
            try result.appendSlice(alloc, segment);
        }
        return .{
            .kind = type_kind,
            .demangled = try result.toOwnedSlice(alloc),
            .function_parameter_types = last.function_parameter_types,
            .valid = self.valid,
        };
    }

    /// 解析类、结构、枚举类型。
    fn demangleClass(self: *Demangler, kind: Kind) Error!Info {
        self.index += 1;
        var info = try self.demangleCommonDecl(true);
        info.kind = kind;
        if (self.peek()) |ch| {
            if (ch == consts.suffix[0]) try self.skipChar(consts.suffix[0]);
        }
        try self.appendModeTypeIfExists(&info);
        return info;
    }

    /// 解析函数类型；`prefix` 为 `F0` 普通函数类型或 `FC` C 函数类型前缀。
    fn demangleFunction(self: *Demangler, prefix: []const u8) Error!Info {
        try self.skipString(prefix);
        var ret = try self.demangleNextUnit("");
        try self.appendModeTypeIfExists(&ret);
        var info = Info{
            .kind = .function,
            .demangled = try ret.fullName(self.allocator(), self.scope_res, 0),
        };
        info.args = try self.demangleArgTypes(", ", null);
        try self.skipChar(consts.suffix[0]);
        try self.appendModeTypeIfExists(&info);
        return info;
    }

    /// 解析元组类型。
    fn demangleTuple(self: *Demangler) Error!Info {
        var info = Info{ .kind = .tuple, .demangled = "Tuple" };
        try self.skipChar(consts.tuple_prefix[0]);
        _ = try self.demangleManglingNumber();
        const generic = try self.demangleGenericTypes(false);
        info.generic_types = try generic.fullName(self.allocator(), self.scope_res, 0);
        try self.skipChar(consts.suffix[0]);
        try self.appendModeTypeIfExists(&info);
        return info;
    }

    /// 解析原始数组类型。
    fn demangleRawArray(self: *Demangler) Error!Info {
        var info = Info{ .kind = .raw_array, .demangled = "RawArray" };
        try self.skipChar(consts.type_array_prefix[0]);
        var dims = try self.demangleManglingNumber();
        // 维度数超过上限时不可能是正常声明，避免按失控数量展开。
        if (dims > max_raw_array_dims) return self.reject("invalid array dimension count");
        var constraints: std.ArrayListUnmanaged(u8) = .empty;
        while (dims > 0) : (dims -= 1) {
            try constraints.appendSlice(self.allocator(), "[]");
        }
        var element = try self.demangleNextUnit("");
        const relocated = try takeTrailingModeSet(self.allocator(), &element.generic_constraints);
        info.generic_constraints = try std.mem.concat(self.allocator(), u8, &.{ constraints.items, relocated });
        info.args = try element.fullName(self.allocator(), self.scope_res, 0);
        try self.appendModeTypeIfExists(&info);
        return info;
    }

    /// 解析变长数组类型。
    fn demangleVArray(self: *Demangler) Error!Info {
        var info = Info{ .kind = .varray, .demangled = "VArray" };
        try self.skipChar(consts.varray_prefix[0]);
        const count = try self.demangleManglingNumber();
        const generic = try self.demangleGenericTypes(true);
        info.generic_constraints = generic.generic_constraints;
        var rendered = generic;
        rendered.generic_constraints = "";
        info.generic_types = try rendered.fullName(self.allocator(), self.scope_res, count);
        try self.appendModeTypeIfExists(&info);
        return info;
    }

    /// 解析指针类型。
    fn demangleCPointer(self: *Demangler) Error!Info {
        var info = Info{ .kind = .cpointer, .demangled = "CPointer" };
        try self.skipChar(consts.pointer_prefix[0]);
        var element = try self.demangleTypeInfo(true);
        info.generic_constraints = element.generic_constraints;
        element.generic_constraints = "";
        info.generic_types = try element.fullName(self.allocator(), self.scope_res, 0);
        try self.appendModeTypeIfExists(&info);
        return info;
    }

    /// 解析原始类型。
    fn demanglePrimitive(self: *Demangler) Error!Info {
        if (self.index >= self.mangled.len) {
            return self.reject(consts.message_length_exceeded);
        }
        const ch = self.mangled[self.index];
        if (self.matchForward("Dh")) {
            try self.skipString("Dh");
        } else {
            if (ch == 'D') return self.reject("invalid primitive type");
            try self.skipChar(ch);
        }
        var info = Info{
            .kind = .primitive,
            .demangled = primitiveName(ch) orelse "",
            .valid = self.valid,
        };
        try self.appendModeTypeIfExists(&info);
        return info;
    }

    /// 解析 C 字符串类型。
    fn demangleCStringType(self: *Demangler) Error!Info {
        try self.skipChar('k');
        var info = Info{ .kind = .cstring, .demangled = "CString", .valid = self.valid };
        try self.appendModeTypeIfExists(&info);
        return info;
    }

    /// 解析类型参数引用。
    fn demangleGenericType(self: *Demangler) Error!Info {
        try self.skipChar(consts.generic_type_prefix[0]);
        const index = try self.demangleManglingNumber();
        var name: []const u8 = undefined;
        var valid = self.valid;
        if (self.generics) |generics| {
            if (index < generics.len) {
                name = try self.allocator().dupe(u8, generics[index]);
            } else {
                name = try std.fmt.allocPrint(self.allocator(), "T{d}", .{index});
                valid = false;
                self.valid = false;
            }
        } else {
            name = try std.fmt.allocPrint(self.allocator(), "T{d}", .{index});
        }
        var info = Info{ .kind = .generic_types, .demangled = name, .valid = valid };
        try self.appendModeTypeIfExists(&info);
        return info;
    }

    /// 解析一个类型的内部步骤，可选择把容器拥有的模态从元素上摘除。
    fn demangleTypeInfo(self: *Demangler, relocate_trailing_modal: bool) Error!Info {
        var info = Info{ .kind = .generic_types };
        if (self.isQualifiedType()) {
            var current = try self.demangleNextUnit("");
            if (self.valid) {
                try self.appendModeTypeIfExists(&current);
                if (relocate_trailing_modal) {
                    const relocated = try takeTrailingModeSet(self.allocator(), &current.generic_constraints);
                    info.generic_constraints = relocated;
                }
                info.args = try current.fullName(self.allocator(), self.scope_res, 0);
                return info;
            }
        }
        self.valid = false;
        return info;
    }

    /// 解析连续多个类型。
    fn demangleGenericTypes(self: *Demangler, relocate_trailing_modal: bool) Error!Info {
        var info = Info{ .kind = .generic_types };
        var first = true;
        var arg_types: std.ArrayListUnmanaged(u8) = .empty;
        while (self.isNotEndOfMangledName() and
            !std.ascii.isDigit(self.mangled[self.index]) and
            self.mangled[self.index] != consts.func_param_type_prefix[0] and
            !self.isOperatorName())
        {
            var current = try self.demangleNextUnit("");
            if (!self.valid) break;
            try self.appendModeTypeIfExists(&current);
            if (relocate_trailing_modal) {
                const relocated = try takeTrailingModeSet(self.allocator(), &current.generic_constraints);
                info.generic_constraints = try std.mem.concat(self.allocator(), u8, &.{
                    info.generic_constraints, relocated,
                });
            }
            if (!first) try arg_types.append(self.allocator(), ',');
            try arg_types.appendSlice(self.allocator(), try current.fullName(self.allocator(), self.scope_res, 0));
            first = false;
        }
        info.args = try arg_types.toOwnedSlice(self.allocator());
        return info;
    }

    /// 解析函数参数类型列表，含可选的 `this` 模态。
    fn demangleFunctionParameterTypes(self: *Demangler) Error!Info {
        var info = Info{ .kind = .function_parameter_types };
        var first = true;
        var arg_types: std.ArrayListUnmanaged(u8) = .empty;
        var this_prefix: []const u8 = "";
        if (self.isThisMode()) {
            this_prefix = try std.mem.concat(self.allocator(), u8, &.{ "this", try self.demangleModeSet() });
        }
        if (self.isNotEndOfMangledName() and self.mangled[self.index] == consts.void_ty_suffix[0]) {
            self.index += 1;
        } else {
            while (self.isNotEndOfMangledName() and
                !std.ascii.isDigit(self.mangled[self.index]) and
                !self.isModeLeader())
            {
                var current = try self.demangleNextUnit("");
                if (!self.valid) break;
                try self.appendModeTypeIfExists(&current);
                if (!first) try arg_types.appendSlice(self.allocator(), ", ");
                try arg_types.appendSlice(self.allocator(), try current.fullName(self.allocator(), self.scope_res, 0));
                first = false;
            }
        }
        if (this_prefix.len != 0) {
            if (arg_types.items.len == 0) {
                info.args = this_prefix;
            } else {
                info.args = try std.mem.concat(self.allocator(), u8, &.{
                    this_prefix, ", ", arg_types.items,
                });
            }
        } else {
            info.args = try arg_types.toOwnedSlice(self.allocator());
        }
        return info;
    }

    /// 解析参数类型列表。
    fn demangleArgTypes(self: *Demangler, delimiter: []const u8, limit: ?usize) Error![]const u8 {
        if (self.index + 1 == self.mangled.len and self.mangled[self.index] == consts.void_ty_suffix[0]) {
            try self.skipChar(consts.void_ty_suffix[0]);
            return "";
        }
        var names: std.ArrayListUnmanaged([]const u8) = .empty;
        const max = limit orelse std.math.maxInt(usize);
        while (self.isNotEndOfMangledName() and names.items.len < max) {
            if (self.mangled[self.index] == consts.wildcard_prefix[0]) {
                try self.skipChar(consts.wildcard_prefix[0]);
            }
            if (self.isMaybeDefaultFuncParamFunction()) break;
            var current = try self.demangleNextUnit("invalid argument type");
            if (!self.valid) return "";
            try self.appendModeTypeIfExists(&current);
            try names.append(self.allocator(), try current.fullName(self.allocator(), self.scope_res, 0));
        }
        if (names.items.len == 0) return "";
        var result: std.ArrayListUnmanaged(u8) = .empty;
        for (names.items, 0..) |name, i| {
            if (i != 0) try result.appendSlice(self.allocator(), delimiter);
            try result.appendSlice(self.allocator(), name);
        }
        return result.toOwnedSlice(self.allocator());
    }

    /// 解析默认参数初始化函数的参数函数标识符与参数列表。
    fn demangleDefaultParamFunction(self: *Demangler) Error!Info {
        const pos = std.mem.indexOfScalarPos(u8, self.mangled, self.index, consts.wildcard_prefix[0]);
        if (pos == null or pos.? == self.mangled.len - 1 or
            !std.ascii.isDigit(self.mangled[pos.? + 1]))
        {
            return self.reject("invalid decl");
        }
        try self.skipChar('$');
        const identifier = self.mangled[self.index..pos.?];
        var info = Info{ .kind = .function_decl, .demangled = identifier };
        try self.skipString(identifier);
        try self.skipChar(consts.wildcard_prefix[0]);
        _ = try self.demangleLength();
        if (!self.isNotEndOfMangledName()) return self.reject("invalid decl");
        info.args = try self.demangleArgTypes(", ", null);
        return info;
    }

    /// 解析内部函数（lambda）。
    fn demangleInnerFunction(self: *Demangler) Error!Info {
        var info = Info{ .kind = .lambda_function };
        const prefix_index = std.mem.indexOf(u8, self.mangled, consts.inner_function_prefix) orelse
            return self.reject("invalid mangling name");
        info.pkg_name = self.mangled[0..prefix_index];
        info.demangled = self.mangled[prefix_index + 1 ..];
        self.index = self.mangled.len;
        return info;
    }

    /// 解析编译期包装函数 `_CV...`。
    fn demangleWrappedFunction(self: *Demangler) Error!Info {
        const end_index = std.mem.indexOfScalarPos(u8, self.mangled, self.index, '$') orelse
            return self.reject("invalid mangling name");
        const prefix_index = self.index + consts.wrapped_function_prefix.len;
        self.mangled = try std.mem.concat(self.allocator(), u8, &.{
            consts.cangjie_prefix, self.mangled[prefix_index..end_index],
        });
        var info = try self.demangleDecl();
        info.demangled = try std.mem.concat(self.allocator(), u8, &.{
            info.demangled, consts.wrapped_function_suffix_info,
        });
        info.kind = .wrapped_function;
        return info;
    }

    /// 按前缀分派解析下一个单元。
    fn demangleByPrefix(self: *Demangler) Error!Info {
        if (self.index >= self.mangled.len) {
            return self.reject(consts.message_length_exceeded);
        }
        const ch = self.mangled[self.index];
        var dispatch_default = false;
        switch (ch) {
            'C' => return self.demangleClass(.class_type),
            'R' => return self.demangleClass(.struct_type),
            'F' => {
                if (self.index + 1 < self.mangled.len) {
                    if (self.mangled[self.index + 1] == '0') return self.demangleFunction(consts.general_func_prefix);
                    if (self.mangled[self.index + 1] == 'C') return self.demangleFunction(consts.cfunc_prefix);
                }
            },
            'N' => return self.demangleClass(.enum_type),
            'T' => return self.demangleTuple(),
            'P' => return self.demangleCPointer(),
            '_' => {},
            'A' => return self.demangleRawArray(),
            'V' => return self.demangleVArray(),
            'k' => return self.demangleCStringType(),
            'G' => return self.demangleGenericType(),
            else => dispatch_default = true,
        }
        if (dispatch_default) {
            if (std.ascii.isDigit(ch)) {
                return .{ .kind = .name, .demangled = try self.demangleStringName(), .valid = self.valid };
            }
            if (primitiveName(ch) != null) return self.demanglePrimitive();
            if (self.isOperatorName()) {
                const name = consts.operatorSymbol(self.mangled[self.index .. self.index + consts.special_name_len]).?;
                self.index += consts.special_name_len;
                return .{ .kind = .name, .demangled = name, .valid = self.valid };
            }
        }
        return self.reject("unexpected character");
    }
};

/// 一次便捷解析的结果。
pub const Demangled = struct {
    arena: std.heap.ArenaAllocator,
    package: []const u8,
    full_name: []const u8,
    is_function_like: bool,
    is_valid: bool,
    is_private_declaration: bool,

    /// 释放全部字符串。
    pub fn deinit(self: *Demangled) void {
        self.arena.deinit();
    }
};

/// 解析一个符号，作用域分隔符为 `::`。
///
/// 指针内存约定：返回结构的字符串在内部 arena 中，调用方用 `deinit` 统一释放。
pub fn demangle(gpa: std.mem.Allocator, mangled: []const u8) Error!Demangled {
    return demangleWithOptions(gpa, mangled, .{});
}

/// 用给定选项解析一个符号。
///
/// 指针内存约定：返回结构的字符串在内部 arena 中，调用方用 `deinit` 统一释放。
pub fn demangleWithOptions(gpa: std.mem.Allocator, mangled: []const u8, options: Options) Error!Demangled {
    var result = Demangled{
        .arena = std.heap.ArenaAllocator.init(gpa),
        .package = "",
        .full_name = "",
        .is_function_like = false,
        .is_valid = false,
        .is_private_declaration = false,
    };
    errdefer result.arena.deinit();
    var parser = try Demangler.initWith(gpa, mangled, .{
        .scope_res = options.scope_res,
        .strip_underscore = options.strip_underscore,
        .generics = options.generics,
    });
    defer parser.deinit();
    const info = try parser.demangle();
    const alloc = result.arena.allocator();
    result.package = try alloc.dupe(u8, info.pkg_name);
    result.full_name = try alloc.dupe(u8, try info.fullName(parser.allocator(), parser.scopeResolution(), 0));
    result.is_function_like = info.isFunctionLike();
    result.is_valid = info.valid;
    result.is_private_declaration = info.is_private_declaration;
    return result;
}

/// 按类型解析一个符号。
///
/// 指针内存约定：返回结构的字符串在内部 arena 中，调用方用 `deinit` 统一释放。
pub fn demangleType(gpa: std.mem.Allocator, mangled: []const u8) Error!Demangled {
    return demangleTypeWithOptions(gpa, mangled, .{});
}

/// 用给定选项按类型解析一个符号。
///
/// 指针内存约定：返回结构的字符串在内部 arena 中，调用方用 `deinit` 统一释放。
pub fn demangleTypeWithOptions(gpa: std.mem.Allocator, mangled: []const u8, options: Options) Error!Demangled {
    var result = Demangled{
        .arena = std.heap.ArenaAllocator.init(gpa),
        .package = "",
        .full_name = "",
        .is_function_like = false,
        .is_valid = false,
        .is_private_declaration = false,
    };
    errdefer result.arena.deinit();
    var parser = try Demangler.initWith(gpa, mangled, .{
        .scope_res = options.scope_res,
        .strip_underscore = options.strip_underscore,
        .generics = options.generics,
    });
    defer parser.deinit();
    const info = try parser.demangleType();
    const alloc = result.arena.allocator();
    result.package = try alloc.dupe(u8, info.pkg_name);
    result.full_name = try alloc.dupe(u8, try info.fullName(parser.allocator(), parser.scopeResolution(), 0));
    result.is_valid = info.valid;
    result.is_private_declaration = info.is_private_declaration;
    return result;
}

/// 取原始类型对应的中文可读名字。
fn primitiveName(ch: u8) ?[]const u8 {
    return switch (ch) {
        'u' => "Unit",
        'n' => "Nothing",
        'b' => "Bool",
        'D' => "Float16",
        'f' => "Float32",
        'd' => "Float64",
        'c' => "Rune",
        'a' => "Int8",
        's' => "Int16",
        'i' => "Int32",
        'l' => "Int64",
        'h' => "UInt8",
        't' => "UInt16",
        'j' => "UInt32",
        'm' => "UInt64",
        'q' => "IntNative",
        'r' => "UIntNative",
        else => null,
    };
}

/// 把字符串中的全部 `from` 替换为 `to`。
///
/// 指针内存约定：返回值由 `alloc` 分配，调用方负责释放。
fn replaceAll(alloc: std.mem.Allocator, text: []const u8, from: []const u8, to: []const u8) Error![]const u8 {
    if (text.len == 0 or from.len == 0) return alloc.dupe(u8, text);
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    var index: usize = 0;
    while (std.mem.indexOfPos(u8, text, index, from)) |found| {
        try out.appendSlice(alloc, text[index..found]);
        try out.appendSlice(alloc, to);
        index = found + from.len;
    }
    try out.appendSlice(alloc, text[index..]);
    return out.toOwnedSlice(alloc);
}

/// 判断文本是否以给定词结尾。
fn endsWithWord(text: []const u8, word: []const u8) bool {
    return text.len >= word.len and std.mem.eql(u8, text[text.len - word.len ..], word);
}

/// 从文本尾部摘除模态文本，返回摘除的部分。
///
/// 用于把容器类型外层拥有的模态从元素文本上移到容器上。
fn takeTrailingModeSet(alloc: std.mem.Allocator, text: *[]const u8) Error![]const u8 {
    var modal: std.ArrayListUnmanaged(u8) = .empty;
    var rest = text.*;
    var stripped = true;
    while (stripped) {
        stripped = false;
        for ([_][]const u8{ " local!", " local?" }) |word| {
            if (endsWithWord(rest, word)) {
                const combined = try std.mem.concat(alloc, u8, &.{ word, modal.items });
                modal.clearRetainingCapacity();
                try modal.appendSlice(alloc, combined);
                rest = rest[0 .. rest.len - word.len];
                stripped = true;
                break;
            }
        }
    }
    if (!endsWithWord(rest, " @")) return "";
    text.* = rest[0 .. rest.len - " @".len];
    return std.mem.concat(alloc, u8, &.{ " @", modal.items });
}

test "包名解析" {
    var parser = try Demangler.init(std.testing.allocator, "4abc:");
    defer parser.deinit();
    const info = try parser.demanglePackageName();
    try std.testing.expectEqualStrings("abc:", info.pkg_name);

    var parser2 = try Demangler.init(std.testing.allocator, "5abc:x");
    defer parser2.deinit();
    const info2 = try parser2.demanglePackageName();
    try std.testing.expectEqualStrings("abc::x", info2.pkg_name);

    var parser3 = try Demangler.init(std.testing.allocator, "2a$");
    defer parser3.deinit();
    const info3 = try parser3.demanglePackageName();
    try std.testing.expectEqualStrings("a/", info3.pkg_name);
}

test "原始类型与 Float16" {
    var parser = try Demangler.init(std.testing.allocator, "Dh");
    defer parser.deinit();
    const info = try parser.demangleType();
    try std.testing.expect(info.valid);
    try std.testing.expectEqualStrings("Float16", try info.fullName(parser.allocator(), "::", 0));

    var lone = try Demangler.init(std.testing.allocator, "D");
    defer lone.deinit();
    const invalid = try lone.demangleType();
    try std.testing.expect(!invalid.valid);
}

test "元组与变长数组的序号编码" {
    var tuple = try Demangler.init(std.testing.allocator, "T0_iE");
    defer tuple.deinit();
    const tuple_info = try tuple.demangleType();
    try std.testing.expect(tuple_info.valid);
    try std.testing.expectEqual(Kind.tuple, tuple_info.kind);
    try std.testing.expectEqualStrings("Tuple<Int32>", try tuple_info.fullName(tuple.allocator(), "::", 0));

    var varray = try Demangler.init(std.testing.allocator, "V0_i");
    defer varray.deinit();
    const varray_info = try varray.demangleType();
    try std.testing.expect(varray_info.valid);
    try std.testing.expectEqual(Kind.varray, varray_info.kind);
    try std.testing.expectEqualStrings("VArray<Int32,$1>", try varray_info.fullName(varray.allocator(), "::", 0));
}

test "模态类型" {
    var class_modal = try Demangler.init(std.testing.allocator, "CN5hello1AEQLE");
    defer class_modal.deinit();
    const class_info = try class_modal.demangleType();
    try std.testing.expect(class_info.valid);
    try std.testing.expectEqualStrings(
        "hello.A @ local!",
        try class_info.fullName(class_modal.allocator(), ".", 0),
    );

    const cases = [_]struct { mangled: []const u8, expected: []const u8 }{
        .{ .mangled = "lQlE", .expected = "Int64 @ local?" },
        .{ .mangled = "T1_lEQlE", .expected = "Tuple<Int64> @ local?" },
        .{ .mangled = "A0_lQLE", .expected = "RawArray<Int64>[] @ local!" },
        .{ .mangled = "V3_lQlE", .expected = "VArray<Int64,$4> @ local?" },
        .{ .mangled = "PlQLE", .expected = "CPointer<Int64> @ local!" },
        .{ .mangled = "F0ilEQlE", .expected = "((Int64) -> Int32) @ local?" },
        .{ .mangled = "PF0ilEQlE", .expected = "CPointer<(Int64) -> Int32> @ local?" },
        .{ .mangled = "A0_F0lQlEiEQLE", .expected = "RawArray<(Int32) -> Int64 @ local?>[] @ local!" },
        .{ .mangled = "A0_A1_lQLE", .expected = "RawArray<RawArray<Int64>[][]>[] @ local!" },
        .{ .mangled = "V3_F0ilEQlE", .expected = "VArray<(Int64) -> Int32,$4> @ local?" },
    };
    for (cases) |case| {
        var parser = try Demangler.init(std.testing.allocator, case.mangled);
        defer parser.deinit();
        const info = try parser.demangleType();
        try std.testing.expect(info.valid);
        const rendered = try info.fullName(parser.allocator(), ".", 0);
        try std.testing.expectEqualStrings(case.expected, rendered);
    }
}

test "非法模态编码被拒绝" {
    var invalid_payload = try Demangler.init(std.testing.allocator, "QxE");
    defer invalid_payload.deinit();
    try std.testing.expect(!(try invalid_payload.demangleType()).valid);

    var unterminated = try Demangler.init(std.testing.allocator, "Ql");
    defer unterminated.deinit();
    try std.testing.expect(!(try unterminated.demangleType()).valid);
}

test "函数与属性的模态" {
    const cases = [_]struct { mangled: []const u8, expected: []const u8 }{
        .{ .mangled = "_CN7default3Box5touchHv", .expected = "default.Box.touch()" },
        .{ .mangled = "_CN7default3Box5touchHWlEv", .expected = "default.Box.touch(this @ local?)" },
        .{ .mangled = "_CN7default3Box5touchHWLEv", .expected = "default.Box.touch(this @ local!)" },
        .{ .mangled = "_CN7default3Box6<init>HWLEv", .expected = "default.Box.init(this @ local!)" },
        .{ .mangled = "_CN7default3Box2pApgHv", .expected = "default.Box.pA::get()" },
        .{ .mangled = "_CN7default3Box2pApgHWLEv", .expected = "default.Box.pA::get(this @ local!)" },
        .{ .mangled = "_CN7default3Box2pApsHWlElQlE", .expected = "default.Box.pA::set(this @ local?, Int64 @ local?)" },
        .{ .mangled = "_CN7default14withLocalParamHlQlElQLE", .expected = "default.withLocalParam(Int64 @ local?, Int64 @ local!)" },
        .{ .mangled = "_CN7default1AclHCNY_1AE", .expected = "default.A.()(default.A)" },
    };
    for (cases) |case| {
        var parser = try Demangler.initWith(std.testing.allocator, case.mangled, .{ .scope_res = "." });
        defer parser.deinit();
        const info = try parser.demangle();
        try std.testing.expect(info.valid);
        const full = try std.mem.concat(parser.allocator(), u8, &.{
            info.pkg_name, ".", try info.fullName(parser.allocator(), ".", 0),
        });
        try std.testing.expectEqualStrings(case.expected, full);
    }
}

test "全局变量初始化函数不带参数列表" {
    var parser = try Demangler.init(std.testing.allocator, "_CGV9pkg1.pkg28global_aHv");
    defer parser.deinit();
    const info = try parser.demangle();
    try std.testing.expect(info.valid);
    const full = try std.mem.concat(parser.allocator(), u8, &.{
        info.pkg_name, ".", try info.fullName(parser.allocator(), ".", 0),
    });
    try std.testing.expectEqualStrings("pkg1.pkg2.global_a", full);
}

test "默认参数初始化函数的参数列表只渲染一次" {
    var parser = try Demangler.initWith(
        std.testing.allocator,
        "_CPI9pkg1.pkg212global_test3HlllE1cHll",
        .{ .scope_res = "." },
    );
    defer parser.deinit();
    const info = try parser.demangle();
    try std.testing.expect(info.valid);
    const full = try std.mem.concat(parser.allocator(), u8, &.{
        info.pkg_name, ".", try info.fullName(parser.allocator(), ".", 0),
    });
    try std.testing.expectEqualStrings("pkg1.pkg2.global_test3(Int64, Int64, Int64).c(Int64, Int64)", full);
}

test "嵌套局部函数只渲染最内层的参数列表" {
    const cases = [_]struct { mangled: []const u8, expected: []const u8 }{
        .{
            .mangled = "_CN6pkg_re4mainHRNat5ArrayIRNat6StringEEE10test_inputHY2_E12test_input_3Hl",
            .expected = "pkg_re::main::test_input::test_input_3(Int64)",
        },
        .{
            .mangled = "_CN6pkg_re4mainHRNat5ArrayIRNat6StringEEE10test_inputHY2_E",
            .expected = "pkg_re::main::test_input(std.core::Array<std.core::String>)",
        },
        .{
            .mangled = "_CN6pkg_re4mainHRNat5ArrayIRNat6StringEEE10test_inputHY2_E12test_input_3HlQlE",
            .expected = "pkg_re::main::test_input::test_input_3(Int64 @ local?)",
        },
    };
    for (cases) |case| {
        var parser = try Demangler.init(std.testing.allocator, case.mangled);
        defer parser.deinit();
        const info = try parser.demangle();
        try std.testing.expect(info.valid);
        const full = try std.mem.concat(parser.allocator(), u8, &.{
            info.pkg_name, "::", try info.fullName(parser.allocator(), "::", 0),
        });
        try std.testing.expectEqualStrings(case.expected, full);
    }
}

test "编译期包装函数" {
    var parser = try Demangler.init(
        std.testing.allocator,
        "_CVNad10LoggerImpl3logHCNax6TokensERNat6StringEb$Nad10LoggerImplE$CNbl6LoggerE",
    );
    defer parser.deinit();
    const info = try parser.demangle();
    try std.testing.expect(info.valid);
    const full = try std.mem.concat(parser.allocator(), u8, &.{
        info.pkg_name, "::", try info.fullName(parser.allocator(), "::", 0),
    });
    try std.testing.expectEqualStrings(
        "std.deriving::LoggerImpl::log<compiler generated>(std.ast::Tokens, std.core::String, Bool)",
        full,
    );
}

test "参考测试中的局部参数与属性访问器用例" {
    const cases = [_]struct { mangled: []const u8, expected: []const u8 }{
        .{
            .mangled = "_CN18stdx.encoding.json9parseJsonHCNY_15JsonParserLocalEQLE",
            .expected = "stdx.encoding.json.parseJson(stdx.encoding.json.JsonParserLocal @ local!)",
        },
        .{
            .mangled = "_CN18stdx.encoding.json14JsonArrayLocal3addHWLECN18stdx.encoding.json14JsonValueLocalEQLE",
            .expected = "stdx.encoding.json.JsonArrayLocal.add(this @ local!, stdx.encoding.json.JsonValueLocal @ local!)",
        },
        .{
            .mangled = "_CN7default3Box2pApsHWLElQLE",
            .expected = "default.Box.pA::set(this @ local!, Int64 @ local!)",
        },
    };
    for (cases) |case| {
        var parser = try Demangler.initWith(std.testing.allocator, case.mangled, .{ .scope_res = "." });
        defer parser.deinit();
        const info = try parser.demangle();
        try std.testing.expect(info.valid);
        const full = try std.mem.concat(parser.allocator(), u8, &.{
            info.pkg_name, ".", try info.fullName(parser.allocator(), ".", 0),
        });
        try std.testing.expectEqualStrings(case.expected, full);
    }
}

test "私有声明的文件标识" {
    var parser = try Demangler.init(std.testing.allocator, "_CN1aUtest$3fooHv");
    defer parser.deinit();
    const info = try parser.demangle();
    try std.testing.expect(info.valid);
    try std.testing.expect(info.is_private_declaration);
    try std.testing.expectEqualStrings("a", info.pkg_name);
}

test "类型参数名字表参与渲染" {
    var parser = try Demangler.initWith(std.testing.allocator, "_CN1a3fooIG_HG_", .{
        .generics = &.{ "T", "U" },
    });
    defer parser.deinit();
    const info = try parser.demangle();
    try std.testing.expect(info.valid);
    try std.testing.expectEqualStrings("foo<T>(T)", try info.fullName(parser.allocator(), "::", 0));

    var out_of_range = try Demangler.initWith(std.testing.allocator, "_CN1a3fooIG0_HG0_", .{
        .generics = &.{"T"},
    });
    defer out_of_range.deinit();
    try std.testing.expect(!(try out_of_range.demangle()).valid);
}

test "便捷解析入口" {
    const gpa = std.testing.allocator;
    var declaration = try demangle(gpa, "_CN7default3Box5touchHl");
    defer declaration.deinit();
    try std.testing.expect(declaration.is_valid);
    try std.testing.expect(declaration.is_function_like);
    try std.testing.expectEqualStrings("default", declaration.package);
    try std.testing.expectEqualStrings("Box::touch(Int64)", declaration.full_name);

    var type_result = try demangleType(gpa, "CN5hello1AEQLE");
    defer type_result.deinit();
    try std.testing.expect(type_result.is_valid);
    try std.testing.expectEqualStrings("hello::A @ local!", type_result.full_name);
}

test "限定名与类类型入口按类型解析" {
    var qualified = try Demangler.initWith(std.testing.allocator, "CN5hello1AE", .{ .scope_res = "." });
    defer qualified.deinit();
    try std.testing.expectEqualStrings("hello.A", try qualified.demangleQualifiedName());

    var class_name = try Demangler.initWith(std.testing.allocator, "CN5hello1AE", .{ .scope_res = "." });
    defer class_name.deinit();
    try std.testing.expectEqualStrings("A", try class_name.demangleClassType());
}

test "下划线前缀选项" {
    var parser = try Demangler.initWith(std.testing.allocator, "_CN1a3fooHv", .{ .strip_underscore = true });
    defer parser.deinit();
    const info = try parser.demangle();
    try std.testing.expect(!info.valid);
    try std.testing.expectEqualStrings("CN1a3fooHv", info.demangled);
}

test "内部函数与 C 函数包装" {
    var inner = try Demangler.init(std.testing.allocator, "a$lambda.3");
    defer inner.deinit();
    const inner_info = try inner.demangle();
    try std.testing.expect(inner_info.valid);
    try std.testing.expectEqualStrings("a", inner_info.pkg_name);
    try std.testing.expectEqualStrings("lambda.3()", try inner_info.fullName(inner.allocator(), "::", 0));

    var wrapper = try Demangler.init(std.testing.allocator, "cfuncInCJ$real");
    defer wrapper.deinit();
    const wrapper_info = try wrapper.demangle();
    try std.testing.expect(wrapper_info.valid);
    try std.testing.expect(!wrapper_info.isFunctionLike());
    try std.testing.expectEqualStrings("cfuncInCJ", wrapper_info.demangled);
}

test "包名冒号补全与泛型约束渲染" {
    var parser = try Demangler.init(std.testing.allocator, "7abc:xyz");
    defer parser.deinit();
    const pkg = try parser.demanglePackageName();
    try std.testing.expectEqualStrings("abc::xyz", pkg.pkg_name);

    const gpa = std.testing.allocator;
    const info = Info{ .kind = .name, .demangled = "C", .args = "a,b," };
    const constraints = try info.fullName(gpa, "::", 0);
    defer gpa.free(constraints);
    try std.testing.expectEqualStrings("C<a,b,>", constraints);

    const generic_constraints = Info{ .kind = .generic_constraints, .demangled = "C", .args = "a,b," };
    const rendered = try generic_constraints.fullName(gpa, "::", 0);
    defer gpa.free(rendered);
    try std.testing.expectEqualStrings(", C <: a &b &", rendered);
}

test "数组维度数超过上限时拒绝" {
    var parser = try Demangler.init(std.testing.allocator, "Azzzzzzzzz_l");
    defer parser.deinit();
    try std.testing.expect(!(try parser.demangleType()).valid);

    var two_dims = try Demangler.init(std.testing.allocator, "A1_l");
    defer two_dims.deinit();
    const info = try two_dims.demangleType();
    try std.testing.expect(info.valid);
    try std.testing.expectEqualStrings("RawArray<Int64>[][]", try info.fullName(two_dims.allocator(), "::", 0));
}

test "序号解码溢出时按无符号回绕" {
    const gpa = std.testing.allocator;
    var result = try demangleType(gpa, "AAzL8n0Y58m7z_l");
    defer result.deinit();
    try std.testing.expect(result.is_valid);
    try std.testing.expectEqualStrings("RawArray<Int64>", result.full_name);
}

test "长度解析不覆盖已记录的非法状态" {
    var parser = try Demangler.initWith(
        std.testing.allocator,
        "_CN1a3fooIG0_3barHv",
        .{ .generics = &.{"T"} },
    );
    defer parser.deinit();
    const info = try parser.demangle();
    try std.testing.expect(!info.valid);
}

test "解析结果不借用调用方输入缓冲区" {
    const gpa = std.testing.allocator;

    const wrapper_input = try gpa.dupe(u8, "cfuncInCJ$real");
    defer gpa.free(wrapper_input);
    var wrapper = try Demangler.init(gpa, wrapper_input);
    defer wrapper.deinit();
    const wrapper_info = try wrapper.demangle();
    @memset(wrapper_input, 'x');
    try std.testing.expect(wrapper_info.valid);
    try std.testing.expectEqualStrings("cfuncInCJ", wrapper_info.demangled);

    const inner_input = try gpa.dupe(u8, "pkg$lambda.2");
    defer gpa.free(inner_input);
    var inner = try Demangler.init(gpa, inner_input);
    defer inner.deinit();
    const inner_info = try inner.demangle();
    @memset(inner_input, 'x');
    try std.testing.expect(inner_info.valid);
    try std.testing.expectEqualStrings("pkg", inner_info.pkg_name);
    try std.testing.expectEqualStrings("lambda.2", inner_info.demangled);

    const rejected_input = try gpa.dupe(u8, "D");
    defer gpa.free(rejected_input);
    var rejected = try Demangler.init(gpa, rejected_input);
    defer rejected.deinit();
    const rejected_info = try rejected.demangleType();
    @memset(rejected_input, 'x');
    try std.testing.expect(!rejected_info.valid);
    try std.testing.expectEqualStrings("D", rejected_info.demangled);
}

test "带约束的函数类型渲染不泄漏临时缓冲" {
    const gpa = std.testing.allocator;
    const info = Info{
        .kind = .function,
        .args = "Int64",
        .demangled = "Int32",
        .generic_constraints = " @ local!",
    };
    const rendered = try info.fullName(gpa, "::", 0);
    defer gpa.free(rendered);
    try std.testing.expectEqualStrings("((Int64) -> Int32) @ local!", rendered);
}

test "作用域分隔符在 initWith 时复制到 arena" {
    const gpa = std.testing.allocator;
    const scope = try gpa.dupe(u8, ".");
    defer gpa.free(scope);
    var parser = try Demangler.initWith(gpa, "_CN7default3Box5touchHl", .{ .scope_res = scope });
    defer parser.deinit();
    @memset(scope, '!');
    try std.testing.expectEqualStrings(".", parser.scopeResolution());
    const info = try parser.demangle();
    try std.testing.expect(info.valid);
    try std.testing.expectEqualStrings(
        "Box.touch(Int64)",
        try info.fullName(parser.allocator(), parser.scopeResolution(), 0),
    );
}

test "函数类型渲染 OOM 路径不重复释放临时缓冲" {
    const info = Info{
        .kind = .function,
        .args = "Int64",
        .demangled = "Int32",
        .generic_constraints = " @ local!",
    };
    var fail_index: usize = 0;
    while (fail_index < 16) : (fail_index += 1) {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        const alloc = failing.allocator();
        const rendered = info.fullName(alloc, "::", 0) catch |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
            continue;
        };
        defer alloc.free(rendered);
        try std.testing.expectEqualStrings("((Int64) -> Int32) @ local!", rendered);
        break;
    }
    try std.testing.expect(fail_index < 16);
}

test "中间含 $real 的普通声明不被误截断" {
    var parser = try Demangler.init(std.testing.allocator, "_CN1a5$realHv");
    defer parser.deinit();
    const info = try parser.demangle();
    try std.testing.expect(info.valid);
    try std.testing.expectEqualStrings("a", info.pkg_name);
    try std.testing.expectEqualStrings(
        "$real()",
        try info.fullName(parser.allocator(), "::", 0),
    );
}

test "内部函数边界条件要求包名与序号非空" {
    const cases = [_][]const u8{ "ab$lambda.", "$lambda.03" };
    for (cases) |input| {
        var parser = try Demangler.init(std.testing.allocator, input);
        defer parser.deinit();
        const info = try parser.demangle();
        try std.testing.expect(!info.valid);
    }
}
