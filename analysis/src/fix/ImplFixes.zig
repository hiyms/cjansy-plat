// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 未实现成员的修复：在类型体右花括号前插入成员实现，并按签名中的类型依赖补齐具名导入。

const std = @import("std");
const common = @import("common");
const frontend = @import("frontend");
const ids = @import("../ids.zig");
const db_mod = @import("../db/Database.zig");
const pkg_state_mod = @import("../db/PackageState.zig");
const access_mod = @import("../resolve/access.zig");
const scope_mod = @import("../resolve/scope.zig");
const symbol_view_mod = @import("../view/SymbolView.zig");
const nominal_model_mod = @import("../nominal/Model.zig");
const type_interner_mod = @import("../interner/TypeInterner.zig");
const Imports = @import("Imports.zig");
const Schemes = @import("Schemes.zig");
const Text = @import("Text.zig");

const Database = db_mod.Database;
const DefId = ids.DefId;
const MemberSig = nominal_model_mod.MemberSig;
const PackageId = ids.PackageId;
const PlatformError = db_mod.PlatformError;
const SymbolKind = ids.SymbolKind;
const TypeId = ids.TypeId;
const unit_ty = type_interner_mod.TypeInterner.unit_ty;

/// 成员块缩进在找不到已声明成员时追加的宽度。
const indent_unit = "    ";

/// 渲染完成的成员签名。
const Rendered = struct {
    /// 签名文本（从修饰符到返回类型），分配于调用方分配器。
    signature: []const u8,
    /// 返回类型是否为 `Unit`，决定成员体写成 `{}` 还是 `throw` 块。
    returns_unit: bool,
};

/// 为“未实现成员”类诊断追加方案：一条编辑补导入，一条编辑插入成员块。
///
/// 任一成员的签名无法安全渲染、类型依赖无法在派生文件内绑定、存在同名不同包的类型依赖、
/// 或插入位置与导入编辑冲突时，整条诊断不产出方案。
///
/// 生成的成员体只是占位实现（`Unit` 返回空块，其它返回 `throw Exception()`），需要作者补充
/// 业务逻辑，因此方案适用度标记为 `.maybe_incorrect`，不会被 `--fix` 自动应用。
pub fn appendSchemes(
    db: *Database,
    alloc: std.mem.Allocator,
    diagnostic: common.Diagnostic,
    schemes: *Schemes.QuickFixSchemeList,
) PlatformError!void {
    const content = try db.fileContent(diagnostic.file);
    const rd = try db.resolve(diagnostic.file);
    const def = (try findOwnerDecl(db, rd, diagnostic)) orelse return;
    const owner_entry = try db.getDef(def);
    const model = (try db.nominalModel(def)) orelse return;
    if (model.unimplemented.len == 0) return;

    const decl = diagnostic.range;
    const close_rel = std.mem.lastIndexOfScalar(u8, content[decl.start..decl.end], '}') orelse return;
    const close_offset: u32 = decl.start + @as(u32, @intCast(close_rel));
    // 右花括号独占一行时插到该行行首，让既有缩进继续修饰右花括号。
    const close_line_start = Text.lineStartOf(content, close_offset);
    const insert_offset: u32 = if (Text.isBlankSpan(content, .{ .start = close_line_start, .end = close_offset }))
        close_line_start
    else
        close_offset;

    var imports: std.ArrayListUnmanaged(Imports.Request) = .empty;
    defer imports.deinit(db.gpa);
    var rendered: std.ArrayListUnmanaged(Rendered) = .empty;
    defer {
        for (rendered.items) |item| alloc.free(item.signature);
        rendered.deinit(db.gpa);
    }

    for (model.unimplemented) |member| {
        const item = (try renderMember(db, alloc, diagnostic.file, rd.pkg_id, owner_entry.kind, close_offset, member, &imports)) orelse return;
        rendered.append(db.gpa, item) catch |err| {
            alloc.free(item.signature);
            return err;
        };
    }

    const member_indent = try memberIndent(db, alloc, diagnostic.file, content, model, close_offset);
    defer alloc.free(member_indent);

    // 非 `Unit` 返回的成员体写入 `throw Exception()`，需要 `std.core` 的异常类型句柄。
    for (rendered.items) |item| {
        if (item.returns_unit) continue;
        if (db.types.known.exception_class == null) return;
        break;
    }

    var scheme: Schemes.QuickFixScheme = .{ .applicability = .maybe_incorrect };
    errdefer Schemes.deinitQuickFixScheme(alloc, &scheme);
    try Schemes.setQuickFixDescription(alloc, &scheme, "implement unimplemented members");
    try Imports.appendImportEdits(db, alloc, diagnostic.file, imports.items, &scheme.edits);
    for (scheme.edits.items) |edit| {
        if (edit.range.start > insert_offset) {
            Schemes.deinitQuickFixScheme(alloc, &scheme);
            return;
        }
    }

    const block = try buildBlock(alloc, rendered.items, content, insert_offset, member_indent);
    scheme.edits.append(alloc, .{
        .range = .{ .start = insert_offset, .end = insert_offset },
        .new_text = block,
    }) catch |err| {
        alloc.free(block);
        return err;
    };
    try schemes.append(alloc, scheme);
}

