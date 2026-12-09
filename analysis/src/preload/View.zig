// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 预编译声明的只读视图文本生成与按 `DefId` 缓存。

const std = @import("std");
const common = @import("common");
const ids = @import("../ids.zig");
const db_mod = @import("../db/Database.zig");
const pkg_state_mod = @import("../db/PackageState.zig");
const file_state_mod = @import("../db/FileState.zig");
const symbol_view_mod = @import("../view/SymbolView.zig");

const CallableHeaderSig = pkg_state_mod.CallableHeaderSig;
const Database = db_mod.Database;
const DefEntry = pkg_state_mod.DefEntry;
const DefId = ids.DefId;
const ExtendEntry = pkg_state_mod.ExtendEntry;
const NominalHeader = pkg_state_mod.NominalHeader;
const PlatformError = file_state_mod.PlatformError;
const PreloadView = db_mod.PreloadView;
const TypeAliasHeader = pkg_state_mod.TypeAliasHeader;
const TypeId = ids.TypeId;
const Visibility = ids.Visibility;

/// 允许的最大嵌套深度；超过时拒绝生成视图。
pub const max_nesting_depth: usize = 32;

/// 渲染结果；`text` 由调用方传入的分配器分配。
pub const Rendered = struct {
    /// 可解析的头部文本。
    text: []const u8,
    /// 声明名在文本中的字节区间。
    name_range: common.TextRange,
};

/// 按需生成 `def` 的只读声明视图并登记到 `Database`；不支持视图的声明返回 `null`。
pub fn materialize(db: *Database, def: DefId) PlatformError!?PreloadView {
    if (db.preload_views.get(def)) |view| return view;

    var arena = std.heap.ArenaAllocator.init(db.gpa);
    defer arena.deinit();
    const rendered = try render(db, arena.allocator(), def) orelse return null;

    const file = try db.addPreloadViewFile(rendered.text);
    const view = PreloadView{ .file = file, .name_range = rendered.name_range };
    try db.preload_views.put(db.gpa, def, view);
    db.preload_view_files.getPtr(file).?.* = def;
    return view;
}

/// 把声明渲染为可解析的仓颉头文件文本；返回文本与声明名在文本中的字节区间。
pub fn render(
    db: *Database,
    alloc: std.mem.Allocator,
    def: DefId,
) PlatformError!?Rendered {
    const entry = db.getDef(def) catch |err| switch (err) {
        error.InvalidDefId => return null,
        else => return err,
    };
    switch (entry.kind) {
        .macro_, .builtin_type => return null,
        else => {},
    }

    if (try ownerDepth(db, entry)) |depth| {
        if (depth > max_nesting_depth) return null;
    }

    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(alloc);
    var writer = Writer{ .db = db, .alloc = alloc, .buf = &buf };

    if (entry.owner) |owner| {
        const owner_entry = try db.getDef(owner);
        try writeDoc(&writer, owner_entry.doc);
        _ = try writeContainerHead(&writer, owner_entry);
        try writer.bytes("\n");
        const name_range = try writeMember(&writer, entry) orelse return null;
        try writer.bytes("\n}\n");
        return .{ .text = try buf.toOwnedSlice(alloc), .name_range = name_range };
    }

    try writeDoc(&writer, entry.doc);
    const name_range = try writeTopLevel(&writer, entry) orelse return null;
    try writer.bytes("\n");
    return .{ .text = try buf.toOwnedSlice(alloc), .name_range = name_range };
}

/// 返回声明沿宿主链上溯的名义容器层数；顶层声明为 0。
fn ownerDepth(db: *Database, entry: *const DefEntry) PlatformError!?usize {
    var depth: usize = 0;
    var current = entry;
    while (current.owner) |owner| {
        depth += 1;
        if (depth > max_nesting_depth) return depth;
        current = try db.getDef(owner);
    }
    return depth;
}

