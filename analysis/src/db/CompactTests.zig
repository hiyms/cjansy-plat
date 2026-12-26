// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 符号态内存压缩的端到端单元测试：状态机、内存释放、快照内容、查询边界、包状态销毁与宏注解收集。

const std = @import("std");
const common = @import("common");
const ids = @import("../ids.zig");
const type_interner_mod = @import("../interner/TypeInterner.zig");
const pkg_state_mod = @import("PackageState.zig");
const compact_state = @import("CompactState.zig");

const Database = @import("Database.zig").Database;
const Residence = compact_state.Residence;
const DefId = ids.DefId;
const PackageState = pkg_state_mod.PackageState;

/// 在包的声明表中按名字查找首个顶层声明。
fn findTopDefByName(ps: *const PackageState, db: *Database, name: []const u8) ?DefId {
    for (ps.defs) |entry| {
        if (entry.owner != null) continue;
        if (std.mem.eql(u8, db.strings.get(entry.name), name)) return entry.id;
    }
    return null;
}

/// 在包的声明表中按名字查找任意声明（含成员）。
fn findAnyDefByName(ps: *const PackageState, db: *Database, name: []const u8) ?DefId {
    for (ps.defs) |entry| {
        if (std.mem.eql(u8, db.strings.get(entry.name), name)) return entry.id;
    }
    return null;
}

test "符号态压缩与恢复的状态机和文本校验" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const src = "public func foo(): Int64 { 1 }\n";
    const fid = try db.addExternalFile("/virtual/compact/a.cj", src, .{ .reloadable = true });

    const before = try db.fileStorageState(fid);
    try std.testing.expectEqual(Residence.full, before.residence);
    try std.testing.expectEqual(true, before.text_resident);
    try std.testing.expectEqualStrings("/virtual/compact/a.cj", (try db.filePath(fid)).?);

    try db.compactFile(fid);
    const compacted = try db.fileStorageState(fid);
    try std.testing.expectEqual(Residence.symbol_only, compacted.residence);
    try std.testing.expectEqual(false, compacted.text_resident);
    try std.testing.expectEqualStrings("/virtual/compact/a.cj", (try db.filePath(fid)).?);

    try db.compactFile(fid);
    try std.testing.expectError(error.ContentReleased, db.restoreFile(fid, null));
    try std.testing.expectError(error.ContentMismatch, db.restoreFile(fid, "public func foo(): Int64 { 2 }\n"));
    const still = try db.fileStorageState(fid);
    try std.testing.expectEqual(Residence.symbol_only, still.residence);
    try std.testing.expectEqual(false, still.text_resident);

    try db.restoreFile(fid, src);
    const restored = try db.fileStorageState(fid);
    try std.testing.expectEqual(Residence.full, restored.residence);
    try std.testing.expectEqual(true, restored.text_resident);
    try std.testing.expectEqualStrings(src, try db.fileContent(fid));
    try std.testing.expectEqualStrings(src, try db.fileContent(fid));
    try db.restoreFile(fid, null);
    try std.testing.expectError(error.ContentMismatch, db.restoreFile(fid, "x"));
}

test "虚拟外部文件压缩保留文本并允许空文本恢复" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const src = "public func v(): Unit {}\n";
    const fid = try db.addExternalFile("/virtual/compact/v.cj", src, .{});

    try db.compactFile(fid);
    const compacted = try db.fileStorageState(fid);
    try std.testing.expectEqual(Residence.symbol_only, compacted.residence);
    try std.testing.expectEqual(true, compacted.text_resident);
    try std.testing.expectError(error.ContentMismatch, db.restoreFile(fid, "different\n"));
    try std.testing.expectError(error.ReadOnlyFile, db.updateFile(fid, &.{}));
    try std.testing.expectError(error.FileCompacted, db.fileContent(fid));
    try std.testing.expectError(error.FileCompacted, db.parse(fid));
    try std.testing.expectError(error.FileCompacted, db.allDiagnostics(gpa, fid));
    try std.testing.expectError(error.FileCompacted, db.completionsAt(gpa, fid, 0));

    try db.restoreFile(fid, null);
    const restored = try db.fileStorageState(fid);
    try std.testing.expectEqual(Residence.full, restored.residence);
    try std.testing.expectEqual(true, restored.text_resident);
}