/// 通过 `FileResolveData.def_source_infos` 反查诊断区间对应的名义类型声明。
///
/// 同时校验声明属于当前文件、不是成员、且种类为类、结构体或枚举。
fn findOwnerDecl(
    db: *Database,
    rd: *const scope_mod.FileResolveData,
    diagnostic: common.Diagnostic,
) PlatformError!?DefId {
    var it = rd.def_source_infos.iterator();
    while (it.next()) |kv| {
        const info = kv.value_ptr.*;
        if (!common.FileId.eql(info.file, diagnostic.file)) continue;
        if (info.decl_range.start != diagnostic.range.start) continue;
        if (info.decl_range.end != diagnostic.range.end) continue;
        const entry = try db.getDef(kv.key_ptr.*);
        if (entry.owner != null) continue;
        switch (entry.kind) {
            .class_, .struct_, .enum_ => {},
            else => continue,
        }
        const source_file = entry.source_file orelse continue;
        if (!common.FileId.eql(source_file, diagnostic.file)) continue;
        return kv.key_ptr.*;
    }
    return null;
}

/// 渲染单个未实现成员的签名，并把签名中的类型依赖登记到 `imports`。
///
/// 返回 `null` 表示该成员无法安全渲染，调用方必须放弃整条诊断。
fn renderMember(
    db: *Database,
    alloc: std.mem.Allocator,
    file: common.FileId,
    file_pkg: PackageId,
    owner_kind: SymbolKind,
    insert_offset: u32,
    member: MemberSig,
    imports: *std.ArrayListUnmanaged(Imports.Request),
) PlatformError!?Rendered {
    if (member.kind != .method) return null;
    const entry = try db.getDef(member.def);
    const header = try db.callableHeaderSig(.{ .def = member.def });
    if (header.type_params.len != 0) return null;
    const fn_data = switch (db.types.get(member.ty)) {
        .func => |f| f,
        else => return null,
    };
    const params = db.types.getList(fn_data.params);
    if (params.len != header.params.len) return null;

    const name = try memberNameText(db, alloc, entry) orelse return null;
    defer alloc.free(name);

    var text: std.ArrayListUnmanaged(u8) = .empty;
    defer text.deinit(alloc);
    var generated_names: std.ArrayListUnmanaged([]const u8) = .empty;
    defer {
        for (generated_names.items) |name_text| alloc.free(name_text);
        generated_names.deinit(alloc);
    }
    try text.appendSlice(alloc, "public ");
    if (member.this_mode == .static_) try text.appendSlice(alloc, "static ");
    if (member.this_mode == .mutable and owner_kind == .struct_) try text.appendSlice(alloc, "mut ");
    if (entry.flags.is_operator) try text.appendSlice(alloc, "operator ");
    try text.appendSlice(alloc, "func ");
    try text.appendSlice(alloc, name);
    try text.append(alloc, '(');
    for (params, 0..) |param_ty, i| {
        if (i > 0) try text.appendSlice(alloc, ", ");
        if (header.params[i].name) |param_name| {
            const plain = db.strings.get(param_name);
            if (header.params[i].is_raw or !isPlainIdentifier(plain) or try isKeywordName(db, plain)) {
                try text.append(alloc, '`');
                try text.appendSlice(alloc, plain);
                try text.append(alloc, '`');
            } else {
                try text.appendSlice(alloc, plain);
            }
        } else {
            var suffix: usize = i;
            const generated = while (true) : (suffix += 1) {
                const candidate = try std.fmt.allocPrint(alloc, "p{d}", .{suffix});
                var taken = false;
                for (header.params) |param| {
                    const param_name = param.name orelse continue;
                    if (std.mem.eql(u8, db.strings.get(param_name), candidate)) {
                        taken = true;
                        break;
                    }
                }
                if (!taken) {
                    for (generated_names.items) |previous| {
                        if (std.mem.eql(u8, previous, candidate)) {
                            taken = true;
                            break;
                        }
                    }
                }
                if (taken) {
                    alloc.free(candidate);
                    continue;
                }
                break candidate;
            };
            text.appendSlice(alloc, generated) catch |err| {
                alloc.free(generated);
                return err;
            };
            generated_names.append(alloc, generated) catch |err| {
                alloc.free(generated);
                return err;
            };
        }
        if (header.params[i].is_named) try text.append(alloc, '!');
        try text.appendSlice(alloc, ": ");
        if (!try appendRenderableType(db, alloc, file, file_pkg, insert_offset, param_ty, imports, &text)) return null;
    }
    try text.appendSlice(alloc, "): ");
    if (!try appendRenderableType(db, alloc, file, file_pkg, insert_offset, fn_data.ret, imports, &text)) return null;

    return .{
        .signature = try text.toOwnedSlice(alloc),
        .returns_unit = fn_data.ret == unit_ty,
    };
}