/// 渲染缓冲区与共享上下文。
const Writer = struct {
    db: *Database,
    alloc: std.mem.Allocator,
    buf: *std.ArrayListUnmanaged(u8),

    /// 追加原始文本。
    fn bytes(self: *Writer, text: []const u8) std.mem.Allocator.Error!void {
        try self.buf.appendSlice(self.alloc, text);
    }

    /// 追加单个字节。
    fn byte(self: *Writer, value: u8) std.mem.Allocator.Error!void {
        try self.buf.append(self.alloc, value);
    }

    /// 返回当前写入长度。
    fn length(self: *Writer) u32 {
        return @intCast(self.buf.items.len);
    }
};

/// 输出以 `/// ` 前缀逐行格式化的文档注释。
fn writeDoc(writer: *Writer, doc: ?ids.InternedId) std.mem.Allocator.Error!void {
    const doc_id = doc orelse return;
    const text = writer.db.strings.get(doc_id);
    var lines = std.mem.splitScalar(u8, text, '\n');
    var first = true;
    while (lines.next()) |line| {
        if (!first) try writer.bytes("\n");
        try writer.bytes("/// ");
        try writer.bytes(line);
        first = false;
    }
    try writer.bytes("\n");
}

/// 输出可见性前缀。
fn writeVisibility(writer: *Writer, vis: Visibility) std.mem.Allocator.Error!void {
    const text = switch (vis) {
        .public => "public ",
        .protected => "protected ",
        .internal => "internal ",
        .private => "private ",
    };
    try writer.bytes(text);
}

/// 输出类型形参列表。
fn writeTypeParams(writer: *Writer, entry: *const DefEntry) std.mem.Allocator.Error!void {
    if (entry.type_param_names.len == 0) return;
    try writer.byte('<');
    for (entry.type_param_names, 0..) |name, i| {
        if (i != 0) try writer.bytes(", ");
        try writer.bytes(writer.db.strings.get(name));
    }
    try writer.byte('>');
}

/// 输出父类型与实现接口列表。
fn writeSupertypes(writer: *Writer, header: ?*const NominalHeader) PlatformError!void {
    const nh = header orelse return;
    if (nh.supertypes.len == 0) return;
    try writer.bytes(" <: ");
    for (nh.supertypes, 0..) |ty, i| {
        if (i != 0) try writer.bytes(" & ");
        const text = try symbol_view_mod.formatType(writer.db, writer.alloc, ty);
        try writer.bytes(text);
    }
}

/// 输出名义容器或扩展块的声明头，不含右花括号；返回名字（或 `extend` 关键字）区间。
fn writeContainerHead(writer: *Writer, entry: *const DefEntry) PlatformError!common.TextRange {
    switch (entry.kind) {
        .class_, .struct_, .enum_, .interface_ => {
            try writeVisibility(writer, entry.declared_vis);
            try writer.bytes(switch (entry.kind) {
                .class_ => "class ",
                .struct_ => "struct ",
                .enum_ => "enum ",
                .interface_ => "interface ",
                else => unreachable,
            });
            const start = writer.length();
            try writer.bytes(writer.db.strings.get(entry.name));
            const end = writer.length();
            try writeTypeParams(writer, entry);
            const header = try writer.db.nominalHeaderOf(entry.id);
            try writeSupertypes(writer, header);
            try writer.bytes(" {");
            return .{ .start = start, .end = end };
        },
        .extend_ => {
            const ps = try writer.db.packageState(entry.id.pkg);
            const ext = ps.findExtend(entry.id) orelse return error.InvalidDefId;
            const start = writer.length();
            try writer.bytes("extend");
            const end = writer.length();
            try writeTypeParams(writer, entry);
            try writer.byte(' ');
            const target = try symbol_view_mod.formatType(writer.db, writer.alloc, ext.target_ty);
            try writer.bytes(target);
            if (ext.implemented_interfaces.len != 0) {
                try writer.bytes(" <: ");
                for (ext.implemented_interfaces, 0..) |iface, i| {
                    if (i != 0) try writer.bytes(" & ");
                    const text = try symbol_view_mod.formatType(writer.db, writer.alloc, iface);
                    try writer.bytes(text);
                }
            }
            try writer.bytes(" {");
            return .{ .start = start, .end = end };
        },
        else => return error.InvalidDefId,
    }
}