test "存储态转换限制与只读错误" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const workspace = try db.addWorkspaceFile("/virtual/compact/w.cj", "func w(): Unit {}\n", .{});
    const external = try db.addExternalFile("/virtual/compact/e.cj", "func e(): Unit {}\n", .{ .reloadable = true });
    const view = try db.addPreloadViewFile("class V {}\n");

    const caller = try db.addWorkspaceFile("/virtual/compact/caller.cj", "@Foo()\n", .{});
    const expansion = try db.source.addExpansion("func generated(): Unit {}\n", .{
        .file = caller,
        .call_range = .{ .start = 0, .end = 6 },
        .macro_name = "a.Foo",
        .expansion_id = 0,
    }, .{ .reloadable = true });
    _ = try db.createFileState(expansion);

    try std.testing.expectError(error.InvalidFileKind, db.compactFile(workspace));
    try std.testing.expectError(error.InvalidFileKind, db.compactFile(view));
    try std.testing.expectError(error.InvalidFileKind, db.compactFile(expansion));
    try std.testing.expectError(error.InvalidFileKind, db.restoreFile(expansion, null));
    try std.testing.expectError(error.ReadOnlyFile, db.openForEdit(expansion));
    try std.testing.expectError(error.InvalidFileKind, db.restoreFile(workspace, null));
    try std.testing.expectError(error.ReadOnlyFile, db.openForEdit(view));

    try db.compactFile(external);
    try std.testing.expectError(error.ContentReleased, db.openForEdit(external));
    try db.restoreFile(external, "func e(): Unit {}\n");
    try std.testing.expectError(error.ReadOnlyFile, db.updateFile(external, &.{.{ .range = .{ .start = 0, .end = 0 }, .new_text = "x" }}));
    try db.openForEdit(external);
    try std.testing.expectError(error.InvalidFileKind, db.compactFile(external));
    try db.updateFile(external, &.{});
    try std.testing.expectEqual(true, (try db.fileStorageState(external)).text_resident);

    try db.openForEdit(workspace);
    try db.updateFile(workspace, &.{});
}

test "异常底层组合 full 且文本已释放的状态约束" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const src = "public func g(): Unit {}\n";
    const fid = try db.addExternalFile("/virtual/compact/g.cj", src, .{ .reloadable = true });
    try db.source.releaseText(fid);

    const state = try db.fileStorageState(fid);
    try std.testing.expectEqual(Residence.full, state.residence);
    try std.testing.expectEqual(false, state.text_resident);
    try std.testing.expectError(error.ContentReleased, db.compactFile(fid));
    try std.testing.expectError(error.ContentReleased, db.restoreFile(fid, null));
    try db.restoreFile(fid, src);
    try std.testing.expectEqual(true, (try db.fileStorageState(fid)).text_resident);
    try std.testing.expectEqualStrings(src, try db.fileContent(fid));
}