/// 取成员名文本；运算符成员返回运算符原文。
///
/// 源码来源成员按声明处的 `common.Name.is_raw` 还原反引号；无源码声明信息时，关键字同名的
/// 成员同样用反引号包裹，名字无法直接作为标识符书写时返回 `null`。
fn memberNameText(
    db: *Database,
    alloc: std.mem.Allocator,
    entry: *const pkg_state_mod.DefEntry,
) PlatformError!?[]const u8 {
    const plain = db.strings.get(entry.name);
    if (entry.flags.is_operator) return try alloc.dupe(u8, plain);
    if (entry.origin) |origin| {
        if (try rawNameOf(db, origin)) |raw| {
            if (!raw) return try alloc.dupe(u8, plain);
            return try rawQuoted(alloc, plain);
        }
    }
    if (!isPlainIdentifier(plain)) return null;
    if (try isKeywordName(db, plain)) return try rawQuoted(alloc, plain);
    return try alloc.dupe(u8, plain);
}

/// 把名字包裹为原始标识符（反引号形态）。
fn rawQuoted(alloc: std.mem.Allocator, name: []const u8) PlatformError![]const u8 {
    return try std.fmt.allocPrint(alloc, "`{s}`", .{name});
}

/// 判定名字被词法分析当作关键字；上下文关键字仍可作为普通标识符书写。
fn isKeywordName(db: *Database, name: []const u8) PlatformError!bool {
    var lex = try frontend.lexer.Lexer.newWithTable(name, db.lexer_features);
    const token = try lex.gen();
    return switch (token.tag) {
        .identifier => false,
        else => |tag| !tag.isContextKeyword(),
    };
}

