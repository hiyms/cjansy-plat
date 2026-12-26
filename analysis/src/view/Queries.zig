// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 面向消费端的聚合查询实现（`symbolAt`、`references`、`completionsAt`、`allDiagnostics`）。

const std = @import("std");
const common = @import("common");
const frontend = @import("frontend");
const ids = @import("../ids.zig");
const diag_specs = @import("../diag/Specs.zig");
const file_state_mod = @import("../db/FileState.zig");
const db_mod = @import("../db/Database.zig");
const lint_bridge_mod = @import("../lint_bridge.zig");
const scope_mod = @import("../resolve/scope.zig");
const access_mod = @import("../resolve/access.zig");
const subtype_mod = @import("../typeck/subtype.zig");
const expansion_mod = @import("../macro/Expansion.zig");
const symbol_view_mod = @import("SymbolView.zig");

const Database = db_mod.Database;
const DefId = ids.DefId;
const PackageId = ids.PackageId;
const PlatformError = file_state_mod.PlatformError;
const SymbolKind = ids.SymbolKind;
const SymbolRef = ids.SymbolRef;
const SymbolView = symbol_view_mod.SymbolView;

/// 跨文件源码定位坐标。
pub const Location = struct {
    file: common.FileId,
    range: common.TextRange,

    /// 供 `std.mem.sort` 按 `(file.index, file.generation, range.start, range.end)` 升序排序的比较函数。
    pub fn lessThan(_: void, a: Location, b: Location) bool {
        if (a.file.index != b.file.index) return a.file.index < b.file.index;
        if (a.file.generation != b.file.generation) return a.file.generation < b.file.generation;
        if (a.range.start != b.range.start) return a.range.start < b.range.start;
        return a.range.end < b.range.end;
    }
};

/// 带引用性质（读写、调用等）的跨文件源码定位坐标。
pub const ReferenceUse = struct {
    file: common.FileId,
    range: common.TextRange,
    kind: ids.ReferenceKind,

    /// 供 `std.mem.sort` 按定位坐标与引用性质升序排序的比较函数。
    pub fn lessThan(_: void, a: ReferenceUse, b: ReferenceUse) bool {
        if (a.file.index != b.file.index) return a.file.index < b.file.index;
        if (a.file.generation != b.file.generation) return a.file.generation < b.file.generation;
        if (a.range.start != b.range.start) return a.range.start < b.range.start;
        if (a.range.end != b.range.end) return a.range.end < b.range.end;
        return @backingInt(a.kind) < @backingInt(b.kind);
    }
};

/// 补全候选条目（文本切片借用自 `StringInterner` 与 `view_arena`，调用者不得单独释放）。
pub const CompletionCandidate = struct {
    target: SymbolRef,
    kind: SymbolKind,
    label: []const u8,
    detail: ?[]const u8 = null,
    doc: ?[]const u8 = null,
    /// 来自 `extend` 扩展方法时为 `true`。
    is_extension_member: bool = false,
    /// 若该符号来自尚未导入的外部包（含预编译 `std` 子包），给出建议补充的包路径。
    auto_import_pkg: ?PackageId = null,
};

/// 定位单文件字节位置 `offset` 处的符号并返回只读 `SymbolView`（仅按需触发所在单个顶层声明项的 `typeCheckItem`）。
/// 返回值内部字符串与切片借用自 `StringInterner` 或当前文件 `view_arena`，调用者不得释放。
pub fn symbolAt(db: *Database, file: common.FileId, offset: u32) PlatformError!?SymbolView {
    // 合成源是展开产物，对外不提供符号定位；调用点处的符号由调用点文件回答。
    if (db.source.expansionOrigin(file) != null) return null;
    if (db.isPreloadViewFile(file)) return null;
    if (db.file_states.get(file)) |fs| {
        if (fs.residence == .symbol_only) return error.FileCompacted;
    }

    const lowered = try db.lower(file);
    const rd = try db.resolve(file);

    // 1. 定位包含 offset 的单个顶层声明项，优先查找该项晚绑定记录（精确覆盖成员、重载与运算符）
    for (lowered.hir_file.items, 0..) |*item, idx| {
        const r = item.range();
        if (offset >= r.start and offset <= r.end) {
            const tc = try db.typeCheckItem(.{ .file = file, .item = common.ItemId.fromIndex(@intCast(idx)) });
            if (scope_mod.binarySearchOccurrence(tc.late_occurrences, offset)) |occ| {
                return try symbol_view_mod.buildSymbolView(db, file, occ.target);
            }
            break;
        }
    }

    // 2. 回退到文件级有序早绑定段定位表
    if (rd.occurrenceAt(offset)) |occ| {
        return try symbol_view_mod.buildSymbolView(db, file, occ.target);
    }
    return null;
}

/// 按目标符号的 `AccessDomain` 精准限定候选文件范围，扫描对应引用并按 `(file, range.start, range.end)` 排序返回。
/// 返回切片由调用者传入的 `alloc` 分配，结束后须由调用者通过 `alloc.free` 释放。
pub fn references(
    db: *Database,
    alloc: std.mem.Allocator,
    target: SymbolRef,
    include_decl: bool,
) PlatformError![]Location {
    return collectReferencesGeneric(Location, db, alloc, target, include_decl);
}

/// 按目标符号的 `AccessDomain` 扫描引用并保留读写/调用性质，按定位坐标与引用性质排序去重后返回。
/// 返回切片由调用者传入的 `alloc` 分配，结束后须由调用者通过 `alloc.free` 释放。
pub fn referencesWithKind(
    db: *Database,
    alloc: std.mem.Allocator,
    target: SymbolRef,
    include_decl: bool,
) PlatformError![]ReferenceUse {
    return collectReferencesGeneric(ReferenceUse, db, alloc, target, include_decl);
}

/// 向引用结果列表追加一条记录；`Location` 丢弃性质，`ReferenceUse` 保留性质。
inline fn appendReference(
    comptime Output: type,
    list: *std.ArrayListUnmanaged(Output),
    alloc: std.mem.Allocator,
    file: common.FileId,
    range: common.TextRange,
    kind: ids.ReferenceKind,
) std.mem.Allocator.Error!void {
    if (Output == Location) {
        try list.append(alloc, .{ .file = file, .range = range });
    } else {
        try list.append(alloc, .{ .file = file, .range = range, .kind = kind });
    }
}

/// 判定两条引用记录在输出类型下是否重复：`Location` 只看定位，`ReferenceUse` 还看引用性质。
inline fn referenceSame(comptime Output: type, a: Output, b: Output) bool {
    if (!common.FileId.eql(a.file, b.file)) return false;
    if (a.range.start != b.range.start or a.range.end != b.range.end) return false;
    if (Output == Location) return true;
    return a.kind == b.kind;
}