/// 输出成员声明，返回名字区间。
fn writeMember(writer: *Writer, entry: *const DefEntry) PlatformError!?common.TextRange {
    switch (entry.kind) {
        .method => return try writeFunction(writer, entry, "func "),
        .constructor => {
            try writeVisibility(writer, entry.declared_vis);
            const start = writer.length();
            try writer.bytes("init");
            const end = writer.length();
            try writeSignatureTail(writer, entry, false);
            return .{ .start = start, .end = end };
        },
        .primary_ctor => {
            try writeVisibility(writer, entry.declared_vis);
            const start = writer.length();
            const owner = entry.owner orelse return null;
            const owner_entry = try writer.db.getDef(owner);
            try writer.bytes(writer.db.strings.get(owner_entry.name));
            const end = writer.length();
            try writeSignatureTail(writer, entry, false);
            return .{ .start = start, .end = end };
        },
        .finalizer => {
            try writeVisibility(writer, entry.declared_vis);
            const start = writer.length();
            try writer.bytes("~init");
            const end = writer.length();
            try writer.bytes("()");
            return .{ .start = start, .end = end };
        },
        .prop => return try writeTypedName(writer, entry, "prop ", ""),
        .field => {
            const prefix: []const u8 = if (entry.flags.is_mut) "var " else "let ";
            return try writeTypedName(writer, entry, prefix, "");
        },
        .enum_variant => return try writeEnumVariant(writer, entry),
        else => return null,
    }
}

/// 输出顶层声明，返回名字区间。
fn writeTopLevel(writer: *Writer, entry: *const DefEntry) PlatformError!?common.TextRange {
    switch (entry.kind) {
        .class_, .struct_, .enum_, .interface_ => {
            const name_range = try writeContainerHead(writer, entry);
            try writer.bytes(" }");
            return name_range;
        },
        .func_ => {
            if (std.mem.eql(u8, writer.db.strings.get(entry.name), "main")) {
                return try writeMain(writer, entry);
            }
            return try writeFunction(writer, entry, "func ");
        },
        .variable => return try writeTypedName(writer, entry, if (entry.flags.is_mut) "var " else "let ", ""),
        .constant => return try writeTypedName(writer, entry, "const ", ""),
        .type_alias => return try writeTypeAlias(writer, entry),
        .extend_ => return try writeExtend(writer, entry),
        else => return null,
    }
}

/// 输出变量、常量、属性类声明。
fn writeTypedName(
    writer: *Writer,
    entry: *const DefEntry,
    prefix: []const u8,
    suffix: []const u8,
) PlatformError!?common.TextRange {
    try writeVisibility(writer, entry.declared_vis);
    try writer.bytes(prefix);
    const start = writer.length();
    try writer.bytes(writer.db.strings.get(entry.name));
    const end = writer.length();
    try writer.bytes(suffix);
    const ty = try variableType(writer.db, entry);
    if (ty) |type_id| {
        try writer.bytes(": ");
        const text = try symbol_view_mod.formatType(writer.db, writer.alloc, type_id);
        try writer.bytes(text);
    }
    return .{ .start = start, .end = end };
}

/// 查询属性或变量声明的冻结类型。
fn variableType(db: *Database, entry: *const DefEntry) PlatformError!?TypeId {
    const ps = try db.packageState(entry.id.pkg);
    if (ps.prop_types.get(entry.id.idx)) |ty| return ty;
    if (ps.explicit_var_types.get(entry.id.idx)) |ty| return ty;
    return switch (entry.kind) {
        .field, .variable, .constant, .enum_variant => try db.varTypeOf(entry.id),
        else => null,
    };
}

/// 输出枚举构造器。
fn writeEnumVariant(writer: *Writer, entry: *const DefEntry) PlatformError!?common.TextRange {
    try writeVisibility(writer, entry.declared_vis);
    const start = writer.length();
    try writer.bytes(writer.db.strings.get(entry.name));
    const end = writer.length();
    const ps = try writer.db.packageState(entry.id.pkg);
    if (ps.callable_headers.get(entry.id.idx)) |sig| {
        try writeParamList(writer, sig);
    }
    return .{ .start = start, .end = end };
}