/// 读取源码成员声明的 `common.Name.is_raw`；结构路径无法映射到函数成员时返回 `null`。
fn rawNameOf(db: *Database, origin: pkg_state_mod.DefOrigin) PlatformError!?bool {
    const lowered = try db.lower(origin.fileId());
    const item_index = origin.itemId().index();
    if (item_index >= lowered.hir_file.items.len) return null;
    const item = &lowered.hir_file.items[item_index];
    const members: []const common.HirItem = switch (item.*) {
        .class => |c| c.members,
        .struct_ => |s| s.members,
        .interface => |i| i.members,
        .enum_ => |e| e.members,
        .extend_ => |ex| ex.members,
        else => return null,
    };
    const member_index = switch (origin) {
        .member => |m| m.member_idx,
        .foreign_member => |m| m.member_idx,
        else => return null,
    };
    if (member_index >= members.len) return null;
    return switch (members[member_index]) {
        .func => |f| switch (f.name) {
            .ident => |n| n.is_raw,
            .operator => null,
        },
        else => null,
    };
}

/// 判断名字是否全部由标识符字符组成（预编译来源成员没有反引号信息时使用）。
fn isPlainIdentifier(name: []const u8) bool {
    if (name.len == 0) return false;
    const first = common.utf8.decode(name) orelse return false;
    if (!Text.isIdentifierStart(first.value)) return false;
    var index: usize = first.len;
    while (index < name.len) {
        const cp = common.utf8.decodeAt(name, index) orelse return false;
        if (!Text.isIdentifierContinue(cp.value)) return false;
        index += cp.len;
    }
    return true;
}

/// 把类型文本追加到缓冲区，并登记该类型在派生文件内可见所需的导入。
///
/// 返回 `false` 表示类型不可渲染或依赖无法安全导入，调用方据此放弃整条诊断。
fn appendRenderableType(
    db: *Database,
    alloc: std.mem.Allocator,
    file: common.FileId,
    file_pkg: PackageId,
    insert_offset: u32,
    ty: TypeId,
    imports: *std.ArrayListUnmanaged(Imports.Request),
    out: *std.ArrayListUnmanaged(u8),
) PlatformError!bool {
    if (!try prepareType(db, alloc, file, file_pkg, insert_offset, ty, imports)) return false;
    try appendTypeText(db, alloc, ty, out);
    return true;
}

/// 校验类型可渲染并登记其依赖的具名导入；不可安全处理时返回 `false`。
fn prepareType(
    db: *Database,
    alloc: std.mem.Allocator,
    file: common.FileId,
    file_pkg: PackageId,
    insert_offset: u32,
    ty: TypeId,
    imports: *std.ArrayListUnmanaged(Imports.Request),
) PlatformError!bool {
    switch (db.types.get(ty)) {
        .err, .quest, .ideal_int, .ideal_float => return false,
        .nominal => |n| {
            if (!try appendTypeDep(db, file, file_pkg, insert_offset, n.def, imports)) return false;
            for (db.types.getList(n.args)) |arg| {
                if (!try prepareType(db, alloc, file, file_pkg, insert_offset, arg, imports)) return false;
            }
            return true;
        },
        .func => |f| {
            for (db.types.getList(f.params)) |param| {
                if (!try prepareType(db, alloc, file, file_pkg, insert_offset, param, imports)) return false;
            }
            return try prepareType(db, alloc, file, file_pkg, insert_offset, f.ret, imports);
        },
        .tuple => |list| {
            for (db.types.getList(list)) |elem| {
                if (!try prepareType(db, alloc, file, file_pkg, insert_offset, elem, imports)) return false;
            }
            return true;
        },
        .cpointer, .raw_array => |elem| return try prepareType(db, alloc, file, file_pkg, insert_offset, elem, imports),
        .varray => |v| return try prepareType(db, alloc, file, file_pkg, insert_offset, v.elem, imports),
        else => return true,
    }
}