/// 共享引用收集实现：按目标符号的 `AccessDomain` 扫描候选文件，按输出类型排序并去重。
///
/// `Output` 为 `Location` 时按 `(file, range)` 去重并丢弃引用性质；为 `ReferenceUse` 时按
/// `(file, range, kind)` 去重并保留性质。两种对外入口共用同一遍历，不产生二次完整分配。
/// 临时候选文件列表由 `db.gpa` 分配并在返回前释放；结果切片由 `alloc` 分配，调用者负责释放。
fn collectReferencesGeneric(
    comptime Output: type,
    db: *Database,
    alloc: std.mem.Allocator,
    target: SymbolRef,
    include_decl: bool,
) PlatformError![]Output {
    var entries: std.ArrayListUnmanaged(Output) = .empty;
    errdefer entries.deinit(alloc);

    switch (target) {
        .local => |loc_id| {
            const file = loc_id.global_item.file;
            const rd = try db.resolve(file);
            for (rd.early_occurrences) |occ| {
                if (!SymbolRef.eql(occ.target, target)) continue;
                if (!include_decl and occ.kind == .decl) continue;
                const loc = mappedLocation(db, file, occ.range);
                try appendReference(Output, &entries, alloc, loc.file, loc.range, occ.kind);
            }
            const tc = try db.typeCheckItem(loc_id.global_item);
            for (tc.late_occurrences) |occ| {
                if (!SymbolRef.eql(occ.target, target)) continue;
                if (!include_decl and occ.kind == .decl) continue;
                const loc = mappedLocation(db, file, occ.range);
                try appendReference(Output, &entries, alloc, loc.file, loc.range, occ.kind);
            }
        },
        .def => |def_id| {
            const target_ps = try db.packageState(def_id.pkg);
            if (target_ps.generation != def_id.pkg_gen) return error.InvalidDefId;
            const target_entry = target_ps.getDef(def_id.idx) orelse return error.InvalidDefId;
            if (target_entry.source_file) |sf| {
                if (db.file_states.get(sf)) |sf_state| {
                    if (sf_state.residence == .symbol_only) return error.FileCompacted;
                }
            }
            const domain = try access_mod.effectiveDomain(db, def_id);
            // 收集受 AccessDomain 约束的候选文件集合
            var candidate_files: std.ArrayListUnmanaged(common.FileId) = .empty;
            defer candidate_files.deinit(db.gpa);

            var it = db.source.iterator();
            while (it.next()) |entry| {
                const fid = entry.id;
                if (db.isPreloadViewFile(fid)) continue;
                const match = switch (domain) {
                    .file_only => |f| common.FileId.eql(fid, f),
                    .def_body => |d| blk: {
                        const de = db.getDef(d) catch |err| switch (err) {
                            error.FileCompacted => return err,
                            else => break :blk false,
                        };
                        break :blk de.source_file != null and common.FileId.eql(fid, de.source_file.?);
                    },
                    .package_subtree => |p| blk: {
                        const fp = try db.packageOfFile(fid);
                        const rel = db.pkg_interner.relation(fp, p);
                        break :blk rel == .same_package or rel == .child_of_target;
                    },
                    .package_subtree_and_parent => |p| blk: {
                        const fp = try db.packageOfFile(fid);
                        const rel = db.pkg_interner.relation(fp, p);
                        break :blk rel == .same_package or rel == .child_of_target or rel == .direct_parent_of_target;
                    },
                    .module_only => |m| blk: {
                        const fp = try db.packageOfFile(fid);
                        break :blk db.pkg_interner.getPackage(fp).module_id == m;
                    },
                    .module_and_subclasses => true,
                    .everywhere => true,
                };
                if (match) try candidate_files.append(db.gpa, fid);
            }

            for (candidate_files.items) |fid| {
                const rd = try db.resolve(fid);
                for (rd.early_occurrences) |occ| {
                    if (!SymbolRef.eql(occ.target, target)) continue;
                    if (!include_decl and occ.kind == .decl) continue;
                    const loc = mappedLocation(db, fid, occ.range);
                    try appendReference(Output, &entries, alloc, loc.file, loc.range, occ.kind);
                }
                const lowered = try db.lower(fid);
                for (0..lowered.lowered_items.len) |i| {
                    const tc = try db.typeCheckItem(.{ .file = fid, .item = common.ItemId.fromIndex(@intCast(i)) });
                    for (tc.outgoing_refs) |oref| {
                        if (!DefId.eql(oref.target, def_id)) continue;
                        const loc = mappedLocation(db, fid, oref.range);
                        try appendReference(Output, &entries, alloc, loc.file, loc.range, oref.kind);
                    }
                }
            }
        },
        else => {},
    }

    // 排序并去重（避免同一位置在早绑定与晚绑定中重复输出）。
    std.mem.sort(Output, entries.items, {}, struct {
        /// 按输出类型的定位坐标（及性质）升序比较。
        fn lessThan(_: void, a: Output, b: Output) bool {
            if (Output == Location) return Location.lessThan({}, a, b);
            return ReferenceUse.lessThan({}, a, b);
        }
    }.lessThan);
    var write: usize = 0;
    for (entries.items) |entry| {
        if (write > 0 and referenceSame(Output, entries.items[write - 1], entry)) continue;
        entries.items[write] = entry;
        write += 1;
    }
    entries.shrinkRetainingCapacity(write);
    return entries.toOwnedSlice(alloc);
}

/// 收集指定位置的补全候选列表（自动区分点分成员补全、包/导入路径补全与无限定作用域补全）。
/// 返回切片由调用者传入的 `alloc` 分配，结束后须由调用者释放；条目内文本切片借用自 `StringInterner` 与 `view_arena`。
pub fn completionsAt(
    db: *Database,
    alloc: std.mem.Allocator,
    file: common.FileId,
    offset: u32,
) PlatformError![]CompletionCandidate {
    if (db.isPreloadViewFile(file)) return try alloc.alloc(CompletionCandidate, 0);
    if (db.file_states.get(file)) |qfs| {
        if (qfs.residence == .symbol_only) return error.FileCompacted;
    }
    const content = try db.fileContent(file);
    const safe_off = @min(offset, @as(u32, @intCast(content.len)));

    // 探测光标前最近非空白字符是否为 '.'（点分成员或子包补全）
    var cur = safe_off;
    while (cur > 0 and (content[cur - 1] == ' ' or content[cur - 1] == '\t')) cur -= 1;
    // 回退已输入的标识符前缀
    const prefix_end = cur;
    while (cur > 0 and isIdentChar(content[cur - 1])) cur -= 1;
    const prefix = content[cur..prefix_end];

    var dot_pos = cur;
    while (dot_pos > 0 and (content[dot_pos - 1] == ' ' or content[dot_pos - 1] == '\t')) dot_pos -= 1;

    if (dot_pos > 0 and content[dot_pos - 1] == '.') {
        const before_dot = dot_pos - 1;
        if (before_dot > 0) {
            if (try symbolAt(db, file, before_dot - 1)) |recv_view| {
                if (recv_view.target == .pkg) {
                    return collectPackageMemberCompletions(db, alloc, file, recv_view.target.pkg, prefix);
                }
                return collectReceiverMemberCompletions(db, alloc, file, recv_view.type_view.id, prefix);
            }
        }
    }

    // 无限定作用域补全
    const sv_opt = try db.scopeAt(file, safe_off);
    var out: std.ArrayListUnmanaged(CompletionCandidate) = .empty;
    errdefer out.deinit(alloc);

    if (sv_opt) |sv| {
        const visible = try sv.collectVisibleSymbols(db.gpa, safe_off);
        defer db.gpa.free(visible);
        for (visible) |cand| {
            if (prefix.len == 0 or std.mem.startsWith(u8, cand.label, prefix)) {
                try out.append(alloc, cand);
            }
        }
    }

    // 若配置了外部预编译索引且输入了非空前缀，附带可自动导入的标准库符号候选
    if (prefix.len > 0) {
        if (db.config.preload_provider) |prov| {
            const matches = try prov.vtable.searchExportedSymbols(prov.ptr, db, prefix, db.gpa);
            defer db.gpa.free(matches);
            for (matches) |m| {
                try out.append(alloc, .{
                    .target = .{ .pkg = m.pkg },
                    .kind = m.kind,
                    .label = db.strings.get(m.name),
                    .auto_import_pkg = m.pkg,
                });
            }
        }
    }

    return out.toOwnedSlice(alloc);
}

/// 将内置目录顶层类型符号追加到补全列表。
///
/// 目录包 `$builtin` 含 `$` 无法被导入，其类型按逻辑包 `std.core` 的预导入暴露；
/// 可见性统一按 `db.builtinTypeVisible(def, file_pkg)` 判定（当前仅 `RawArray` 受
/// `opencj/global_embed_api` 门控）；`VArray` 是类型关键字，不作为补全名称出现。
/// `file_pkg` 是发起查询的文件所属包，`prefix` 为空时不过滤。
/// 与 `out` 中已有的同名候选去重：已在源码 `std.core` 声明中的同名类型优先。
pub fn appendBuiltinCatalogTypeCompletions(
    db: *Database,
    alloc: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(CompletionCandidate),
    file_pkg: PackageId,
    prefix: []const u8,
) PlatformError!void {
    var taken: std.StringHashMapUnmanaged(void) = .empty;
    defer taken.deinit(db.gpa);
    for (out.items) |cand| try taken.put(db.gpa, cand.label, {});

    const catalog_types = [_]?DefId{
        db.types.known.cpointer_type,
        db.types.known.cstring_type,
        db.types.known.cfunc_type,
        db.types.known.raw_array_type,
    };
    for (catalog_types) |maybe_def| {
        const def = maybe_def orelse continue;
        if (!try db.builtinTypeVisible(def, file_pkg)) continue;
        const entry = try db.getDef(def);
        const label = db.strings.get(entry.name);
        if (prefix.len > 0 and !std.mem.startsWith(u8, label, prefix)) continue;
        if (taken.contains(label)) continue;
        try taken.put(db.gpa, label, {});
        try out.append(alloc, .{
            .target = .{ .def = def },
            .kind = entry.kind,
            .label = label,
            .doc = if (entry.doc) |d| db.strings.get(d) else null,
        });
    }
}