test "压缩释放五池、文本与派生字段" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const src =
        \\package p
        \\public class Big {
        \\    public let value: Int64
        \\    public func calc(): Int64 {
        \\        let a = 1
        \\        let b = a + 2
        \\        b
        \\    }
        \\}
        \\public func helper(): Int64 {
        \\    Big(1).value
        \\}
    ;
    const fid = try db.addExternalFile("/virtual/compact/big.cj", src, .{ .reloadable = true });
    _ = try db.parse(fid);
    _ = try db.lower(fid);
    _ = try db.resolve(fid);
    _ = try db.declCheck(fid);
    const lowered = try db.lower(fid);
    for (0..lowered.lowered_items.len) |i| {
        _ = try db.typeCheckItem(.{ .file = fid, .item = common.ItemId.fromIndex(@intCast(i)) });
    }
    const diags = try db.allDiagnostics(gpa, fid);
    gpa.free(diags);

    const fs_before = db.file_states.get(fid).?;
    try std.testing.expect(fs_before.ast_hir_arena.queryCapacity() > 0);
    try std.testing.expect(fs_before.sema_arena.queryCapacity() > 0);

    try db.compactFile(fid);
    const fs = db.file_states.get(fid).?;
    try std.testing.expectEqual(@as(usize, 0), fs.ast_hir_arena.queryCapacity());
    try std.testing.expectEqual(@as(usize, 0), fs.sema_arena.queryCapacity());
    try std.testing.expectEqual(@as(usize, 0), fs.view_arena.queryCapacity());
    try std.testing.expectEqual(@as(usize, 0), fs.expansion_arena.queryCapacity());
    try std.testing.expectEqual(@as(usize, 0), fs.diag_arena.queryCapacity());
    try std.testing.expect(fs.syntax_tree == null);
    try std.testing.expect(fs.lowered == null);
    try std.testing.expectEqual(@as(usize, 0), fs.tokens.len);
    try std.testing.expectEqual(@as(usize, 0), fs.green_to_hir.count());
    try std.testing.expect(fs.resolve_data == null);
    try std.testing.expectEqual(@as(usize, 0), fs.item_typeck.len);
    try std.testing.expect(fs.expanded_version == null);
    try std.testing.expect(fs.cached_version == null);
    const src_file = db.source.get(fid).?;
    try std.testing.expectEqual(true, src_file.text_released);
    try std.testing.expectEqual(@as(usize, 0), src_file.text.capacity);
    try std.testing.expectEqual(@as(usize, 0), src_file.line_index.starts.capacity);
}

test "符号态快照只含公开符号并保留位置与贡献" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const src =
        \\macro package p
        \\/// 公开文档
        \\public class A {
        \\    public let visible: Int64
        \\    private let hidden: Int64
        \\}
        \\private func secret(): Unit {}
        \\func implicitInternal(): Unit {}
        \\@Annotation
        \\public class MyAnn {}
        \\public type AnnAlias = MyAnn
        \\public macro Derive(input: Tokens): Tokens { input }
    ;
    const fid = try db.addExternalFile("/virtual/compact/snap.cj", src, .{ .reloadable = true });
    const pkg = try db.packageOfFile(fid);
    const ps = try db.packageState(pkg);
    const public_a = findTopDefByName(ps, &db, "A").?;
    const public_ann = findTopDefByName(ps, &db, "MyAnn").?;

    try db.compactFile(fid);
    const fs = db.file_states.get(fid).?;
    const snap = &fs.snapshot.?;
    try std.testing.expectEqual(pkg, snap.pkg);
    try std.testing.expectEqual(true, snap.has_macro_decl);
    try std.testing.expect(snap.macro_names.len >= 1);
    try std.testing.expectEqualStrings("Derive", snap.macro_names[0]);
    try std.testing.expectEqual(@as(usize, 1), snap.annotation_names.len);
    try std.testing.expectEqualStrings("MyAnn", snap.annotation_names[0]);
    try std.testing.expectEqual(@as(usize, 1), snap.annotation_alias_targets.len);
    try std.testing.expectEqualStrings("AnnAlias", snap.annotation_alias_targets[0].name);
    try std.testing.expectEqualStrings("MyAnn", snap.annotation_alias_targets[0].target);

    var seen_a = false;
    var seen_ann = false;
    for (snap.public_defs) |sym| {
        try std.testing.expectEqual(ids.Visibility.public, sym.effective_vis);
        if (DefId.eql(sym.def, public_a)) {
            seen_a = true;
            try std.testing.expectEqualStrings("A", sym.name);
            try std.testing.expectEqualStrings("公开文档", sym.doc.?);
            try std.testing.expect(sym.loc != null);
            try std.testing.expectEqual(fid, sym.loc.?.file);
        }
        if (DefId.eql(sym.def, public_ann)) seen_ann = true;
    }
    try std.testing.expect(seen_a);
    try std.testing.expect(seen_ann);

    // 快照字符串独立于已释放文本与五池，可在 gcTypes 后继续读取
    try db.gcTypes();
    try std.testing.expectEqualStrings("Derive", snap.macro_names[0]);
    var found: ?[]const u8 = null;
    for (snap.public_defs) |sym| {
        if (DefId.eql(sym.def, public_a)) found = sym.name;
    }
    try std.testing.expectEqualStrings("A", found.?);
}