/// 把类型文本写入缓冲区；调用前必须已通过 `prepareType` 校验。
fn appendTypeText(
    db: *Database,
    alloc: std.mem.Allocator,
    ty: TypeId,
    out: *std.ArrayListUnmanaged(u8),
) PlatformError!void {
    const text = try symbol_view_mod.formatType(db, alloc, ty);
    defer alloc.free(text);
    try out.appendSlice(alloc, text);
}

/// 登记一个名义类型在派生文件内的可见性需求。
///
/// 同包与内置关键字类型不需要导入；`std.core` 与其它包的简单名必须在插入位置绑定到同一个
/// `DefId`，否则具名导入会与既有绑定冲突，返回 `false`。
fn appendTypeDep(
    db: *Database,
    file: common.FileId,
    file_pkg: PackageId,
    insert_offset: u32,
    def: DefId,
    imports: *std.ArrayListUnmanaged(Imports.Request),
) PlatformError!bool {
    const entry = try db.getDef(def);
    if (entry.builtin) |kind| {
        return switch (kind) {
            .raw_array => db.builtinTypeVisible(def, file_pkg),
            else => true,
        };
    }
    if (db.types.known.std_core_pkg) |core_pkg| {
        if (def.pkg == core_pkg) {
            return try boundTo(db, file, insert_offset, db.strings.get(entry.name), def);
        }
    }
    if (def.pkg == file_pkg) return true;

    const ps = try db.packageState(def.pkg);
    if (!access_mod.canImportPackage(&db.pkg_interner, file_pkg, def.pkg, ps.pkg_vis)) return false;
    const rel = db.pkg_interner.relation(file_pkg, def.pkg);
    const name = db.strings.get(entry.name);
    var exported = false;
    for (ps.lookupTop(entry.name)) |already_exported| {
        if (!DefId.eql(already_exported.def, def)) continue;
        if (!access_mod.isVisibleInRelation(already_exported.vis, rel)) continue;
        exported = true;
        break;
    }
    if (!exported) return false;
    if (try boundTo(db, file, insert_offset, name, def)) return true;

    for (imports.items) |request| {
        if (!std.mem.eql(u8, request.name, name)) continue;
        // 同名不同包的两个简单名无法同时具名导入，放弃整条诊断。
        if (request.pkg != def.pkg) return false;
        return true;
    }
    try imports.append(db.gpa, .{ .pkg = def.pkg, .name = name });
    return true;
}

/// 判断插入点所在作用域里简单名是否绑定到指定 `DefId`；未被绑定时返回 `false`。
fn boundTo(
    db: *Database,
    file: common.FileId,
    insert_offset: u32,
    name: []const u8,
    def: DefId,
) PlatformError!bool {
    const sv = (try db.scopeAt(file, insert_offset)) orelse return false;
    const visible = try sv.collectVisibleSymbols(db.gpa, insert_offset);
    defer db.gpa.free(visible);
    for (visible) |candidate| {
        if (!std.mem.eql(u8, candidate.label, name)) continue;
        return switch (candidate.target) {
            .def => |target| DefId.eql(target, def),
            else => false,
        };
    }
    return false;
}

/// 计算成员块的缩进：取首个已声明成员所在行的前导空白，没有成员时用右花括号缩进加四个空格。
fn memberIndent(
    db: *Database,
    alloc: std.mem.Allocator,
    file: common.FileId,
    content: []const u8,
    model: *const nominal_model_mod.NominalModel,
    close_offset: u32,
) PlatformError![]const u8 {
    const close_indent = Text.lineIndentAt(content, close_offset);
    for (model.declared) |declared| {
        const entry = try db.getDef(declared.def);
        const origin = entry.origin orelse continue;
        if (!common.FileId.eql(origin.fileId(), file)) continue;
        const lowered = try db.lower(origin.fileId());
        const range = nominal_model_mod.memberOriginRange(lowered, origin);
        return try alloc.dupe(u8, Text.lineIndentAt(content, range.start));
    }
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, close_indent);
    try out.appendSlice(alloc, indent_unit);
    return out.toOwnedSlice(alloc);
}