/// 收集包限定路径 `pkg.` 后的直接导出符号与预编译子包补全候选。
fn collectPackageMemberCompletions(
    db: *Database,
    alloc: std.mem.Allocator,
    file: common.FileId,
    pkg_id: PackageId,
    prefix: []const u8,
) PlatformError![]CompletionCandidate {
    var out: std.ArrayListUnmanaged(CompletionCandidate) = .empty;
    errdefer out.deinit(alloc);

    const rd = try db.resolve(file);
    const rel = db.pkg_interner.relation(rd.pkg_id, pkg_id);

    if (db.packageState(pkg_id)) |ps| {
        var it = ps.top_exports.iterator();
        while (it.next()) |kv| {
            const label = db.strings.get(kv.key_ptr.*);
            if (prefix.len > 0 and !std.mem.startsWith(u8, label, prefix)) continue;
            for (kv.value_ptr.*) |exp| {
                if (!access_mod.isVisibleInRelation(exp.vis, rel)) continue;
                const de = db.getDef(exp.def) catch |err| switch (err) {
                    error.FileCompacted => return err,
                    else => continue,
                };
                try out.append(alloc, .{
                    .target = .{ .def = exp.def },
                    .kind = de.kind,
                    .label = label,
                    .doc = if (de.doc) |d| db.strings.get(d) else null,
                });
            }
        }
    } else |err| switch (err) {
        error.FileCompacted => return err,
        else => {},
    }

    // 逻辑包 `std.core` 同时暴露内置目录类型；目录包 `$builtin` 不可导入，不作为真实包参与枚举。
    if (db.isStdCorePackage(pkg_id)) {
        try appendBuiltinCatalogTypeCompletions(db, alloc, &out, rd.pkg_id, prefix);
    }

    if (db.config.preload_provider) |prov| {
        const subpkgs = try prov.vtable.listSubpackages(prov.ptr, db, pkg_id, db.gpa);
        defer db.gpa.free(subpkgs);
        for (subpkgs) |sp| {
            const info = db.pkg_interner.getPackage(sp);
            if (info.segments.len == 0) continue;
            const seg = db.strings.get(info.segments[info.segments.len - 1]);
            if (prefix.len > 0 and !std.mem.startsWith(u8, seg, prefix)) continue;
            try out.append(alloc, .{
                .target = .{ .pkg = sp },
                .kind = .package,
                .label = seg,
            });
        }
    }
    return out.toOwnedSlice(alloc);
}

/// 将可见 `extend` 定义中目标类型匹配 `recv_ty` 的成员追加到补全列表（同一目标只取首个匹配的扩展记录）。
fn appendMatchingExtendMembers(
    db: *Database,
    alloc: std.mem.Allocator,
    file: common.FileId,
    recv_ty: ids.TypeId,
    ext_defs: []const DefId,
    out: *std.ArrayListUnmanaged(CompletionCandidate),
    seen: *std.AutoHashMapUnmanaged(DefId, void),
    ctx: ids.AccessContext,
    prefix: []const u8,
) PlatformError!void {
    for (ext_defs) |ext_def| {
        const eps = db.packageState(ext_def.pkg) catch |err| switch (err) {
            error.FileCompacted => return err,
            else => continue,
        };
        const ext = eps.findExtend(ext_def) orelse continue;
        const matched = (try subtype_mod.matchExtendTarget(db, db.gpa, file, recv_ty, ext.*)) orelse continue;
        defer db.gpa.free(matched);
        try appendMembersOfDef(db, alloc, out, seen, ext_def, ctx, prefix, true);
    }
}

/// 收集接收者类型 `recv_ty` 的成员与可见 `extend` 扩展方法补全候选。
fn collectReceiverMemberCompletions(
    db: *Database,
    alloc: std.mem.Allocator,
    file: common.FileId,
    recv_ty: ids.TypeId,
    prefix: []const u8,
) PlatformError![]CompletionCandidate {
    var out: std.ArrayListUnmanaged(CompletionCandidate) = .empty;
    errdefer out.deinit(alloc);
    var seen: std.AutoHashMapUnmanaged(DefId, void) = .empty;
    defer seen.deinit(db.gpa);

    const rd = try db.resolve(file);
    const unboxed = db.types.unboxOption(recv_ty);
    const ctx: ids.AccessContext = .{
        .module_id = rd.module_id,
        .pkg_id = rd.pkg_id,
        .file_id = file,
    };

    switch (db.types.get(unboxed)) {
        .nominal => |nom| {
            try appendMembersOfDef(db, alloc, &out, &seen, nom.def, ctx, prefix, false);
            const supers = try subtype_mod.collectAllSupertypes(db, db.gpa, file, unboxed);
            defer db.gpa.free(supers);
            for (supers) |st| {
                if (db.types.get(st) == .nominal) {
                    try appendMembersOfDef(db, alloc, &out, &seen, db.types.get(st).nominal.def, ctx, prefix, false);
                }
            }
            try appendMatchingExtendMembers(db, alloc, file, unboxed, rd.visible_extends.getForNominal(nom.def), &out, &seen, ctx, prefix);
        },
        .prim => |pk| {
            for (rd.visible_extends.getForPrim(pk)) |ext_def| {
                try appendMembersOfDef(db, alloc, &out, &seen, ext_def, ctx, prefix, true);
            }
        },
        .cpointer, .raw_array, .varray, .func => {
            const builtin_target = subtype_mod.builtinExtendTargetOf(db, unboxed) orelse return out.toOwnedSlice(alloc);
            try appendMatchingExtendMembers(db, alloc, file, unboxed, rd.visible_extends.getForBuiltin(builtin_target), &out, &seen, ctx, prefix);
        },
        else => {},
    }

    return out.toOwnedSlice(alloc);
}

/// 将指定容器或扩展定义中的可访问成员追加到补全列表。
fn appendMembersOfDef(
    db: *Database,
    alloc: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(CompletionCandidate),
    seen: *std.AutoHashMapUnmanaged(DefId, void),
    owner_def: DefId,
    ctx: ids.AccessContext,
    prefix: []const u8,
    is_ext: bool,
) PlatformError!void {
    const oe = db.getDef(owner_def) catch |err| switch (err) {
        error.FileCompacted => return err,
        else => return,
    };
    for (oe.members) |m_def| {
        if (seen.contains(m_def)) continue;
        const me = db.getDef(m_def) catch |err| switch (err) {
            error.FileCompacted => return err,
            else => continue,
        };
        if (me.kind == .constructor or me.kind == .finalizer) continue;
        const label = db.strings.get(me.name);
        if (prefix.len > 0 and !std.mem.startsWith(u8, label, prefix)) continue;
        if (is_ext) {
            if (!try access_mod.isExtendMemberAccessible(db, ctx.file_id, owner_def, m_def)) continue;
        } else {
            if (!try access_mod.checkAccess(db, m_def, ctx)) continue;
        }
        try seen.put(db.gpa, m_def, {});
        try out.append(alloc, .{
            .target = .{ .def = m_def },
            .kind = me.kind,
            .label = label,
            .doc = if (me.doc) |d| db.strings.get(d) else null,
            .is_extension_member = is_ext,
        });
    }
}

/// 判断当前源文件是否为已登记工作区文件中的首个（用于全局入口缺失诊断只报一次）。
fn isFirstWorkspaceFile(db: *Database, file: common.FileId) bool {
    const entry_files = db.config.module.entry_files;
    if (entry_files.len > 0) {
        const cur = db.source.get(file) orelse return false;
        const path = cur.path orelse return false;
        return std.mem.eql(u8, path, entry_files[0]);
    }
    var it = db.source.iterator();
    while (it.next()) |entry| {
        const f = db.source.get(entry.id) orelse continue;
        if (f.kind != .workspace) continue;
        if (db.isPreloadViewFile(entry.id)) continue;
        return common.FileId.eql(entry.id, file);
    }
    return false;
}

/// 扫描全部工作区源码包，判断是否存在可执行入口 `main` 声明（含宏展开产物）。
fn workspaceHasEntryMain(db: *Database) PlatformError!bool {
    const entry_files = db.config.module.entry_files;
    var it = db.source.iterator();
    while (it.next()) |entry| {
        const f = db.source.get(entry.id) orelse continue;
        if (f.kind != .workspace) continue;
        if (db.isPreloadViewFile(entry.id)) continue;
        if (entry_files.len > 0) {
            const path = f.path orelse continue;
            var matched = false;
            for (entry_files) |ef| {
                if (std.mem.eql(u8, ef, path)) {
                    matched = true;
                    break;
                }
            }
            if (!matched) continue;
        }
        const pkg = db.packageOfFile(entry.id) catch |err| switch (err) {
            error.FileCompacted => return err,
            else => continue,
        };
        const ps = db.packageState(pkg) catch |err| switch (err) {
            error.FileCompacted => return err,
            else => continue,
        };
        for (ps.defs) |de| {
            if (!de.flags.is_entry_main) continue;
            if (entry_files.len == 0) return true;
            const sfile = de.source_file orelse continue;
            const s = db.source.get(sfile) orelse continue;
            const spath = s.path orelse continue;
            for (entry_files) |ef| {
                if (std.mem.eql(u8, ef, spath)) return true;
            }
        }
    }
    return false;
}