test "允许查询矩阵与拒绝矩阵" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const src =
        \\package p
        \\/// 文档
        \\public class A {
        \\    public let x: Int64
        \\}
        \\public type Alias = A
        \\public func explicitRet(): Int64 { 1 }
        \\public func inferredRet() { 1 }
        \\func internalFunc(): Unit {}
    ;
    const fid = try db.addExternalFile("/virtual/compact/q.cj", src, .{ .reloadable = true });
    const pkg = try db.packageOfFile(fid);
    const ps = try db.packageState(pkg);
    const def_a = findTopDefByName(ps, &db, "A").?;
    const def_alias = findTopDefByName(ps, &db, "Alias").?;
    const def_explicit = findTopDefByName(ps, &db, "explicitRet").?;
    const def_inferred = findTopDefByName(ps, &db, "inferredRet").?;
    const def_internal = findTopDefByName(ps, &db, "internalFunc").?;
    const def_member_x = findAnyDefByName(ps, &db, "x").?;

    // 压缩前预热省略返回类型与显式返回类型缓存，验证符号态守卫位于缓存查询之前
    _ = try db.returnTypeOf(def_inferred);
    _ = try db.returnTypeOf(def_explicit);

    const complete = try db.addWorkspaceFile("/virtual/compact/complete.cj", "package other\nfunc use(): Unit {}\n", .{});

    try db.compactFile(fid);

    // 允许的包归属与定义位置查询
    try std.testing.expectEqual(pkg, try db.packageOfFile(fid));
    const entry_a = try db.getDef(def_a);
    try std.testing.expectEqualStrings("A", db.strings.get(entry_a.name));
    _ = try db.getDef(def_internal);
    _ = try db.nominalHeaderOf(def_a);
    _ = try db.typeAliasHeaderOf(def_alias);
    _ = try db.callableHeaderSig(.{ .def = def_explicit });
    _ = try db.nominalModel(def_a);
    try std.testing.expectEqual(@as(?DefId, null), try db.enumDeclOf(def_a));
    _ = try db.typeAliasTargetOf(def_alias);
    try std.testing.expectEqual(type_interner_mod.TypeInterner.prim(.int64), try db.returnTypeOf(def_explicit));
    try std.testing.expectEqual(type_interner_mod.TypeInterner.prim(.int64), try db.varTypeOf(def_member_x));
    try std.testing.expectError(error.FileCompacted, db.returnTypeOf(def_inferred));
    const loc = (try @import("../view/SymbolView.zig").resolveDefLocation(&db, def_a, entry_a)).?;
    try std.testing.expectEqual(fid, loc.file);
    const tv = try db.typeViewOf(fid, type_interner_mod.TypeInterner.prim(.int64), null);
    try std.testing.expectEqualStrings("Int64", tv.display);
    _ = try db.typeViewOf(complete, type_interner_mod.TypeInterner.prim(.int64), null);

    // 拒绝矩阵
    try std.testing.expectError(error.FileCompacted, db.fileContent(fid));
    try std.testing.expectError(error.FileCompacted, db.positionOf(fid, 0));
    try std.testing.expectError(error.FileCompacted, db.offsetOf(fid, .{ .line = 0, .column = 0 }));
    try std.testing.expectError(error.FileCompacted, db.encodedPositionOf(fid, .utf16, 0));
    try std.testing.expectError(error.FileCompacted, db.offsetOfEncoded(fid, .utf16, .{ .line = 0, .column = 0 }));
    try std.testing.expectError(error.FileCompacted, db.encodedLineLength(fid, .utf16, 0));
    try std.testing.expectError(error.FileCompacted, db.lineRange(fid, 0));
    try std.testing.expectError(error.FileCompacted, db.syntaxRoot(fid));
    try std.testing.expectError(error.FileCompacted, db.parse(fid));
    try std.testing.expectError(error.FileCompacted, db.lower(fid));
    try std.testing.expectError(error.FileCompacted, db.greenToHir(fid));
    try std.testing.expectError(error.FileCompacted, db.resolve(fid));
    try std.testing.expectError(error.FileCompacted, db.declCheck(fid));
    try std.testing.expectError(error.FileCompacted, db.typeCheckItem(.{ .file = fid, .item = common.ItemId.fromIndex(0) }));
    try std.testing.expectError(error.FileCompacted, db.allDiagnostics(gpa, fid));
    try std.testing.expectError(error.FileCompacted, db.lintFileDiagnostics(fid));
    try std.testing.expectError(error.FileCompacted, db.symbolAt(fid, 0));
    try std.testing.expectError(error.FileCompacted, db.scopeAt(fid, 0));
    try std.testing.expectError(error.FileCompacted, db.completionsAt(gpa, fid, 0));
    try std.testing.expectError(error.FileCompacted, db.references(gpa, .{ .def = def_a }, true));
    try std.testing.expectError(error.FileCompacted, db.referencesWithKind(gpa, .{ .def = def_a }, true));
    try std.testing.expectError(error.FileCompacted, db.quickFix(gpa, .{
        .id = "sema_undeclared_identifier",
        .file = fid,
        .range = .{ .start = 0, .end = 1 },
        .severity = .err,
        .source = .name_res,
        .message = "unused",
    }));
    try std.testing.expectError(error.FileCompacted, db.quickFix(gpa, .{
        .id = null,
        .file = fid,
        .range = .{ .start = 0, .end = 1 },
        .severity = .err,
        .source = .name_res,
        .message = "unused",
    }));

    // 允许查询之后非 view_arena 字段仍为空
    try std.testing.expect(db.file_states.get(fid).?.syntax_tree == null);
    try std.testing.expect(db.file_states.get(fid).?.lowered == null);
    try std.testing.expectEqual(@as(usize, 0), db.file_states.get(fid).?.ast_hir_arena.queryCapacity());
    try std.testing.expectEqual(@as(usize, 0), db.file_states.get(fid).?.sema_arena.queryCapacity());

    // 恢复后清理符号态期间增长的 view_arena
    try db.restoreFile(fid, src);
    try std.testing.expectEqual(@as(usize, 0), db.file_states.get(fid).?.view_arena.queryCapacity());
}