/// 拼装成员块文本：逐成员写缩进、签名与成员体，插入点前不是换行时以换行开头。
fn buildBlock(
    alloc: std.mem.Allocator,
    rendered: []const Rendered,
    content: []const u8,
    insert_offset: u32,
    member_indent: []const u8,
) PlatformError![]const u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    if (insert_offset > 0 and content[insert_offset - 1] != '\n') try out.append(alloc, '\n');
    for (rendered) |item| {
        try out.appendSlice(alloc, member_indent);
        try out.appendSlice(alloc, item.signature);
        if (item.returns_unit) {
            try out.appendSlice(alloc, " {}\n");
            continue;
        }
        try out.appendSlice(alloc, " {\n");
        try out.appendSlice(alloc, member_indent);
        try out.appendSlice(alloc, indent_unit);
        try out.appendSlice(alloc, "throw Exception()\n");
        try out.appendSlice(alloc, member_indent);
        try out.appendSlice(alloc, "}\n");
    }
    return out.toOwnedSlice(alloc);
}

test "跨包接口成员生成实现并补齐类型导入" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    _ = try db.addWorkspaceFile(
        "/ext/lib.cj",
        "package ext\npublic class Payload {}\npublic interface I {\n    func take(x: Payload): Unit\n}\n",
        .{},
    );
    const app = try db.addWorkspaceFile("/app/main.cj", "package app\nimport ext.I\npublic class C <: I {}\n", .{});
    const diags = try db.allDiagnostics(gpa, app);
    defer gpa.free(diags);
    const diag = findDiag(diags, "sema_interface_member_must_be_implemented") orelse return error.MissingDiagnostic;

    var schemes: Schemes.QuickFixSchemeList = .empty;
    defer Schemes.deinitQuickFixSchemes(gpa, &schemes);
    try appendSchemes(&db, gpa, diag, &schemes);
    try std.testing.expectEqual(@as(usize, 1), schemes.items.len);
    try std.testing.expectEqual(common.Applicability.maybe_incorrect, schemes.items[0].applicability);
    try std.testing.expectEqualStrings("implement unimplemented members", schemes.items[0].description);
    try std.testing.expectEqual(@as(usize, 2), schemes.items[0].edits.items.len);
    try std.testing.expectEqualStrings("{I, Payload}", schemes.items[0].edits.items[0].new_text);
    try std.testing.expect(std.mem.indexOf(u8, schemes.items[0].edits.items[1].new_text, "public func take(x: Payload): Unit {}") != null);

    try db.updateFile(app, schemes.items[0].edits.items);
    const after = try db.allDiagnostics(gpa, app);
    defer gpa.free(after);
    try std.testing.expectEqual(@as(usize, 0), after.len);
}

test "结构体实现接口的可变成员生成 mut 函数" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    _ = try db.addWorkspaceFile("/ext/lib.cj", "package ext\npublic interface M {\n    mut func touch(): Unit\n}\n", .{});
    const app = try db.addWorkspaceFile("/app/main.cj", "package app\nimport ext.M\npublic struct S <: M {}\n", .{});
    const diags = try db.allDiagnostics(gpa, app);
    defer gpa.free(diags);
    const diag = findDiag(diags, "sema_need_member_implementation") orelse return error.MissingDiagnostic;

    var schemes: Schemes.QuickFixSchemeList = .empty;
    defer Schemes.deinitQuickFixSchemes(gpa, &schemes);
    try appendSchemes(&db, gpa, diag, &schemes);
    try std.testing.expectEqual(@as(usize, 1), schemes.items.len);
    try std.testing.expect(std.mem.indexOf(u8, schemes.items[0].edits.items[0].new_text, "public mut func touch(): Unit {}") != null);

    try db.updateFile(app, schemes.items[0].edits.items);
    const after = try db.allDiagnostics(gpa, app);
    defer gpa.free(after);
    try std.testing.expectEqual(@as(usize, 0), after.len);
}