/// 判断文件是否显式导入了 `std.core.Object`（通配导入 `std.core.*` 或具名/别名导入 Object）。
fn fileImportsCoreObject(db: *Database, rd: *const scope_mod.FileResolveData) bool {
    const core_pkg = db.types.known.std_core_pkg orelse return false;
    for (rd.glob_import_pkgs) |gp| {
        if (gp == core_pkg) return true;
    }
    const object_name = db.strings.lookup("Object") orelse return false;
    var it = rd.explicit_imports.iterator();
    while (it.next()) |kv| {
        for (kv.value_ptr.*) |exp| {
            if (exp.def.pkg != core_pkg) continue;
            const de = db.getDef(exp.def) catch continue;
            if (de.name == object_name) return true;
        }
    }
    return false;
}

/// 聚合单文件全部阶段诊断（普通词法、语法、解析期 lint、`lower`、包级、`resolve`、本文件全部
/// 声明项 `typeck` 与通过 lint 桥接获取的 `.decl` 至 `.flow` lint 阶段及其合成源诊断），
/// 按文件内位置优先 `(range.start, range.end, severity, source_order)` 稳定排序。
///
/// 对 `id != null` 的诊断按 `(id, message, file, range, origin)` 去重；`id` 与 `message`
/// 保存为切片并用自定义 HashMap Context 按内容哈希与 `std.mem.eql` 比较，避免哈希碰撞误删诊断。
/// 挂载了 lint 桥接时，查询会经 `Database.lintFileDiagnostics` 触发包内全部工作区文件与合成源的
/// lint 阶段；未挂载时 lint 诊断视为空集。
///
/// 返回切片由调用者传入的 `alloc` 分配，结束后须由调用者通过 `alloc.free` 释放。
/// 每条诊断的 `message` 与 `related[].message` 都深拷贝进本文件的 `FileQueryState.diag_arena`，
/// 在以下两个事件中最先发生的那一个之前有效：再次对同一文件调用 `allDiagnostics`，
/// 或 `Database.removeFile(file)`。跨这两个事件持有返回值即为悬垂读取。
pub fn allDiagnostics(
    db: *Database,
    alloc: std.mem.Allocator,
    file: common.FileId,
) PlatformError![]common.Diagnostic {
    if (db.isPreloadViewFile(file)) return try alloc.alloc(common.Diagnostic, 0);
    const fs = db.file_states.get(file) orelse return error.InvalidFileId;
    if (fs.residence == .symbol_only) return error.FileCompacted;
    // 先检查重入守卫再重置诊断文本池：lint 桥接回调内再次查询同一文件时不能清掉外层正在
    // 使用的 `diag_arena` 条目，因此直接返回 `error.ReentrantQuery`。
    if (fs.diag_query_in_progress) return error.ReentrantQuery;
    fs.diag_query_in_progress = true;
    defer fs.diag_query_in_progress = false;
    // 进入查询即重置诊断文本池：上一次返回的诊断文本到这里全部失效。
    _ = fs.diag_arena.reset(.retain_capacity);
    const diag_alloc = fs.diag_arena.allocator();

    _ = try db.parse(file);
    const lowered = try db.lower(file);

    // 先触发本文件所有声明项的类型检查，确保可能出现的 sema_arena 阈值重置全部稳定完成后再收集诊断借用切片。
    for (0..lowered.lowered_items.len) |i| {
        _ = try db.typeCheckItem(.{ .file = file, .item = common.ItemId.fromIndex(@intCast(i)) });
    }

    const rd = try db.resolve(file);
    const ps = try db.packageState(rd.pkg_id);

    const DedupEntry = struct {
        diag: common.Diagnostic,
        origin_id: OriginKey,
    };
    var entries: std.ArrayListUnmanaged(DedupEntry) = .empty;
    defer entries.deinit(db.gpa);

    try appendClonedEntries(&entries, db.gpa, diag_alloc, fs.parse_diagnostics, .same_file);
    try appendClonedEntries(&entries, db.gpa, diag_alloc, fs.lint_parse_diagnostics, .same_file);
    try appendClonedEntries(&entries, db.gpa, diag_alloc, lowered.diagnostics, .same_file);
    for (lowered.lowered_items) |li| {
        try appendClonedEntries(&entries, db.gpa, diag_alloc, li.diagnostics, .same_file);
    }
    try appendClonedEntries(&entries, db.gpa, diag_alloc, try db.declCheck(file), .same_file);
    const is_first_pkg_file = ps.files.len > 0 and common.FileId.eql(ps.files[0], file);
    for (ps.diagnostics) |d| {
        const belongs = common.FileId.eql(d.file, file) or
            (is_first_pkg_file and db.source.get(d.file) == null);
        if (!belongs) continue;
        var cloned = try cloneDiagnostic(diag_alloc, d);
        if (is_first_pkg_file and db.source.get(d.file) == null) {
            cloned.file = file;
        }
        try entries.append(db.gpa, .{ .diag = cloned, .origin_id = .same_file });
    }
    try appendClonedEntries(&entries, db.gpa, diag_alloc, rd.diagnostics, .same_file);

    // 可执行包入口 `main` 缺失与 `--no-prelude` 下 `std.core.Object` 可见性前置检查。
    const cur_src = db.source.get(file) orelse return error.InvalidFileId;
    if (cur_src.kind == .workspace) {
        if (!db.config.compile_macro and db.config.module.check_entry and db.config.module.output_kind == .exe and
            isFirstWorkspaceFile(db, file) and !try workspaceHasEntryMain(db))
        {
            const main_spec = diag_specs.get(.sema_main_missing);
            try entries.append(db.gpa, .{
                .diag = .{
                    .id = main_spec.name,
                    .file = file,
                    .range = .{ .start = 0, .end = 1 },
                    .severity = .err,
                    .source = .typeck,
                    .message = try diag_alloc.dupe(u8, main_spec.template),
                },
                .origin_id = .same_file,
            });
        }
        if (!db.config.target.implicit_prelude and !fileImportsCoreObject(db, rd)) {
            const obj_spec = diag_specs.get(.sema_core_object_not_found_when_no_prelude);
            try entries.append(db.gpa, .{
                .diag = .{
                    .id = obj_spec.name,
                    .file = file,
                    .range = .{ .start = 0, .end = 1 },
                    .severity = .err,
                    .source = .typeck,
                    .message = try diag_alloc.dupe(u8, obj_spec.template),
                },
                .origin_id = .same_file,
            });
        }
    }

    // 展开记录里的诊断（宏体上报、失败原因）位置已在调用点坐标系。
    for (fs.expansions) |maybe_record| {
        const record = maybe_record orelse continue;
        try appendClonedEntries(&entries, db.gpa, diag_alloc, record.diagnostics, .same_file);
    }

    for (0..lowered.lowered_items.len) |i| {
        const tc = try db.typeCheckItem(.{ .file = file, .item = common.ItemId.fromIndex(@intCast(i)) });
        try appendClonedEntries(&entries, db.gpa, diag_alloc, tc.diagnostics, .same_file);
    }

    const lint_diags = try db.lintFileDiagnostics(file);
    try appendClonedEntries(&entries, db.gpa, diag_alloc, lint_diags, .lint_call_site);

    // 合成源自身的各阶段诊断映射回调用点区间；原始产物位置保留在 `related` 里。
    try appendSyntheticEntries(db, db.gpa, diag_alloc, &entries, file);

    // 去重键为 `(id, message, file, range, origin)`，只对 `id != null` 生效。
    // `id` 与 `message` 存为切片并在 Context 内按内容比较，避免哈希碰撞导致误丢诊断；
    // 字符串位于本次 `diag_arena`，生命周期覆盖整个函数的去重阶段。
    var out: std.ArrayListUnmanaged(common.Diagnostic) = .empty;
    errdefer out.deinit(alloc);
    var seen_keys: DiagnosticDedupMap = .empty;
    defer seen_keys.deinit(db.gpa);
    for (entries.items) |entry| {
        if (entry.diag.id) |id_str| {
            const key: DiagnosticDedupKey = .{
                .id = id_str,
                .message = entry.diag.message,
                .file = entry.diag.file,
                .range = entry.diag.range,
                .origin = entry.origin_id,
            };
            const gop = try seen_keys.getOrPut(db.gpa, key);
            if (gop.found_existing) continue;
        }
        try out.append(alloc, entry.diag);
    }

    if (db.macro_terminated_cleanly) {
        out.clearRetainingCapacity();
        return out.toOwnedSlice(alloc);
    }
    std.mem.sort(common.Diagnostic, out.items, {}, diagnosticPosLessThan);
    return out.toOwnedSlice(alloc);
}