test "包状态销毁与下游包重建传播" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const p_src = "package p\npublic func foo(): Int64 { 1 }\npublic func bar(): Int64 { 2 }\n";
    const fid = try db.addExternalFile("/virtual/compact/p1.cj", p_src, .{ .reloadable = true });
    const p_pkg = try db.packageOfFile(fid);
    const d_file = try db.addWorkspaceFile("/virtual/compact/d.cj", "package d\nimport p.foo\nfunc use(): Int64 { foo() }\n", .{});
    const d_pkg = try db.packageOfFile(d_file);
    _ = try db.packageState(p_pkg);
    _ = try db.packageState(d_pkg);

    try db.compactFile(fid);
    _ = try db.packageState(p_pkg);
    try db.gcTypes();
    try std.testing.expectError(error.FileCompacted, db.packageState(p_pkg));
    try std.testing.expectError(error.FileCompacted, db.packageState(d_pkg));
    try std.testing.expectEqual(p_pkg, try db.packageOfFile(fid));
    try std.testing.expectEqual(Residence.symbol_only, (try db.fileStorageState(fid)).residence);
    try std.testing.expect(!db.packages.contains(p_pkg));
    try std.testing.expect(!db.packages.contains(d_pkg));

    const second = try db.addExternalFile("/virtual/compact/p2.cj", "package p\npublic func baz(): Unit {}\n", .{ .reloadable = true });
    try std.testing.expectError(error.FileCompacted, db.compactFile(second));

    try db.restoreFile(fid, p_src);
    _ = try db.packageState(p_pkg);
    _ = try db.packageState(d_pkg);
    try db.compactFile(second);
}