/// 输出函数或方法声明。
fn writeFunction(
    writer: *Writer,
    entry: *const DefEntry,
    keyword: []const u8,
) PlatformError!?common.TextRange {
    try writeVisibility(writer, entry.declared_vis);
    if (entry.flags.is_static) try writer.bytes("static ");
    if (entry.flags.is_unsafe) try writer.bytes("unsafe ");
    if (entry.flags.is_operator) try writer.bytes("operator ");
    try writer.bytes(keyword);
    const start = writer.length();
    try writer.bytes(writer.db.strings.get(entry.name));
    const end = writer.length();
    try writeSignatureTail(writer, entry, true);
    return .{ .start = start, .end = end };
}

/// 输出 `main` 声明，带空函数体保证可解析。
fn writeMain(writer: *Writer, entry: *const DefEntry) PlatformError!?common.TextRange {
    const start = writer.length();
    try writer.bytes("main");
    const end = writer.length();
    const ty = try returnTypeOf(writer.db, entry);
    try writer.bytes("()");
    if (ty) |type_id| {
        try writer.bytes(": ");
        const text = try symbol_view_mod.formatType(writer.db, writer.alloc, type_id);
        try writer.bytes(text);
    }
    try writer.bytes(" { }");
    return .{ .start = start, .end = end };
}

/// 输出形参列表与返回类型。
fn writeSignatureTail(writer: *Writer, entry: *const DefEntry, with_return: bool) PlatformError!void {
    const ps = try writer.db.packageState(entry.id.pkg);
    const sig = ps.callable_headers.get(entry.id.idx);
    if (sig) |s| {
        try writeParamList(writer, s);
    } else {
        try writer.bytes("()");
    }
    if (!with_return) return;
    const ty = try returnTypeOf(writer.db, entry);
    if (ty) |type_id| {
        try writer.bytes(": ");
        const text = try symbol_view_mod.formatType(writer.db, writer.alloc, type_id);
        try writer.bytes(text);
    }
}

/// 输出形参列表。
fn writeParamList(writer: *Writer, sig: *const CallableHeaderSig) PlatformError!void {
    try writer.byte('(');
    for (sig.params, 0..) |param, i| {
        if (i != 0) try writer.bytes(", ");
        if (param.name) |name| {
            try writer.bytes(writer.db.strings.get(name));
            if (param.is_named) try writer.byte('!');
            try writer.bytes(": ");
        }
        const text = try symbol_view_mod.formatType(writer.db, writer.alloc, param.ty);
        try writer.bytes(text);
    }
    try writer.byte(')');
}

/// 查询可调用声明的返回类型。
fn returnTypeOf(db: *Database, entry: *const DefEntry) PlatformError!?TypeId {
    const ps = try db.packageState(entry.id.pkg);
    if (ps.callable_headers.get(entry.id.idx)) |sig| {
        if (sig.explicit_ret) |ty| return ty;
    }
    if (entry.owner != null and (entry.kind == .constructor or entry.kind == .primary_ctor or entry.kind == .finalizer)) {
        return null;
    }
    return try db.returnTypeOf(entry.id);
}

/// 输出类型别名声明。
fn writeTypeAlias(writer: *Writer, entry: *const DefEntry) PlatformError!?common.TextRange {
    try writeVisibility(writer, entry.declared_vis);
    try writer.bytes("type ");
    const start = writer.length();
    try writer.bytes(writer.db.strings.get(entry.name));
    const end = writer.length();
    const header = try writer.db.typeAliasHeaderOf(entry.id);
    try writeTypeParams(writer, entry);
    try writer.bytes(" = ");
    const text = try symbol_view_mod.formatType(writer.db, writer.alloc, header.target);
    try writer.bytes(text);
    return .{ .start = start, .end = end };
}

/// 输出扩展块声明头。
fn writeExtend(writer: *Writer, entry: *const DefEntry) PlatformError!?common.TextRange {
    const name_range = try writeContainerHead(writer, entry);
    try writer.bytes(" }");
    return name_range;
}