/// 诊断来源键：`same_file` 表示普通同文件诊断，`expansion` 区分不同展开记录，
/// `lint_call_site` 让合成源 lint 诊断与调用点 lint 诊断（包括包裹项）归入同一来源组参与去重。
const OriginKey = union(enum) {
    same_file,
    expansion: u64,
    lint_call_site,
};

/// `allDiagnostics` 对 `id != null` 诊断去重使用的键。
///
/// `id` 与 `message` 直接保存切片而非哈希值：哈希只用于确定桶位置，
/// 相等判定再由 `DiagnosticDedupContext.eql` 按内容逐字节比较，哈希碰撞不会误丢诊断。
const DiagnosticDedupKey = struct {
    id: []const u8,
    message: []const u8,
    file: common.FileId,
    range: common.TextRange,
    origin: OriginKey,
};

/// `DiagnosticDedupKey` 的自定义 HashMap Context：按内容哈希并逐字段比较。
const DiagnosticDedupContext = struct {
    /// 计算包含 `id`、`message` 内容及定位/来源字段的 64 位哈希。
    pub fn hash(_: DiagnosticDedupContext, key: DiagnosticDedupKey) u64 {
        var hasher = std.hash.Wyhash.init(0);
        const id_len = key.id.len;
        hasher.update(std.mem.asBytes(&id_len));
        hasher.update(key.id);
        const message_len = key.message.len;
        hasher.update(std.mem.asBytes(&message_len));
        hasher.update(key.message);
        hasher.update(std.mem.asBytes(&key.file.index));
        hasher.update(std.mem.asBytes(&key.file.generation));
        hasher.update(std.mem.asBytes(&key.range.start));
        hasher.update(std.mem.asBytes(&key.range.end));
        switch (key.origin) {
            .same_file => hasher.update("same_file"),
            .lint_call_site => hasher.update("lint_call_site"),
            .expansion => |id| {
                hasher.update("expansion");
                hasher.update(std.mem.asBytes(&id));
            },
        }
        return hasher.final();
    }

    /// 按内容比较两个去重键：`id`、`message` 用 `std.mem.eql` 比较，定位与来源逐字段比较。
    pub fn eql(_: DiagnosticDedupContext, a: DiagnosticDedupKey, b: DiagnosticDedupKey) bool {
        if (!std.mem.eql(u8, a.id, b.id)) return false;
        if (!std.mem.eql(u8, a.message, b.message)) return false;
        if (!common.FileId.eql(a.file, b.file)) return false;
        if (a.range.start != b.range.start or a.range.end != b.range.end) return false;
        if (std.meta.activeTag(a.origin) != std.meta.activeTag(b.origin)) return false;
        return switch (a.origin) {
            .expansion => |id| id == b.origin.expansion,
            else => true,
        };
    }
};

/// 使用内容比较 Context 的去重哈希表类型。
const DiagnosticDedupMap = std.HashMapUnmanaged(
    DiagnosticDedupKey,
    void,
    DiagnosticDedupContext,
    std.hash_map.default_max_load_percentage,
);

/// 包装带来源标识的诊断条目（仅 `allDiagnostics` 去重使用）。
const DedupDiagEntry = struct {
    diag: common.Diagnostic,
    origin_id: OriginKey,
};

/// 把一组诊断逐条深拷贝并补齐 `id` 后追加进去重列表。
///
/// 指针内存约定：`out` 的条目数组由 `alloc` 分配，条目内的文本由 `text_alloc` 分配，
/// 随 `text_alloc` 所属内存池释放。
fn appendClonedEntries(
    out: anytype,
    alloc: std.mem.Allocator,
    text_alloc: std.mem.Allocator,
    items: []const common.Diagnostic,
    origin_key: OriginKey,
) std.mem.Allocator.Error!void {
    for (items) |item| {
        // 调用点侧所有 lint 来源诊断（含词法/解析钩子暂存的 lint 项）与合成源 lint 诊断
        // 同属 `.lint_call_site` 来源组；非 lint 诊断保持调用方指定的来源键。
        const effective_origin: OriginKey = if (origin_key == .same_file and std.meta.activeTag(item.source) == .linter)
            .lint_call_site
        else
            origin_key;
        try out.append(alloc, .{
            .diag = try cloneDiagnostic(text_alloc, item),
            .origin_id = effective_origin,
        });
    }
}

/// 深拷贝一条诊断的 `message` 与 `related[].message` 到 `text_alloc`，并按 `Specs` 补齐缺失的 `id`。
///
/// `related` 里的文件与位置照抄；只有文本需要深拷贝。
fn cloneDiagnostic(text_alloc: std.mem.Allocator, item: common.Diagnostic) std.mem.Allocator.Error!common.Diagnostic {
    var cloned = item;
    if (cloned.id == null) {
        if (diag_specs.inferIdFromMessage(item.message)) |inferred| {
            const spec = diag_specs.get(inferred);
            cloned.id = spec.name;
            if (inferred == .sema_float_literal_too_large or inferred == .sema_float_literal_too_small) {
                cloned.severity = spec.severity;
            }
        }
    }
    cloned.message = try text_alloc.dupe(u8, item.message);
    if (item.related.len == 0) return cloned;
    const related = try text_alloc.alloc(common.RelatedInfo, item.related.len);
    for (item.related, related) |src, *dst| {
        dst.* = src;
        dst.message = try text_alloc.dupe(u8, src.message);
    }
    cloned.related = related;
    return cloned;
}

/// 把出现位置映射回调用点文件；无法用单个区间表示时保留原位置。
fn mappedLocation(db: *Database, file: common.FileId, range: common.TextRange) Location {
    if (db.mapToOrigin(file, range)) |mapped| return .{ .file = mapped.file, .range = mapped.range };
    return .{ .file = file, .range = range };
}

/// 收集调用点文件全部合成源的诊断，把主区间映射回调用点、原始产物位置放进 `related`。
///
/// lint 诊断要求按产物 token 精确映射，无法精确映射时丢弃，避免退化为整个根调用区间或
/// 调用点无关源码；非 lint 诊断映射失败时退回根调用区间，使宏产物诊断仍在调用点可见。
///
/// 指针内存约定：重映射后的文本直接写入调用方传入的 `text_alloc`（`FileQueryState.diag_arena`），
/// 不再向合成源的 `expansion_arena` 追加，避免每次查询都让该内存池单调增长。
fn appendSyntheticEntries(
    db: *Database,
    alloc: std.mem.Allocator,
    text_alloc: std.mem.Allocator,
    out: anytype,
    caller: common.FileId,
) PlatformError!void {
    var synthetic: std.ArrayListUnmanaged(common.FileId) = .empty;
    defer synthetic.deinit(db.gpa);
    var it = db.expansion_index.iterator();
    while (it.next()) |kv| {
        if (!common.FileId.eql(kv.value_ptr.*.caller, caller)) continue;
        try synthetic.append(db.gpa, kv.key_ptr.*);
    }

    for (synthetic.items) |sid| {
        const lowered = try db.lower(sid);
        const srd = try db.resolve(sid);
        const sfs = db.file_states.get(sid) orelse continue;

        var own_arena = std.heap.ArenaAllocator.init(db.gpa);
        defer own_arena.deinit();
        const own_alloc = own_arena.allocator();
        var own: std.ArrayListUnmanaged(common.Diagnostic) = .empty;
        defer own.deinit(db.gpa);
        try appendOwnedDiagnostics(own_alloc, db.gpa, &own, sfs.parse_diagnostics);
        try appendOwnedDiagnostics(own_alloc, db.gpa, &own, sfs.lint_parse_diagnostics);
        try appendOwnedDiagnostics(own_alloc, db.gpa, &own, lowered.diagnostics);
        for (lowered.lowered_items) |li| try appendOwnedDiagnostics(own_alloc, db.gpa, &own, li.diagnostics);
        try appendOwnedDiagnostics(own_alloc, db.gpa, &own, try db.declCheck(sid));
        try appendOwnedDiagnostics(own_alloc, db.gpa, &own, srd.diagnostics);
        const s_pkg = db.packageOfFile(sid) catch |err| switch (err) {
            error.FileCompacted => return err,
            else => null,
        };
        if (s_pkg) |pkg_id| {
            const sps = db.packageState(pkg_id) catch |err| switch (err) {
                error.FileCompacted => return err,
                else => null,
            };
            if (sps) |st| {
                var pkg_diags: std.ArrayListUnmanaged(common.Diagnostic) = .empty;
                defer pkg_diags.deinit(db.gpa);
                for (st.diagnostics) |d| {
                    if (common.FileId.eql(d.file, sid)) try pkg_diags.append(db.gpa, d);
                }
                try appendOwnedDiagnostics(own_alloc, db.gpa, &own, pkg_diags.items);
            }
        }
        for (0..lowered.lowered_items.len) |i| {
            const tc = try db.typeCheckItem(.{ .file = sid, .item = common.ItemId.fromIndex(@intCast(i)) });
            try appendOwnedDiagnostics(own_alloc, db.gpa, &own, tc.diagnostics);
        }
        // 合成源上运行的 lint 阶段诊断（解析阶段走 `lint_parse_diagnostics`、其余阶段由 lint 会话缓存）
        // 与调用点诊断共用规则标识和文案模板；未挂载 lint 桥接时返回空集。
        const synth_lint_diags = try db.lintFileDiagnostics(sid);
        try appendOwnedDiagnostics(own_alloc, db.gpa, &own, synth_lint_diags);

        const origin = db.source.expansionOrigin(sid) orelse continue;
        for (own.items) |diag| {
            const is_lint = diag.source == .linter;
            const mapped_option = if (is_lint) db.mapToOriginExact(sid, diag.range) else db.mapToOrigin(sid, diag.range);
            const mapped: Location = if (mapped_option) |m|
                .{ .file = m.file, .range = m.range }
            else if (is_lint)
                continue
            else
                .{ .file = caller, .range = origin.call_range };
            const inferred_id = diag.id;
            const message = if (is_lint)
                try text_alloc.dupe(u8, diag.message)
            else
                try std.fmt.allocPrint(text_alloc, "{s}（宏 {s} 的产物）", .{ diag.message, origin.macro_name });
            // `origin.macro_name` 借用合成源的 `File.arena`，与返回值寿命不一致，必须深拷贝。
            const related = try text_alloc.alloc(common.RelatedInfo, diag.related.len + 1);
            for (diag.related, 0..) |src_rel, idx| {
                related[idx] = src_rel;
                related[idx].message = try text_alloc.dupe(u8, src_rel.message);
            }
            related[diag.related.len] = .{
                .file = sid,
                .range = diag.range,
                .message = try text_alloc.dupe(u8, origin.macro_name),
            };
            try out.append(alloc, .{
                .diag = .{
                    .id = inferred_id,
                    .file = mapped.file,
                    .range = mapped.range,
                    .severity = diag.severity,
                    .source = diag.source,
                    .message = message,
                    .related = related,
                },
                // lint 诊断与调用点包裹项可能给出同一规则同文案项，归入统一来源键参与去重。
                .origin_id = if (is_lint) .lint_call_site else .{ .expansion = origin.expansion_id },
            });
        }
    }
}