test "包级宏名与注解类名收集器读取符号态快照贡献" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const src =
        \\macro package mac
        \\public macro Derive(input: Tokens): Tokens { input }
        \\@Annotation
        \\public class Ann {}
        \\public type AnnAlias = Ann
    ;
    const fid = try db.addExternalFile("/virtual/compact/mac.cj", src, .{ .reloadable = true });
    _ = try db.packageOfFile(fid);
    try db.compactFile(fid);

    var tmp = std.heap.ArenaAllocator.init(gpa);
    defer tmp.deinit();
    var names = try @import("../resolve/package.zig").collectPackageMacroNames(&db, tmp.allocator(), (try db.packageOfFile(fid)));
    try std.testing.expect(names.contains("Derive"));
    var annos = try @import("../resolve/package.zig").collectPackageAnnotationNames(&db, tmp.allocator(), (try db.packageOfFile(fid)));
    try std.testing.expect(annos.contains("Ann"));
    try std.testing.expect(annos.contains("AnnAlias"));

    // 同包完整文件执行 updateFile 与新增文件仍能完成展开阶段
    const sibling_src = "package mac\nfunc sib(): Unit {}\n";
    const sibling = try db.addWorkspaceFile("/virtual/compact/sib.cj", sibling_src, .{});
    const sibling_pkg = try db.packageOfFile(sibling);
    try db.updateFile(sibling, &.{.{ .range = .{ .start = @intCast(sibling_src.len), .end = @intCast(sibling_src.len) }, .new_text = "\npublic func added(): Unit {}\n" }});
    try std.testing.expect(std.mem.indexOf(u8, try db.fileContent(sibling), "public func added") != null);
    try std.testing.expectError(error.FileCompacted, db.packageState(sibling_pkg));
    try db.gcTypes();
    names = try @import("../resolve/package.zig").collectPackageMacroNames(&db, tmp.allocator(), (try db.packageOfFile(fid)));
    try std.testing.expect(names.contains("Derive"));
}

/// 记录 lint 桥接回调次数的测试桥接状态。
const RecordingBridge = struct {
    forget_count: usize = 0,
    invalidate_count: usize = 0,
    last_forget: ?common.FileId = null,
    last_invalidate: ?common.FileId = null,
};

/// 测试桥接的解析钩子回调：不启用 lint 钩子。
fn recordingParseHook(
    _: *anyopaque,
    _: *Database,
    _: common.FileId,
    _: std.mem.Allocator,
    _: *std.ArrayListUnmanaged(common.Diagnostic),
) @import("../db/FileState.zig").PlatformError!?@import("frontend").LintHook {
    return null;
}

/// 测试桥接的单文件诊断回调：返回空切片。
fn recordingFileDiagnostics(_: *anyopaque, _: *Database, _: common.FileId) @import("../db/FileState.zig").PlatformError![]const common.Diagnostic {
    return &.{};
}

/// 测试桥接的快速修复回调：返回空切片。
fn recordingQuickFix(
    _: *anyopaque,
    _: *Database,
    alloc: std.mem.Allocator,
    _: common.Diagnostic,
    _: []const u8,
) @import("../db/FileState.zig").PlatformError![]common.QuickFix {
    return alloc.alloc(common.QuickFix, 0);
}

/// 测试桥接的文件失效回调：记录最后一次失效文件。
fn recordingInvalidateFile(ctx: *anyopaque, file: common.FileId) void {
    const state: *RecordingBridge = @ptrCast(@alignCast(ctx));
    state.invalidate_count += 1;
    state.last_invalidate = file;
}

/// 测试桥接的文件移除回调：记录最后一次移除文件。
fn recordingForgetFile(ctx: *anyopaque, file: common.FileId) void {
    const state: *RecordingBridge = @ptrCast(@alignCast(ctx));
    state.forget_count += 1;
    state.last_forget = file;
}