test "非 Unit 返回类型插入 throw 成员体" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    _ = try db.addWorkspaceFile("/ext/lib.cj", "package ext\npublic interface I {\n    func value(): Int64\n}\n", .{});
    const app = try db.addWorkspaceFile("/app/main.cj", "package app\nimport ext.I\npublic class C <: I {}\n", .{});
    const diags = try db.allDiagnostics(gpa, app);
    defer gpa.free(diags);
    const diag = findDiag(diags, "sema_interface_member_must_be_implemented") orelse return error.MissingDiagnostic;

    var schemes: Schemes.QuickFixSchemeList = .empty;
    defer Schemes.deinitQuickFixSchemes(gpa, &schemes);
    try appendSchemes(&db, gpa, diag, &schemes);
    try std.testing.expectEqual(@as(usize, 1), schemes.items.len);
    const block = schemes.items[0].edits.items[0].new_text;
    try std.testing.expect(std.mem.indexOf(u8, block, "public func value(): Int64 {") != null);
    try std.testing.expect(std.mem.indexOf(u8, block, "throw Exception()") != null);

    try db.updateFile(app, schemes.items[0].edits.items);
    const after = try db.allDiagnostics(gpa, app);
    defer gpa.free(after);
    try std.testing.expectEqual(@as(usize, 0), after.len);
}

test "运算符成员生成 operator func" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    _ = try db.addWorkspaceFile(
        "/ext/lib.cj",
        "package ext\npublic interface Eq {\n    operator func ==(other: Eq): Bool\n}\n",
        .{},
    );
    const app = try db.addWorkspaceFile("/app/main.cj", "package app\nimport ext.Eq\npublic class C <: Eq {}\n", .{});
    const diags = try db.allDiagnostics(gpa, app);
    defer gpa.free(diags);
    const diag = findDiag(diags, "sema_interface_member_must_be_implemented") orelse return error.MissingDiagnostic;

    var schemes: Schemes.QuickFixSchemeList = .empty;
    defer Schemes.deinitQuickFixSchemes(gpa, &schemes);
    try appendSchemes(&db, gpa, diag, &schemes);
    try std.testing.expectEqual(@as(usize, 1), schemes.items.len);
    try std.testing.expect(std.mem.indexOf(u8, schemes.items[0].edits.items[0].new_text, "public operator func ==(other: Eq): Bool {") != null);

    try db.updateFile(app, schemes.items[0].edits.items);
    const after = try db.allDiagnostics(gpa, app);
    defer gpa.free(after);
    try std.testing.expectEqual(@as(usize, 0), after.len);
}

test "命名形参保留感叹号标记" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    _ = try db.addWorkspaceFile("/ext/lib.cj", "package ext\npublic interface N {\n    func f(a!: Int64): Unit\n}\n", .{});
    const app = try db.addWorkspaceFile("/app/main.cj", "package app\nimport ext.N\npublic class C <: N {}\n", .{});
    const diags = try db.allDiagnostics(gpa, app);
    defer gpa.free(diags);
    const diag = findDiag(diags, "sema_interface_member_must_be_implemented") orelse return error.MissingDiagnostic;

    var schemes: Schemes.QuickFixSchemeList = .empty;
    defer Schemes.deinitQuickFixSchemes(gpa, &schemes);
    try appendSchemes(&db, gpa, diag, &schemes);
    try std.testing.expectEqual(@as(usize, 1), schemes.items.len);
    try std.testing.expect(std.mem.indexOf(u8, schemes.items[0].edits.items[0].new_text, "public func f(a!: Int64): Unit {}") != null);
}