/// 把诊断经 `cloneDiagnostic` 深拷贝进临时 arena 并追加到 `out`，避免后续查询重置阶段内存池后切片悬垂。
fn appendOwnedDiagnostics(
    text_alloc: std.mem.Allocator,
    list_alloc: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(common.Diagnostic),
    items: []const common.Diagnostic,
) std.mem.Allocator.Error!void {
    for (items) |item| {
        try out.append(list_alloc, try cloneDiagnostic(text_alloc, item));
    }
}

/// 文件内诊断位置优先比较器：依次按 `range.start`、`range.end`、`severity`、来源阶段序号比较。
fn diagnosticPosLessThan(_: void, a: common.Diagnostic, b: common.Diagnostic) bool {
    if (a.range.start != b.range.start) return a.range.start < b.range.start;
    if (a.range.end != b.range.end) return a.range.end < b.range.end;
    if (@backingInt(a.severity) != @backingInt(b.severity)) {
        return @backingInt(a.severity) < @backingInt(b.severity);
    }
    return sourceOrder(a.source) < sourceOrder(b.source);
}

/// 将诊断来源阶段映射为稳定排序序号。
inline fn sourceOrder(src: common.DiagnosticSource) u8 {
    return switch (src) {
        .lexer => 0,
        .parser => 1,
        .name_res => 2,
        .typeck => 3,
        .linter => 4,
    };
}

/// 判定补全候选列表中是否存在指定标签（仅用于测试断言）。
fn hasCompletionLabel(candidates: []const CompletionCandidate, label: []const u8) bool {
    for (candidates) |cand| {
        if (std.mem.eql(u8, cand.label, label)) return true;
    }
    return false;
}

/// 统计补全候选列表中指定标签的出现次数（仅用于测试断言）。
fn countCompletionLabel(candidates: []const CompletionCandidate, label: []const u8) usize {
    var count: usize = 0;
    for (candidates) |cand| {
        if (std.mem.eql(u8, cand.label, label)) count += 1;
    }
    return count;
}

/// 将特性列表文本解析为 `FeatureSet`（仅用于构造带特性的测试 `Database`）。
fn testFeatureSet(text: []const u8) !common.features.FeatureSet {
    return switch (common.features.resolveList(text)) {
        .ok => |set| set,
        .invalid_ref, .failure => error.UnexpectedFeatureOutcome,
    };
}

test "无限定补全在 std.core 预导入中包含内置目录类型名并按特性控制 RawArray" {
    const gpa = std.testing.allocator;
    const src =
        \\func f(): Unit {
        \\    
        \\}
    ;
    const offset: u32 = @intCast(std.mem.indexOf(u8, src, "{\n").? + "{\n    ".len);

    var db = try Database.init(gpa, .{});
    defer db.deinit();
    const fid = try db.addWorkspaceFile("/builtin/view/completions.cj", src, .{});
    const candidates = try completionsAt(&db, gpa, fid, offset);
    defer gpa.free(candidates);
    try std.testing.expect(hasCompletionLabel(candidates, "CPointer"));
    try std.testing.expect(hasCompletionLabel(candidates, "CString"));
    try std.testing.expect(hasCompletionLabel(candidates, "CFunc"));
    // `VArray` 是类型关键字，不作为补全名称出现
    try std.testing.expect(!hasCompletionLabel(candidates, "VArray"));
    // 默认只在 `std.core` 包内可见 `RawArray`
    try std.testing.expect(!hasCompletionLabel(candidates, "RawArray"));

    var embedded_db = try Database.init(gpa, .{ .features = try testFeatureSet("opencj/global_embed_api") });
    defer embedded_db.deinit();
    const embedded_fid = try embedded_db.addWorkspaceFile("/builtin/view/completions.cj", src, .{});
    const embedded = try completionsAt(&embedded_db, gpa, embedded_fid, offset);
    defer gpa.free(embedded);
    try std.testing.expect(hasCompletionLabel(embedded, "RawArray"));
}

test "std.core 逻辑包的成员补全包含内置目录类型名且不重复" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const src =
        \\import std.core
        \\
        \\func f(): Unit {
        \\    let c: core.String
        \\}
    ;
    const fid = try db.addWorkspaceFile("/builtin/view/core_member.cj", src, .{});
    const offset: u32 = @intCast(std.mem.indexOf(u8, src, "core.String").? + "core.".len);
    const candidates = try completionsAt(&db, gpa, fid, offset);
    defer gpa.free(candidates);

    // 源码 `std.core` 导出类型照常枚举
    try std.testing.expect(hasCompletionLabel(candidates, "String"));
    // 内置目录类型按逻辑包 `std.core` 暴露
    try std.testing.expectEqual(@as(usize, 1), countCompletionLabel(candidates, "CPointer"));
    try std.testing.expectEqual(@as(usize, 1), countCompletionLabel(candidates, "CString"));
    try std.testing.expectEqual(@as(usize, 1), countCompletionLabel(candidates, "CFunc"));
    try std.testing.expect(!hasCompletionLabel(candidates, "RawArray"));
    try std.testing.expect(!hasCompletionLabel(candidates, "VArray"));
}