/// 测试桥接的包失效回调：空操作。
fn recordingInvalidatePackage(_: *anyopaque, _: ids.PackageId) void {}

/// 测试桥接的全量失效回调：空操作。
fn recordingInvalidateAll(_: *anyopaque) void {}

test "压缩与转换触发 lint 桥接失效通知" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    var ctx = RecordingBridge{};
    db.lint_bridge = .{
        .ctx = @ptrCast(&ctx),
        .parseHook = recordingParseHook,
        .fileDiagnostics = recordingFileDiagnostics,
        .quickFix = recordingQuickFix,
        .invalidateFile = recordingInvalidateFile,
        .forgetFile = recordingForgetFile,
        .invalidatePackage = recordingInvalidatePackage,
        .invalidateAll = recordingInvalidateAll,
    };

    const src = "public func linted(): Unit {}\n";
    const fid = try db.addExternalFile("/virtual/compact/lint.cj", src, .{ .reloadable = true });
    const base_invalidate = ctx.invalidate_count;
    try db.compactFile(fid);
    try std.testing.expectEqual(@as(usize, 1), ctx.forget_count);
    try std.testing.expectEqual(fid, ctx.last_forget.?);
    try std.testing.expectError(error.FileCompacted, db.lintFileDiagnostics(fid));

    try db.restoreFile(fid, src);
    try std.testing.expect(ctx.invalidate_count > base_invalidate);
    try std.testing.expectEqual(fid, ctx.last_invalidate.?);
    const after_restore = ctx.invalidate_count;

    try db.openForEdit(fid);
    try std.testing.expectEqual(after_restore + 1, ctx.invalidate_count);
}

test "诊断查询进行中拒绝压缩文件" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const fid = try db.addExternalFile("/virtual/compact/busy.cj", "public func busy(): Unit {}\n", .{});
    const fs = db.file_states.get(fid).?;
    fs.diag_query_in_progress = true;
    try std.testing.expectError(error.ReentrantQuery, db.compactFile(fid));
    fs.diag_query_in_progress = false;
    try db.compactFile(fid);
}

test "虚拟符号态文件转为工作区" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const src = "public func vopen(): Unit {}\n";
    const fid = try db.addExternalFile("/virtual/compact/vopen.cj", src, .{});
    try db.compactFile(fid);
    try db.openForEdit(fid);
    try std.testing.expectEqual(Residence.full, (try db.fileStorageState(fid)).residence);
    try std.testing.expectEqual(common.FileKind.workspace, db.source.get(fid).?.kind);
    try db.updateFile(fid, &.{.{ .range = .{ .start = 0, .end = 0 }, .new_text = "// edited\n" }});
    try std.testing.expect(std.mem.startsWith(u8, try db.fileContent(fid), "// edited\n"));
}

test "std.core 符号态源文件在引导包替换入口返回 FileCompacted" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const core_src = "package std.core\npublic interface Any {}\n";
    const fid = try db.addExternalFile("/std/core/ext.cj", core_src, .{ .reloadable = true });
    const core_pkg = try db.packageOfFile(fid);
    try db.compactFile(fid);
    try db.gcTypes();

    try std.testing.expectError(error.FileCompacted, db.packageState(core_pkg));
    const bootstrap = db.packages.get(core_pkg) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(true, bootstrap.is_bootstrap);
    try std.testing.expect(db.types.known.std_core_pkg != null);

    try db.restoreFile(fid, core_src);
    const rebuilt = try db.packageState(core_pkg);
    try std.testing.expectEqual(false, rebuilt.is_bootstrap);
}

test "移除符号态文件与再次访问错误" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const fid = try db.addExternalFile("/virtual/compact/remove.cj", "public func r(): Unit {}\n", .{ .reloadable = true });
    const pkg = try db.packageOfFile(fid);
    try db.compactFile(fid);
    try db.removeFile(fid);
    try std.testing.expectError(error.InvalidFileId, db.fileStorageState(fid));
    try std.testing.expectError(error.InvalidFileId, db.fileContent(fid));
    _ = try db.packageState(pkg);
}