test "签名类型无法解析时不产出方案且不泄漏" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    _ = try db.addWorkspaceFile("/ext/lib.cj", "package ext\npublic interface Bad {\n    func take(x: Missing): Unit\n}\n", .{});
    const app = try db.addWorkspaceFile("/app/main.cj", "package app\nimport ext.Bad\npublic class C <: Bad {}\n", .{});
    const diags = try db.allDiagnostics(gpa, app);
    defer gpa.free(diags);
    const diag = findDiag(diags, "sema_interface_member_must_be_implemented") orelse return error.MissingDiagnostic;

    var schemes: Schemes.QuickFixSchemeList = .empty;
    defer Schemes.deinitQuickFixSchemes(gpa, &schemes);
    try appendSchemes(&db, gpa, diag, &schemes);
    try std.testing.expectEqual(@as(usize, 0), schemes.items.len);
}

test "与关键字重名的成员用反引号形态生成" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    _ = try db.addWorkspaceFile(
        "/ext/lib.cj",
        "package ext\npublic interface Raw {\n    func `type`(): Unit\n}\n",
        .{},
    );
    const app = try db.addWorkspaceFile("/app/main.cj", "package app\nimport ext.Raw\npublic class C <: Raw {}\n", .{});
    const diags = try db.allDiagnostics(gpa, app);
    defer gpa.free(diags);
    const diag = findDiag(diags, "sema_interface_member_must_be_implemented") orelse return error.MissingDiagnostic;

    var schemes: Schemes.QuickFixSchemeList = .empty;
    defer Schemes.deinitQuickFixSchemes(gpa, &schemes);
    try appendSchemes(&db, gpa, diag, &schemes);
    try std.testing.expectEqual(@as(usize, 1), schemes.items.len);
    const block = schemes.items[0].edits.items[0].new_text;
    try std.testing.expect(std.mem.indexOf(u8, block, "public func `type`(): Unit {}") != null);

    try db.updateFile(app, schemes.items[0].edits.items);
    const after = try db.allDiagnostics(gpa, app);
    defer gpa.free(after);
    try std.testing.expectEqual(@as(usize, 0), after.len);
}

test "右花括号独占一行时插到该行行首" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    _ = try db.addWorkspaceFile("/ext/lib.cj", "package ext\npublic interface I {\n    func take(): Unit\n}\n", .{});
    const app = try db.addWorkspaceFile(
        "/app/main.cj",
        "package app\nimport ext.I\npublic class C <: I {\n    }\n",
        .{},
    );
    const diags = try db.allDiagnostics(gpa, app);
    defer gpa.free(diags);
    const diag = findDiag(diags, "sema_interface_member_must_be_implemented") orelse return error.MissingDiagnostic;

    var schemes: Schemes.QuickFixSchemeList = .empty;
    defer Schemes.deinitQuickFixSchemes(gpa, &schemes);
    try appendSchemes(&db, gpa, diag, &schemes);
    try std.testing.expectEqual(@as(usize, 1), schemes.items.len);
    const edit = schemes.items[0].edits.items[0];
    const content = try db.fileContent(app);
    try std.testing.expectEqualStrings("", content[edit.range.start..edit.range.end]);
    try std.testing.expectEqual(@as(u8, '\n'), content[edit.range.start - 1]);
    try std.testing.expect(std.mem.startsWith(u8, edit.new_text, "        public func take(): Unit {}"));
}

/// 在诊断列表里按 `id` 查找第一条诊断。
fn findDiag(diags: []const common.Diagnostic, id: []const u8) ?common.Diagnostic {
    for (diags) |diag| {
        const value = diag.id orelse continue;
        if (std.mem.eql(u8, value, id)) return diag;
    }
    return null;
}