/// 测试用 lint 桥接实现：解析钩子向 `lint_parse_diagnostics` 追加一条 linter 诊断，
/// 诊断查询回调返回同文案重复项与不同文案变体，用于验证跨阶段去重。
const DedupLintBridge = struct {
    file: common.FileId = .invalid,
    diagnostics: [2]common.Diagnostic = undefined,

    /// 解析阶段钩子回调：追加解析阶段同文案 linter 诊断并返回无操作钩子。
    fn parseHook(
        ctx: *anyopaque,
        _: *Database,
        file: common.FileId,
        alloc: std.mem.Allocator,
        out: *std.ArrayListUnmanaged(common.Diagnostic),
    ) PlatformError!?frontend.LintHook {
        const self: *DedupLintBridge = @ptrCast(@alignCast(ctx));
        self.file = file;
        const original = "possibly confusing line terminator";
        self.diagnostics[0] = .{
            .id = "opencj::style_confusing_newline",
            .file = file,
            .range = .{ .start = 9, .end = 10 },
            .severity = .warning,
            .source = .{ .linter = "opencj::style_confusing_newline" },
            .message = original,
        };
        self.diagnostics[1] = self.diagnostics[0];
        self.diagnostics[1].message = "different message";
        const message = try alloc.dupe(u8, original);
        try out.append(alloc, .{
            .id = "opencj::style_confusing_newline",
            .file = file,
            .range = .{ .start = 9, .end = 10 },
            .severity = .warning,
            .source = .{ .linter = "opencj::style_confusing_newline" },
            .message = message,
        });
        return null;
    }

    /// 诊断查询回调：返回同文案重复项与不同文案变体。
    fn fileDiagnostics(ctx: *anyopaque, _: *Database, _: common.FileId) PlatformError![]const common.Diagnostic {
        const self: *DedupLintBridge = @ptrCast(@alignCast(ctx));
        return self.diagnostics[0..];
    }

    /// 快速修复回调在去重测试中不产出方案。
    fn quickFix(_: *anyopaque, _: *Database, alloc: std.mem.Allocator, _: common.Diagnostic, _: []const u8) PlatformError![]common.QuickFix {
        return alloc.alloc(common.QuickFix, 0);
    }

    /// 文件失效回调在测试中为空操作。
    fn invalidateFile(_: *anyopaque, _: common.FileId) void {}

    /// 文件移除回调在测试中为空操作。
    fn forgetFile(_: *anyopaque, _: common.FileId) void {}

    /// 包失效回调在测试中为空操作。
    fn invalidatePackage(_: *anyopaque, _: PackageId) void {}

    /// 全量失效回调在测试中为空操作。
    fn invalidateAll(_: *anyopaque) void {}
};

/// 测试用 lint 桥接：分别向调用点文件与合成源返回同一规则、同一文案、同一映射区间的 lint 诊断。
const SynthLintBridge = struct {
    caller: common.FileId = .invalid,
    synthetic: common.FileId = .invalid,
    diagnostics: [2]common.Diagnostic = undefined,

    /// 解析阶段钩子在本题中不注入 linter 诊断。
    fn parseHook(
        _: *anyopaque,
        _: *Database,
        _: common.FileId,
        _: std.mem.Allocator,
        _: *std.ArrayListUnmanaged(common.Diagnostic),
    ) PlatformError!?frontend.LintHook {
        return null;
    }

    /// 按查询文件返回对应的同规则、同文案、同调用点区间 lint 诊断。
    fn fileDiagnostics(ctx: *anyopaque, _: *Database, file: common.FileId) PlatformError![]const common.Diagnostic {
        const self: *SynthLintBridge = @ptrCast(@alignCast(ctx));
        if (common.FileId.eql(file, self.caller)) {
            self.diagnostics[0] = .{
                .id = "opencj::callsite_rule",
                .file = self.caller,
                .range = .{ .start = 0, .end = 5 },
                .severity = .warning,
                .source = .{ .linter = "opencj::callsite_rule" },
                .message = "same callsite message",
            };
            return self.diagnostics[0..1];
        }
        if (common.FileId.eql(file, self.synthetic)) {
            self.diagnostics[1] = .{
                .id = "opencj::callsite_rule",
                .file = self.synthetic,
                .range = .{ .start = 0, .end = 5 },
                .severity = .warning,
                .source = .{ .linter = "opencj::callsite_rule" },
                .message = "same callsite message",
            };
            return self.diagnostics[1..2];
        }
        return &.{};
    }

    /// 快速修复回调在去重测试中不产出方案。
    fn quickFix(_: *anyopaque, _: *Database, alloc: std.mem.Allocator, _: common.Diagnostic, _: []const u8) PlatformError![]common.QuickFix {
        return alloc.alloc(common.QuickFix, 0);
    }

    /// 文件失效回调在测试中为空操作。
    fn invalidateFile(_: *anyopaque, _: common.FileId) void {}

    /// 文件移除回调在测试中为空操作。
    fn forgetFile(_: *anyopaque, _: common.FileId) void {}

    /// 包失效回调在测试中为空操作。
    fn invalidatePackage(_: *anyopaque, _: PackageId) void {}

    /// 全量失效回调在测试中为空操作。
    fn invalidateAll(_: *anyopaque) void {}
};

test "allDiagnostics 按规则与消息内容去重跨阶段同文案诊断" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();
    var bridge_ctx: DedupLintBridge = .{};
    db.lint_bridge = .{
        .ctx = @ptrCast(&bridge_ctx),
        .parseHook = DedupLintBridge.parseHook,
        .fileDiagnostics = DedupLintBridge.fileDiagnostics,
        .quickFix = DedupLintBridge.quickFix,
        .invalidateFile = DedupLintBridge.invalidateFile,
        .forgetFile = DedupLintBridge.forgetFile,
        .invalidatePackage = DedupLintBridge.invalidatePackage,
        .invalidateAll = DedupLintBridge.invalidateAll,
    };
    const src = "let x = 1\n+ 2\n";
    const file = try db.addWorkspaceFile("/lint/dedup.cj", src, .{});
    const diags = try db.allDiagnostics(gpa, file);
    defer gpa.free(diags);
    var original_count: usize = 0;
    var variant_count: usize = 0;
    for (diags) |d| {
        if (d.id) |id| {
            if (std.mem.eql(u8, id, "opencj::style_confusing_newline")) {
                if (std.mem.eql(u8, d.message, "possibly confusing line terminator")) original_count += 1;
                if (std.mem.eql(u8, d.message, "different message")) variant_count += 1;
            }
        }
    }
    try std.testing.expectEqual(@as(usize, 1), original_count);
    try std.testing.expectEqual(@as(usize, 1), variant_count);
}

test "referencesWithKind 保留属性读写引用性质" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\class A {
        \\    mut prop p: Int64 {
        \\        get() { 1 }
        \\        set(v) {}
        \\    }
        \\}
        \\main() {
        \\    let a = A()
        \\    let r = a.p
        \\    a.p = 2
        \\    a.p += 1
        \\    r
        \\}
    ;
    const file = try db.addWorkspaceFile("/queries/refkind_prop.cj", src, .{});
    const pkg = try db.packageOfFile(file);
    const ps = try db.packageState(pkg);
    var prop_id: ?DefId = null;
    for (ps.defs) |entry| {
        if (entry.kind == .prop) {
            prop_id = entry.id;
            break;
        }
    }
    const target = prop_id orelse return error.TestUnexpectedResult;
    const uses = try db.referencesWithKind(gpa, .{ .def = target }, false);
    defer gpa.free(uses);
    var saw_read = false;
    var saw_write = false;
    var saw_read_write = false;
    for (uses) |use| switch (use.kind) {
        .read => saw_read = true,
        .write => saw_write = true,
        .read_write => saw_read_write = true,
        else => {},
    };
    try std.testing.expect(saw_read);
    try std.testing.expect(saw_write);
    try std.testing.expect(saw_read_write);
    const locs = try db.references(gpa, .{ .def = target }, false);
    defer gpa.free(locs);
    try std.testing.expect(locs.len >= 3);
}

/// 判定字节是否属于 ASCII 标识符字符。
inline fn isIdentChar(ch: u8) bool {
    return (ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or (ch >= '0' and ch <= '9') or ch == '_';
}

test "references 与 referencesWithKind 的定位集合等价" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\class A {
        \\    public func m(): Int64 { 1 }
        \\}
        \\func call(a: A): Int64 {
        \\    a.m() + a.m()
        \\}
    ;
    const file = try db.addWorkspaceFile("/queries/ref_equiv.cj", src, .{});
    const pkg = try db.packageOfFile(file);
    const ps = try db.packageState(pkg);
    var method_id: ?DefId = null;
    for (ps.defs) |entry| {
        if (entry.kind == .method) method_id = entry.id;
    }
    const target = method_id orelse return error.TestUnexpectedResult;
    const uses = try db.referencesWithKind(gpa, .{ .def = target }, true);
    defer gpa.free(uses);
    const locs = try db.references(gpa, .{ .def = target }, true);
    defer gpa.free(locs);

    var expected: std.ArrayListUnmanaged(Location) = .empty;
    defer expected.deinit(gpa);
    for (uses) |use| {
        if (expected.items.len > 0) {
            const prev = expected.items[expected.items.len - 1];
            if (common.FileId.eql(prev.file, use.file) and prev.range.start == use.range.start and prev.range.end == use.range.end) continue;
        }
        try expected.append(gpa, .{ .file = use.file, .range = use.range });
    }
    try std.testing.expectEqual(expected.items.len, locs.len);
    for (expected.items, locs) |want, got| {
        try std.testing.expect(common.FileId.eql(want.file, got.file));
        try std.testing.expectEqual(want.range.start, got.range.start);
        try std.testing.expectEqual(want.range.end, got.range.end);
    }
}

test "allDiagnostics 调用点与合成源同规则同文案 lint 诊断去重" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();
    const caller_src = "public class Caller {}\n";
    const caller = try db.addWorkspaceFile("/lint/callsite_dedup.cj", caller_src, .{});
    const product_src = "func g(): Unit { 1 }\n";
    const product_len: u32 = @intCast(product_src.len);
    const synthetic = try db.source.addExpansion(product_src, .{
        .file = caller,
        .call_range = .{ .start = 0, .end = product_len },
        .macro_name = "exp.M",
        .expansion_id = 0,
    }, .{});
    _ = try db.createFileState(synthetic);
    const fs = db.file_states.get(caller) orelse return error.InvalidFileId;
    const a = fs.expansion_arena.allocator();
    const origins = try a.dupe(expansion_mod.TokenOrigin, &.{.{
        .product_range = .{ .start = 0, .end = product_len },
        .origin_range = .{ .start = 0, .end = product_len },
    }});
    const substitutions = try a.dupe(expansion_mod.Substitution, &.{.{
        .call_range = .{ .start = 0, .end = product_len },
        .product_range = .{ .start = 0, .end = product_len },
        .status = .expanded,
        .token_origins = origins,
    }});
    const record = try a.create(expansion_mod.ExpansionRecord);
    record.* = .{
        .caller = caller,
        .caller_item = common.ItemId.fromIndex(0),
        .product_file = synthetic,
        .substitutions = substitutions,
        .product_items = &.{},
        .diagnostics = &.{},
    };
    try db.expansion_index.put(gpa, synthetic, record);

    var bridge_ctx: SynthLintBridge = .{ .caller = caller, .synthetic = synthetic };
    db.lint_bridge = .{
        .ctx = @ptrCast(&bridge_ctx),
        .parseHook = SynthLintBridge.parseHook,
        .fileDiagnostics = SynthLintBridge.fileDiagnostics,
        .quickFix = SynthLintBridge.quickFix,
        .invalidateFile = SynthLintBridge.invalidateFile,
        .forgetFile = SynthLintBridge.forgetFile,
        .invalidatePackage = SynthLintBridge.invalidatePackage,
        .invalidateAll = SynthLintBridge.invalidateAll,
    };
    const diags = try db.allDiagnostics(gpa, caller);
    defer gpa.free(diags);
    var count: usize = 0;
    for (diags) |diag| {
        if (diag.id) |id| {
            if (std.mem.eql(u8, id, "opencj::callsite_rule") and std.mem.eql(u8, diag.message, "same callsite message")) count += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), count);
}

/// 解析期 lint 桥接测试桩：解析钩子追加一条 linter 诊断，诊断查询默认返回空集；
/// 可配置在回调内重入 `parse` 或 `allDiagnostics` 以验证守卫。
const ParseLintBridge = struct {
    gpa: std.mem.Allocator = undefined,
    reenter_parse: bool = false,
    reenter_diag: bool = false,

    /// 构造指向本测试桩的桥接值。
    fn toBridge(self: *ParseLintBridge) lint_bridge_mod.Bridge {
        return .{
            .ctx = @ptrCast(self),
            .parseHook = parseHook,
            .fileDiagnostics = fileDiagnostics,
            .quickFix = quickFix,
            .invalidateFile = invalidateFile,
            .forgetFile = forgetFile,
            .invalidatePackage = invalidatePackage,
            .invalidateAll = invalidateAll,
        };
    }

    /// 解析钩子：可选地重入 `db.parse`，随后向 `out` 追加一条 linter 诊断。
    fn parseHook(
        ctx: *anyopaque,
        db: *Database,
        file: common.FileId,
        alloc: std.mem.Allocator,
        out: *std.ArrayListUnmanaged(common.Diagnostic),
    ) PlatformError!?frontend.LintHook {
        const self: *ParseLintBridge = @ptrCast(@alignCast(ctx));
        if (self.reenter_parse) _ = try db.parse(file);
        try out.append(alloc, .{
            .id = "opencj::style_confusing_newline",
            .file = file,
            .range = .{ .start = 0, .end = 5 },
            .severity = .warning,
            .source = .{ .linter = "opencj::style_confusing_newline" },
            .message = try alloc.dupe(u8, "lint parse diagnostic"),
        });
        return null;
    }

    /// 诊断查询：可选地重入同一文件的 `allDiagnostics`，默认返回空集。
    fn fileDiagnostics(ctx: *anyopaque, db: *Database, file: common.FileId) PlatformError![]const common.Diagnostic {
        const self: *ParseLintBridge = @ptrCast(@alignCast(ctx));
        if (self.reenter_diag) {
            const nested = try db.allDiagnostics(self.gpa, file);
            self.gpa.free(nested);
        }
        return &.{};
    }

    /// 快速修复回调不产出方案。
    fn quickFix(_: *anyopaque, _: *Database, alloc: std.mem.Allocator, _: common.Diagnostic, _: []const u8) PlatformError![]common.QuickFix {
        return alloc.alloc(common.QuickFix, 0);
    }

    /// 文件失效回调为空操作。
    fn invalidateFile(_: *anyopaque, _: common.FileId) void {}

    /// 文件移除回调为空操作。
    fn forgetFile(_: *anyopaque, _: common.FileId) void {}

    /// 包失效回调为空操作。
    fn invalidatePackage(_: *anyopaque, _: PackageId) void {}

    /// 全量失效回调为空操作。
    fn invalidateAll(_: *anyopaque) void {}
};

test "解析期 lint 诊断分离存储并随桥接挂载、卸载与缓存命中一致" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();
    var bridge: ParseLintBridge = .{};
    const fid = try db.addWorkspaceFile("/lint/parse_bridge_state.cj", "public class A {}\n", .{});

    // 未挂载桥接：普通解析诊断与 lint 解析诊断都为空。
    _ = try db.parse(fid);
    {
        const fs = db.file_states.get(fid) orelse return error.InvalidFileId;
        try std.testing.expectEqual(@as(usize, 0), fs.parse_diagnostics.len);
        try std.testing.expectEqual(@as(usize, 0), fs.lint_parse_diagnostics.len);
    }

    // 解析后再挂载桥接：缓存仍需补齐 lint 解析诊断。
    db.lint_bridge = bridge.toBridge();
    _ = try db.parse(fid);
    {
        const fs = db.file_states.get(fid) orelse return error.InvalidFileId;
        try std.testing.expectEqual(@as(usize, 0), fs.parse_diagnostics.len);
        try std.testing.expectEqual(@as(usize, 1), fs.lint_parse_diagnostics.len);
        try std.testing.expect(common.DiagnosticSource.eql(.{ .linter = "opencj::style_confusing_newline" }, fs.lint_parse_diagnostics[0].source));
    }

    // 同一桥接下缓存命中直接复用同一 lint 诊断切片。
    const ptr_before = db.file_states.get(fid).?.lint_parse_diagnostics.ptr;
    _ = try db.parse(fid);
    try std.testing.expectEqual(ptr_before, db.file_states.get(fid).?.lint_parse_diagnostics.ptr);

    // 聚合诊断包含解析期 lint 诊断。
    const attached_diags = try db.allDiagnostics(gpa, fid);
    defer gpa.free(attached_diags);
    var attached_lint: usize = 0;
    for (attached_diags) |d| {
        if (std.meta.activeTag(d.source) == .linter) attached_lint += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), attached_lint);

    // 卸载桥接：缓存命中路径立即清空 lint 解析诊断，普通解析诊断不受影响。
    db.lint_bridge = null;
    _ = try db.parse(fid);
    {
        const fs = db.file_states.get(fid) orelse return error.InvalidFileId;
        try std.testing.expectEqual(@as(usize, 0), fs.parse_diagnostics.len);
        try std.testing.expectEqual(@as(usize, 0), fs.lint_parse_diagnostics.len);
    }
    const detached_diags = try db.allDiagnostics(gpa, fid);
    defer gpa.free(detached_diags);
    for (detached_diags) |d| {
        try std.testing.expect(std.meta.activeTag(d.source) != .linter);
    }

    // 重新挂载后再次补齐。
    db.lint_bridge = bridge.toBridge();
    _ = try db.parse(fid);
    try std.testing.expectEqual(@as(usize, 1), db.file_states.get(fid).?.lint_parse_diagnostics.len);
}

test "parse 与 allDiagnostics 拒绝桥接回调重入同一文件" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();
    var bridge: ParseLintBridge = .{ .gpa = gpa, .reenter_parse = true };
    const fid = try db.addWorkspaceFile("/lint/parse_reentrant.cj", "public class A {}\n", .{});
    db.lint_bridge = bridge.toBridge();
    try std.testing.expectError(error.ReentrantQuery, db.parse(fid));

    bridge.reenter_parse = false;
    bridge.reenter_diag = true;
    db.lint_bridge = bridge.toBridge();
    try std.testing.expectError(error.ReentrantQuery, db.allDiagnostics(gpa, fid));
}
