// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 包级声明汇聚（`buildPackageState`）：声明登记、重导出不动点、循环依赖/别名/继承拦截、
//! 包级声明头构建、文档注释提取、内置注解校验与注解元数据派生。

const std = @import("std");
const common = @import("common");
const frontend = @import("frontend");
const ids = @import("../ids.zig");
const file_state_mod = @import("../db/FileState.zig");
const pkg_state_mod = @import("../db/PackageState.zig");
const db_mod = @import("../db/Database.zig");
const type_interner_mod = @import("../interner/TypeInterner.zig");
const when_mod = @import("../platform/When.zig");
const access_mod = @import("access.zig");
const builtin_ann = @import("../builtin/Annotations.zig");
const subtype_mod = @import("../typeck/subtype.zig");
const builtin_type_mod = @import("../typeck/builtin_type.zig");
const literal_mod = @import("../typeck/literal.zig");
const nominal_attrs_mod = @import("../nominal/Attributes.zig");
const nominal_model_mod = @import("../nominal/Model.zig");
const nominal_override_mod = @import("../nominal/Override.zig");
const nominal_completeness_mod = @import("../nominal/Completeness.zig");
const nominal_generic_mod = @import("../nominal/Generic.zig");
const diag_emitter = @import("../diag/Emitter.zig");

const AnnotationMeta = pkg_state_mod.AnnotationMeta;
const CallableHeaderSig = pkg_state_mod.CallableHeaderSig;
const CallableParamSig = pkg_state_mod.CallableParamSig;
const CallingConvention = pkg_state_mod.CallingConvention;
const Database = db_mod.Database;
const DefEntry = pkg_state_mod.DefEntry;
const DefFlags = pkg_state_mod.DefFlags;
const DefId = ids.DefId;
const DefOrigin = pkg_state_mod.DefOrigin;
const DeprecatedInfo = pkg_state_mod.DeprecatedInfo;
const ExportEntry = pkg_state_mod.ExportEntry;
const ExtendEntry = pkg_state_mod.ExtendEntry;
const ExtendMemberIface = pkg_state_mod.ExtendMemberIface;
const ExtendTargetKind = pkg_state_mod.ExtendTargetKind;
const FileQueryState = file_state_mod.FileQueryState;
const GenericBoundSig = pkg_state_mod.GenericBoundSig;
const InternedId = ids.InternedId;
const NominalHeader = pkg_state_mod.NominalHeader;
const PackageId = ids.PackageId;
const PackageState = pkg_state_mod.PackageState;
const PlatformError = file_state_mod.PlatformError;
const PrimKind = ids.PrimKind;
const SymbolKind = ids.SymbolKind;
const TypeAliasHeader = pkg_state_mod.TypeAliasHeader;
const TypeId = ids.TypeId;
const TypeInterner = type_interner_mod.TypeInterner;
const TypeListId = ids.TypeListId;
const TypeParamRef = ids.TypeParamRef;
const Visibility = ids.Visibility;

/// 类型消解环境（供 `package.zig` 与 `file.zig` 共用）。
pub const TypeResolveEnv = struct {
    db: *Database,
    pkg_state: *const PackageState,
    file: common.FileId,
    /// 当前文件显式导入符号（含具名与别名）。
    explicit_imports: *const std.AutoHashMapUnmanaged(InternedId, []const ExportEntry),
    /// 当前文件显式导入包前缀。
    explicit_pkg_imports: *const std.AutoHashMapUnmanaged(InternedId, PackageId),
    /// 当前文件通配符导入包列表（含隐式 `std.core`）。
    glob_import_pkgs: []const PackageId,
    /// 当前封闭名义类型或 `extend`（用于消解 `This`）。
    enclosing_this: ?DefId = null,
    /// 解析 `type_alias` 目标时排除别名自身，避免 `type Array = Array<Int64>` 遮蔽外层/内置类型。
    exclude_type_alias: ?DefId = null,
    /// 从外向内排列的可见泛型形参表（封闭宿主容器在前、声明自身在后；每层包含形参名与对应 `TypeParamRef`，
    /// 查找时逆序自内向外匹配）。
    type_param_scopes: []const TypeParamScope = &.{},
    /// 包构建期间用于按需求值前向引用同包 `type_alias` 的回调上下文（包外或常规查询时为 `null`）。
    local_alias_ctx: ?*anyopaque = null,
    local_alias_eval: ?*const fn (ctx: *anyopaque, def: DefId) PlatformError!TypeId = null,
};

/// 单个源文件展平后的导入信息集合（仅在 `buildPackageState` 内部使用）。
const FileImportBundle = struct {
    explicit: std.AutoHashMapUnmanaged(InternedId, []const ExportEntry) = .empty,
    explicit_pkgs: std.AutoHashMapUnmanaged(InternedId, PackageId) = .empty,
    globs: std.ArrayListUnmanaged(PackageId) = .empty,
};

/// 容器成员登记来源：调用点或合成源的一批成员。
///
/// 归属方（`owner_def`、可见性、写入哪个 `file_defs`）由调用方给出；本结构只描述成员文本与
/// 语法上下文。调用点与产物各构造一份，归属都记调用点文件。
pub const MemberSource = struct {
    /// 与 `syntax_tree` 对应的源文件。
    file: common.FileId,
    /// 成员所在的语法树；文档注释从它读取。
    syntax_tree: common.SyntaxTree,
    /// 与 `syntax_tree` 对应的 HIR 顶层项句柄。
    item_id: common.ItemId,
    /// 顶层项内的成员列表。
    members: []const common.HirItem,
};

/// 包构建阶段按需求值同包 `type_alias` 的上下文。
const LocalAliasEvalCtx = struct {
    db: *Database,
    arena: std.mem.Allocator,
    state: *PackageState,
    file_imports: *std.AutoHashMapUnmanaged(common.FileId, FileImportBundle),
    extends_buf: *std.ArrayListUnmanaged(ExtendEntry),
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
    reported_cycles: std.AutoHashMapUnmanaged(DefId, void) = .empty,
};

/// 按需求值本包内的 `type_alias` 声明（支持前向引用并接入 `db.type_alias_cache` 三色环路截断）。
fn evalLocalTypeAlias(raw_ctx: *anyopaque, def_id: DefId) PlatformError!TypeId {
    const ctx: *LocalAliasEvalCtx = @ptrCast(@alignCast(raw_ctx));
    if (ctx.state.type_alias_headers.get(def_id.idx)) |tah| return tah.target;
    if (ctx.db.type_alias_cache.get(def_id)) |st| {
        return switch (st) {
            .computed => |ty| ty,
            .computing => blk: {
                if (!ctx.reported_cycles.contains(def_id)) {
                    try ctx.reported_cycles.put(ctx.arena, def_id, {});
                    if (ctx.state.getDef(def_id.idx)) |entry| {
                        if (entry.origin) |origin| {
                            const fid = origin.fileId();
                            const lowered = try ctx.db.lower(fid);
                            const idx = origin.itemId().index();
                            const r = if (idx < lowered.lowered_items.len)
                                unwrapMacroItem(lowered.lowered_items[idx].item).range()
                            else
                                common.TextRange.zero;
                            try ctx.diags.append(ctx.arena, .{
                                .file = fid,
                                .range = r,
                                .severity = .err,
                                .source = .typeck,
                                .message = "检测到循环类型别名定义",
                            });
                        }
                    }
                }
                break :blk TypeInterner.err_ty;
            },
            .uncomputed => unreachable,
        };
    }
    const entry = ctx.state.getDef(def_id.idx) orelse return TypeInterner.err_ty;
    if (entry.kind != .type_alias) return TypeInterner.err_ty;
    const origin = entry.origin orelse return TypeInterner.err_ty;
    const fid = origin.fileId();
    const bundle = ctx.file_imports.getPtr(fid) orelse return TypeInterner.err_ty;
    const lowered = try ctx.db.lower(fid);

    try buildHeaderForDef(
        ctx.db,
        ctx.arena,
        ctx.state,
        entry.*,
        lowered,
        &bundle.explicit,
        &bundle.explicit_pkgs,
        bundle.globs.items,
        ctx.extends_buf,
        ctx.diags,
        ctx,
    );
    return if (ctx.state.type_alias_headers.get(def_id.idx)) |tah| tah.target else TypeInterner.err_ty;
}

/// 单层泛型形参查找表。
pub const TypeParamScope = struct {
    names: []const InternedId,
    refs: []const TypeParamRef,
};

/// 临时收集文件导入展开条目。
pub const FlatImport = struct {
    modifier: ?common.Modifier,
    org: ?InternedId,
    prefix: []const InternedId,
    kind: enum(u8) { single, alias, glob },
    target_name: InternedId = .invalid,
    alias_name: InternedId = .invalid,
    range: common.TextRange,
};

/// 递归展平单条 `ImportItem`（展开 `ImportKind.group` 并继承外层 `modifier` 与 `org`）。
/// 返回结果追加至调用者传入的 `out` 列表，内部 `prefix` 切片分配于 `arena`。
pub fn flattenImportItem(
    ctx: when_mod.Context,
    arena: std.mem.Allocator,
    imp: common.ImportItem,
    parent_mod: ?common.Modifier,
    parent_org: ?InternedId,
    parent_prefix: []const InternedId,
    out: *std.ArrayListUnmanaged(FlatImport),
) PlatformError!void {
    const db = ctx.db;
    if (!try when_mod.isAnnotationsActive(ctx, imp.annotations)) return;
    const eff_mod = imp.modifier orelse parent_mod;
    const eff_org = if (imp.org) |o| try db.strings.intern(o.text) else parent_org;
    const combined = try arena.alloc(InternedId, parent_prefix.len + imp.prefix.len);
    @memcpy(combined[0..parent_prefix.len], parent_prefix);
    for (imp.prefix, 0..) |seg, i| {
        combined[parent_prefix.len + i] = try db.strings.intern(seg.text);
    }

    switch (imp.kind) {
        .single => |n| {
            try out.append(arena, .{
                .modifier = eff_mod,
                .org = eff_org,
                .prefix = combined,
                .kind = .single,
                .target_name = try db.strings.intern(n.text),
                .range = imp.range,
            });
        },
        .alias => |al| {
            try out.append(arena, .{
                .modifier = eff_mod,
                .org = eff_org,
                .prefix = combined,
                .kind = .alias,
                .target_name = try db.strings.intern(al.name.text),
                .alias_name = try db.strings.intern(al.alias.text),
                .range = imp.range,
            });
        },
        .glob => {
            try out.append(arena, .{
                .modifier = eff_mod,
                .org = eff_org,
                .prefix = combined,
                .kind = .glob,
                .range = imp.range,
            });
        },
        .group => |items| {
            for (items) |sub| {
                try flattenImportItem(ctx, arena, sub, eff_mod, eff_org, combined, out);
            }
        },
    }
}

/// 在绿树中按声明字节区间定位对应 `GreenNode` 并提取其前导文档注释驻留句柄。
pub fn extractDocAtRange(
    db: *Database,
    syntax_tree: common.SyntaxTree,
    decl_range: common.TextRange,
) std.mem.Allocator.Error!?InternedId {
    const node = findGreenNodeBySpan(syntax_tree.tree.root, 0, decl_range) orelse return null;
    const cleaned = (try file_state_mod.extractLeadingDocComment(db.gpa, node)) orelse return null;
    defer db.gpa.free(cleaned);
    return try db.strings.intern(cleaned);
}

/// 在绿树中查找精确覆盖目标声明区间的非叶子声明节点。
fn findGreenNodeBySpan(
    node: *const common.GreenNode,
    offset: u32,
    target: common.TextRange,
) ?*const common.GreenNode {
    const end = offset + node.text_len;
    if (target.start < offset or target.end > end) return null;
    if (node.isLeaf()) return null;

    var cur_offset = offset;
    for (node.children()) |child| {
        const child_end = cur_offset + child.text_len;
        if (!child.isLeaf() and target.start >= cur_offset and target.end <= child_end) {
            if (findGreenNodeBySpan(child, cur_offset, target)) |found| return found;
            // 命中带前导 trivia 的声明节点（绿树节点包含前导空白与文档注释，故起止区间略宽于 HIR 有效区间）
            if (isDeclSyntaxKind(child.kind)) return child;
        }
        cur_offset = child_end;
    }
    return if (isDeclSyntaxKind(node.kind)) node else null;
}

/// 判定 CST 标签是否属于可挂载前导 `doc_comment` 的声明节点。
fn isDeclSyntaxKind(kind: common.SyntaxKind) bool {
    return switch (kind) {
        .class_decl,
        .struct_decl,
        .enum_decl,
        .interface_decl,
        .extend_decl,
        .type_alias_decl,
        .func_decl,
        .main_decl,
        .var_decl,
        .prop_decl,
        .init_decl,
        .finalizer_decl,
        .primary_ctor_decl,
        .enum_constructor,
        .macro_decl,
        .foreign_decl,
        => true,
        else => false,
    };
}

/// 包级声明汇聚入口：使用 `db.gpa` 分配并构建 `*PackageState`（包含全部包级声明头、重导出不动点与扩展目录），
/// 返回指针所有权移交 `Database` 托管。
pub fn buildPackageState(db: *Database, pkg: PackageId) PlatformError!*PackageState {
    const pkg_info = db.pkg_interner.tryGetPackage(pkg) orelse return error.InvalidPackageId;
    {
        var guard_it = db.file_states.valueIterator();
        while (guard_it.next()) |fs_ptr| {
            const fs = fs_ptr.*;
            if (fs.residence != .symbol_only) continue;
            const snap = fs.snapshot orelse return error.FileCompacted;
            if (snap.pkg == pkg) return error.FileCompacted;
        }
    }
    const next_gen: u32 = (db.pkg_generations.get(pkg) orelse 0) + 1;
    try db.pkg_generations.put(db.gpa, pkg, next_gen);

    const state = try db.gpa.create(PackageState);
    errdefer db.gpa.destroy(state);
    state.* = .{
        .pkg_id = pkg,
        .module_id = pkg_info.module_id,
        .pkg_vis = .public,
        .generation = next_gen,
        .arena = .init(db.gpa),
    };
    errdefer state.deinit();

    const a = state.arena.allocator();

    // 1. 校验归属当前包的全部非合成源文件都已完成展开。展开由写路径推进（`addWorkspaceFile`/
    //    `addExternalFile`/`updateFile`/`gcTypes`），读路径不再隐式展开；未准备好说明调用方绕过了
    //    写入口。合成源本身是展开产物，不再参与展开推进。
    {
        var pre_it = db.source.iterator();
        while (pre_it.next()) |entry| {
            if (db.source.expansionOrigin(entry.id) != null) continue;
            if (db.isPreloadViewFile(entry.id)) continue;
            const f_pkg = try db.packageOfFile(entry.id);
            if (f_pkg != pkg) continue;
            const fstate = db.file_states.get(entry.id) orelse return error.InvalidFileId;
            if (fstate.expanded_version == null) return error.ExpansionNotPrepared;
        }
    }

    var pkg_files: std.ArrayListUnmanaged(common.FileId) = .empty;
    var it = db.source.iterator();
    while (it.next()) |entry| {
        if (db.isPreloadViewFile(entry.id)) continue;
        const f_pkg = try db.packageOfFile(entry.id);
        if (f_pkg == pkg) {
            try pkg_files.append(a, entry.id);
        }
    }
    state.files = try pkg_files.toOwnedSlice(a);

    var diags: std.ArrayListUnmanaged(common.Diagnostic) = .empty;
    var defs_buf: std.ArrayListUnmanaged(DefEntry) = .empty;
    var top_export_lists: std.AutoHashMapUnmanaged(InternedId, std.ArrayListUnmanaged(ExportEntry)) = .empty;
    var enum_ctor_lists: std.AutoHashMapUnmanaged(InternedId, std.ArrayListUnmanaged(DefId)) = .empty;
    var member_owner_lists: std.AutoHashMapUnmanaged(InternedId, std.ArrayListUnmanaged(DefId)) = .empty;

    // `module_scope == .std_only` 的内置注解（`@ConstSafe`）按模块根名判定，全包共用一次结果
    const in_std_module = pkg_info.segments.len > 0 and
        std.mem.eql(u8, db.strings.get(pkg_info.segments[0]), "std");

    // 2. 校验包声明头一致性并登记全部顶层与容器成员 DefId
    var header_vis_seen: ?Visibility = null;
    var header_macro_seen: ?bool = null;

    for (state.files) |fid| {
        // 合成源在第二遍按产物整体替换登记，避免与调用点项重复。
        if (db.source.expansionOrigin(fid) != null) continue;
        const lowered = try db.lower(fid);
        const st = try db.parse(fid);
        const fstate = db.file_states.get(fid) orelse return error.InvalidFileId;
        const file_obj = db.source.get(fid) orelse return error.InvalidFileId;
        const is_header_file = file_obj.extra.typ == .Header;

        if (lowered.hir_file.package) |ph| {
            const mod_vis = if (ph.modifier) |m| Visibility.fromModifiers(&.{m}, .public) else .public;
            if (pkg_info.parent == null and mod_vis != .public) {
                try diags.append(a, .{
                    .file = fid,
                    .range = ph.range,
                    .severity = .err,
                    .source = .name_res,
                    .message = "根包声明不允许使用 internal 或 protected 修饰符",
                });
            }
            if (header_vis_seen) |prev_v| {
                if (prev_v != mod_vis) {
                    try diags.append(a, .{
                        .file = fid,
                        .range = ph.range,
                        .severity = .err,
                        .source = .name_res,
                        .message = "同一包不同源文件的 package 可见性修饰符不一致",
                    });
                }
            } else {
                header_vis_seen = mod_vis;
                state.pkg_vis = mod_vis;
            }
            if (header_macro_seen) |prev_m| {
                if (prev_m != ph.is_macro) {
                    try diags.append(a, .{
                        .file = fid,
                        .range = ph.range,
                        .severity = .err,
                        .source = .name_res,
                        .message = "同一包不同源文件的 macro package 声明不一致",
                    });
                }
            } else {
                header_macro_seen = ph.is_macro;
                state.is_macro_pkg = ph.is_macro;
            }
        }

        // 2a. 内置注解预校验：位置、实参个数、模块范围与重复；先于登记发射，诊断区间取自注解本身
        try validateFileAnnotations(db, a, fid, lowered, in_std_module, &diags);

        var file_def_list: std.ArrayListUnmanaged(DefId) = .empty;
        for (lowered.hir_file.items, 0..) |*item, item_idx| {
            // 已被成功产物替换的项不再登记自身（含 `.macro_expand.wrapped`）：编译器在
            // `ReplaceDecls` 里先 `erase` 宏调用节点再 `insert` 产物声明
            // （`src/Macro/MacroExpansion.cpp:232-249`），产物项在 2b 步统一登记。
            if (expansionReplacesItem(fstate, item_idx)) continue;
            try registerTopItem(
                db,
                a,
                state,
                fid,
                st,
                common.ItemId.fromIndex(@intCast(item_idx)),
                item,
                false,
                is_header_file,
                &defs_buf,
                &file_def_list,
                &top_export_lists,
                &enum_ctor_lists,
                &member_owner_lists,
            );
        }
        try state.file_defs.put(a, fid, try file_def_list.toOwnedSlice(a));
    }

    // 2b. 产物项整体替换调用点声明：逐个产物项按调用点文件归属登记。
    for (state.files) |fid| {
        if (db.source.expansionOrigin(fid) == null) continue;
        try registerExpansionProducts(db, a, state, fid, &defs_buf, &top_export_lists, &enum_ctor_lists, &member_owner_lists);
    }

    // 2c. 宏语义校验：宏声明必须在宏包；宏定义与宏调用不能位于同一包。
    try checkPackageMacros(db, a, state, &diags);

    state.defs = defs_buf.items;

    // 先写入本包顶层声明映射（供后续导入解析与头部消解使用）
    {
        var exp_it = top_export_lists.iterator();
        while (exp_it.next()) |kv| {
            try state.top_exports.put(a, kv.key_ptr.*, kv.value_ptr.items);
        }
    }

    // 3. 收集依赖包与非私有重导出（单轮 + 环路检测）
    var deps_set: std.AutoHashMapUnmanaged(PackageId, void) = .empty;
    var deps_list: std.ArrayListUnmanaged(PackageId) = .empty;

    // 隐式 `std.core` 预导入同样是本包的直接依赖，引导包被源码包替换时下游包随之失效
    if (db.config.target.implicit_prelude) {
        if (db.types.known.std_core_pkg) |core_pkg| {
            if (core_pkg != pkg) {
                try deps_set.put(a, core_pkg, {});
                try deps_list.append(a, core_pkg);
            }
        }
    }

    // 暂存每个文件展平后的导入表，供步骤 4 消解包级声明头使用
    var file_imports: std.AutoHashMapUnmanaged(common.FileId, FileImportBundle) = .empty;

    // 标记当前包正在构建中，阻断相互循环 import 并允许本包声明头查询当前状态
    try db.building_pkgs.put(db.gpa, pkg, {});
    defer _ = db.building_pkgs.remove(pkg);
    try db.building_pkg_states.put(db.gpa, pkg, state);
    defer _ = db.building_pkg_states.remove(pkg);

    for (state.files) |fid| {
        const lowered = try db.lower(fid);
        var bundle: FileImportBundle = .{};
        if (db.config.target.implicit_prelude) {
            if (db.types.known.std_core_pkg) |core_pkg| {
                if (core_pkg != pkg) try bundle.globs.append(a, core_pkg);
            }
        }

        var flat_imps: std.ArrayListUnmanaged(FlatImport) = .empty;
        for (lowered.hir_file.imports) |imp| {
            try flattenImportItem(.{ .db = db, .file = fid, .arena = a }, a, imp, null, null, &.{}, &flat_imps);
        }

        var explicit_acc: std.AutoHashMapUnmanaged(InternedId, std.ArrayListUnmanaged(ExportEntry)) = .empty;

        for (flat_imps.items) |fi| {
            const imp_vis = if (fi.modifier) |m| Visibility.fromModifiers(&.{m}, .private) else .private;
            const is_reexport = imp_vis != .private;

            // 尝试解析导入目标为“包名”或“包.成员”
            const full_segs = if (fi.kind == .glob)
                fi.prefix
            else blk: {
                const tmp = try a.alloc(InternedId, fi.prefix.len + 1);
                @memcpy(tmp[0..fi.prefix.len], fi.prefix);
                tmp[fi.prefix.len] = fi.target_name;
                break :blk tmp;
            };

            const as_pkg_opt = resolveImportPackage(db, fi.org, full_segs);
            const parent_pkg_opt = if (fi.prefix.len > 0) resolveImportPackage(db, fi.org, fi.prefix) else null;

            if (fi.kind == .glob) {
                if (as_pkg_opt) |tgt_pkg| {
                    if (tgt_pkg == pkg) {
                        try diags.append(a, .{
                            .file = fid,
                            .range = fi.range,
                            .severity = .err,
                            .source = .name_res,
                            .message = "禁止使用 import 导入当前包自身",
                        });
                        continue;
                    }
                    if (!deps_set.contains(tgt_pkg)) {
                        try deps_set.put(a, tgt_pkg, {});
                        try deps_list.append(a, tgt_pkg);
                    }
                    if (db.building_pkgs.contains(tgt_pkg)) {
                        try diags.append(a, .{
                            .file = fid,
                            .range = fi.range,
                            .severity = .err,
                            .source = .name_res,
                            .message = "检测到包间循环 import 依赖",
                        });
                        continue;
                    }
                    const tgt_state = db.packageState(tgt_pkg) catch |err| switch (err) {
                        error.FileCompacted => return err,
                        else => continue,
                    };
                    if (!access_mod.canImportPackage(&db.pkg_interner, pkg, tgt_pkg, tgt_state.pkg_vis)) {
                        try diags.append(a, .{
                            .file = fid,
                            .range = fi.range,
                            .severity = .err,
                            .source = .name_res,
                            .message = "目标包访问级别不足，无法导入",
                        });
                        continue;
                    }
                    try bundle.globs.append(a, tgt_pkg);

                    // 重导出通配符成员（仅导出可见性不低于导入修饰符且未被当前包声明遮蔽的符号）
                    if (is_reexport) {
                        const rel = db.pkg_interner.relation(pkg, tgt_pkg);
                        var te_it = tgt_state.top_exports.iterator();
                        while (te_it.next()) |kv| {
                            for (kv.value_ptr.*) |entry| {
                                if (!access_mod.isVisibleInRelation(entry.vis, rel)) continue;
                                if (!imp_vis.isNoMoreOpenThan(entry.vis)) continue;
                                const gop = try top_export_lists.getOrPut(a, kv.key_ptr.*);
                                if (!gop.found_existing) gop.value_ptr.* = .empty;
                                var exists = false;
                                for (gop.value_ptr.items) |prev| {
                                    if (DefId.eql(prev.def, entry.def)) {
                                        exists = true;
                                        break;
                                    }
                                }
                                if (exists) continue;
                                try gop.value_ptr.append(a, .{
                                    .def = entry.def,
                                    .exported_name = kv.key_ptr.*,
                                    .vis = imp_vis,
                                    .is_reexport = true,
                                    .source_file = fid,
                                });
                            }
                        }
                    }
                } else {
                    try diags.append(a, .{
                        .file = fid,
                        .range = fi.range,
                        .severity = .err,
                        .source = .name_res,
                        .message = "找不到要导入的包",
                    });
                }
                continue;
            }

            // 单导入或别名导入：优先匹配包成员，其次匹配子包本身
            const bind_name = if (fi.kind == .alias) fi.alias_name else fi.target_name;
            var resolved_member = false;
            var import_diag_emitted = false;
            // 当前包前缀命中时，完整路径若指向当前包的子包则按包导入处理
            const member_pkg: ?PackageId = if (parent_pkg_opt) |tgt_pkg| blk: {
                if (tgt_pkg != pkg) break :blk tgt_pkg;
                if (as_pkg_opt) |sub_pkg| {
                    if (sub_pkg != pkg) break :blk null;
                }
                try diags.append(a, .{
                    .file = fid,
                    .range = fi.range,
                    .severity = .err,
                    .source = .name_res,
                    .message = "禁止使用 import 导入当前包中的成员",
                });
                continue;
            } else null;
            if (member_pkg) |tgt_pkg| {
                if (!deps_set.contains(tgt_pkg)) {
                    try deps_set.put(a, tgt_pkg, {});
                    try deps_list.append(a, tgt_pkg);
                }
                if (db.building_pkgs.contains(tgt_pkg)) {
                    try diags.append(a, .{
                        .file = fid,
                        .range = fi.range,
                        .severity = .err,
                        .source = .name_res,
                        .message = "检测到包间循环 import 依赖",
                    });
                    continue;
                }
                if (db.packageState(tgt_pkg)) |tgt_state| {
                    if (access_mod.canImportPackage(&db.pkg_interner, pkg, tgt_pkg, tgt_state.pkg_vis)) {
                        const rel = db.pkg_interner.relation(pkg, tgt_pkg);
                        const entries = tgt_state.lookupTop(fi.target_name);
                        if (entries.len > 0) {
                            var visible_count: usize = 0;
                            var reexport_ok_count: usize = 0;
                            for (entries) |entry| {
                                if (!access_mod.isVisibleInRelation(entry.vis, rel)) continue;
                                visible_count += 1;
                                const gop = try explicit_acc.getOrPut(a, bind_name);
                                if (!gop.found_existing) gop.value_ptr.* = .empty;
                                try gop.value_ptr.append(a, .{
                                    .def = entry.def,
                                    .exported_name = bind_name,
                                    .vis = imp_vis,
                                    .is_reexport = is_reexport,
                                    .source_file = fid,
                                });
                                if (is_reexport and imp_vis.isNoMoreOpenThan(entry.vis)) {
                                    reexport_ok_count += 1;
                                    const tgop = try top_export_lists.getOrPut(a, bind_name);
                                    if (!tgop.found_existing) tgop.value_ptr.* = .empty;
                                    try tgop.value_ptr.append(a, .{
                                        .def = entry.def,
                                        .exported_name = bind_name,
                                        .vis = imp_vis,
                                        .is_reexport = true,
                                        .source_file = fid,
                                    });
                                }
                            }
                            if (visible_count > 0) {
                                resolved_member = true;
                                if (is_reexport and reexport_ok_count == 0) {
                                    try diags.append(a, .{
                                        .file = fid,
                                        .range = fi.range,
                                        .severity = .err,
                                        .source = .name_res,
                                        .message = "重导出可见性高于被导入符号的可见性",
                                    });
                                }
                            } else if (as_pkg_opt == null) {
                                resolved_member = true;
                                try diags.append(a, .{
                                    .file = fid,
                                    .range = fi.range,
                                    .severity = .err,
                                    .source = .name_res,
                                    .message = "导入的符号在当前包不可访问",
                                });
                            }
                        }
                    } else if (as_pkg_opt == null) {
                        import_diag_emitted = true;
                        try diags.append(a, .{
                            .file = fid,
                            .range = fi.range,
                            .severity = .err,
                            .source = .name_res,
                            .message = "目标包访问级别不足，无法导入",
                        });
                    }
                } else |err| switch (err) {
                    error.FileCompacted => return err,
                    else => {},
                }
            }

            if (!resolved_member) {
                if (as_pkg_opt) |imp_pkg| {
                    if (imp_pkg == pkg) {
                        try diags.append(a, .{
                            .file = fid,
                            .range = fi.range,
                            .severity = .err,
                            .source = .name_res,
                            .message = "禁止使用 import 导入当前包自身",
                        });
                        continue;
                    }
                    if (is_reexport) {
                        try diags.append(a, .{
                            .file = fid,
                            .range = fi.range,
                            .severity = .err,
                            .source = .name_res,
                            .message = "不允许使用 public、protected 或 internal 重导出包名本身",
                        });
                    }
                    if (!deps_set.contains(imp_pkg)) {
                        try deps_set.put(a, imp_pkg, {});
                        try deps_list.append(a, imp_pkg);
                    }
                    if (db.building_pkgs.contains(imp_pkg)) {
                        try diags.append(a, .{
                            .file = fid,
                            .range = fi.range,
                            .severity = .err,
                            .source = .name_res,
                            .message = "检测到包间循环 import 依赖",
                        });
                        continue;
                    }
                    if (db.packageState(imp_pkg)) |imp_state| {
                        if (!access_mod.canImportPackage(&db.pkg_interner, pkg, imp_pkg, imp_state.pkg_vis)) {
                            try diags.append(a, .{
                                .file = fid,
                                .range = fi.range,
                                .severity = .err,
                                .source = .name_res,
                                .message = "目标包访问级别不足，无法导入",
                            });
                            continue;
                        }
                    } else |err| switch (err) {
                        error.FileCompacted => return err,
                        else => {},
                    }
                    try bundle.explicit_pkgs.put(a, bind_name, imp_pkg);
                } else if (!import_diag_emitted) {
                    try diags.append(a, .{
                        .file = fid,
                        .range = fi.range,
                        .severity = .err,
                        .source = .name_res,
                        .message = "找不到要导入的包或符号",
                    });
                }
            }
        }

        var ex_it = explicit_acc.iterator();
        while (ex_it.next()) |kv| {
            try bundle.explicit.put(a, kv.key_ptr.*, kv.value_ptr.items);
        }
        try file_imports.put(a, fid, bundle);
    }

    // 汇总各文件导入的枚举类型构造器：与编译器 `BuildImportedEnumConstructorMap` 一致，包内任一文件导入的枚举
    // 其构造器对整个包可见（显式导入枚举类型或通配符导入含枚举构造器的包）。
    {
        var imported_acc: std.AutoHashMapUnmanaged(InternedId, std.ArrayListUnmanaged(DefId)) = .empty;
        defer {
            var acc_it = imported_acc.valueIterator();
            while (acc_it.next()) |ctor_list| ctor_list.deinit(a);
            imported_acc.deinit(a);
        }
        var bundle_it = file_imports.valueIterator();
        while (bundle_it.next()) |bundle| {
            var exp_it = bundle.explicit.valueIterator();
            while (exp_it.next()) |entries| {
                for (entries.*) |exp| {
                    const enum_def = (try db.enumDeclOf(exp.def)) orelse continue;
                    const enum_entry = db.getDef(enum_def) catch |err| switch (err) {
                        error.FileCompacted => return err,
                        else => continue,
                    };
                    for (enum_entry.members) |m_def| {
                        const me = db.getDef(m_def) catch |err| switch (err) {
                            error.FileCompacted => return err,
                            else => continue,
                        };
                        if (me.kind != .enum_variant) continue;
                        try appendImportedEnumCtor(a, &imported_acc, me.name, m_def);
                    }
                }
            }
            for (bundle.globs.items) |gp| {
                const gp_state = db.packageState(gp) catch |err| switch (err) {
                    error.FileCompacted => return err,
                    else => continue,
                };
                var ctor_it = gp_state.enum_ctors.iterator();
                while (ctor_it.next()) |kv| {
                    for (kv.value_ptr.*) |ctor_def| {
                        try appendImportedEnumCtor(a, &imported_acc, kv.key_ptr.*, ctor_def);
                    }
                }
            }
        }
        var imported_it = imported_acc.iterator();
        while (imported_it.next()) |kv| {
            try state.imported_enum_ctors.put(a, kv.key_ptr.*, try a.dupe(DefId, kv.value_ptr.items));
        }
    }

    // 写回合并重导出后的顶层符号表、枚举构造器表与成员反向索引
    {
        var exp_it = top_export_lists.iterator();
        while (exp_it.next()) |kv| {
            try state.top_exports.put(a, kv.key_ptr.*, kv.value_ptr.items);
        }
        var ec_it = enum_ctor_lists.iterator();
        while (ec_it.next()) |kv| {
            try state.enum_ctors.put(a, kv.key_ptr.*, kv.value_ptr.items);
        }
        var mo_it = member_owner_lists.iterator();
        while (mo_it.next()) |kv| {
            try state.member_to_owners.put(a, kv.key_ptr.*, kv.value_ptr.items);
        }
    }
    state.direct_deps = try deps_list.toOwnedSlice(a);

    // 4. 先按需求值本包全部 type_alias 头（支持任意前向引用并接入三色缓存拦截循环别名），再消解其余声明头
    var extends_buf: std.ArrayListUnmanaged(ExtendEntry) = .empty;
    var alias_ctx: LocalAliasEvalCtx = .{
        .db = db,
        .arena = a,
        .state = state,
        .file_imports = &file_imports,
        .extends_buf = &extends_buf,
        .diags = &diags,
    };
    for (state.defs) |entry| {
        if (entry.kind != .type_alias) continue;
        _ = try evalLocalTypeAlias(&alias_ctx, entry.id);
    }
    for (state.defs) |entry| {
        if (entry.kind == .type_alias) continue;
        const origin = entry.origin orelse continue;
        const fid = origin.fileId();
        const bundle = file_imports.getPtr(fid) orelse continue;
        const lowered = try db.lower(fid);

        try buildHeaderForDef(
            db,
            a,
            state,
            entry,
            lowered,
            &bundle.explicit,
            &bundle.explicit_pkgs,
            bundle.globs.items,
            &extends_buf,
            &diags,
            null,
        );
    }

    state.extends = try extends_buf.toOwnedSlice(a);
    try capExtendMemberVisibility(db, state.extends, defs_buf.items);

    // 4a. 校验包顶层同名重定义（函数与宏允许重载）
    try validateTopLevelRedefinitions(db, a, state, &diags);
    try validateTopLevelOverloads(db, a, state, &diags);
    try validateExtendMutModifiers(db, a, state, &diags);
    try validateExtendInterfaces(db, a, state, &diags);
    try validateExtendInterfaceDefaultConflicts(db, a, state, &diags);
    try validateCrossPackageExtendDefaultConflicts(db, a, state, &file_imports, &diags);
    try validateExtendInterfaceImplementations(db, a, state, &diags);

    // 5. 校验本包名义类型的继承合法性与循环继承
    try validateNominalInheritance(db, a, state, &diags);
    try validateConstInitRequirements(db, a, state, &diags);

    // 5a. eager 构建包内名义成员模型并执行覆写、实现完整性与泛型约束检查
    try nominal_model_mod.buildPackageModels(db, state, &diags);
    try nominal_override_mod.checkPackageOverrides(db, state, &diags);
    try nominal_completeness_mod.checkPackageCompleteness(db, state, &diags);
    try nominal_generic_mod.checkPackageGenerics(db, state, &diags);

    // 5b. 校验 `@C` 结构体、`@Annotation` 类、`@C` 函数与 `@Intrinsic` 声明的编译标记约束
    try validateCStructDeclarations(db, a, state, &diags);
    try validateCFuncDeclarations(db, a, state, &diags);
    try validateForeignFunctionSignatures(db, a, state, &diags);
    try validateMiscDeclarationRules(db, a, state, &diags);
    try validateInterfaceMemberCompatibility(db, a, state, &diags);
    try validateMultiBaseCompatibility(db, a, state, &diags);
    try validateInheritedMemberKindConflicts(db, a, state, &diags);
    try validateAnnotationClassDeclarations(db, a, state, &diags);
    try validateIntrinsicDeclarations(db, a, state, &diags);

    state.diagnostics = try diags.toOwnedSlice(a);

    // 将本包依赖登记到 Database 反向依赖图
    for (state.direct_deps) |dep_pkg| {
        try db.registerReversePkgDep(dep_pkg, pkg);
    }
    return state;
}

/// 取顶层声明项的宏声明名字；声明不是宏时返回 `null`。
///
/// 声明位置上的宏调用（`.macro_expand`）在登记时被透明，这里同样穿透，使「宏声明必须在宏包」
/// 与「同包宏名集合」不会漏掉被宏调用包裹的宏声明。
///
/// 指针内存约定：返回值是纯值结构，名字文本借用自 `item` 所属 `LoweredFile`。
pub fn macroDeclName(item: *const common.HirItem) ?common.Name {
    return switch (unwrapMacroItem(item).*) {
        .macro_ => |mc| mc.name,
        else => null,
    };
}

/// 收集包内全部顶层 `macro` 声明的名字集合，供「宏定义与宏调用同包」判定。
///
/// 与编译器的 `CollectMacros` 口径一致：只看本包源文件里活跃（未注解过滤）的顶层 `macro` 项，
/// 不收集展开产物里的声明（产物在宏展开前并不存在）；比较使用单段名字（`GetFullName()`）。
///
/// 指针内存约定：返回值是 `alloc` 分配的字符串表，调用方负责 `deinit(alloc)`；键切片借用各文件的
/// `LoweredFile`（位于对应 `FileQueryState.ast_hir_arena`）或符号态文件的快照 arena，随文件内容变更、
/// `restoreFile` 或文件移除失效，调用方不得跨这些事件持有返回表。
pub fn collectPackageMacroNames(
    db: *Database,
    alloc: std.mem.Allocator,
    pkg: PackageId,
) PlatformError!std.StringHashMapUnmanaged(void) {
    var names: std.StringHashMapUnmanaged(void) = .empty;
    errdefer names.deinit(alloc);
    var it = db.source.iterator();
    while (it.next()) |entry| {
        if (db.source.expansionOrigin(entry.id) != null) continue;
        if (db.isPreloadViewFile(entry.id)) continue;
        if ((try db.packageOfFile(entry.id)) != pkg) continue;
        if (db.file_states.get(entry.id)) |fs| {
            if (fs.residence == .symbol_only) {
                const snap = fs.snapshot orelse return error.FileCompacted;
                for (snap.macro_names) |name| try names.put(alloc, name, {});
                continue;
            }
        }
        const lowered = try db.lower(entry.id);
        for (lowered.hir_file.items) |*item| {
            const name = macroDeclName(item) orelse continue;
            if (!try when_mod.isItemActive(.{ .db = db, .file = entry.id, .arena = alloc }, item)) continue;
            try names.put(alloc, name.text, {});
        }
    }
    return names;
}

/// 收集包 `pkg` 内所有活跃顶层 `@Annotation` 类的类名，供宏展开前的自定义注解消歧使用。
///
/// 指针内存约定：返回值是 `alloc` 分配的字符串表，调用方负责 `deinit(alloc)`；键切片借用各文件的
/// `LoweredFile`（位于对应 `FileQueryState.ast_hir_arena`）或符号态文件的快照 arena，随文件内容变更、
/// `restoreFile` 或文件移除失效，调用方不得跨这些事件持有返回表。
pub fn collectPackageAnnotationNames(
    db: *Database,
    alloc: std.mem.Allocator,
    pkg: PackageId,
) PlatformError!std.StringHashMapUnmanaged(void) {
    var names: std.StringHashMapUnmanaged(void) = .empty;
    errdefer names.deinit(alloc);
    var alias_targets: std.ArrayListUnmanaged(struct { name: []const u8, target: []const u8 }) = .empty;
    defer alias_targets.deinit(alloc);
    var it = db.source.iterator();
    while (it.next()) |entry| {
        if (db.source.expansionOrigin(entry.id) != null) continue;
        if (db.isPreloadViewFile(entry.id)) continue;
        if ((try db.packageOfFile(entry.id)) != pkg) continue;
        if (db.file_states.get(entry.id)) |fs| {
            if (fs.residence == .symbol_only) {
                const snap = fs.snapshot orelse return error.FileCompacted;
                for (snap.annotation_names) |name| try names.put(alloc, name, {});
                for (snap.annotation_alias_targets) |alias| {
                    try alias_targets.append(alloc, .{ .name = alias.name, .target = alias.target });
                }
                continue;
            }
        }
        const lowered = try db.lower(entry.id);
        for (lowered.hir_file.items) |*item| {
            if (!try when_mod.isItemActive(.{ .db = db, .file = entry.id, .arena = alloc }, item)) continue;
            const unwrapped = unwrapMacroItem(item);
            if (unwrapped.* == .class) {
                const cls = unwrapped.class;
                var has_annotation = false;
                for (cls.annotations) |anno| {
                    if (anno.builtin == .annotation) {
                        has_annotation = true;
                        break;
                    }
                }
                if (has_annotation) try names.put(alloc, cls.name.text, {});
            } else if (unwrapped.* == .type_alias) {
                const ta = unwrapped.type_alias;
                if (ta.target.* == .path and ta.target.path.segments.len != 0) {
                    const last = ta.target.path.segments[ta.target.path.segments.len - 1];
                    try alias_targets.append(alloc, .{ .name = ta.name.text, .target = last.name.text });
                }
            }
        }
    }
    // 类型别名链指向 `@Annotation` 类时同样按自定义注解类处理（`type AA = A`）。
    var changed = true;
    while (changed) {
        changed = false;
        for (alias_targets.items) |alias| {
            if (names.contains(alias.name)) continue;
            if (names.contains(alias.target)) {
                try names.put(alloc, alias.name, {});
                changed = true;
            }
        }
    }
    return names;
}

/// 发射宏语义的两类包级诊断。
///
/// 1. 宏声明必须在宏包：文件所属包不是 `macro package` 时，每个顶层 `macro` 声明报一次
///    （`src/Parse/ParseMacro.cpp:217-226`）。默认包（无包声明）同样属于「不是宏包」。
/// 2. 宏定义与宏调用不能位于同一包：把本包宏定义名集合与每个调用的全名逐个比较，命中即报
///    （`src/Macro/MacroExpansion.cpp:37-52`）。只比较单段调用名：与本包宏声明同包时编译器拿到的
///    `GetFullName()` 就是裸标识符。
///
/// 这里是这两类诊断的唯一发射点：展开阶段（`ensureExpansions`）与名称解析（`resolveFile`）都只
/// 记录判定结果，不重复报错。
fn checkPackageMacros(
    db: *Database,
    a: std.mem.Allocator,
    state: *const PackageState,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
) PlatformError!void {
    var names = try collectPackageMacroNames(db, a, state.pkg_id);
    defer names.deinit(a);

    for (state.files) |fid| {
        if (db.source.expansionOrigin(fid) != null) continue;
        const lowered = try db.lower(fid);
        if (!state.is_macro_pkg) {
            for (lowered.hir_file.items) |*item| {
                const name = macroDeclName(item) orelse continue;
                if (!try when_mod.isItemActive(.{ .db = db, .file = fid, .arena = a }, item)) continue;
                try diags.append(a, .{
                    .id = "sema_macro_outside_macro_pkg",
                    .file = fid,
                    .range = name.range,
                    .severity = .err,
                    .source = .name_res,
                    .message = "宏声明必须定义在宏包中",
                });
            }
        } else {
            // 宏包内不允许声明非宏的 public 顶层符号。
            for (lowered.hir_file.items) |*item| {
                if (item.* == .macro_ or item.* == .macro_expand) continue;
                if (!try when_mod.isItemActive(.{ .db = db, .file = fid, .arena = a }, item)) continue;
                const mods: []const common.Modifier = switch (item.*) {
                    .func => |f| f.modifiers,
                    .class => |c| c.modifiers,
                    .struct_ => |s| s.modifiers,
                    .enum_ => |e| e.modifiers,
                    .interface => |i| i.modifiers,
                    .type_alias => |t| t.modifiers,
                    .binding => |b| b.modifiers,
                    else => &.{},
                };
                if (std.mem.indexOfScalar(common.Modifier, mods, .public) != null) {
                    try diags.append(a, .{
                        .id = "sema_macro_public_decl_in_macro_pkg",
                        .file = fid,
                        .range = item.range(),
                        .severity = .err,
                        .source = .name_res,
                        .message = "宏包中不允许声明非宏的 public 顶层符号",
                    });
                }
            }
        }

        if (names.count() == 0) continue;
        // 只消费展开阶段已按 @When 过滤并解析过的调用表，避免对非活跃子树里的同包宏调用误报。
        const fs = db.file_states.get(fid) orelse continue;
        for (fs.macro_calls) |call| {
            if (call.result != .same_package) continue;
            try diags.append(a, .{
                .file = fid,
                .range = call.name_range,
                .severity = .err,
                .source = .name_res,
                .message = "宏定义与宏调用不能位于同一包",
            });
        }
    }
}

/// 尝试将导入路径解析为已知工作区包或预编译索引包 `PackageId`。
/// 将导入枚举类型的单个构造器去重追加到包级导入构造器累加表。
fn appendImportedEnumCtor(
    a: std.mem.Allocator,
    acc: *std.AutoHashMapUnmanaged(InternedId, std.ArrayListUnmanaged(DefId)),
    name: InternedId,
    ctor_def: DefId,
) std.mem.Allocator.Error!void {
    const gop = try acc.getOrPut(a, name);
    if (!gop.found_existing) gop.value_ptr.* = .empty;
    for (gop.value_ptr.items) |existing| {
        if (DefId.eql(existing, ctor_def)) return;
    }
    try gop.value_ptr.append(a, ctor_def);
}

pub fn resolveImportPackage(
    db: *Database,
    org: ?InternedId,
    segments: []const InternedId,
) ?PackageId {
    if (segments.len == 0) return null;
    if (db.pkg_interner.lookupPackage(org, segments)) |existing| {
        if (db.packages.contains(existing)) return existing;
        if (db.config.preload_provider) |prov| {
            if (prov.vtable.hasPackage(prov.ptr, db, existing)) return existing;
        }
        // 检查是否存在工作区文件归属该包
        var it = db.source.iterator();
        while (it.next()) |item| {
            const fp = db.packageOfFile(item.id) catch continue;
            if (fp == existing) return existing;
        }
    }
    // 尝试向预编译索引查询未驻留路径
    if (db.config.preload_provider) |prov| {
        const cand = db.pkg_interner.internPackage(org, segments) catch return null;
        if (prov.vtable.hasPackage(prov.ptr, db, cand)) return cand;
    }
    return null;
}

/// 判定顶层项是否已被成功产物整体替换：有合成源且替换表非空。
///
/// `substitutions` 为空说明本组没有任何根完成替换（全部失败或未支持），此时调用点声明必须
/// 照常登记，否则声明会凭空消失。
fn expansionReplacesItem(fs: *const FileQueryState, item_idx: usize) bool {
    if (item_idx >= fs.expansions.len) return false;
    const record = fs.expansions[item_idx] orelse return false;
    if (!record.replaces) return false;
    if (common.FileId.eql(record.product_file, common.FileId.invalid)) return false;
    return record.substitutions.len != 0;
}

/// 把本次新增的声明改为归属 `attribute` 文件：改 `source_file`、改导出条目的来源、写入归属文件的声明表。
fn attributeNewDefs(
    a: std.mem.Allocator,
    defs_buf: *std.ArrayListUnmanaged(DefEntry),
    defs_before: usize,
    new_ids: []const DefId,
    attribute: common.FileId,
    file_defs: *std.ArrayListUnmanaged(DefId),
    top_exports: *std.AutoHashMapUnmanaged(InternedId, std.ArrayListUnmanaged(ExportEntry)),
) std.mem.Allocator.Error!void {
    var index = defs_before;
    while (index < defs_buf.items.len) : (index += 1) defs_buf.items[index].source_file = attribute;
    for (new_ids) |id| {
        if (id.idx < defs_buf.items.len) {
            const name = defs_buf.items[id.idx].name;
            if (top_exports.get(name)) |list| {
                for (list.items) |*entry| {
                    if (DefId.eql(entry.def, id)) entry.source_file = attribute;
                }
            }
        }
        try file_defs.append(a, id);
    }
}

/// 登记一个合成源的产物项：产物整体替换调用点声明。
///
/// 编译器先 `erase` 宏调用节点再 `insert` 产物声明（`src/Macro/MacroExpansion.cpp:232-249`），
/// 因此调用点项已在 2a 步跳过，这里不再按名字与调用点项合并；每个产物项独立登记，并把
/// `source_file` 与导出条目归属改写为调用点文件（保留 `origin` 指向合成源，供声明头消解）。
fn registerExpansionProducts(
    db: *Database,
    a: std.mem.Allocator,
    state: *PackageState,
    synthetic: common.FileId,
    defs_buf: *std.ArrayListUnmanaged(DefEntry),
    top_exports: *std.AutoHashMapUnmanaged(InternedId, std.ArrayListUnmanaged(ExportEntry)),
    enum_ctors: *std.AutoHashMapUnmanaged(InternedId, std.ArrayListUnmanaged(DefId)),
    member_owners: *std.AutoHashMapUnmanaged(InternedId, std.ArrayListUnmanaged(DefId)),
) PlatformError!void {
    const record = db.expansion_index.get(synthetic) orelse return;
    // 产物里残留宏调用时编译器放弃替换：调用点声明保留，产物声明不登记。
    if (!record.replaces) return;
    const caller = record.caller;
    const lowered = try db.lower(synthetic);
    const st = try db.parse(synthetic);
    const caller_obj = db.source.get(caller) orelse return error.InvalidFileId;
    const is_header = caller_obj.extra.typ == .Header;

    var caller_file_defs: std.ArrayListUnmanaged(DefId) = .empty;
    errdefer caller_file_defs.deinit(a);
    if (state.file_defs.get(caller)) |existing| try caller_file_defs.appendSlice(a, existing);
    var synthetic_file_defs: std.ArrayListUnmanaged(DefId) = .empty;
    errdefer synthetic_file_defs.deinit(a);
    // 调用点宏调用之前的注解（如 `@Annotation`）在宏替换后继续作用于产物顶层声明。
    var caller_outer_annos: []const common.Annotation = &.{};
    if (db.lower(caller)) |caller_lowered| {
        const cidx = record.caller_item.index();
        if (cidx < caller_lowered.lowered_items.len) {
            switch (caller_lowered.lowered_items[cidx].item.*) {
                .macro_expand => |me| {
                    caller_outer_annos = me.annotations;
                    if (me.wrapped) |w| {
                        const wa: []const common.Annotation = switch (w.*) {
                            .class => |c| c.annotations,
                            .struct_ => |x| x.annotations,
                            .enum_ => |e| e.annotations,
                            .interface => |i| i.annotations,
                            .type_alias => |t| t.annotations,
                            .func => |f| f.annotations,
                            else => &.{},
                        };
                        if (caller_outer_annos.len == 0) caller_outer_annos = wa;
                    }
                },
                else => {},
            }
        }
    } else |_| {}

    for (record.product_items) |product_item_id| {
        const index = product_item_id.index();
        if (index >= lowered.lowered_items.len) continue;
        const item = unwrapMacroItem(lowered.lowered_items[index].item);

        var temp: std.ArrayListUnmanaged(DefId) = .empty;
        defer temp.deinit(a);
        const before = defs_buf.items.len;
        try registerTopItem(
            db,
            a,
            state,
            synthetic,
            st,
            product_item_id,
            item,
            false,
            is_header,
            defs_buf,
            &temp,
            top_exports,
            enum_ctors,
            member_owners,
        );
        try synthetic_file_defs.appendSlice(a, temp.items);
        if (caller_outer_annos.len > 0) {
            if (annotationMetaFromAnnotations(db, a, synthetic, caller_outer_annos)) |caller_meta| {
                for (temp.items) |did| {
                    if (did.idx >= defs_buf.items.len) continue;
                    if (defs_buf.items[did.idx].owner != null) continue;
                    if (caller_meta.meta.is_annotation_class) {
                        defs_buf.items[did.idx].annotation.is_annotation_class = true;
                        defs_buf.items[did.idx].annotation.annotation_targets = caller_meta.meta.annotation_targets;
                    }
                    if (caller_meta.meta.is_intrinsic) defs_buf.items[did.idx].annotation.is_intrinsic = true;
                    if (caller_meta.is_c) defs_buf.items[did.idx].flags.is_c = true;
                    if (defs_buf.items[did.idx].annotation.deprecated == null) {
                        defs_buf.items[did.idx].annotation.deprecated = caller_meta.meta.deprecated;
                    }
                }
            } else |_| {}
        }
        try attributeNewDefs(a, defs_buf, before, temp.items, caller, &caller_file_defs, top_exports);
    }

    try state.file_defs.put(a, caller, try caller_file_defs.toOwnedSlice(a));
    try state.file_defs.put(a, synthetic, try synthetic_file_defs.toOwnedSlice(a));
}

/// 登记单个顶层声明项及其内部成员的 `DefEntry`。
///
/// `skip_when` 为 `true` 时当前项位于宏调用输入子树：子树的 `@When` 不求值（编译器条件编译阶段
/// 对 `MACRO_EXPAND_DECL` 一律 `SKIP_CHILDREN`），因此下钻到 `me.wrapped` 时一律置位。
fn registerTopItem(
    db: *Database,
    a: std.mem.Allocator,
    state: *PackageState,
    fid: common.FileId,
    st: common.SyntaxTree,
    item_id: common.ItemId,
    item: *const common.HirItem,
    skip_when: bool,
    is_header_file: bool,
    defs_buf: *std.ArrayListUnmanaged(DefEntry),
    file_def_list: *std.ArrayListUnmanaged(DefId),
    top_exports: *std.AutoHashMapUnmanaged(InternedId, std.ArrayListUnmanaged(ExportEntry)),
    enum_ctors: *std.AutoHashMapUnmanaged(InternedId, std.ArrayListUnmanaged(DefId)),
    member_owners: *std.AutoHashMapUnmanaged(InternedId, std.ArrayListUnmanaged(DefId)),
) PlatformError!void {
    if (!try when_mod.isItemActive(.{ .db = db, .file = fid, .arena = a, .skip_when = skip_when }, item)) return;
    switch (item.*) {
        .macro_expand => |me| {
            if (me.wrapped) |w| {
                const before_len = file_def_list.items.len;
                try registerTopItem(db, a, state, fid, st, item_id, w, true, is_header_file, defs_buf, file_def_list, top_exports, enum_ctors, member_owners);
                if (me.annotations.len > 0) {
                    if (annotationMetaFromAnnotations(db, a, fid, me.annotations)) |outer_meta| {
                        if (outer_meta.meta.is_annotation_class) {
                            for (file_def_list.items[before_len..]) |did| {
                                if (did.idx >= defs_buf.items.len) continue;
                                if (defs_buf.items[did.idx].owner != null) continue;
                                defs_buf.items[did.idx].annotation.is_annotation_class = true;
                                defs_buf.items[did.idx].annotation.annotation_targets = outer_meta.meta.annotation_targets;
                            }
                        }
                    } else |_| {}
                }
            }
        },
        .class => |c| {
            const vis = Visibility.fromModifiers(c.modifiers, .internal);
            const name_id = try db.strings.intern(c.name.text);
            const tps = try internNames(db, a, c.type_params);
            const doc = try extractDocAtRange(db, st, c.range);
            const mods = try a.dupe(common.Modifier, c.modifiers);
            var flags = (pkg_state_mod.ModifierSet{ .written = mods }).flags(true, false);
            const annotation = try annotationMetaFromAnnotations(db, a, fid, c.annotations);
            flags.is_c = annotation.is_c;
            const is_std_core = db.types.known.std_core_pkg != null and state.pkg_id == db.types.known.std_core_pkg.?;
            const def_id = try appendDef(a, state, defs_buf, file_def_list, .{
                .id = undefined,
                .kind = .class_,
                .name = name_id,
                .origin = .{ .top_item = .{ .file = fid, .item = item_id } },
                .source_file = fid,
                .declared_vis = vis,
                .effective_vis = vis,
                .doc = doc,
                .flags = flags,
                .modifiers = .{ .written = mods },
                .nominal = nominal_attrs_mod.derive(.class_, flags, nominal_attrs_mod.detectBuiltinPolicy(c.name.text, is_std_core)),
                .type_param_names = tps,
                .is_header_decl = is_header_file,
                .annotation = annotation.meta,
            });
            try addTopExport(a, top_exports, name_id, def_id, vis, fid);
            const members = try registerContainerMembers(db, a, state, fid, st, item_id, def_id, vis, false, c.members, skip_when, is_header_file, defs_buf, file_def_list, member_owners);
            defs_buf.items[def_id.idx].members = members;
        },
        .struct_ => |s| {
            const vis = Visibility.fromModifiers(s.modifiers, .internal);
            const name_id = try db.strings.intern(s.name.text);
            const tps = try internNames(db, a, s.type_params);
            const doc = try extractDocAtRange(db, st, s.range);
            const mods = try a.dupe(common.Modifier, s.modifiers);
            var flags = (pkg_state_mod.ModifierSet{ .written = mods }).flags(true, false);
            const annotation = try annotationMetaFromAnnotations(db, a, fid, s.annotations);
            flags.is_c = annotation.is_c;
            const def_id = try appendDef(a, state, defs_buf, file_def_list, .{
                .id = undefined,
                .kind = .struct_,
                .name = name_id,
                .origin = .{ .top_item = .{ .file = fid, .item = item_id } },
                .source_file = fid,
                .declared_vis = vis,
                .effective_vis = vis,
                .doc = doc,
                .flags = flags,
                .modifiers = .{ .written = mods },
                .nominal = nominal_attrs_mod.derive(.struct_, flags, .none),
                .type_param_names = tps,
                .is_header_decl = is_header_file,
                .annotation = annotation.meta,
            });
            try addTopExport(a, top_exports, name_id, def_id, vis, fid);
            const members = try registerContainerMembers(db, a, state, fid, st, item_id, def_id, vis, false, s.members, skip_when, is_header_file, defs_buf, file_def_list, member_owners);
            defs_buf.items[def_id.idx].members = members;
        },
        .interface => |i| {
            const vis = Visibility.fromModifiers(i.modifiers, .internal);
            const name_id = try db.strings.intern(i.name.text);
            const tps = try internNames(db, a, i.type_params);
            const doc = try extractDocAtRange(db, st, i.range);
            const mods = try a.dupe(common.Modifier, i.modifiers);
            var flags = (pkg_state_mod.ModifierSet{ .written = mods }).flags(true, false);
            const annotation = try annotationMetaFromAnnotations(db, a, fid, i.annotations);
            flags.is_c = annotation.is_c;
            const is_std_core = db.types.known.std_core_pkg != null and state.pkg_id == db.types.known.std_core_pkg.?;
            const def_id = try appendDef(a, state, defs_buf, file_def_list, .{
                .id = undefined,
                .kind = .interface_,
                .name = name_id,
                .origin = .{ .top_item = .{ .file = fid, .item = item_id } },
                .source_file = fid,
                .declared_vis = vis,
                .effective_vis = vis,
                .doc = doc,
                .flags = flags,
                .modifiers = .{ .written = mods },
                .nominal = nominal_attrs_mod.derive(.interface_, flags, nominal_attrs_mod.detectBuiltinPolicy(i.name.text, is_std_core)),
                .type_param_names = tps,
                .is_header_decl = is_header_file,
                .annotation = annotation.meta,
            });
            try addTopExport(a, top_exports, name_id, def_id, vis, fid);
            const members = try registerContainerMembers(db, a, state, fid, st, item_id, def_id, vis, true, i.members, skip_when, is_header_file, defs_buf, file_def_list, member_owners);
            defs_buf.items[def_id.idx].members = members;
        },
        .enum_ => |e| {
            const vis = Visibility.fromModifiers(e.modifiers, .internal);
            const name_id = try db.strings.intern(e.name.text);
            const tps = try internNames(db, a, e.type_params);
            const doc = try extractDocAtRange(db, st, e.range);
            const mods = try a.dupe(common.Modifier, e.modifiers);
            var flags = (pkg_state_mod.ModifierSet{ .written = mods }).flags(true, false);
            const annotation = try annotationMetaFromAnnotations(db, a, fid, e.annotations);
            flags.is_c = annotation.is_c;
            const def_id = try appendDef(a, state, defs_buf, file_def_list, .{
                .id = undefined,
                .kind = .enum_,
                .name = name_id,
                .origin = .{ .top_item = .{ .file = fid, .item = item_id } },
                .source_file = fid,
                .declared_vis = vis,
                .effective_vis = vis,
                .doc = doc,
                .flags = flags,
                .modifiers = .{ .written = mods },
                .nominal = nominal_attrs_mod.derive(.enum_, flags, .none),
                .type_param_names = tps,
                .is_header_decl = is_header_file,
                .annotation = annotation.meta,
            });
            try addTopExport(a, top_exports, name_id, def_id, vis, fid);
            var all_members: std.ArrayListUnmanaged(DefId) = .empty;
            for (e.variants, 0..) |*v, v_idx| {
                if (!try when_mod.isVariantActive(.{ .db = db, .file = fid, .arena = a, .skip_when = skip_when }, v)) continue;
                if (unwrapEnumCtor(v)) |ctor| {
                    const v_name = try db.strings.intern(ctor.name.text);
                    const v_doc = try extractDocAtRange(db, st, ctor.range);
                    var v_flags: DefFlags = .{};
                    const v_annotation = try annotationMetaFromAnnotations(db, a, fid, ctor.annotations);
                    v_flags.is_c = v_annotation.is_c;
                    const v_def = try appendDef(a, state, defs_buf, file_def_list, .{
                        .id = undefined,
                        .kind = .enum_variant,
                        .name = v_name,
                        .origin = .{ .enum_variant = .{ .file = fid, .item = item_id, .variant_idx = @intCast(v_idx) } },
                        .source_file = fid,
                        .declared_vis = .public,
                        .effective_vis = vis,
                        .owner = def_id,
                        .doc = v_doc,
                        .flags = v_flags,
                        .is_header_decl = is_header_file,
                        .annotation = v_annotation.meta,
                    });
                    try all_members.append(a, v_def);
                    const cgop = try enum_ctors.getOrPut(a, v_name);
                    if (!cgop.found_existing) cgop.value_ptr.* = .empty;
                    try cgop.value_ptr.append(a, v_def);
                }
            }
            const extra_members = try registerContainerMembers(db, a, state, fid, st, item_id, def_id, vis, false, e.members, skip_when, is_header_file, defs_buf, file_def_list, member_owners);
            try all_members.appendSlice(a, extra_members);
            defs_buf.items[def_id.idx].members = try all_members.toOwnedSlice(a);
        },
        .extend_ => |ex| {
            const tps = try internNames(db, a, ex.type_params);
            const doc = try extractDocAtRange(db, st, ex.range);
            const ext_name = try db.strings.intern("extend");
            const annotation = try annotationMetaFromAnnotations(db, a, fid, ex.annotations);
            const def_id = try appendDef(a, state, defs_buf, file_def_list, .{
                .id = undefined,
                .kind = .extend_,
                .name = ext_name,
                .origin = .{ .top_item = .{ .file = fid, .item = item_id } },
                .source_file = fid,
                .declared_vis = .public,
                .effective_vis = .public,
                .doc = doc,
                .type_param_names = tps,
                .is_header_decl = is_header_file,
                .annotation = annotation.meta,
            });
            const members = try registerContainerMembers(db, a, state, fid, st, item_id, def_id, .public, false, ex.members, skip_when, is_header_file, defs_buf, file_def_list, member_owners);
            defs_buf.items[def_id.idx].members = members;
        },
        .type_alias => |ta| {
            const vis = Visibility.fromModifiers(ta.modifiers, .internal);
            const name_id = try db.strings.intern(ta.name.text);
            const tps = try internNames(db, a, ta.type_params);
            const doc = try extractDocAtRange(db, st, ta.range);
            var flags = DefFlags.fromModifiers(ta.modifiers, false, false);
            const annotation = try annotationMetaFromAnnotations(db, a, fid, ta.annotations);
            flags.is_c = annotation.is_c;
            const def_id = try appendDef(a, state, defs_buf, file_def_list, .{
                .id = undefined,
                .kind = .type_alias,
                .name = name_id,
                .origin = .{ .top_item = .{ .file = fid, .item = item_id } },
                .source_file = fid,
                .declared_vis = vis,
                .effective_vis = vis,
                .doc = doc,
                .flags = flags,
                .type_param_names = tps,
                .is_header_decl = is_header_file,
                .annotation = annotation.meta,
            });
            try addTopExport(a, top_exports, name_id, def_id, vis, fid);
        },
        .func => |f| {
            const vis = Visibility.fromModifiers(f.modifiers, .internal);
            const fn_name_raw = switch (f.name) {
                .ident, .operator => |n| n.text,
            };
            const name_id = try db.strings.intern(fn_name_raw);
            const tps = try internNames(db, a, f.type_params);
            const doc = try extractDocAtRange(db, st, f.range);
            var flags = DefFlags.fromModifiers(f.modifiers, f.body != null, f.is_variadic);
            const annotation = try annotationMetaFromAnnotations(db, a, fid, f.annotations);
            flags.is_c = annotation.is_c;
            const def_id = try appendDef(a, state, defs_buf, file_def_list, .{
                .id = undefined,
                .kind = .func_,
                .name = name_id,
                .origin = .{ .top_item = .{ .file = fid, .item = item_id } },
                .source_file = fid,
                .declared_vis = vis,
                .effective_vis = vis,
                .doc = doc,
                .flags = flags,
                .type_param_names = tps,
                .is_header_decl = is_header_file,
                .annotation = annotation.meta,
            });
            try addTopExport(a, top_exports, name_id, def_id, vis, fid);
        },
        .main => |m| {
            const name_id = try db.strings.intern("main");
            const doc = try extractDocAtRange(db, st, m.range);
            var flags = DefFlags.fromModifiers(m.modifiers, true, m.is_variadic);
            flags.is_entry_main = true;
            const annotation = try annotationMetaFromAnnotations(db, a, fid, m.annotations);
            flags.is_c = annotation.is_c;
            _ = try appendDef(a, state, defs_buf, file_def_list, .{
                .id = undefined,
                .kind = .func_,
                .name = name_id,
                .origin = .{ .top_item = .{ .file = fid, .item = item_id } },
                .source_file = fid,
                .declared_vis = .private,
                .effective_vis = .private,
                .doc = doc,
                .flags = flags,
                .is_header_decl = is_header_file,
                .annotation = annotation.meta,
            });
        },
        .binding => |b| {
            const vis = Visibility.fromModifiers(b.modifiers, .internal);
            const doc = try extractDocAtRange(db, st, b.range);
            const annotation = try annotationMetaFromAnnotations(db, a, fid, b.annotations);
            var ordinal: u32 = 0;
            try registerBindingPatternDefs(db, a, state, fid, item_id, null, null, vis, vis, b.kind, b.modifiers, annotation.meta, doc, b.pattern, is_header_file, &ordinal, defs_buf, file_def_list, top_exports, null, null);
        },
        .foreign => |fg| {
            for (fg.members, 0..) |*mem, m_idx| {
                if (!try when_mod.isItemActive(.{ .db = db, .file = fid, .arena = a, .skip_when = skip_when }, mem)) continue;
                if (mem.* == .func) {
                    const f = mem.func;
                    const fn_name_raw = switch (f.name) {
                        .ident, .operator => |n| n.text,
                    };
                    const name_id = try db.strings.intern(fn_name_raw);
                    const doc = try extractDocAtRange(db, st, f.range);
                    var flags = DefFlags.fromModifiers(f.modifiers, false, f.is_variadic);
                    flags.is_foreign = true;
                    // 非块形式 `foreign func ...` 的注解书写在外层 `foreign` 项上；这些注解语义上修饰该函数，
                    // 合并后再提取元数据，使 `@C`/`@CallingConv`/`@FastNative` 等标志落到成员 Def 上。
                    var merged_annotations: []const common.Annotation = f.annotations;
                    if (!fg.is_block and fg.members.len == 1 and fg.annotations.len > 0) {
                        const buf = try a.alloc(common.Annotation, fg.annotations.len + f.annotations.len);
                        @memcpy(buf[0..fg.annotations.len], fg.annotations);
                        @memcpy(buf[fg.annotations.len..], f.annotations);
                        merged_annotations = buf;
                    }
                    const annotation = try annotationMetaFromAnnotations(db, a, fid, merged_annotations);
                    flags.is_c = annotation.is_c;
                    const def_id = try appendDef(a, state, defs_buf, file_def_list, .{
                        .id = undefined,
                        .kind = .func_,
                        .name = name_id,
                        .origin = .{ .foreign_member = .{ .file = fid, .item = item_id, .member_idx = @intCast(m_idx) } },
                        .source_file = fid,
                        .declared_vis = .internal,
                        .effective_vis = .internal,
                        .doc = doc,
                        .flags = flags,
                        .is_header_decl = true,
                        .annotation = annotation.meta,
                    });
                    try addTopExport(a, top_exports, name_id, def_id, .internal, fid);
                }
            }
        },
        .macro_ => |mc| {
            const vis = Visibility.fromModifiers(mc.modifiers, .public);
            const name_id = try db.strings.intern(mc.name.text);
            const doc = try extractDocAtRange(db, st, mc.range);
            const annotation = try annotationMetaFromAnnotations(db, a, fid, mc.annotations);
            const def_id = try appendDef(a, state, defs_buf, file_def_list, .{
                .id = undefined,
                .kind = .macro_,
                .name = name_id,
                .origin = .{ .top_item = .{ .file = fid, .item = item_id } },
                .source_file = fid,
                .declared_vis = vis,
                .effective_vis = vis,
                .doc = doc,
                .flags = DefFlags.fromModifiers(mc.modifiers, true, mc.is_variadic),
                .is_header_decl = is_header_file,
                .macro_params = @intCast(@min(mc.params.len, 255)),
                .annotation = annotation.meta,
            });
            try addTopExport(a, top_exports, name_id, def_id, vis, fid);
        },
        else => {},
    }
}

/// 登记容器（`class`/`struct`/`enum`/`interface`/`extend`）内部成员的 `DefEntry`。
///
/// `skip_when` 与 `registerTopItem` 同义：`true` 表示成员位于宏调用输入子树，其 `@When` 不求值。
///
/// 指针内存约定：返回切片的元素是 `DefId` 值，切片由 `a` 分配，随包状态 arena 释放。
fn registerContainerMembers(
    db: *Database,
    a: std.mem.Allocator,
    state: *PackageState,
    fid: common.FileId,
    st: common.SyntaxTree,
    item_id: common.ItemId,
    owner_def: DefId,
    owner_vis: Visibility,
    is_interface: bool,
    members: []const common.HirItem,
    skip_when: bool,
    is_header_file: bool,
    defs_buf: *std.ArrayListUnmanaged(DefEntry),
    file_def_list: *std.ArrayListUnmanaged(DefId),
    member_owners: *std.AutoHashMapUnmanaged(InternedId, std.ArrayListUnmanaged(DefId)),
) PlatformError![]const DefId {
    var out: std.ArrayListUnmanaged(DefId) = .empty;
    for (members, 0..) |*mem, m_idx| {
        if (!try when_mod.isItemActive(.{ .db = db, .file = fid, .arena = a, .skip_when = skip_when }, mem)) continue;
        const registered = try registerContainerMember(
            db,
            a,
            state,
            fid,
            st,
            item_id,
            m_idx,
            owner_def,
            owner_vis,
            is_interface,
            mem,
            is_header_file,
            defs_buf,
            file_def_list,
            member_owners,
        );
        try out.appendSlice(a, registered);
    }
    return try out.toOwnedSlice(a);
}

/// 登记容器内下标为 `m_idx` 的单个成员的 `DefEntry`。
///
/// 成员是宏调用（`.macro_expand`）时递归登记被修饰的成员：成功展开的成员其外层容器已被产物
/// 整体替换（见 `registerExpansionProducts`），走不到这里；走到这里说明该成员没有成功展开
/// （失败或未支持），不登记会让成员凭空消失。
///
/// 被包裹成员属于宏调用输入，其 `@When` 不求值（编译器对 `MACRO_EXPAND_DECL` 一律 `SKIP_CHILDREN`）。
///
/// 指针内存约定：返回切片的元素是 `DefId` 值，切片由 `a` 分配，随包状态 arena 释放。
fn registerContainerMember(
    db: *Database,
    a: std.mem.Allocator,
    state: *PackageState,
    fid: common.FileId,
    st: common.SyntaxTree,
    item_id: common.ItemId,
    m_idx: usize,
    owner_def: DefId,
    owner_vis: Visibility,
    is_interface: bool,
    mem: *const common.HirItem,
    is_header_file: bool,
    defs_buf: *std.ArrayListUnmanaged(DefEntry),
    file_def_list: *std.ArrayListUnmanaged(DefId),
    member_owners: *std.AutoHashMapUnmanaged(InternedId, std.ArrayListUnmanaged(DefId)),
) PlatformError![]const DefId {
    var out: std.ArrayListUnmanaged(DefId) = .empty;
    const default_vis: Visibility = if (is_interface) .public else .internal;
    switch (mem.*) {
        .macro_expand => |me| {
            if (me.wrapped) |w| {
                const nested = try registerContainerMember(
                    db,
                    a,
                    state,
                    fid,
                    st,
                    item_id,
                    m_idx,
                    owner_def,
                    owner_vis,
                    is_interface,
                    w,
                    is_header_file,
                    defs_buf,
                    file_def_list,
                    member_owners,
                );
                try out.appendSlice(a, nested);
            }
        },
        .func => |f| {
            const vis = if (is_interface) .public else Visibility.fromModifiers(f.modifiers, default_vis);
            const eff = Visibility.min(vis, owner_vis);
            const fn_name_raw = switch (f.name) {
                .ident, .operator => |n| n.text,
            };
            const name_id = try db.strings.intern(fn_name_raw);
            const tps = try internNames(db, a, f.type_params);
            const doc = try extractDocAtRange(db, st, f.range);
            var flags = DefFlags.fromModifiers(f.modifiers, f.body != null, f.is_variadic);
            const annotation = try annotationMetaFromAnnotations(db, a, fid, f.annotations);
            // 抽象类与接口中无函数体的成员由编译器隐式置 `ABSTRACT`（Parse/ParseDecl.cpp）；
            // `@Intrinsic` 成员由编译器豁免（`CheckFuncBody` 与 `CheckClassLikeFuncBodyAbstractness`）。
            const owner_kind_for_abstract = defs_buf.items[owner_def.idx].kind;
            if (f.body == null and !annotation.meta.is_intrinsic and
                (owner_kind_for_abstract == .class_ or owner_kind_for_abstract == .interface_))
            {
                flags.is_abstract = true;
            }
            flags.is_c = annotation.is_c;
            const d = try appendDef(a, state, defs_buf, file_def_list, .{
                .id = undefined,
                .kind = .method,
                .name = name_id,
                .origin = .{ .member = .{ .file = fid, .item = item_id, .member_idx = @intCast(m_idx) } },
                .source_file = fid,
                .declared_vis = vis,
                .effective_vis = eff,
                .owner = owner_def,
                .doc = doc,
                .flags = flags,
                .type_param_names = tps,
                .is_header_decl = is_header_file,
                .annotation = annotation.meta,
            });
            try out.append(a, d);
            try addMemberOwner(a, member_owners, name_id, owner_def);
        },
        .prop => |p| {
            const vis = if (is_interface) .public else Visibility.fromModifiers(p.modifiers, default_vis);
            const eff = Visibility.min(vis, owner_vis);
            const name_id = try db.strings.intern(p.name.text);
            const doc = try extractDocAtRange(db, st, p.range);
            var flags = DefFlags.fromModifiers(p.modifiers, p.accessors.len > 0, false);
            const annotation = try annotationMetaFromAnnotations(db, a, fid, p.annotations);
            // 无属性体（无访问器且无 `{}` 块）的类/接口属性由编译器隐式置 `ABSTRACT`（Parser.cpp ParsePropDecl）；
            // `@Intrinsic` 同样豁免。
            const prop_owner_kind = defs_buf.items[owner_def.idx].kind;
            const prop_has_body = p.accessors.len > 0 or p.range.end > p.ty.range().end;
            if (!prop_has_body and !annotation.meta.is_intrinsic and
                (prop_owner_kind == .class_ or prop_owner_kind == .interface_))
            {
                flags.is_abstract = true;
            }
            flags.is_c = annotation.is_c;
            const d = try appendDef(a, state, defs_buf, file_def_list, .{
                .id = undefined,
                .kind = .prop,
                .name = name_id,
                .origin = .{ .member = .{ .file = fid, .item = item_id, .member_idx = @intCast(m_idx) } },
                .source_file = fid,
                .declared_vis = vis,
                .effective_vis = eff,
                .owner = owner_def,
                .doc = doc,
                .flags = flags,
                .is_header_decl = is_header_file,
                .annotation = annotation.meta,
            });
            try out.append(a, d);
            try addMemberOwner(a, member_owners, name_id, owner_def);
        },
        .init => |in| {
            const vis = Visibility.fromModifiers(in.modifiers, default_vis);
            const eff = Visibility.min(vis, owner_vis);
            const name_id = try db.strings.intern("init");
            const doc = try extractDocAtRange(db, st, in.range);
            var flags = DefFlags.fromModifiers(in.modifiers, true, in.is_variadic);
            const annotation = try annotationMetaFromAnnotations(db, a, fid, in.annotations);
            flags.is_c = annotation.is_c;
            const d = try appendDef(a, state, defs_buf, file_def_list, .{
                .id = undefined,
                .kind = .constructor,
                .name = name_id,
                .origin = .{ .member = .{ .file = fid, .item = item_id, .member_idx = @intCast(m_idx) } },
                .source_file = fid,
                .declared_vis = vis,
                .effective_vis = eff,
                .owner = owner_def,
                .doc = doc,
                .flags = flags,
                .is_header_decl = is_header_file,
                .annotation = annotation.meta,
            });
            try out.append(a, d);
        },
        .primary_ctor => |pc| {
            const vis = Visibility.fromModifiers(pc.modifiers, default_vis);
            const eff = Visibility.min(vis, owner_vis);
            const name_id = try db.strings.intern(pc.name.text);
            const doc = try extractDocAtRange(db, st, pc.range);
            var flags = DefFlags.fromModifiers(pc.modifiers, true, pc.is_variadic);
            const annotation = try annotationMetaFromAnnotations(db, a, fid, pc.annotations);
            flags.is_c = annotation.is_c;
            const d = try appendDef(a, state, defs_buf, file_def_list, .{
                .id = undefined,
                .kind = .primary_ctor,
                .name = name_id,
                .origin = .{ .member = .{ .file = fid, .item = item_id, .member_idx = @intCast(m_idx) } },
                .source_file = fid,
                .declared_vis = vis,
                .effective_vis = eff,
                .owner = owner_def,
                .doc = doc,
                .flags = flags,
                .is_header_decl = is_header_file,
                .annotation = annotation.meta,
            });
            try out.append(a, d);

            // 主构造器带 let/var 绑定的参数自动注册为所属容器的成员字段
            for (pc.params, 0..) |param, p_idx| {
                if (!try when_mod.isParamActive(.{ .db = db, .file = fid, .arena = a }, &param)) continue;
                if (unwrapHirParam(param)) |hp| {
                    if (hp.binding) |bk| {
                        if (hp.name) |pn| {
                            const f_vis = Visibility.fromModifiers(hp.modifiers, .internal);
                            const f_eff = Visibility.min(f_vis, owner_vis);
                            const f_name = try db.strings.intern(pn.text);
                            const f_annotation = try annotationMetaFromAnnotations(db, a, fid, hp.annotations);
                            var f_flags = DefFlags.fromModifiers(hp.modifiers, false, false);
                            if (bk == .var_) f_flags.is_mut = true;
                            if (bk == .const_) f_flags.is_const = true;
                            const f_def = try appendDef(a, state, defs_buf, file_def_list, .{
                                .id = undefined,
                                .kind = .field,
                                .name = f_name,
                                .origin = .{ .primary_ctor_field = .{
                                    .file = fid,
                                    .item = item_id,
                                    .member_idx = @intCast(m_idx),
                                    .param_idx = @intCast(p_idx),
                                } },
                                .source_file = fid,
                                .declared_vis = f_vis,
                                .effective_vis = f_eff,
                                .owner = owner_def,
                                .flags = f_flags,
                                .is_header_decl = is_header_file,
                                .annotation = f_annotation.meta,
                            });
                            try out.append(a, f_def);
                            try addMemberOwner(a, member_owners, f_name, owner_def);
                        }
                    }
                }
            }
        },
        .finalizer => |fin| {
            const name_id = try db.strings.intern("~init");
            const doc = try extractDocAtRange(db, st, fin.range);
            var flags = DefFlags.fromModifiers(fin.modifiers, true, false);
            const annotation = try annotationMetaFromAnnotations(db, a, fid, fin.annotations);
            flags.is_c = annotation.is_c;
            const d = try appendDef(a, state, defs_buf, file_def_list, .{
                .id = undefined,
                .kind = .finalizer,
                .name = name_id,
                .origin = .{ .member = .{ .file = fid, .item = item_id, .member_idx = @intCast(m_idx) } },
                .source_file = fid,
                .declared_vis = .private,
                .effective_vis = .private,
                .owner = owner_def,
                .doc = doc,
                .flags = flags,
                .is_header_decl = is_header_file,
                .annotation = annotation.meta,
            });
            try out.append(a, d);
        },
        .binding => |b| {
            const vis = Visibility.fromModifiers(b.modifiers, default_vis);
            const eff = Visibility.min(vis, owner_vis);
            const doc = try extractDocAtRange(db, st, b.range);
            const annotation = try annotationMetaFromAnnotations(db, a, fid, b.annotations);
            var ordinal: u32 = 0;
            try registerBindingPatternDefs(db, a, state, fid, item_id, @intCast(m_idx), owner_def, vis, eff, b.kind, b.modifiers, annotation.meta, doc, b.pattern, is_header_file, &ordinal, defs_buf, file_def_list, null, &out, member_owners);
        },
        else => {},
    }
    return try out.toOwnedSlice(a);
}

/// 递归登记绑定模式中引入的变量声明（支持单名绑定、元组解构与带类型模式）。
///
/// `annotation` 是绑定声明上的注解派生元数据，同一绑定的全部解构变量共用。
fn registerBindingPatternDefs(
    db: *Database,
    a: std.mem.Allocator,
    state: *PackageState,
    fid: common.FileId,
    item_id: common.ItemId,
    member_idx: ?u32,
    owner_def: ?DefId,
    declared_vis: Visibility,
    effective_vis: Visibility,
    kind: common.BindingKind,
    modifiers: []const common.Modifier,
    annotation: AnnotationMeta,
    doc: ?InternedId,
    pat: *const common.HirPattern,
    is_header_file: bool,
    ordinal: *u32,
    defs_buf: *std.ArrayListUnmanaged(DefEntry),
    file_def_list: *std.ArrayListUnmanaged(DefId),
    top_exports: ?*std.AutoHashMapUnmanaged(InternedId, std.ArrayListUnmanaged(ExportEntry)),
    member_out: ?*std.ArrayListUnmanaged(DefId),
    member_owners: ?*std.AutoHashMapUnmanaged(InternedId, std.ArrayListUnmanaged(DefId)),
) PlatformError!void {
    switch (pat.*) {
        .binding => |bp| {
            const ord = ordinal.*;
            ordinal.* += 1;
            const name_id = try db.strings.intern(bp.name.text);
            var flags = DefFlags.fromModifiers(modifiers, false, false);
            if (kind == .var_) flags.is_mut = true;
            if (kind == .const_) flags.is_const = true;
            const sym_kind: SymbolKind = if (owner_def != null)
                .field
            else if (kind == .const_)
                .constant
            else
                .variable;
            const def_id = try appendDef(a, state, defs_buf, file_def_list, .{
                .id = undefined,
                .kind = sym_kind,
                .name = name_id,
                .origin = .{ .binding_var = .{
                    .file = fid,
                    .item = item_id,
                    .member_idx = member_idx,
                    .pat_ordinal = ord,
                } },
                .source_file = fid,
                .declared_vis = declared_vis,
                .effective_vis = effective_vis,
                .owner = owner_def,
                .doc = doc,
                .flags = flags,
                .is_header_decl = is_header_file,
                .annotation = annotation,
            });
            if (top_exports) |te| try addTopExport(a, te, name_id, def_id, declared_vis, fid);
            if (member_out) |mo| try mo.append(a, def_id);
            if (member_owners) |m_map| {
                if (owner_def) |od| try addMemberOwner(a, m_map, name_id, od);
            }
        },
        .tuple => |tp| {
            for (tp.elements) |*el| {
                try registerBindingPatternDefs(db, a, state, fid, item_id, member_idx, owner_def, declared_vis, effective_vis, kind, modifiers, annotation, doc, el, is_header_file, ordinal, defs_buf, file_def_list, top_exports, member_out, member_owners);
            }
        },
        .enum_ => |ep| {
            for (ep.args) |*arg| {
                try registerBindingPatternDefs(db, a, state, fid, item_id, member_idx, owner_def, declared_vis, effective_vis, kind, modifiers, annotation, doc, arg, is_header_file, ordinal, defs_buf, file_def_list, top_exports, member_out, member_owners);
            }
        },
        .typed => |tpat| {
            if (tpat.name) |n| {
                const ord = ordinal.*;
                ordinal.* += 1;
                const name_id = try db.strings.intern(n.text);
                var flags = DefFlags.fromModifiers(modifiers, false, false);
                if (kind == .var_) flags.is_mut = true;
                if (kind == .const_) flags.is_const = true;
                const def_id = try appendDef(a, state, defs_buf, file_def_list, .{
                    .id = undefined,
                    .kind = if (owner_def != null) .field else .variable,
                    .name = name_id,
                    .origin = .{ .binding_var = .{
                        .file = fid,
                        .item = item_id,
                        .member_idx = member_idx,
                        .pat_ordinal = ord,
                    } },
                    .source_file = fid,
                    .declared_vis = declared_vis,
                    .effective_vis = effective_vis,
                    .owner = owner_def,
                    .doc = doc,
                    .flags = flags,
                    .is_header_decl = is_header_file,
                    .annotation = annotation,
                });
                if (top_exports) |te| try addTopExport(a, te, name_id, def_id, declared_vis, fid);
                if (member_out) |mo| try mo.append(a, def_id);
                if (member_owners) |m_map| {
                    if (owner_def) |od| try addMemberOwner(a, m_map, name_id, od);
                }
            }
        },
        else => {},
    }
}

/// 按被扩展目标类型的有效可见性封顶本包 `extend` 成员的 `effective_vis`：
/// `.nominal` 目标使用目标声明的 `effective_vis`，`.prim`/`.builtin` 目标保持成员原有效值。
fn capExtendMemberVisibility(db: *Database, extends: []const ExtendEntry, defs: []DefEntry) PlatformError!void {
    for (extends) |ext| {
        const target_def = switch (ext.target_kind) {
            .nominal => |d| d,
            .prim, .builtin => continue,
        };
        if (ext.def.idx >= defs.len) continue;
        const target_entry = db.getDef(target_def) catch continue;
        const ext_entry = &defs[ext.def.idx];
        for (ext_entry.members) |m_def| {
            if (m_def.pkg != ext.def.pkg or m_def.idx >= defs.len) continue;
            const member = &defs[m_def.idx];
            member.effective_vis = Visibility.min(member.effective_vis, target_entry.effective_vis);
        }
    }
}

/// 为单个 `DefEntry` 消解其声明头（`NominalHeader`、`TypeAliasHeader`、`CallableHeaderSig`、`prop_types`、`explicit_var_types`、`ExtendEntry`）。
fn buildHeaderForDef(
    db: *Database,
    a: std.mem.Allocator,
    state: *PackageState,
    entry: DefEntry,
    lowered: *const frontend.LoweredFile,
    explicit_imports: *const std.AutoHashMapUnmanaged(InternedId, []const ExportEntry),
    explicit_pkg_imports: *const std.AutoHashMapUnmanaged(InternedId, PackageId),
    glob_import_pkgs: []const PackageId,
    extends_buf: *std.ArrayListUnmanaged(ExtendEntry),
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
    alias_ctx: ?*LocalAliasEvalCtx,
) PlatformError!void {
    const origin = entry.origin orelse return;
    const fid = origin.fileId();

    // 构造最多两层泛型形参查找作用域，顺序由外到内（封闭宿主容器在前，声明自身在后）
    var scope_buf: [2]TypeParamScope = undefined;
    var scope_len: usize = 0;

    var owner_refs: []const TypeParamRef = &.{};
    if (entry.owner) |owner_def| {
        if (state.getDef(owner_def.idx)) |owner_entry| {
            owner_refs = try makeTypeParamRefs(a, .{ .def = owner_def }, owner_entry.type_param_names.len);
            if (owner_entry.type_param_names.len > 0) {
                scope_buf[scope_len] = .{ .names = owner_entry.type_param_names, .refs = owner_refs };
                scope_len += 1;
            }
        }
    }

    const self_refs = try makeTypeParamRefs(a, .{ .def = entry.id }, entry.type_param_names.len);
    if (entry.type_param_names.len > 0) {
        scope_buf[scope_len] = .{ .names = entry.type_param_names, .refs = self_refs };
        scope_len += 1;
    }

    const enclosing_this: ?DefId = switch (entry.kind) {
        .class_, .struct_, .enum_, .interface_, .extend_ => entry.id,
        else => entry.owner,
    };

    const env: TypeResolveEnv = .{
        .db = db,
        .pkg_state = state,
        .file = fid,
        .explicit_imports = explicit_imports,
        .explicit_pkg_imports = explicit_pkg_imports,
        .glob_import_pkgs = glob_import_pkgs,
        .enclosing_this = enclosing_this,
        .exclude_type_alias = if (entry.kind == .type_alias) entry.id else null,
        .type_param_scopes = scope_buf[0..scope_len],
        .local_alias_ctx = if (alias_ctx) |ac| @ptrCast(ac) else null,
        .local_alias_eval = if (alias_ctx != null) evalLocalTypeAlias else null,
    };

    switch (origin) {
        .top_item => |ti| {
            const top = unwrapMacroItem(lowered.lowered_items[ti.item.index()].item);
            switch (top.*) {
                .class => |c| {
                    var supers: std.ArrayListUnmanaged(TypeId) = .empty;
                    for (c.supertypes) |*st_ty| {
                        try supers.append(a, try resolveHirTypeInEnv(&env, st_ty));
                    }
                    // 未显式指定父类时默认继承 Object（Object 自身除外）
                    if (db.types.known.object_class) |obj_def| {
                        if (!DefId.eql(entry.id, obj_def)) {
                            const has_class_super = if (supers.items.len > 0) blk: {
                                if (db.types.get(supers.items[0]) == .nominal) {
                                    const d = db.getDef(db.types.get(supers.items[0]).nominal.def) catch break :blk false;
                                    break :blk d.kind == .class_;
                                }
                                break :blk false;
                            } else false;
                            if (!has_class_super) {
                                const obj_ty = try db.types.internObject();
                                try supers.insert(a, 0, obj_ty);
                            }
                        }
                    }
                    const nh = try a.create(NominalHeader);
                    nh.* = .{
                        .def = entry.id,
                        .type_params = self_refs,
                        .supertypes = try supers.toOwnedSlice(a),
                        .where_bounds = try resolveWhereBounds(&env, a, c.where_clause),
                        .doc = entry.doc,
                    };
                    try state.nominal_headers.put(a, entry.id.idx, nh);
                },
                .struct_ => |s| {
                    var supers = try a.alloc(TypeId, s.interfaces.len);
                    for (s.interfaces, 0..) |*it_ty, i| supers[i] = try resolveHirTypeInEnv(&env, it_ty);
                    const nh = try a.create(NominalHeader);
                    nh.* = .{
                        .def = entry.id,
                        .type_params = self_refs,
                        .supertypes = supers,
                        .where_bounds = try resolveWhereBounds(&env, a, s.where_clause),
                        .doc = entry.doc,
                        .is_c_type = entry.flags.is_c,
                    };
                    try state.nominal_headers.put(a, entry.id.idx, nh);
                },
                .enum_ => |e| {
                    var supers = try a.alloc(TypeId, e.interfaces.len);
                    for (e.interfaces, 0..) |*it_ty, i| supers[i] = try resolveHirTypeInEnv(&env, it_ty);
                    const nh = try a.create(NominalHeader);
                    nh.* = .{
                        .def = entry.id,
                        .type_params = self_refs,
                        .supertypes = supers,
                        .where_bounds = try resolveWhereBounds(&env, a, e.where_clause),
                        .doc = entry.doc,
                    };
                    try state.nominal_headers.put(a, entry.id.idx, nh);
                },
                .interface => |i| {
                    var supers = try a.alloc(TypeId, i.interfaces.len);
                    for (i.interfaces, 0..) |*it_ty, idx| supers[idx] = try resolveHirTypeInEnv(&env, it_ty);
                    const nh = try a.create(NominalHeader);
                    nh.* = .{
                        .def = entry.id,
                        .type_params = self_refs,
                        .supertypes = supers,
                        .where_bounds = try resolveWhereBounds(&env, a, i.where_clause),
                        .doc = entry.doc,
                    };
                    try state.nominal_headers.put(a, entry.id.idx, nh);
                },
                .type_alias => |ta| {
                    try db.type_alias_cache.put(db.gpa, entry.id, .computing);
                    errdefer _ = db.type_alias_cache.fetchRemove(entry.id);
                    const target_ty = try resolveHirTypeInEnv(&env, ta.target);
                    try db.type_alias_cache.put(db.gpa, entry.id, .{ .computed = target_ty });
                    const tah = try a.create(TypeAliasHeader);
                    tah.* = .{
                        .def = entry.id,
                        .type_params = self_refs,
                        .target = target_ty,
                        .doc = entry.doc,
                    };
                    try state.type_alias_headers.put(a, entry.id.idx, tah);
                },
                .func => |f| {
                    const sig = try buildFuncHeaderSig(&env, a, .{ .def = entry.id }, self_refs, f, entry.is_header_decl, diags, fid);
                    try state.callable_headers.put(a, entry.id.idx, sig);
                },
                .main => |m| {
                    const params = try resolveCallableParams(&env, a, m.params, diags, fid);
                    const ret = if (m.ret_type) |rt| try resolveHirTypeInEnv(&env, rt) else null;
                    const sig = try a.create(CallableHeaderSig);
                    sig.* = .{
                        .owner = .{ .def = entry.id },
                        .type_params = &.{},
                        .where_bounds = &.{},
                        .params = params,
                        .is_variadic = m.is_variadic,
                        .explicit_ret = ret,
                    };
                    try state.callable_headers.put(a, entry.id.idx, sig);
                },
                .extend_ => |ex| {
                    const target_ty = try resolveHirTypeInEnv(&env, ex.target);
                    const target_kind: ?ExtendTargetKind = switch (db.types.get(target_ty)) {
                        .nominal => |n| blk: {
                            const te = db.getDef(n.def) catch break :blk null;
                            break :blk if (te.kind == .interface_) null else .{ .nominal = n.def };
                        },
                        .prim => |p| .{ .prim = p },
                        .cpointer => .{ .builtin = .cpointer },
                        .raw_array => .{ .builtin = .raw_array },
                        .varray => .{ .builtin = .varray },
                        .func => |f| if (f.is_cfunc) .{ .builtin = .cfunc } else null,
                        else => null,
                    };
                    if (target_kind) |tk| {
                        var ifaces = try a.alloc(TypeId, ex.interfaces.len);
                        for (ex.interfaces, 0..) |*it_ty, idx| ifaces[idx] = try resolveHirTypeInEnv(&env, it_ty);
                        const wbs = try resolveWhereBounds(&env, a, ex.where_clause);

                        // 计算扩展导出可见性（SetExtendExternalAttr）
                        const is_direct = ifaces.len == 0;
                        var is_exported = false;
                        var export_vis: Visibility = .public;
                        var ct_buf: std.ArrayListUnmanaged(DefId) = .empty;
                        for (wbs) |wb| {
                            for (wb.upper_bounds) |ub| {
                                if (db.types.get(ub) == .nominal) {
                                    const d = db.types.get(ub).nominal.def;
                                    try ct_buf.append(a, d);
                                    if (db.getDef(d)) |de| {
                                        export_vis = Visibility.min(export_vis, de.effective_vis);
                                    } else |_| {}
                                }
                            }
                        }
                        switch (tk) {
                            .nominal => |tdef| {
                                const same_pkg = tdef.pkg == state.pkg_id;
                                if (db.getDef(tdef)) |t_entry| {
                                    export_vis = Visibility.min(export_vis, t_entry.effective_vis);
                                } else |_| {}
                                if (is_direct) {
                                    is_exported = same_pkg or (db.types.known.std_core_pkg == state.pkg_id);
                                } else {
                                    is_exported = true;
                                    // 孤儿规则检查
                                    if (!same_pkg) {
                                        var any_local_iface = false;
                                        for (ifaces) |it_ty| {
                                            if (db.types.get(it_ty) == .nominal and db.types.get(it_ty).nominal.def.pkg == state.pkg_id) {
                                                any_local_iface = true;
                                                break;
                                            }
                                        }
                                        if (!any_local_iface) {
                                            try diags.append(a, .{
                                                .file = fid,
                                                .range = ex.range,
                                                .severity = .err,
                                                .source = .name_res,
                                                .message = "违反孤儿规则：无法在外部包中为外部类型实现外部接口",
                                            });
                                        }
                                    }
                                }
                            },
                            .prim => {
                                is_exported = (!is_direct) or (db.types.known.std_core_pkg == state.pkg_id);
                            },
                            .builtin => {
                                is_exported = (!is_direct) or (db.types.known.std_core_pkg == state.pkg_id);
                            },
                        }

                        // 被扩展类型位于包外时，扩展导出级别同时受所实现接口的最大可见性封顶
                        const target_external = switch (tk) {
                            .nominal => |tdef| tdef.pkg != state.pkg_id,
                            else => true,
                        };
                        if (target_external) {
                            var iface_vis: ?Visibility = null;
                            for (ifaces) |iface_ty| {
                                if (db.types.get(iface_ty) != .nominal) continue;
                                const iface_def = db.types.get(iface_ty).nominal.def;
                                const ie = db.getDef(iface_def) catch continue;
                                iface_vis = if (iface_vis) |v| v.max(ie.effective_vis) else ie.effective_vis;
                            }
                            if (iface_vis) |iv| export_vis = Visibility.min(export_vis, iv);
                        }

                        // 记录成员与实现接口的对应关系
                        var mem_ifaces: std.ArrayListUnmanaged(ExtendMemberIface) = .empty;
                        for (entry.members) |m_def| {
                            const m_entry = state.getDef(m_def.idx) orelse continue;
                            var matched_iface: ?DefId = null;
                            for (ifaces) |iface_ty| {
                                if (db.types.get(iface_ty) == .nominal) {
                                    const iface_def = db.types.get(iface_ty).nominal.def;
                                    if (db.getDef(iface_def)) |ie| {
                                        for (ie.members) |im_def| {
                                            if (db.getDef(im_def)) |ime| {
                                                if (ime.name == m_entry.name) {
                                                    matched_iface = iface_def;
                                                    break;
                                                }
                                            } else |_| {}
                                        }
                                    } else |_| {}
                                    if (matched_iface != null) break;
                                }
                            }
                            try mem_ifaces.append(a, .{ .member = m_def, .implemented_iface = matched_iface });
                        }

                        try extends_buf.append(a, .{
                            .def = entry.id,
                            .target_kind = tk,
                            .target_ty = target_ty,
                            .type_params = self_refs,
                            .where_bounds = wbs,
                            .implemented_interfaces = ifaces,
                            .member_ifaces = try mem_ifaces.toOwnedSlice(a),
                            .export_vis = export_vis,
                            .is_direct = is_direct,
                            .is_exported = is_exported,
                            .constraint_types = try ct_buf.toOwnedSlice(a),
                            .doc = entry.doc,
                        });
                    } else if (target_ty != TypeInterner.err_ty) {
                        try diags.append(a, .{
                            .file = fid,
                            .range = ex.target.range(),
                            .severity = .err,
                            .source = .typeck,
                            .message = "该类型不支持 extend 扩展声明",
                        });
                    }
                },
                else => {},
            }
        },
        .member => |mi| {
            const top = unwrapMacroItem(lowered.lowered_items[mi.item.index()].item);
            const mem = getContainerMember(top, mi.member_idx) orelse return;
            switch (mem.*) {
                .func => |f| {
                    const sig = try buildFuncHeaderSig(&env, a, .{ .def = entry.id }, self_refs, f, entry.is_header_decl, diags, fid);
                    try state.callable_headers.put(a, entry.id.idx, sig);
                },
                .prop => |p| {
                    const pty = try resolveHirTypeInEnv(&env, p.ty);
                    try state.prop_types.put(a, entry.id.idx, pty);
                },
                .init => |in| {
                    const params = try resolveCallableParams(&env, a, in.params, diags, fid);
                    const ret_ty = if (entry.flags.is_static)
                        TypeInterner.unit_ty
                    else
                        try makeOwnerSelfType(db, entry.owner.?, owner_refs);
                    const sig = try a.create(CallableHeaderSig);
                    sig.* = .{
                        .owner = .{ .def = entry.id },
                        .type_params = owner_refs,
                        .where_bounds = &.{},
                        .params = params,
                        .is_variadic = in.is_variadic,
                        .explicit_ret = ret_ty,
                        .is_ctor = !entry.flags.is_static,
                    };
                    try state.callable_headers.put(a, entry.id.idx, sig);
                },
                .primary_ctor => |pc| {
                    const params = try resolveCallableParams(&env, a, pc.params, diags, fid);
                    const ret_ty = try makeOwnerSelfType(db, entry.owner.?, owner_refs);
                    const sig = try a.create(CallableHeaderSig);
                    sig.* = .{
                        .owner = .{ .def = entry.id },
                        .type_params = owner_refs,
                        .where_bounds = &.{},
                        .params = params,
                        .is_variadic = pc.is_variadic,
                        .explicit_ret = ret_ty,
                        .is_ctor = true,
                    };
                    try state.callable_headers.put(a, entry.id.idx, sig);
                },
                .finalizer => {
                    const sig = try a.create(CallableHeaderSig);
                    sig.* = .{
                        .owner = .{ .def = entry.id },
                        .type_params = &.{},
                        .where_bounds = &.{},
                        .params = &.{},
                        .is_variadic = false,
                        .explicit_ret = TypeInterner.unit_ty,
                    };
                    try state.callable_headers.put(a, entry.id.idx, sig);
                },
                else => {},
            }
        },
        .enum_variant => |ev| {
            const top = unwrapMacroItem(lowered.lowered_items[ev.item.index()].item);
            if (top.* == .enum_ and ev.variant_idx < top.enum_.variants.len) {
                if (unwrapEnumCtor(&top.enum_.variants[ev.variant_idx])) |ctor| {
                    const owner_ty = try makeOwnerSelfType(db, entry.owner.?, owner_refs);
                    if (ctor.payload.len == 0) {
                        try state.explicit_var_types.put(a, entry.id.idx, owner_ty);
                    } else {
                        var params = try a.alloc(CallableParamSig, ctor.payload.len);
                        for (ctor.payload, 0..) |pl, i| {
                            const pty = switch (pl) {
                                .ty => |pt| try resolveHirTypeInEnv(&env, pt.ty),
                                .macro_call => TypeInterner.err_ty,
                            };
                            if (try subtype_mod.isCStructType(db, pty)) {
                                try diags.append(a, .{
                                    .file = fid,
                                    .range = switch (pl) {
                                        .ty => |pt| pt.range,
                                        .macro_call => |pm| pm.range,
                                    },
                                    .severity = .err,
                                    .source = .typeck,
                                    .message = "@C 结构体不能作为枚举关联值类型",
                                });
                            }
                            params[i] = .{ .name = null, .ty = pty, .is_named = false, .has_default = false };
                        }
                        const sig = try a.create(CallableHeaderSig);
                        sig.* = .{
                            .owner = .{ .def = entry.id },
                            .type_params = owner_refs,
                            .where_bounds = &.{},
                            .params = params,
                            .is_variadic = false,
                            .explicit_ret = owner_ty,
                            .is_enum_ctor = true,
                        };
                        try state.callable_headers.put(a, entry.id.idx, sig);
                    }
                }
            }
        },
        .primary_ctor_field => |pcf| {
            const top = unwrapMacroItem(lowered.lowered_items[pcf.item.index()].item);
            if (getContainerMember(top, pcf.member_idx)) |mem| {
                if (mem.* == .primary_ctor and pcf.param_idx < mem.primary_ctor.params.len) {
                    if (unwrapHirParam(mem.primary_ctor.params[pcf.param_idx])) |hp| {
                        if (hp.ty) |ht| {
                            try state.explicit_var_types.put(a, entry.id.idx, try resolveHirTypeInEnv(&env, ht));
                        }
                    }
                }
            }
        },
        .foreign_member => |fm| {
            const top = unwrapMacroItem(lowered.lowered_items[fm.item.index()].item);
            if (top.* == .foreign and fm.member_idx < top.foreign.members.len) {
                const mem = &top.foreign.members[fm.member_idx];
                if (mem.* == .func) {
                    const sig = try buildFuncHeaderSig(&env, a, .{ .def = entry.id }, self_refs, mem.func, true, diags, fid);
                    try state.callable_headers.put(a, entry.id.idx, sig);
                }
            }
        },
        .binding_var => |bv| {
            const top = unwrapMacroItem(lowered.lowered_items[bv.item.index()].item);
            const binding_opt: ?common.Binding = if (bv.member_idx) |midx| blk: {
                const mem = getContainerMember(top, midx) orelse break :blk null;
                break :blk if (mem.* == .binding) mem.binding else null;
            } else if (top.* == .binding) top.binding else null;

            if (binding_opt) |b| {
                if (b.ty) |ht| {
                    const ann = try resolveHirTypeInEnv(&env, ht);
                    const extracted = extractPatternTypeAt(db, b.pattern, ann, bv.pat_ordinal);
                    if (extracted) |et| try state.explicit_var_types.put(a, entry.id.idx, et);
                }
            }
        },
    }
}

/// 比较两个可调用声明的形参类型序列是否相同。
fn sameCallableParamTypes(db: *Database, a_def: DefId, b_def: DefId) bool {
    const sa = db.callableHeaderSig(.{ .def = a_def }) catch return false;
    const sb = db.callableHeaderSig(.{ .def = b_def }) catch return false;
    return nominal_model_mod.callableParamsAlphaEqual(db, sa.params, sb.params);
}

/// 校验同一包顶层函数的签名重载冲突（形参类型列表相同）。
fn validateTopLevelOverloads(
    db: *Database,
    a: std.mem.Allocator,
    state: *const PackageState,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
) PlatformError!void {
    var funcs_by_name: std.AutoHashMapUnmanaged(InternedId, std.ArrayListUnmanaged(DefId)) = .empty;
    defer {
        var it = funcs_by_name.valueIterator();
        while (it.next()) |list| list.deinit(db.gpa);
        funcs_by_name.deinit(db.gpa);
    }
    for (state.defs) |entry| {
        if (entry.owner != null or entry.kind != .func_) continue;
        const gop = try funcs_by_name.getOrPut(db.gpa, entry.name);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        for (gop.value_ptr.items) |prev_def| {
            if (!sameCallableParamTypes(db, prev_def, entry.id)) continue;
            const origin = entry.origin orelse continue;
            const fid = origin.fileId();
            const lowered = try db.lower(fid);
            const range = nominal_model_mod.memberOriginRange(lowered, origin);
            try diags.append(a, .{
                .file = fid,
                .range = range,
                .severity = .err,
                .source = .typeck,
                .message = "同一作用域内存在参数签名冲突的重载函数",
            });
            break;
        }
        try gop.value_ptr.append(db.gpa, entry.id);
    }
}

/// 校验同一包顶层声明的同名重定义；可调用声明之间的重载不在此规则报错。
fn validateTopLevelRedefinitions(
    db: *Database,
    a: std.mem.Allocator,
    state: *const PackageState,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
) PlatformError!void {
    const Seen = struct { def: DefId, kind: SymbolKind };
    var seen: std.StringHashMapUnmanaged(Seen) = .empty;
    defer seen.deinit(db.gpa);
    for (state.defs) |entry| {
        if (entry.owner != null) continue;
        if (entry.flags.is_entry_main) continue;
        switch (entry.kind) {
            .variable, .constant, .class_, .struct_, .enum_, .interface_, .type_alias, .func_, .macro_ => {},
            else => continue,
        }
        const name = db.strings.get(entry.name);
        if (seen.get(name)) |prev| {
            const both_callable = (prev.kind == .func_ and entry.kind == .func_) or
                (prev.kind == .macro_ and entry.kind == .macro_);
            if (both_callable) continue;
            const origin = entry.origin orelse continue;
            const fid = origin.fileId();
            const lowered = try db.lower(fid);
            const range = nominal_model_mod.memberOriginRange(lowered, origin);
            try diags.append(a, .{
                .file = fid,
                .range = range,
                .severity = .err,
                .source = .typeck,
                .message = "同一作用域内重复定义标识符",
            });
        } else {
            try seen.put(db.gpa, name, .{ .def = entry.id, .kind = entry.kind });
        }
    }
}

/// 递归统计祖先接口定义；同一接口在祖先闭包中出现次数超过 1 时标记重复。
fn collectDuplicateAncestorInterfaces(
    db: *Database,
    state: *const PackageState,
    ty: TypeId,
    counts: *std.AutoHashMapUnmanaged(DefId, u32),
    path: *std.AutoHashMapUnmanaged(DefId, void),
    dup: *bool,
    depth: u8,
) PlatformError!void {
    if (depth > 32) return;
    const data = db.types.get(ty);
    if (data != .nominal) return;
    const def = data.nominal.def;
    if (path.contains(def)) return;
    const ps = if (def.pkg == state.pkg_id) state else db.packageState(def.pkg) catch |err| switch (err) {
        error.FileCompacted => return err,
        else => return,
    };
    const entry = ps.getDef(def.idx) orelse return;
    if (entry.kind == .interface_) {
        const prev = counts.get(def) orelse 0;
        try counts.put(db.gpa, def, prev + 1);
        if (prev >= 1) dup.* = true;
    }
    const nh = ps.nominal_headers.get(def.idx) orelse return;
    try path.put(db.gpa, def, {});
    defer _ = path.remove(def);
    for (nh.supertypes) |st_ty| {
        try collectDuplicateAncestorInterfaces(db, state, st_ty, counts, path, dup, depth + 1);
    }
}

/// 收集接口及其继承接口中的抽象成员。
fn collectInterfaceRequiredMembers(
    db: *Database,
    state: *const PackageState,
    iface_def: DefId,
    out: *std.ArrayListUnmanaged(DefId),
    depth: u8,
) PlatformError!void {
    if (depth > 8) return;
    const ps = if (iface_def.pkg == state.pkg_id) state else db.packageState(iface_def.pkg) catch |err| switch (err) {
        error.FileCompacted => return err,
        else => return,
    };
    const entry = ps.getDef(iface_def.idx) orelse return;
    for (entry.members) |m_def| {
        const me = try db.getDef(m_def);
        if (me.kind != .method and me.kind != .func_ and me.kind != .prop) continue;
        if (me.flags.has_body and !me.flags.is_abstract) continue;
        try out.append(db.gpa, m_def);
    }
    const nh = ps.nominal_headers.get(iface_def.idx) orelse return;
    for (nh.supertypes) |st| {
        const sd = db.types.get(st);
        if (sd != .nominal) continue;
        const se = try db.getDef(sd.nominal.def);
        if (se.kind == .interface_) try collectInterfaceRequiredMembers(db, state, sd.nominal.def, out, depth + 1);
    }
}

/// 判定 extend 自身或其被扩展类型是否提供了接口成员实现。
fn extendProvidesInterfaceMember(
    db: *Database,
    state: *const PackageState,
    ext_entry: *const DefEntry,
    target_entry: ?*const DefEntry,
    target_kind: ExtendTargetKind,
    req_entry: *const DefEntry,
    iface_ty: TypeId,
) PlatformError!bool {
    const req_is_fn = req_entry.kind == .method or req_entry.kind == .func_;
    const req_static = req_entry.flags.is_static;
    const req_arity = if (req_is_fn) blk: {
        const h = db.callableHeaderSig(.{ .def = req_entry.id }) catch break :blk @as(?usize, null);
        break :blk @as(?usize, h.params.len);
    } else null;
    const check_entry = struct {
        fn run(d: *Database, ps: *const PackageState, owner: *const DefEntry, name: ids.InternedId, req_is_fn_: bool, req_static_: bool, req_arity_: ?usize, allow_abstract: bool) bool {
            for (owner.members) |m_def| {
                const me = ps.getDef(m_def.idx) orelse continue;
                if (me.name != name) continue;
                const me_is_fn = me.kind == .method or me.kind == .func_;
                if (req_is_fn_ != me_is_fn) continue;
                if (me.flags.is_static != req_static_) continue;
                if (!allow_abstract and (me.flags.is_abstract or !me.flags.has_body)) continue;
                if (allow_abstract and !me_is_fn and me.kind != .prop) continue;
                if (req_arity_) |ra| {
                    const mh = d.callableHeaderSig(.{ .def = me.id }) catch continue;
                    if (mh.params.len != ra) continue;
                }
                return true;
            }
            return false;
        }
    };
    if (check_entry.run(db, state, ext_entry, req_entry.name, req_is_fn, req_static, req_arity, false)) return true;
    // 目标类型自身及其继承链（父类、接口默认实现）已提供的成员同样满足接口义务。
    if (target_entry) |te| {
        var work: std.ArrayListUnmanaged(DefId) = .empty;
        defer work.deinit(db.gpa);
        var visited: std.AutoHashMapUnmanaged(DefId, void) = .empty;
        defer visited.deinit(db.gpa);
        work.append(db.gpa, te.id) catch {};
        while (work.pop()) |cur_def| {
            if (visited.contains(cur_def)) continue;
            visited.put(db.gpa, cur_def, {}) catch {};
            const tps = if (cur_def.pkg == state.pkg_id) state else db.packageState(cur_def.pkg) catch |err| switch (err) {
                error.FileCompacted => return err,
                else => continue,
            };
            const oe = tps.getDef(cur_def.idx) orelse continue;
            if (check_entry.run(db, tps, oe, req_entry.name, req_is_fn, req_static, req_arity, true)) return true;
            for (tps.extends) |other_ext| {
                if (other_ext.target_kind != .nominal) continue;
                if (!ids.DefId.eql(other_ext.target_kind.nominal, cur_def)) continue;
                const other_owner = tps.getDef(other_ext.def.idx) orelse continue;
                if (check_entry.run(db, tps, other_owner, req_entry.name, req_is_fn, req_static, req_arity, false)) return true;
            }
            const nh = tps.nominal_headers.get(cur_def.idx) orelse continue;
            for (nh.supertypes) |st| {
                const sd = db.types.get(st);
                if (sd != .nominal) continue;
                work.append(db.gpa, sd.nominal.def) catch {};
            }
        }
    }
    // 同一目标类型在其它 extend 中实现的接口成员也满足约束。
    for (state.extends) |other_ext| {
        if (other_ext.def.idx == ext_entry.id.idx) continue;
        if (!extendTargetKindEql(other_ext.target_kind, target_kind)) continue;
        const other_owner = state.getDef(other_ext.def.idx) orelse continue;
        if (check_entry.run(db, state, other_owner, req_entry.name, req_is_fn, req_static, req_arity, false)) return true;
    }
    var pkg_it = db.packages.valueIterator();
    while (pkg_it.next()) |ps_ptr| {
        const other_ps = ps_ptr.*;
        if (other_ps.pkg_id == state.pkg_id) continue;
        for (other_ps.extends) |other_ext| {
            if (!extendTargetKindEql(other_ext.target_kind, target_kind)) continue;
            const other_owner = other_ps.getDef(other_ext.def.idx) orelse continue;
            if (check_entry.run(db, other_ps, other_owner, req_entry.name, req_is_fn, req_static, req_arity, false)) return true;
        }
    }
    // 基础类型扩展：接口形参为该基础类型自身的同名内置运算符由核心库内建提供。
    if (target_kind == .prim and req_entry.flags.is_operator) {
        if (db.types.get(iface_ty) == .nominal) {
            const args = db.types.getList(db.types.get(iface_ty).nominal.args);
            if (args.len == 1) {
                const arg_d = db.types.get(args[0]);
                if (arg_d == .prim and arg_d.prim == target_kind.prim) return true;
            }
        }
    }
    return false;
}

/// 判定接口实例（含父接口）是否提供与 `req` 同名的具体默认实现。
fn interfaceProvidesConcreteMember(db: *Database, state: *const PackageState, iface_ty: TypeId, req: *const DefEntry) PlatformError!bool {
    var work: std.ArrayListUnmanaged(TypeId) = .empty;
    defer work.deinit(db.gpa);
    var visited: std.AutoHashMapUnmanaged(DefId, void) = .empty;
    defer visited.deinit(db.gpa);
    try work.append(db.gpa, iface_ty);
    const req_is_fn = req.kind == .method or req.kind == .func_;
    const req_arity = if (req_is_fn) blk: {
        const h = db.callableHeaderSig(.{ .def = req.id }) catch break :blk @as(?usize, null);
        break :blk @as(?usize, h.params.len);
    } else null;
    while (work.pop()) |cur| {
        const cd = db.types.get(cur);
        if (cd != .nominal) continue;
        const cdef = cd.nominal.def;
        if (visited.contains(cdef)) continue;
        try visited.put(db.gpa, cdef, {});
        const ps = if (cdef.pkg == state.pkg_id) state else db.packageState(cdef.pkg) catch |err| switch (err) {
            error.FileCompacted => return err,
            else => continue,
        };
        const ie = ps.getDef(cdef.idx) orelse continue;
        for (ie.members) |md| {
            const me = ps.getDef(md.idx) orelse continue;
            if (me.name != req.name) continue;
            const me_is_fn = me.kind == .method or me.kind == .func_;
            if (req_is_fn != me_is_fn) continue;
            if (me.flags.is_static != req.flags.is_static) continue;
            if (me.flags.is_abstract or !me.flags.has_body) continue;
            if (req_arity) |ra| {
                const mh = db.callableHeaderSig(.{ .def = me.id }) catch continue;
                if (mh.params.len != ra) continue;
            }
            return true;
        }
        const nh = ps.nominal_headers.get(cdef.idx) orelse continue;
        for (nh.supertypes) |st| try work.append(db.gpa, st);
    }
    return false;
}

/// 校验 `extend T <: I` 必须为本 extend 或目标类型已有的成员实现接口抽象成员。
fn validateExtendInterfaceImplementations(
    db: *Database,
    a: std.mem.Allocator,
    state: *const PackageState,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
) PlatformError!void {
    for (state.extends) |ext| {
        if (ext.implemented_interfaces.len == 0) continue;
        const ext_entry = state.getDef(ext.def.idx) orelse continue;
        const origin = ext_entry.origin orelse continue;
        const fid = origin.fileId();
        const range = try defDeclRange(db, ext_entry.*);
        const target_entry: ?*const DefEntry = switch (ext.target_kind) {
            .nominal => |d| if (d.pkg == state.pkg_id) state.getDef(d.idx) else db.getDef(d) catch null,
            else => null,
        };
        for (ext.implemented_interfaces) |iface_ty| {
            const data = db.types.get(iface_ty);
            if (data != .nominal) continue;
            var reqs: std.ArrayListUnmanaged(DefId) = .empty;
            defer reqs.deinit(db.gpa);
            try collectInterfaceRequiredMembers(db, state, data.nominal.def, &reqs, 0);
            for (reqs.items) |req_def| {
                const rps = if (req_def.pkg == state.pkg_id) state else db.packageState(req_def.pkg) catch |err| switch (err) {
                    error.FileCompacted => return err,
                    else => continue,
                };
                const re = rps.getDef(req_def.idx) orelse continue;
                if (try extendProvidesInterfaceMember(db, state, ext_entry, target_entry, ext.target_kind, re, iface_ty)) continue;
                var satisfied_by_default = false;
                for (ext.implemented_interfaces) |other_iface| {
                    if (other_iface == iface_ty) continue;
                    if (try interfaceProvidesConcreteMember(db, state, other_iface, re)) {
                        satisfied_by_default = true;
                        break;
                    }
                }
                if (satisfied_by_default) continue;
                try diags.append(a, .{
                    .file = fid,
                    .range = range,
                    .severity = .err,
                    .source = .typeck,
                    .message = "接口成员尚未在 extend 或目标类型中实现",
                });
                break;
            }
        }
    }
}

/// 当前文件中可见的跨包扩展及其所属包状态。
const VisibleExtendRef = struct {
    ps: *const PackageState,
    ext: *const ExtendEntry,
};

/// 判定两个 extend 的被扩展目标类型是否相同。
fn extendTargetKindEql(a: ExtendTargetKind, b: ExtendTargetKind) bool {
    return switch (a) {
        .nominal => |da| switch (b) {
            .nominal => |db_def| ids.DefId.eql(da, db_def),
            else => false,
        },
        .prim => |pa| switch (b) {
            .prim => |pb| pa == pb,
            else => false,
        },
        .builtin => |ba| switch (b) {
            .builtin => |bb| ba == bb,
            else => false,
        },
    };
}

/// 判定接口（含祖先接口）是否含有指定名称与种类的默认成员。
fn interfaceHasDefaultMember(db: *Database, iface_def: ids.DefId, name: ids.InternedId, is_prop: bool, depth: u8) bool {
    if (depth > 8) return false;
    const ps = db.packageState(iface_def.pkg) catch return false;
    const entry = ps.getDef(iface_def.idx) orelse return false;
    for (entry.members) |m_def| {
        const me = ps.getDef(m_def.idx) orelse continue;
        if (me.name != name) continue;
        if ((me.kind == .prop) != is_prop) continue;
        if (me.flags.has_body and !me.flags.is_abstract) return true;
    }
    const nh = ps.nominal_headers.get(iface_def.idx) orelse return false;
    for (nh.supertypes) |st| {
        const sd = db.types.get(st);
        if (sd != .nominal) continue;
        if (interfaceHasDefaultMember(db, sd.nominal.def, name, is_prop, depth + 1)) return true;
    }
    return false;
}

/// 查找两个接口共享的同名默认成员；无共享默认成员时返回 `null`。
fn sharedDefaultMember(db: *Database, ps_a: *const PackageState, iface_a: ids.DefId, iface_b: ids.DefId) ?ids.InternedId {
    const ea = ps_a.getDef(iface_a.idx) orelse return null;
    for (ea.members) |m_def| {
        const me = ps_a.getDef(m_def.idx) orelse continue;
        if (me.kind != .prop and me.kind != .method and me.kind != .func_) continue;
        if (!me.flags.has_body or me.flags.is_abstract) continue;
        if (interfaceHasDefaultMember(db, iface_b, me.name, me.kind == .prop, 0)) return me.name;
    }
    return null;
}

/// 判定 extend 自身是否显式提供了指定名称的成员实现。
fn extendProvidesOwnMember(ps: *const PackageState, ext: *const ExtendEntry, name: ids.InternedId) bool {
    const ext_entry = ps.getDef(ext.def.idx) orelse return false;
    for (ext_entry.members) |m_def| {
        const me = ps.getDef(m_def.idx) orelse continue;
        if (me.name != name) continue;
        if ((me.kind == .prop or me.kind == .method or me.kind == .func_) and me.flags.has_body and !me.flags.is_abstract) return true;
    }
    return false;
}

/// 校验不同包可见的扩展同时作用于同一类型且提供同名默认成员时必须在扩展中显式实现。
fn validateCrossPackageExtendDefaultConflicts(
    db: *Database,
    a: std.mem.Allocator,
    state: *const PackageState,
    file_imports: *const std.AutoHashMapUnmanaged(common.FileId, FileImportBundle),
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
) PlatformError!void {
    for (state.files) |fid| {
        const bundle = file_imports.getPtr(fid) orelse continue;
        var dep_set: std.AutoHashMapUnmanaged(PackageId, void) = .empty;
        defer dep_set.deinit(db.gpa);
        for (bundle.globs.items) |gp| {
            if (gp != state.pkg_id) try dep_set.put(db.gpa, gp, {});
        }
        var ep_it = bundle.explicit_pkgs.valueIterator();
        while (ep_it.next()) |vp| {
            if (vp.* != state.pkg_id) try dep_set.put(db.gpa, vp.*, {});
        }
        var ex_it = bundle.explicit.valueIterator();
        while (ex_it.next()) |entries| {
            for (entries.*) |exp| {
                if (exp.def.pkg != state.pkg_id) try dep_set.put(db.gpa, exp.def.pkg, {});
            }
        }
        if (dep_set.count() < 2) continue;

        var visible: std.ArrayListUnmanaged(VisibleExtendRef) = .empty;
        defer visible.deinit(db.gpa);
        var pkg_it = dep_set.keyIterator();
        while (pkg_it.next()) |dp| {
            const dps = db.packageState(dp.*) catch continue;
            for (dps.extends) |*ext| try visible.append(db.gpa, .{ .ps = dps, .ext = ext });
        }
        if (visible.items.len < 2) continue;

        var conflict = false;
        outer: for (visible.items, 0..) |x, i| {
            for (visible.items[i + 1 ..]) |y| {
                if (!extendTargetKindEql(x.ext.target_kind, y.ext.target_kind)) continue;
                for (x.ext.implemented_interfaces) |tx| {
                    const dx = db.types.get(tx);
                    if (dx != .nominal) continue;
                    for (y.ext.implemented_interfaces) |ty| {
                        const dy = db.types.get(ty);
                        if (dy != .nominal) continue;
                        if (ids.DefId.eql(dx.nominal.def, dy.nominal.def)) continue;
                        const ps_x_iface = db.packageState(dx.nominal.def.pkg) catch continue;
                        const member_name = sharedDefaultMember(db, ps_x_iface, dx.nominal.def, dy.nominal.def) orelse continue;
                        if (extendProvidesOwnMember(x.ps, x.ext, member_name) and extendProvidesOwnMember(y.ps, y.ext, member_name)) continue;
                        conflict = true;
                        break :outer;
                    }
                }
            }
        }
        if (!conflict) continue;
        try diags.append(a, .{
            .file = fid,
            .range = .{ .start = 0, .end = 0 },
            .severity = .err,
            .source = .typeck,
            .message = "同一类型的多个扩展提供同名默认成员，必须在扩展中显式实现",
        });
    }
}

/// 校验单个 extend 同时实现多个含同名同签名默认实现接口时必须显式覆写。
fn validateExtendInterfaceDefaultConflicts(
    db: *Database,
    a: std.mem.Allocator,
    state: *const PackageState,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
) PlatformError!void {
    for (state.extends) |ext| {
        if (ext.implemented_interfaces.len < 2) continue;
        const ext_entry = state.getDef(ext.def.idx) orelse continue;
        const origin = ext_entry.origin orelse continue;
        const fid = origin.fileId();
        const range = try defDeclRange(db, ext_entry.*);
        const target_entry: ?*const DefEntry = switch (ext.target_kind) {
            .nominal => |d| if (d.pkg == state.pkg_id) state.getDef(d.idx) else db.getDef(d) catch null,
            else => null,
        };
        for (ext.implemented_interfaces, 0..) |ty_a, i| {
            const da = db.types.get(ty_a);
            if (da != .nominal) continue;
            const ea = db.getDef(da.nominal.def) catch continue;
            for (ext.implemented_interfaces[i + 1 ..]) |ty_b| {
                const db_data = db.types.get(ty_b);
                if (db_data != .nominal) continue;
                const eb = db.getDef(db_data.nominal.def) catch continue;
                for (ea.members) |ma| {
                    const mea = db.getDef(ma) catch continue;
                    if ((mea.kind != .method and mea.kind != .func_ and mea.kind != .prop) or !mea.flags.has_body) continue;
                    var arity_a: usize = 0;
                    if (mea.kind != .prop) {
                        if (db.callableHeaderSig(.{ .def = ma })) |h| arity_a = h.params.len else |_| {}
                    }
                    for (eb.members) |mb| {
                        const meb = db.getDef(mb) catch continue;
                        if ((meb.kind != .method and meb.kind != .func_ and meb.kind != .prop) or !meb.flags.has_body) continue;
                        if (mea.name != meb.name or mea.kind != meb.kind) continue;
                        var arity_b: usize = 0;
                        if (meb.kind != .prop) {
                            if (db.callableHeaderSig(.{ .def = mb })) |h| arity_b = h.params.len else |_| {}
                        }
                        if (arity_a != arity_b) continue;
                        var overridden = false;
                        for (ext_entry.members) |me_def| {
                            const me = state.getDef(me_def.idx) orelse continue;
                            if (me.name == mea.name) {
                                overridden = true;
                                break;
                            }
                        }
                        if (!overridden and try extendProvidesInterfaceMember(db, state, ext_entry, target_entry, ext.target_kind, mea, ty_a)) {
                            overridden = true;
                        }
                        if (!overridden) {
                            try diags.append(a, .{
                                .file = fid,
                                .range = range,
                                .severity = .err,
                                .source = .typeck,
                                .message = "多个接口提供同名默认实现，必须在 extend 中显式实现",
                            });
                        }
                    }
                }
            }
        }
    }
}

/// 校验声明了 const 实例成员函数的 class/struct 必须定义至少一个 const 构造器。
fn validateConstInitRequirements(
    db: *Database,
    a: std.mem.Allocator,
    state: *const PackageState,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
) PlatformError!void {
    for (state.defs) |entry| {
        if (entry.kind != .class_ and entry.kind != .struct_) continue;
        var has_const_method = false;
        var has_const_init = false;
        for (entry.members) |m_def| {
            const me = state.getDef(m_def.idx) orelse continue;
            if ((me.kind == .method or me.kind == .func_) and me.flags.is_const and !me.flags.is_static) has_const_method = true;
            if ((me.kind == .constructor or me.kind == .primary_ctor) and me.flags.is_const) has_const_init = true;
        }
        if (!has_const_method or has_const_init) continue;
        const origin = entry.origin orelse continue;
        try diags.append(a, .{
            .file = origin.fileId(),
            .range = try defDeclRange(db, entry),
            .severity = .err,
            .source = .typeck,
            .message = "包含 const 实例成员函数的类型必须提供 const 构造器",
        });
    }
}

/// 判定接口自身或其祖先是否来自其他包。
fn extendClosureHasImportedInterface(
    db: *Database,
    state: *const PackageState,
    iface_def: DefId,
    depth: u8,
) PlatformError!bool {
    if (depth > 16) return false;
    if (iface_def.pkg != state.pkg_id) return true;
    const ps = state;
    if (ps.nominal_headers.get(iface_def.idx)) |nh| {
        for (nh.supertypes) |st| {
            const sd = db.types.get(st);
            if (sd != .nominal) continue;
            if (try extendClosureHasImportedInterface(db, state, sd.nominal.def, depth + 1)) return true;
        }
    }
    return false;
}

fn validateExtendInterfaces(
    db: *Database,
    a: std.mem.Allocator,
    state: *const PackageState,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
) PlatformError!void {
    for (state.extends) |ext| {
        if (ext.implemented_interfaces.len == 0) continue;
        const ext_entry = state.getDef(ext.def.idx) orelse continue;
        const origin = ext_entry.origin orelse continue;
        const fid = origin.fileId();
        const range = try defDeclRange(db, ext_entry.*);
        for (ext.implemented_interfaces) |iface_ty| {
            const data = db.types.get(iface_ty);
            if (data != .nominal) continue;
            const iface_def = data.nominal.def;
            const target_nom_def: ?DefId = switch (ext.target_kind) {
                .nominal => |d| d,
                else => null,
            };
            const iface_entry = if (iface_def.pkg == state.pkg_id) state.getDef(iface_def.idx) else db.getDef(iface_def) catch null;
            const ie = iface_entry orelse continue;
            if (ie.kind != .interface_) {
                try diags.append(a, .{
                    .file = fid,
                    .range = range,
                    .severity = .err,
                    .source = .typeck,
                    .message = "extend 实现目标必须是接口类型",
                });
                continue;
            }
            if (target_nom_def) |td| {
                const target_is_imported = td.pkg != state.pkg_id;
                if (target_is_imported and iface_def.pkg != state.pkg_id) {
                    try diags.append(a, .{
                        .file = fid,
                        .range = range,
                        .severity = .err,
                        .source = .typeck,
                        .message = "导入类型不能 extend 导入接口",
                    });
                }
                const te = if (td.pkg == state.pkg_id) state.getDef(td.idx) else db.getDef(td) catch null;
                if (te) |t| if (t.kind == .struct_ and t.flags.is_c) {
                    try diags.append(a, .{
                        .file = fid,
                        .range = range,
                        .severity = .err,
                        .source = .typeck,
                        .message = "@C 结构类型不能通过 extend 实现接口",
                    });
                };
            }
            if (db.types.known.any_iface) |any_def| {
                if (ids.DefId.eql(iface_def, any_def)) {
                    try diags.append(a, .{
                        .file = fid,
                        .range = range,
                        .severity = .err,
                        .source = .typeck,
                        .message = "Any 接口不能通过 extend 实现",
                    });
                }
            }
            try nominal_attrs_mod.checkExtendInterface(a, diags, fid, range, state.pkg_id, ie);
        }
    }
}

/// 校验 `extend` 体内 `mut` 成员的合法性：仅 struct 扩展允许 `mut` 函数，
/// 非 struct 扩展允许 `mut prop`，基础类型扩展拒绝任何显式 `mut` 成员（与 cjc CheckExtendAttribute 一致）。
fn validateExtendMutModifiers(
    db: *Database,
    a: std.mem.Allocator,
    state: *const PackageState,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
) PlatformError!void {
    for (state.extends) |ext| {
        const ext_entry = state.getDef(ext.def.idx) orelse continue;
        for (ext_entry.members) |m_def| {
            const me = state.getDef(m_def.idx) orelse continue;
            if (!me.flags.is_mut) continue;
            const bad = switch (ext.target_kind) {
                .prim => true,
                .nominal => |target_def| blk: {
                    const entry = if (target_def.pkg == state.pkg_id) state.getDef(target_def.idx) else db.getDef(target_def) catch null;
                    const is_struct = entry != null and entry.?.kind == .struct_;
                    break :blk !is_struct and me.kind != .prop;
                },
                else => false,
            };
            if (!bad) continue;
            const orig = me.origin orelse continue;
            const fid = orig.fileId();
            const lowered = try db.lower(fid);
            const range = nominal_model_mod.memberOriginRange(lowered, orig);
            try diag_emitter.emit(diags, a, fid, range, .typeck, .sema_invalid_mut_modifier_extend_of_struct);
        }
    }
}

/// 递归收集接口自身及其祖先接口的定义句柄，供 extend/实现检查使用。
fn collectIfaceDefsRecursive(
    db: *Database,
    state: *const PackageState,
    iface_def: DefId,
    out: *std.ArrayListUnmanaged(DefId),
    depth: u8,
) PlatformError!void {
    if (depth > 16) return;
    for (out.items) |x| if (ids.DefId.eql(x, iface_def)) return;
    const ps = if (iface_def.pkg == state.pkg_id) state else db.packageState(iface_def.pkg) catch |err| switch (err) {
        error.FileCompacted => return err,
        else => return,
    };
    if (ps.getDef(iface_def.idx) == null) return;
    try out.append(db.gpa, iface_def);
    const nh = ps.nominal_headers.get(iface_def.idx) orelse return;
    for (nh.supertypes) |st| {
        const sd = db.types.get(st);
        if (sd != .nominal) continue;
        const se = db.getDef(sd.nominal.def) catch continue;
        if (se.kind == .interface_) try collectIfaceDefsRecursive(db, state, sd.nominal.def, out, depth + 1);
    }
}

/// 递归收集名义类型继承链上的全部直接/间接接口定义。
fn collectSupertypesIfaceDefs(
    db: *Database,
    state: *const PackageState,
    def: DefId,
    out: *std.ArrayListUnmanaged(DefId),
    depth: u8,
) PlatformError!void {
    if (depth > 16) return;
    const ps = if (def.pkg == state.pkg_id) state else db.packageState(def.pkg) catch |err| switch (err) {
        error.FileCompacted => return err,
        else => return,
    };
    const nh = ps.nominal_headers.get(def.idx) orelse return;
    for (nh.supertypes) |st| {
        const sd = db.types.get(st);
        if (sd != .nominal) continue;
        const se = db.getDef(sd.nominal.def) catch continue;
        if (se.kind == .interface_) {
            try collectIfaceDefsRecursive(db, state, sd.nominal.def, out, 0);
        } else {
            try collectSupertypesIfaceDefs(db, state, sd.nominal.def, out, depth + 1);
        }
    }
}

/// 检查实现/覆写接口成员的 `@!Hide` 一致性与返回类型兼容性。
fn validateInterfaceMemberCompatibility(
    db: *Database,
    a: std.mem.Allocator,
    state: *const PackageState,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
) PlatformError!void {
    const Checker = struct {
        fn hideInfo(db_: *Database, state_: *const PackageState, e: *const DefEntry) ?bool {
            if (e.annotation.has_hide) return e.annotation.hide_checked;
            if (e.owner) |o| {
                const oe = if (o.pkg == state_.pkg_id) state_.getDef(o.idx) else db_.getDef(o) catch null;
                if (oe) |x| if (x.annotation.has_hide) return x.annotation.hide_checked;
            }
            return null;
        }
        fn checkMember(
            db_: *Database,
            a_: std.mem.Allocator,
            state_: *const PackageState,
            diags_: *std.ArrayListUnmanaged(common.Diagnostic),
            fid: common.FileId,
            range: common.TextRange,
            owner_entry: *const DefEntry,
            me: *const DefEntry,
            iface_defs: []const DefId,
        ) PlatformError!void {
            const me_fn = me.kind == .func_ or me.kind == .method;
            const me_h = db_.callableHeaderSig(.{ .def = me.id }) catch null;
            const derived_hide = hideInfo(db_, state_, me) orelse hideInfo(db_, state_, owner_entry);
            var reported = false;
            for (iface_defs) |idef| {
                const ips = if (idef.pkg == state_.pkg_id) state_ else db_.packageState(idef.pkg) catch |err| switch (err) {
                    error.FileCompacted => return err,
                    else => continue,
                };
                const ie = ips.getDef(idef.idx) orelse continue;
                for (ie.members) |bm_def| {
                    const be = ips.getDef(bm_def.idx) orelse continue;
                    if (be.name != me.name) continue;
                    const be_fn = be.kind == .func_ or be.kind == .method;
                    if (me_fn != be_fn) continue;
                    if (me_fn) {
                        const bh = db_.callableHeaderSig(.{ .def = be.id }) catch continue;
                        if (me_h) |mh| if (mh.params.len != bh.params.len) continue;
                    }
                    const dv: u8 = switch (me.declared_vis) {
                        .private => 0,
                        .internal => 1,
                        .protected => 2,
                        .public => 3,
                    };
                    const bv: u8 = switch (be.declared_vis) {
                        .private => 0,
                        .internal => 1,
                        .protected => 2,
                        .public => 3,
                    };
                    if (dv < bv) {
                        try diags_.append(a_, .{ .file = fid, .range = range, .severity = .err, .source = .typeck, .message = "实现成员可见性不能低于接口成员" });
                        reported = true;
                        break;
                    }
                    const base_hide = hideInfo(db_, state_, be) orelse hideInfo(db_, state_, ie);
                    if (derived_hide) |dh| {
                        if (base_hide == null or base_hide.? != dh) {
                            try diags_.append(a_, .{ .file = fid, .range = range, .severity = .err, .source = .typeck, .message = "接口成员应标记匹配的 @!Hide" });
                            reported = true;
                            break;
                        }
                    }
                }
                if (reported) break;
            }
        }
    };

    for (state.defs) |entry| {
        if (entry.kind != .class_ and entry.kind != .struct_ and entry.kind != .interface_) continue;
        var ifaces: std.ArrayListUnmanaged(DefId) = .empty;
        defer ifaces.deinit(db.gpa);
        try collectSupertypesIfaceDefs(db, state, entry.id, &ifaces, 0);
        if (ifaces.items.len == 0) continue;
        for (entry.members) |m_def| {
            const me = state.getDef(m_def.idx) orelse continue;
            if (me.kind != .func_ and me.kind != .method) continue;
            const mo = me.origin orelse continue;
            const lowered = try db.lower(mo.fileId());
            const range = nominal_model_mod.memberOriginRange(lowered, mo);
            try Checker.checkMember(db, a, state, diags, mo.fileId(), range, &entry, me, ifaces.items);
        }
        // 将成员 DefId 列表展开为接口定义列表用于统一比较
    }
    for (state.extends) |ext| {
        const ext_entry = state.getDef(ext.def.idx) orelse continue;
        var ifaces: std.ArrayListUnmanaged(DefId) = .empty;
        defer ifaces.deinit(db.gpa);
        for (ext.implemented_interfaces) |it| {
            const idata = db.types.get(it);
            if (idata != .nominal) continue;
            try collectIfaceDefsRecursive(db, state, idata.nominal.def, &ifaces, 0);
        }
        if (ifaces.items.len == 0) continue;
        const orig = ext_entry.origin orelse continue;
        const fid = orig.fileId();
        for (ext_entry.members) |m_def| {
            const me = state.getDef(m_def.idx) orelse continue;
            if (me.kind != .func_ and me.kind != .method) continue;
            const mo = me.origin orelse continue;
            const lowered = try db.lower(mo.fileId());
            const range = nominal_model_mod.memberOriginRange(lowered, mo);
            try Checker.checkMember(db, a, state, diags, fid, range, ext_entry, me, ifaces.items);
        }
    }
}

fn typeHasOpenParams(db: *Database, ty: TypeId, depth: u8) bool {
    if (depth > 8) return true;
    return switch (db.types.get(ty)) {
        .type_param, .class_this => true,
        .nominal => |n| blk: {
            for (db.types.getList(n.args)) |arg| if (typeHasOpenParams(db, arg, depth + 1)) break :blk true;
            break :blk false;
        },
        .tuple => |list| blk: {
            for (db.types.getList(list)) |el| if (typeHasOpenParams(db, el, depth + 1)) break :blk true;
            break :blk false;
        },
        .func => |f| blk: {
            if (typeHasOpenParams(db, f.ret, depth + 1)) break :blk true;
            for (db.types.getList(f.params)) |p| if (typeHasOpenParams(db, p, depth + 1)) break :blk true;
            break :blk false;
        },
        .quest => true,
        else => false,
    };
}

/// 对多继承/多接口实现检查返回类型兼容与泛型约束不变量。
fn validateMultiBaseCompatibility(
    db: *Database,
    a: std.mem.Allocator,
    state: *const PackageState,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
) PlatformError!void {
    const check_impl = struct {
        fn runFn(
            db_: *Database,
            a_: std.mem.Allocator,
            diags_: *std.ArrayListUnmanaged(common.Diagnostic),
            fid: common.FileId,
            range: common.TextRange,
            d: *const DefEntry,
            b: *const DefEntry,
        ) PlatformError!void {
            const dh = db_.callableHeaderSig(.{ .def = d.id }) catch return;
            const bh = db_.callableHeaderSig(.{ .def = b.id }) catch return;
            // 泛型形参约束不得比任一基函数更严格
            if (d.flags.is_override or d.flags.is_redef) {
                for (dh.where_bounds) |dwb| {
                    const ds = db_.types.get(dwb.subject);
                    if (ds != .type_param) continue;
                    for (bh.where_bounds) |bwb| {
                        const bs = db_.types.get(bwb.subject);
                        if (bs != .type_param or bs.type_param.index != ds.type_param.index) continue;
                        for (dwb.upper_bounds) |dub| {
                            var ok = false;
                            for (bwb.upper_bounds) |bub| {
                                if (bub == dub or try subtype_mod.isSubtype(db_, fid, bub, dub, .{})) {
                                    ok = true;
                                    break;
                                }
                            }
                            if (!ok) {
                                try diags_.append(a_, .{ .file = fid, .range = range, .severity = .err, .source = .typeck, .message = "泛型形参约束不得比基函数更严格" });
                                return;
                            }
                        }
                    }
                }
            }
            if (bh.type_params.len > 0 or dh.type_params.len > 0) return;
            if (dh.explicit_ret != null and bh.explicit_ret != null) {
                const dr = dh.explicit_ret.?;
                const br = bh.explicit_ret.?;
                if (dr != TypeInterner.err_ty and br != TypeInterner.err_ty and dr != br and !typeHasOpenParams(db_, dr, 0) and !typeHasOpenParams(db_, br, 0)) {
                    if (!try subtype_mod.isSubtype(db_, fid, dr, br, .{})) {
                        try diags_.append(a_, .{ .file = fid, .range = range, .severity = .err, .source = .typeck, .message = "函数返回类型与被覆写或实现的基函数不兼容" });
                    }
                }
            }
        }
    };

    for (state.defs) |entry| {
        const nh = state.nominal_headers.get(entry.id.idx) orelse continue;
        if (entry.kind != .class_ and entry.kind != .struct_ and entry.kind != .interface_) continue;
        // 子类覆写父类通过 extend 默认接口实现的不允许直接声明同名函数
        if (entry.kind == .class_) {
            var super_def: ?DefId = null;
            for (nh.supertypes) |st| {
                const sd = db.types.get(st);
                if (sd != .nominal) continue;
                if (db.getDef(sd.nominal.def)) |se| {
                    if (se.kind == .class_) {
                        super_def = sd.nominal.def;
                        break;
                    }
                } else |_| {}
            }
            if (super_def) |sdef| {
                const sps = if (sdef.pkg == state.pkg_id) state else db.packageState(sdef.pkg) catch null;
                if (sps) |super_state| {
                    for (super_state.extends) |ext| {
                        if (ext.target_kind != .nominal or !ids.DefId.eql(ext.target_kind.nominal, sdef)) continue;
                        const ext_entry = super_state.getDef(ext.def.idx) orelse continue;
                        for (entry.members) |md| {
                            const me = state.getDef(md.idx) orelse continue;
                            if (me.kind != .func_ and me.kind != .method and me.kind != .prop) continue;
                            for (ext_entry.members) |emd| {
                                const eme = super_state.getDef(emd.idx) orelse continue;
                                if (eme.name != me.name) continue;
                                if (eme.flags.is_static != me.flags.is_static) continue;
                                if ((eme.kind == .func_ or eme.kind == .method) and (me.kind == .func_ or me.kind == .method)) {
                                    if (!sameCallableParamTypes(db, me.id, eme.id)) continue;
                                } else if (eme.kind != me.kind) continue;
                                const mo = me.origin orelse continue;
                                const lowered = try db.lower(mo.fileId());
                                try diag_emitter.emit(diags, a, mo.fileId(), nominal_model_mod.memberOriginRange(lowered, mo), .typeck, .sema_extend_function_cannot_overridden);
                                break;
                            }
                        }
                        var ifaces2: std.ArrayListUnmanaged(DefId) = .empty;
                        defer ifaces2.deinit(db.gpa);
                        for (ext.implemented_interfaces) |it| {
                            const idata = db.types.get(it);
                            if (idata != .nominal) continue;
                            const ie2 = db.getDef(idata.nominal.def) catch continue;
                            if (ie2.kind == .interface_) try collectIfaceDefsRecursive(db, state, idata.nominal.def, &ifaces2, 0);
                        }
                        for (entry.members) |md| {
                            const me = state.getDef(md.idx) orelse continue;
                            if ((me.kind != .func_ and me.kind != .method) or me.flags.is_override or me.flags.is_redef) continue;
                            for (ifaces2.items) |idef| {
                                const ips = if (idef.pkg == state.pkg_id) state else db.packageState(idef.pkg) catch |err| switch (err) {
                                    error.FileCompacted => return err,
                                    else => continue,
                                };
                                const ie = ips.getDef(idef.idx) orelse continue;
                                for (ie.members) |bm| {
                                    const be = ips.getDef(bm.idx) orelse continue;
                                    if (be.name != me.name or !be.flags.has_body) continue;
                                    const mo = me.origin orelse continue;
                                    const lowered = try db.lower(mo.fileId());
                                    try diags.append(a, .{ .file = mo.fileId(), .range = nominal_model_mod.memberOriginRange(lowered, mo), .severity = .err, .source = .typeck, .message = "不能直接覆写父类型通过 extend 提供的接口默认实现" });
                                }
                            }
                        }
                    }
                }
            }
        }
    }
    for (state.extends) |ext| {
        const ext_entry = state.getDef(ext.def.idx) orelse continue;
        var bases: std.ArrayListUnmanaged(DefId) = .empty;
        defer bases.deinit(db.gpa);
        for (ext.implemented_interfaces) |it| {
            const idata = db.types.get(it);
            if (idata != .nominal) continue;
            const ie2 = db.getDef(idata.nominal.def) catch continue;
            if (ie2.kind == .interface_) try collectIfaceDefsRecursive(db, state, idata.nominal.def, &bases, 0);
        }
        if (bases.items.len == 0) continue;
        for (ext_entry.members) |md| {
            const me = state.getDef(md.idx) orelse continue;
            if (me.kind != .func_ and me.kind != .method) continue;
            const mo = me.origin orelse continue;
            const lowered = try db.lower(mo.fileId());
            const range = nominal_model_mod.memberOriginRange(lowered, mo);
            const dh = db.callableHeaderSig(.{ .def = me.id }) catch continue;
            for (bases.items) |idef| {
                const ips = if (idef.pkg == state.pkg_id) state else db.packageState(idef.pkg) catch |err| switch (err) {
                    error.FileCompacted => return err,
                    else => continue,
                };
                const ie = ips.getDef(idef.idx) orelse continue;
                for (ie.members) |bm| {
                    const be = ips.getDef(bm.idx) orelse continue;
                    if (be.name != me.name) continue;
                    if ((be.kind != .func_ and be.kind != .method) or be.flags.is_static != me.flags.is_static) continue;
                    const bh = db.callableHeaderSig(.{ .def = be.id }) catch continue;
                    if (bh.params.len != dh.params.len) continue;
                    if (!sameCallableParamTypes(db, me.id, be.id)) continue;
                    try check_impl.runFn(db, a, diags, mo.fileId(), range, me, be);
                }
            }
        }
    }
}

/// 校验多个父接口提供同名但声明种类不一致的成员（函数与属性/字段冲突）。
fn validateInheritedMemberKindConflicts(
    db: *Database,
    a: std.mem.Allocator,
    state: *const PackageState,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
) PlatformError!void {
    const Chk = struct {
        fn checkList(db_: *Database, a_: std.mem.Allocator, state_: *const PackageState, diags_: *std.ArrayListUnmanaged(common.Diagnostic), fid: common.FileId, range: common.TextRange, ifaces: []const DefId) PlatformError!void {
            var mems: std.ArrayListUnmanaged(DefId) = .empty;
            defer mems.deinit(db_.gpa);
            for (ifaces) |idef| {
                const ips = if (idef.pkg == state_.pkg_id) state_ else db_.packageState(idef.pkg) catch |err| switch (err) {
                    error.FileCompacted => return err,
                    else => continue,
                };
                const ie = ips.getDef(idef.idx) orelse continue;
                for (ie.members) |md| try mems.append(db_.gpa, md);
            }
            for (mems.items, 0..) |d1, i| {
                const e1 = if (d1.pkg == state_.pkg_id) state_.getDef(d1.idx) orelse continue else db_.getDef(d1) catch continue;
                const c1 = (e1.kind == .func_ or e1.kind == .method);
                for (mems.items[i + 1 ..]) |d2| {
                    const e2 = if (d2.pkg == state_.pkg_id) state_.getDef(d2.idx) orelse continue else db_.getDef(d2) catch continue;
                    if (e1.name != e2.name) continue;
                    const c2 = (e2.kind == .func_ or e2.kind == .method);
                    if (c1 != c2) {
                        try diags_.append(a_, .{ .file = fid, .range = range, .severity = .err, .source = .typeck, .message = "继承的同名成员声明种类不一致" });
                        return;
                    }
                    if (c1 and c2 and e1.flags.is_static == e2.flags.is_static and
                        e1.flags.is_const != e2.flags.is_const and sameCallableParamTypes(db_, d1, d2))
                    {
                        try diags_.append(a_, .{ .file = fid, .range = range, .severity = .err, .source = .typeck, .message = "继承的同名函数 const 修饰不一致" });
                        return;
                    }
                }
            }
        }
    };
    for (state.defs) |entry| {
        if (entry.kind == .class_ or entry.kind == .struct_ or entry.kind == .interface_) {
            if (state.nominal_models.get(entry.id.idx)) |model| {
                for (model.pairs) |pair| {
                    const de = if (pair.derived.pkg == state.pkg_id) state.getDef(pair.derived.idx) orelse continue else db.getDef(pair.derived) catch continue;
                    const be = if (pair.base.pkg == state.pkg_id) state.getDef(pair.base.idx) orelse continue else db.getDef(pair.base) catch continue;
                    if (de.kind != .method and de.kind != .func_) continue;
                    if (be.kind != .method and be.kind != .func_) continue;
                    if (de.flags.is_static != be.flags.is_static) continue;
                    if (de.flags.is_const == be.flags.is_const) continue;
                    if (!sameCallableParamTypes(db, pair.derived, pair.base)) continue;
                    const m_orig = de.origin orelse continue;
                    const m_fid = m_orig.fileId();
                    const lowered = try db.lower(m_fid);
                    try diags.append(a, .{
                        .file = m_fid,
                        .range = nominal_model_mod.memberOriginRange(lowered, m_orig),
                        .severity = .err,
                        .source = .typeck,
                        .message = "继承的同名函数 const 修饰不一致",
                    });
                }
            }
        }
    }
    for (state.defs) |entry| {
        if (entry.kind != .class_ and entry.kind != .struct_ and entry.kind != .interface_) continue;
        const origin = entry.origin orelse continue;
        const fid = origin.fileId();
        const range = try defDeclRange(db, entry);
        var ifaces: std.ArrayListUnmanaged(DefId) = .empty;
        defer ifaces.deinit(db.gpa);
        try collectSupertypesIfaceDefs(db, state, entry.id, &ifaces, 0);
        if (ifaces.items.len < 2) continue;
        try Chk.checkList(db, a, state, diags, fid, range, ifaces.items);
    }
    for (state.extends) |ext| {
        if (ext.implemented_interfaces.len < 2) continue;
        const ee = state.getDef(ext.def.idx) orelse continue;
        const origin = ee.origin orelse continue;
        var ifaces: std.ArrayListUnmanaged(DefId) = .empty;
        defer ifaces.deinit(db.gpa);
        for (ext.implemented_interfaces) |it| {
            const idata = db.types.get(it);
            if (idata != .nominal) continue;
            const ie = db.getDef(idata.nominal.def) catch continue;
            if (ie.kind == .interface_) try collectIfaceDefsRecursive(db, state, idata.nominal.def, &ifaces, 0);
        }
        try Chk.checkList(db, a, state, diags, origin.fileId(), try defDeclRange(db, ee.*), ifaces.items);
    }
}

fn validateMiscDeclarationRules(
    db: *Database,
    a: std.mem.Allocator,
    state: *const PackageState,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
) PlatformError!void {
    // foreign 块内同名函数不可重载；@C 函数形参与返回类型必须满足 CType
    for (state.defs, 0..) |entry, idx| {
        if (entry.kind != .func_) continue;
        const origin = entry.origin orelse continue;
        const fid = origin.fileId();
        const range = try defDeclRange(db, entry);
        if (origin == .foreign_member) {
            for (state.defs[0..idx]) |prev| {
                if (prev.kind != .func_) continue;
                const po = prev.origin orelse continue;
                if (po != .foreign_member) continue;
                if (po.foreign_member.item != origin.foreign_member.item) continue;
                if (prev.name != entry.name) continue;
                try diags.append(a, .{ .file = fid, .range = range, .severity = .err, .source = .typeck, .message = "foreign 块内重复定义同名函数" });
                break;
            }
        }
        if (entry.flags.is_c) {
            if (state.callable_headers.get(entry.id.idx)) |hdr| {
                for (hdr.params) |p| {
                    if (p.ty == TypeInterner.unit_ty or !try subtype_mod.isCType(db, p.ty)) {
                        try diags.append(a, .{ .file = fid, .range = range, .severity = .err, .source = .typeck, .message = "CFunc 形参类型必须满足 CType 约束" });
                    }
                }
                if (hdr.explicit_ret) |ret| {
                    if (ret != TypeInterner.err_ty and !try subtype_mod.isCType(db, ret)) {
                        try diags.append(a, .{ .file = fid, .range = range, .severity = .err, .source = .typeck, .message = "CFunc 返回类型必须满足 CType 约束" });
                    }
                }
            }
        }
    }

    // 容器内同名函数不可混用 static 与非 static，也不可有相同形参类型列表
    for (state.defs) |entry| {
        if (entry.members.len < 2) continue;
        for (entry.members, 0..) |m_def, mi| {
            const me = state.getDef(m_def.idx) orelse continue;
            if (me.kind != .func_ and me.kind != .method) continue;
            const mo = me.origin orelse continue;
            const mfid = mo.fileId();
            const lowered = try db.lower(mfid);
            const mrange = nominal_model_mod.memberOriginRange(lowered, mo);
            for (entry.members[0..mi]) |pm_def| {
                const pm = state.getDef(pm_def.idx) orelse continue;
                if ((pm.kind != .func_ and pm.kind != .method) or pm.name != me.name) continue;
                if (pm.flags.is_static != me.flags.is_static) {
                    try diags.append(a, .{ .file = mfid, .range = mrange, .severity = .err, .source = .typeck, .message = "同名重载函数不能混用 static 与非 static" });
                    break;
                }
                if (sameCallableParamTypes(db, pm.id, me.id)) {
                    try diags.append(a, .{ .file = mfid, .range = mrange, .severity = .err, .source = .typeck, .message = "同一类型内存在重载冲突函数" });
                    break;
                }
            }
        }
    }

    // extend 成员遮蔽目标成员与跨 extend 冲突由 nominal/Model.zig 的统一检查负责。
    // 同一目标多次 extend 的接口继承交叉导致顺序无法确定；同时列出祖先与子接口时默认实现需显式覆写
    for (state.extends, 0..) |e1, ei| {
        const e1_entry = state.getDef(e1.def.idx) orelse continue;
        const eo1 = e1_entry.origin orelse continue;
        const e1_range = try defDeclRange(db, e1_entry.*);
        if (e1.target_kind == .nominal) {
            for (state.extends[ei + 1 ..]) |e2| {
                if (e2.target_kind != .nominal) continue;
                if (!ids.DefId.eql(e1.target_kind.nominal, e2.target_kind.nominal)) continue;
                var ab = false;
                var ba = false;
                for (e1.implemented_interfaces) |t1| {
                    for (e2.implemented_interfaces) |t2| {
                        if (t1 == t2) continue;
                        if (try subtype_mod.isSubtype(db, eo1.fileId(), t1, t2, .{})) ab = true;
                        if (try subtype_mod.isSubtype(db, eo1.fileId(), t2, t1, .{})) ba = true;
                    }
                }
                if (ab and ba) {
                    try diags.append(a, .{ .file = eo1.fileId(), .range = e1_range, .severity = .err, .source = .typeck, .message = "多个 extend 的接口继承关系相交叉，无法确定初始化顺序" });
                    break;
                }
            }
        }
        for (e1.implemented_interfaces, 0..) |ti, ii| {
            for (e1.implemented_interfaces[ii + 1 ..]) |tj| {
                if (ti == tj) continue;
                const id_i = db.types.get(ti);
                const id_j = db.types.get(tj);
                if (id_i != .nominal or id_j != .nominal) continue;
                const sub_ij = try subtype_mod.isSubtype(db, eo1.fileId(), ti, tj, .{});
                const sub_ji = try subtype_mod.isSubtype(db, eo1.fileId(), tj, ti, .{});
                const anc_def = if (sub_ij) id_j.nominal.def else if (sub_ji) id_i.nominal.def else null;
                const anc = anc_def orelse continue;
                const aps = if (anc.pkg == state.pkg_id) state else db.packageState(anc.pkg) catch |err| switch (err) {
                    error.FileCompacted => return err,
                    else => continue,
                };
                const ae = aps.getDef(anc.idx) orelse continue;
                for (ae.members) |amd| {
                    const ame = aps.getDef(amd.idx) orelse continue;
                    if ((ame.kind != .func_ and ame.kind != .method and ame.kind != .prop) or !ame.flags.has_body) continue;
                    var implemented = false;
                    for (e1_entry.members) |emd| {
                        const eme = state.getDef(emd.idx) orelse continue;
                        if (eme.name == ame.name) {
                            implemented = true;
                            break;
                        }
                    }
                    if (!implemented) {
                        try diags.append(a, .{ .file = eo1.fileId(), .range = e1_range, .severity = .err, .source = .typeck, .message = "同时继承父子接口时必须显式实现默认接口成员" });
                    }
                }
            }
        }
    }

    // extend 泛型实参重复且目标位置约束不兼容；不可变类型禁止索引赋值运算符重载
    for (state.extends) |ext| {
        if (ext.target_kind == .nominal) {
            const td = ext.target_kind.nominal;
            const targs_data = db.types.get(ext.target_ty);
            if (targs_data == .nominal) {
                const args = db.types.getList(targs_data.nominal.args);
                if (db.nominalHeaderOf(td)) |nh| {
                    for (args, 0..) |arg_ty, i| {
                        if (i >= nh.type_params.len) break;
                        for (args[0..i], 0..) |pa, j| {
                            if (j >= nh.type_params.len) break;
                            if (pa != arg_ty) continue;
                            const ad = db.types.get(arg_ty);
                            if (ad != .type_param) continue;
                            var has_bi = false;
                            var has_bj = false;
                            for (nh.where_bounds) |wb| {
                                const sub = db.types.get(wb.subject);
                                if (sub != .type_param) continue;
                                if (sub.type_param.index == nh.type_params[i].index) has_bi = wb.upper_bounds.len > 0;
                                if (sub.type_param.index == nh.type_params[j].index) has_bj = wb.upper_bounds.len > 0;
                            }
                            if (has_bi and has_bj) {
                                const eo = (state.getDef(ext.def.idx) orelse continue).origin orelse continue;
                                try diags.append(a, .{ .file = eo.fileId(), .range = try defDeclRange(db, state.getDef(ext.def.idx).?.*), .severity = .err, .source = .typeck, .message = "泛型实参重复导致多个上界约束冲突" });
                                break;
                            }
                        }
                    }
                } else |_| {}
            }
        }
        const is_immutable_target = blk: {
            if (ext.target_kind == .prim) break :blk true;
            if (ext.target_kind == .nominal) {
                const td = ext.target_kind.nominal;
                const is_known_string = if (db.types.known.string_struct) |sd| ids.DefId.eql(td, sd) else false;
                if (is_known_string) break :blk true;
                if (db.getDef(td)) |te| {
                    if (te.kind == .enum_) break :blk false;
                } else |_| {}
            }
            break :blk false;
        };
        if (!is_immutable_target) continue;
        const ee = state.getDef(ext.def.idx) orelse continue;
        const eo = ee.origin orelse continue;
        const lowered = try db.lower(eo.fileId());
        for (ee.members) |md| {
            const me = state.getDef(md.idx) orelse continue;
            if (me.kind != .func_ and me.kind != .method) continue;
            if (!me.flags.is_operator) continue;
            const hdr = db.callableHeaderSig(.{ .def = me.id }) catch continue;
            if (hdr.params.len == 2 and hdr.params[1].is_named) {
                const mo = me.origin orelse continue;
                try diags.append(a, .{ .file = eo.fileId(), .range = nominal_model_mod.memberOriginRange(lowered, mo), .severity = .err, .source = .typeck, .message = "不可变类型不能定义索引赋值运算符" });
            }
        }
    }

    // APILevel 版本格式与 @Deprecated 实参/非法目标校验
    for (state.defs) |entry| {
        const origin = entry.origin orelse continue;
        if (entry.annotation.api_level_since) |sid| {
            const txt = db.strings.get(sid);
            var parts: usize = 0;
            var comp_len: usize = 0;
            var ok = txt.len > 0;
            for (txt) |ch| {
                if (ch == '.') {
                    if (comp_len == 0 or parts >= 2) {
                        ok = false;
                        break;
                    }
                    parts += 1;
                    comp_len = 0;
                } else if (ch >= '0' and ch <= '9') {
                    comp_len += 1;
                } else {
                    ok = false;
                    break;
                }
            }
            if (comp_len == 0) ok = false;
            if (!ok) {
                try diags.append(a, .{ .file = origin.fileId(), .range = try defDeclRange(db, entry), .severity = .err, .source = .typeck, .message = "APILevel 版本格式非法" });
            }
        }
        if (entry.annotation.deprecated) |dep| {
            if (dep.message) |mid| {
                if (db.strings.get(mid).len == 0) {
                    try diags.append(a, .{ .file = origin.fileId(), .range = try defDeclRange(db, entry), .severity = .err, .source = .parser, .message = "@Deprecated 的 message 不能为空字符串" });
                }
            }
            if (entry.kind == .extend_ or entry.kind == .finalizer) {
                try diags.append(a, .{ .file = origin.fileId(), .range = try defDeclRange(db, entry), .severity = .err, .source = .parser, .message = "@Deprecated 不能修饰该声明" });
            }
        }
    }

    // 禁止用户类型通过 extend 实现内置 ThreadContext 接口；继承与实现路径已由 checkSuperEdge 报告。
    for (state.extends) |ext| {
        for (ext.implemented_interfaces) |it| {
            const idata = db.types.get(it);
            if (idata != .nominal) continue;
            const ie = db.getDef(idata.nominal.def) catch continue;
            if (nominal_attrs_mod.ofEntry(ie).builtin_policy == .thread_context or isThreadContextSuper(db, ie)) {
                const ee = state.getDef(ext.def.idx) orelse continue;
                const eo = ee.origin orelse continue;
                try diag_emitter.emit(diags, a, eo.fileId(), try defDeclRange(db, ee.*), .typeck, .sema_inherit_thread_context_invalid);
            }
        }
    }

    // 顶层解构模式绑定附带注解时，注解实参应可被符号表收集
    for (state.files) |fid| {
        const lf = db.lower(fid) catch continue;
        for (lf.hir_file.items) |*raw_item| {
            const top = unwrapMacroItem(raw_item);
            if (top.* != .binding) continue;
            if (top.binding.pattern.* == .binding) continue;
            if (top.binding.annotations.len == 0 and raw_item.* != .macro_expand) continue;
            try diags.append(a, .{ .file = fid, .range = raw_item.range(), .severity = .err, .source = .typeck, .message = "顶层解构模式注解实参无法在符号表中收集" });
        }
    }

    // where 约束末尾多余逗号
    for (state.files) |fid| {
        const lf = db.lower(fid) catch continue;
        const src = db.fileContent(fid) catch continue;
        for (lf.hir_file.items) |*raw_item| {
            const top = unwrapMacroItem(raw_item);
            const wc_opt: ?*const common.WhereClause = switch (top.*) {
                .func => |f| f.where_clause,
                .class => |c| c.where_clause,
                .struct_ => |st| st.where_clause,
                .interface => |i| i.where_clause,
                .enum_ => |e| e.where_clause,
                else => null,
            };
            const wc = wc_opt orelse continue;
            if (wc.range.end > src.len or wc.range.start > wc.range.end) continue;
            var j: usize = @intCast(wc.range.end);
            while (j < src.len and (src[j] == ' ' or src[j] == '\t' or src[j] == '\r' or src[j] == '\n')) : (j += 1) {}
            var trailing_comma = j < src.len and src[j] == ',';
            var k: usize = @intCast(wc.range.end);
            while (k > wc.range.start and (src[k - 1] == ' ' or src[k - 1] == '\t' or src[k - 1] == '\r' or src[k - 1] == '\n')) : (k -= 1) {}
            if (k > wc.range.start and src[k - 1] == ',') trailing_comma = true;
            if (trailing_comma) {
                try diags.append(a, .{ .file = fid, .range = raw_item.range(), .severity = .err, .source = .parser, .message = "where 约束列表末尾不允许多余逗号" });
            }
        }
    }

    // 枚举构造器空括号或尾逗号参数非法
    for (state.files) |fid| {
        const lf = db.lower(fid) catch continue;
        const src = db.fileContent(fid) catch continue;
        for (lf.hir_file.items) |*item| {
            const top = unwrapMacroItem(item);
            if (top.* != .enum_) continue;
            for (top.enum_.variants) |var_| {
                const ctor = switch (var_) {
                    .constructor => |cc| cc,
                    .macro_call => continue,
                };
                if (ctor.range.end > src.len or ctor.range.start >= ctor.range.end) continue;
                const txt = src[ctor.range.start..ctor.range.end];
                const lp = std.mem.indexOfScalar(u8, txt, '(') orelse continue;
                const rp = std.mem.lastIndexOfScalar(u8, txt, ')') orelse continue;
                if (rp <= lp) continue;
                const inner = std.mem.trim(u8, txt[lp + 1 .. rp], " \t\r\n");
                if (ctor.payload.len == 0 or inner.len == 0 or inner[inner.len - 1] == ',') {
                    try diags.append(a, .{ .file = fid, .range = ctor.range, .severity = .err, .source = .parser, .message = "枚举构造器参数列表不合法" });
                }
            }
        }
    }

    // 校验宏包装形式的 `@!APILevel` 版本格式（声明未被引用时也会检查）
    for (state.files) |fid| {
        const lf = db.lower(fid) catch continue;
        const src = db.fileContent(fid) catch continue;
        for (lf.hir_file.items) |*raw_item| {
            var cur: *const common.HirItem = raw_item;
            var guard: usize = 0;
            while (cur.* == .macro_expand and guard < 16) : (guard += 1) {
                const me = &cur.macro_expand;
                if (me.call.path.len > 0) {
                    const raw_last = me.call.path[me.call.path.len - 1].text;
                    const last = if (raw_last.len > 0 and raw_last[0] == '!') raw_last[1..] else raw_last;
                    if (std.mem.eql(u8, last, "APILevel")) {
                        if (me.call.attributes) |attr_range| {
                            const lowered = frontend.parseAndLowerAnnotationArgs(db.gpa, a, fid, src, attr_range, db.feature_set, 0) catch {
                                cur = me.wrapped orelse break;
                                continue;
                            };
                            for (lowered.args) |arg| {
                                const name = arg.name orelse continue;
                                if (!std.mem.eql(u8, name.text, "since")) continue;
                                if (arg.value.* != .string_lit) continue;
                                var txt = arg.value.string_lit.text;
                                if (txt.len >= 2 and (txt[0] == '"' or txt[0] == '\'')) txt = txt[1 .. txt.len - 1];
                                var parts: usize = 0;
                                var clen: usize = 0;
                                var ok = txt.len > 0;
                                for (txt) |ch| {
                                    if (ch == '.') {
                                        if (clen == 0 or parts >= 2) {
                                            ok = false;
                                            break;
                                        }
                                        parts += 1;
                                        clen = 0;
                                    } else if (ch >= '0' and ch <= '9') {
                                        clen += 1;
                                    } else {
                                        ok = false;
                                        break;
                                    }
                                }
                                if (clen == 0) ok = false;
                                if (!ok) {
                                    try diags.append(a, .{ .file = fid, .range = raw_item.range(), .severity = .err, .source = .parser, .message = "APILevel 版本格式非法" });
                                }
                            }
                        }
                    }
                }
                cur = me.wrapped orelse break;
            }
        }
    }

    // 包名点分长度超过 200 字节限制
    for (state.files) |fid| {
        const lf = db.lower(fid) catch continue;
        const ph = lf.hir_file.package orelse continue;
        var total_len: usize = 0;
        for (ph.name, 0..) |seg, i| {
            if (i > 0) total_len += 1;
            total_len += seg.text.len;
        }
        if (total_len > 200) {
            try diags.append(a, .{ .file = fid, .range = ph.range, .severity = .err, .source = .parser, .message = "包名长度超出限制" });
            break;
        }
    }

    // 泛型形参不能同时具备多个无继承关系的 class/struct 上界
    for (state.defs) |entry| {
        const nh = state.nominal_headers.get(entry.id.idx) orelse continue;
        if (entry.origin == null) continue;
        for (nh.where_bounds) |wb| {
            const sub = db.types.get(wb.subject);
            if (sub != .type_param) continue;
            var class_count: usize = 0;
            for (wb.upper_bounds) |ub| {
                const d = db.types.get(ub);
                if (d != .nominal) continue;
                const ue = db.getDef(d.nominal.def) catch continue;
                if (ue.kind == .class_ or ue.kind == .struct_) class_count += 1;
            }
            if (class_count > 1) {
                try diags.append(a, .{ .file = (entry.origin orelse continue).fileId(), .range = try defDeclRange(db, entry), .severity = .err, .source = .typeck, .message = "泛型形参不能具有多个 class 上界" });
            }
        }
    }
}

/// 判定顶层接口是否为 `std.core.ThreadContext`（含预编译索引来源）。
fn isThreadContextSuper(db: *Database, super_entry: *const DefEntry) bool {
    if (!std.mem.eql(u8, db.strings.get(super_entry.name), "ThreadContext")) return false;
    const info = db.pkg_interner.tryGetPackage(super_entry.id.pkg) orelse return false;
    return info.segments.len == 2 and
        std.mem.eql(u8, db.strings.get(info.segments[0]), "std") and
        std.mem.eql(u8, db.strings.get(info.segments[1]), "core");
}

/// 判定继承 `std.core.ThreadContext` 的声明是否属于 cjc 白名单（`std.core.ThreadContext` 与 `ohos.base.MainThreadContext`）。
fn isThreadContextWhitelisted(db: *Database, super_entry: *const DefEntry, state: *const PackageState, derived: *const DefEntry) bool {
    if (!isThreadContextSuper(db, super_entry)) return false;
    const derived_name = db.strings.get(derived.name);
    if (!std.mem.eql(u8, derived_name, "ThreadContext") and !std.mem.eql(u8, derived_name, "MainThreadContext")) return false;
    const d_info = db.pkg_interner.tryGetPackage(derived.id.pkg) orelse return false;
    if (std.mem.eql(u8, derived_name, "ThreadContext") and d_info.segments.len == 2 and
        std.mem.eql(u8, db.strings.get(d_info.segments[0]), "std") and
        std.mem.eql(u8, db.strings.get(d_info.segments[1]), "core")) return true;
    if (std.mem.eql(u8, derived_name, "MainThreadContext") and d_info.segments.len == 2 and
        std.mem.eql(u8, db.strings.get(d_info.segments[0]), "ohos") and
        std.mem.eql(u8, db.strings.get(d_info.segments[1]), "base")) return true;
    _ = state;
    return false;
}

fn validateNominalInheritance(
    db: *Database,
    a: std.mem.Allocator,
    state: *const PackageState,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
) PlatformError!void {
    for (state.defs) |entry| {
        if (entry.kind != .class_ and entry.kind != .struct_ and entry.kind != .enum_ and entry.kind != .interface_) continue;
        const nh = state.nominal_headers.get(entry.id.idx) orelse continue;
        const origin = entry.origin orelse continue;
        const fid = origin.fileId();
        const lowered = try db.lower(fid);
        const item_idx = origin.itemId().index();
        const decl_range = if (item_idx < lowered.lowered_items.len)
            unwrapMacroItem(lowered.lowered_items[item_idx].item).range()
        else
            common.TextRange.zero;

        try nominal_attrs_mod.checkNominalSelfRules(a, diags, fid, decl_range, &entry);
        for (entry.members) |m_def| {
            const m_entry = state.getDef(m_def.idx) orelse continue;
            const m_range = if (m_entry.origin) |mo| nominal_model_mod.memberOriginRange(lowered, mo) else decl_range;
            try nominal_attrs_mod.checkMemberVisibility(a, diags, fid, m_range, entry.kind, m_entry);
        }

        var class_super_count: usize = 0;
        for (nh.supertypes) |st_ty| {
            if (st_ty == TypeInterner.err_ty) continue;
            const st_data = db.types.get(st_ty);
            if (st_data != .nominal) {
                try diags.append(a, .{
                    .file = fid,
                    .range = decl_range,
                    .severity = .err,
                    .source = .typeck,
                    .message = "父类型列表中只允许出现类或接口类型",
                });
                continue;
            }
            const super_entry = db.getDef(st_data.nominal.def) catch continue;
            switch (entry.kind) {
                .class_ => {
                    if (super_entry.kind == .class_) {
                        class_super_count += 1;
                        if (class_super_count > 1) {
                            try diags.append(a, .{
                                .file = fid,
                                .range = decl_range,
                                .severity = .err,
                                .source = .typeck,
                                .message = "类声明最多只能继承一个直接父类",
                            });
                        }
                        const is_object = db.types.known.object_class != null and DefId.eql(super_entry.id, db.types.known.object_class.?);
                        try nominal_attrs_mod.checkSuperEdge(a, diags, fid, decl_range, state.pkg_id, &entry, super_entry, is_object, isThreadContextSuper(db, super_entry), isThreadContextWhitelisted(db, super_entry, state, &entry));
                    } else if (super_entry.kind == .interface_) {
                        try nominal_attrs_mod.checkSuperEdge(a, diags, fid, decl_range, state.pkg_id, &entry, super_entry, false, isThreadContextSuper(db, super_entry), isThreadContextWhitelisted(db, super_entry, state, &entry));
                    } else {
                        try diags.append(a, .{
                            .file = fid,
                            .range = decl_range,
                            .severity = .err,
                            .source = .typeck,
                            .message = "类声明只能继承类或实现接口",
                        });
                    }
                },
                .struct_, .enum_, .interface_ => {
                    if (super_entry.kind == .interface_) {
                        try nominal_attrs_mod.checkSuperEdge(a, diags, fid, decl_range, state.pkg_id, &entry, super_entry, false, isThreadContextSuper(db, super_entry), isThreadContextWhitelisted(db, super_entry, state, &entry));
                    } else {
                        try diags.append(a, .{
                            .file = fid,
                            .range = decl_range,
                            .severity = .err,
                            .source = .typeck,
                            .message = "结构体、枚举与接口只能继承或实现接口类型",
                        });
                    }
                },
                else => {},
            }
        }

        // 仅直接父类型中比较实例化接口是否重复；每层父接口递归使用独立集合（菱形继承合法）。
        var dup_iface = false;
        for (nh.supertypes, 0..) |st_ty, si| {
            if (st_ty == TypeInterner.err_ty) continue;
            const sd = db.types.get(st_ty);
            if (sd != .nominal) continue;
            const se = db.getDef(sd.nominal.def) catch continue;
            if (se.kind != .interface_) continue;
            for (nh.supertypes[0..si]) |prev_ty| {
                const pd = db.types.get(prev_ty);
                if (pd != .nominal) continue;
                const pe = db.getDef(pd.nominal.def) catch continue;
                if (pe.kind != .interface_) continue;
                if (std.meta.eql(prev_ty, st_ty)) {
                    dup_iface = true;
                    break;
                }
                if (prev_ty == st_ty) {
                    dup_iface = true;
                    break;
                }
                if (try subtype_mod.isTypeEqual(db, fid, prev_ty, st_ty)) {
                    dup_iface = true;
                    break;
                }
            }
            if (dup_iface) break;
        }
        if (dup_iface) {
            try diags.append(a, .{
                .file = fid,
                .range = decl_range,
                .severity = .err,
                .source = .typeck,
                .message = "父类型列表中存在重复接口",
            });
        }

        // 检测继承链环路（沿 NominalHeader.supertypes 遍历判断是否回到 entry.id）
        var visited: std.AutoHashMapUnmanaged(DefId, void) = .empty;
        defer visited.deinit(db.gpa);
        var worklist: std.ArrayListUnmanaged(DefId) = .empty;
        defer worklist.deinit(db.gpa);

        for (nh.supertypes) |st_ty| {
            if (db.types.get(st_ty) == .nominal) {
                try worklist.append(db.gpa, db.types.get(st_ty).nominal.def);
            }
        }
        var has_cycle = false;
        while (worklist.items.len > 0) {
            const cur = worklist.pop().?;
            if (DefId.eql(cur, entry.id)) {
                has_cycle = true;
                break;
            }
            if (visited.contains(cur)) continue;
            try visited.put(db.gpa, cur, {});
            const cur_nh = if (cur.pkg == state.pkg_id)
                state.nominal_headers.get(cur.idx)
            else
                db.nominalHeaderOf(cur) catch null;
            if (cur_nh) |cnh| {
                for (cnh.supertypes) |st_ty| {
                    if (db.types.get(st_ty) == .nominal) {
                        try worklist.append(db.gpa, db.types.get(st_ty).nominal.def);
                    }
                }
            }
        }
        if (has_cycle) {
            try diags.append(a, .{
                .file = fid,
                .range = decl_range,
                .severity = .err,
                .source = .typeck,
                .message = "检测到循环继承关系",
            });
        }
    }
}

/// 返回声明在源码中的覆盖区间；无法定位时返回零区间。
///
/// 顶层声明取声明项区间，容器成员取成员声明区间，其余来源按所属顶层项区间兜底。
fn defDeclRange(db: *Database, entry: DefEntry) PlatformError!common.TextRange {
    const origin = entry.origin orelse return common.TextRange.zero;
    const lowered = try db.lower(origin.fileId());
    const item_idx = origin.itemId().index();
    if (item_idx >= lowered.lowered_items.len) return common.TextRange.zero;
    const top = unwrapMacroItem(lowered.lowered_items[item_idx].item);
    switch (origin) {
        .top_item => return top.range(),
        .member => |m| {
            if (getContainerMember(top, m.member_idx)) |mem| return mem.range();
        },
        else => {},
    }
    return top.range();
}

/// 取顶层声明项自身携带的注解列表；声明无对应 HIR 项时返回空切片。
///
/// 指针内存约定：返回切片借用自 `LoweredFile`，随该文件内容变更失效，调用者不得释放。
fn topItemAnnotations(db: *Database, entry: DefEntry) PlatformError![]const common.Annotation {
    const origin = entry.origin orelse return &.{};
    if (origin != .top_item) return &.{};
    const lowered = try db.lower(origin.fileId());
    const item_idx = origin.itemId().index();
    if (item_idx >= lowered.lowered_items.len) return &.{};
    return switch (unwrapMacroItem(lowered.lowered_items[item_idx].item).*) {
        inline else => |payload| payload.annotations,
    };
}

/// 校验 `@C` 结构体的声明约束：不能带泛型参数、不能实现接口。
///
/// 成员变量类型的 `Unit` 与 `CType` 约束在类型检查阶段判定
/// （`checker.ItemChecker.checkCStructMemberType`），因为成员类型可能依赖类型推导；
/// 主构造器 `let`/`var` 形参生成的成员字段没有绑定声明节点，暂不由该路径校验。
fn validateCStructDeclarations(
    db: *Database,
    a: std.mem.Allocator,
    state: *const PackageState,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
) PlatformError!void {
    for (state.defs) |entry| {
        if (entry.kind != .struct_) continue;
        const nh = state.nominal_headers.get(entry.id.idx) orelse continue;
        if (!nh.is_c_type) continue;
        const origin = entry.origin orelse continue;
        const fid = origin.fileId();
        const decl_range = try defDeclRange(db, entry);

        if (entry.type_param_names.len > 0) {
            try diags.append(a, .{
                .file = fid,
                .range = decl_range,
                .severity = .err,
                .source = .typeck,
                .message = "@C 结构体不能带泛型参数",
            });
        }
        if (nh.supertypes.len > 0) {
            try diags.append(a, .{
                .file = fid,
                .range = decl_range,
                .severity = .err,
                .source = .typeck,
                .message = "@C 结构体不能实现接口",
            });
        }
    }
}

/// 校验 `@C` 函数的声明约束：不能带泛型参数（对应编译器 `sema_cffi_cannot_have_type_param`）。
///
/// `@C` 的目标位置与作用域约束由内置注解目标表负责；`@CallingConv(CDECL)` 同样把函数归为 C ABI，
/// 因此与 `@C` 共用 `DefFlags.is_c`。
///
/// 指针内存约定：`db`、`state` 与 `diags` 仅作读写借用，不转移所有权。
fn validateCFuncDeclarations(
    db: *Database,
    a: std.mem.Allocator,
    state: *const PackageState,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
) PlatformError!void {
    for (state.defs) |entry| {
        if (entry.kind != .func_) continue;
        if (!entry.flags.is_c) continue;
        if (entry.type_param_names.len == 0) continue;
        const origin = entry.origin orelse continue;
        try diags.append(a, .{
            .file = origin.fileId(),
            .range = try defDeclRange(db, entry),
            .severity = .err,
            .source = .typeck,
            .message = "@C 函数不能带泛型参数",
        });
    }
}

/// 校验 foreign 函数形参与返回类型满足 CType 约束，且形参不能为 Unit。
fn validateForeignFunctionSignatures(
    db: *Database,
    a: std.mem.Allocator,
    state: *const PackageState,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
) PlatformError!void {
    for (state.defs) |entry| {
        if (entry.kind != .func_ or !entry.flags.is_foreign) continue;
        const origin = entry.origin orelse continue;
        const hdr = state.callable_headers.get(entry.id.idx) orelse continue;
        const fid = origin.fileId();
        const range = try defDeclRange(db, entry);
        for (hdr.params) |p| {
            if (p.ty == TypeInterner.unit_ty) {
                try diags.append(a, .{
                    .file = fid,
                    .range = range,
                    .severity = .err,
                    .source = .typeck,
                    .message = "foreign 函数形参不能为 Unit",
                });
                continue;
            }
            if (!try subtype_mod.isCType(db, p.ty)) {
                try diags.append(a, .{
                    .file = fid,
                    .range = range,
                    .severity = .err,
                    .source = .typeck,
                    .message = "foreign 函数形参类型必须满足 CType 约束",
                });
            }
        }
        if (hdr.explicit_ret) |ret| {
            if (db.types.get(ret) == .varray) {
                try diags.append(a, .{
                    .file = fid,
                    .range = range,
                    .severity = .err,
                    .source = .typeck,
                    .message = "VArray 不能直接作为 foreign 函数返回类型",
                });
            } else if (ret != TypeInterner.err_ty and !try subtype_mod.isCType(db, ret)) {
                try diags.append(a, .{
                    .file = fid,
                    .range = range,
                    .severity = .err,
                    .source = .typeck,
                    .message = "foreign 函数返回类型必须满足 CType 约束",
                });
            }
        }
    }
}

/// 校验 `@Annotation` 类的声明约束：只能是 `class`，必须公开并至少提供一个 `const init`，
/// 不能声明为 `abstract`、`open` 或 `sealed`，且 `target` 实参必须是 `AnnotationKind` 数组字面量。
fn validateAnnotationClassDeclarations(
    db: *Database,
    a: std.mem.Allocator,
    state: *const PackageState,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
) PlatformError!void {
    for (state.defs) |entry| {
        if (!entry.annotation.is_annotation_class) continue;
        const origin = entry.origin orelse continue;
        const fid = origin.fileId();
        const decl_range = try defDeclRange(db, entry);
        if (entry.kind != .class_) {
            try diags.append(a, .{
                .file = fid,
                .range = decl_range,
                .severity = .err,
                .source = .typeck,
                .message = "@Annotation 只能修饰 class 声明",
            });
            continue;
        }
        if (entry.declared_vis != .public) {
            try diags.append(a, .{
                .file = fid,
                .range = decl_range,
                .severity = .warning,
                .source = .typeck,
                .message = "@Annotation 类必须声明为 public",
            });
        }
        if (entry.flags.is_abstract or entry.flags.is_open or entry.flags.is_sealed) {
            try diags.append(a, .{
                .file = fid,
                .range = decl_range,
                .severity = .err,
                .source = .typeck,
                .message = "@Annotation 类不能声明为 abstract、open 或 sealed",
            });
        }
        var has_const_init = false;
        for (entry.members) |member| {
            const member_entry = state.getDef(member.idx) orelse continue;
            if ((member_entry.kind == .constructor or member_entry.kind == .primary_ctor) and member_entry.flags.is_const) {
                has_const_init = true;
                break;
            }
        }
        if (!has_const_init) {
            try diags.append(a, .{
                .file = fid,
                .range = decl_range,
                .severity = .err,
                .source = .typeck,
                .message = "@Annotation 类必须提供至少一个 const init",
            });
        }
        try validateAnnotationTargetArg(db, a, fid, try topItemAnnotations(db, entry), diags);
    }
}

/// 校验 `@Annotation` 声明的 `target` 实参形态：只允许一个命名实参 `target`，
/// 其值必须是 `AnnotationKind` 成员名组成的数组字面量。
fn validateAnnotationTargetArg(
    db: *Database,
    a: std.mem.Allocator,
    fid: common.FileId,
    annotations: []const common.Annotation,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
) PlatformError!void {
    for (annotations) |annotation| {
        const kind = annotation.builtin orelse continue;
        if (kind != .annotation) continue;
        var seen_target = false;
        for (annotation.args) |arg| {
            const name = arg.name orelse {
                try diags.append(a, .{
                    .file = fid,
                    .range = arg.range,
                    .severity = .err,
                    .source = .typeck,
                    .message = "@Annotation 只接受命名实参 target",
                });
                continue;
            };
            if (!std.mem.eql(u8, name.text, "target")) {
                try diags.append(a, .{
                    .file = fid,
                    .range = arg.range,
                    .severity = .err,
                    .source = .typeck,
                    .message = "@Annotation 只接受命名实参 target",
                });
                continue;
            }
            if (seen_target) {
                try diags.append(a, .{
                    .file = fid,
                    .range = arg.range,
                    .severity = .err,
                    .source = .typeck,
                    .message = "@Annotation 最多只能指定一个 target 实参",
                });
                continue;
            }
            seen_target = true;
            const elements = switch (arg.value.*) {
                .array_lit => |lit| lit.elements,
                else => {
                    try diags.append(a, .{
                        .file = fid,
                        .range = arg.value.range(),
                        .severity = .err,
                        .source = .typeck,
                        .message = "@Annotation 的 target 实参必须为 AnnotationKind 数组字面量",
                    });
                    continue;
                },
            };
            for (elements) |element| {
                const element_name = annotationKindMemberText(element.value);
                if (element_name != null and annotationTargetMaskOfName(element_name.?) != null) continue;
                if (evalConstTargetExpr(db, fid, element.value, 0) != null) continue;
                try diags.append(a, .{
                    .file = fid,
                    .range = element.value.range(),
                    .severity = .err,
                    .source = .typeck,
                    .message = "@Annotation 的 target 实参只能使用 AnnotationKind 成员名",
                });
            }
        }
    }
}

/// `@Intrinsic` 允许出现的标准库包路径；与编译器 `Collector.cpp` 的 `intrinsicPkgs` 集合一致。
const intrinsic_packages = [_][]const []const u8{
    &.{ "std", "core" },
    &.{ "std", "sync" },
    &.{ "std", "math" },
    &.{ "std", "overflow" },
    &.{ "std", "runtime" },
    &.{ "std", "net" },
    &.{ "std", "reflect" },
    &.{ "std", "unittest", "mock", "internal" },
    &.{ "stdx", "effect" },
    &.{ "std", "interop" },
    &.{ "ohos", "ark_interop" },
};

/// 判定包路径是否在 `intrinsic_packages` 允许集合内。
fn isIntrinsicAllowedPackage(db: *Database, pkg: PackageId) bool {
    const info = db.pkg_interner.tryGetPackage(pkg) orelse return false;
    for (intrinsic_packages) |path| {
        if (info.segments.len != path.len) continue;
        var matched = true;
        for (info.segments, path) |seg, expected| {
            if (!std.mem.eql(u8, db.strings.get(seg), expected)) {
                matched = false;
                break;
            }
        }
        if (matched) return true;
    }
    return false;
}

/// 校验 `@Intrinsic` 声明：只能修饰顶层函数、必须显式书写返回类型，且只能出现在允许的标准库包。
///
/// `@Intrinsic` 函数允许没有函数体，因此这里不检查 `DefFlags.has_body`。
fn validateIntrinsicDeclarations(
    db: *Database,
    a: std.mem.Allocator,
    state: *const PackageState,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
) PlatformError!void {
    const allowed_package = isIntrinsicAllowedPackage(db, state.pkg_id);
    for (state.defs) |entry| {
        if (!entry.annotation.is_intrinsic) continue;
        const origin = entry.origin orelse continue;
        const fid = origin.fileId();
        const decl_range = try defDeclRange(db, entry);
        if (entry.kind != .func_ or entry.owner != null) {
            try diags.append(a, .{
                .file = fid,
                .range = decl_range,
                .severity = .err,
                .source = .typeck,
                .message = "@Intrinsic 只能修饰顶层函数",
            });
            continue;
        }
        const sig = state.callable_headers.get(entry.id.idx);
        if (sig != null and sig.?.explicit_ret == null) {
            try diags.append(a, .{
                .file = fid,
                .range = decl_range,
                .severity = .err,
                .source = .typeck,
                .message = "@Intrinsic 函数必须显式书写返回类型",
            });
        }
        if (!allowed_package) {
            try diags.append(a, .{
                .file = fid,
                .range = decl_range,
                .severity = .err,
                .source = .typeck,
                .message = "@Intrinsic 只能声明在允许的标准库包中",
            });
        }
    }
}

/// 内置注解校验位置：文件顶层声明或容器（类、结构体、枚举、接口、`extend`）成员声明。
const AnnotationDeclSite = enum {
    /// 文件顶层声明。
    top_level,
    /// 容器成员声明。
    member,
};

/// 声明项在当前位置对应的内置注解可修饰位置；宏展开项没有可判定的位置，返回 `null`。
///
/// 指针内存约定：`item` 仅作只读借用，不转移所有权。
fn builtinTargetOf(item: *const common.HirItem, site: AnnotationDeclSite) ?builtin_ann.Target {
    return switch (item.*) {
        .func => if (site == .member) .member_func else .global_func,
        .main => .main_func,
        .class => .class_decl,
        .struct_ => .struct_decl,
        .enum_ => .enum_decl,
        .interface => .interface_decl,
        .extend_ => .extend_decl,
        .type_alias => .type_alias,
        .binding => if (site == .member) .member_var else .global_var,
        .prop => .member_prop,
        .init, .primary_ctor, .finalizer => .ctor,
        .foreign => |fg| if (fg.is_block) .foreign_block else .foreign_func,
        .macro_ => .macro_def,
        .macro_expand => null,
    };
}

/// 追加一条内置注解诊断；`message` 由 `a` 分配，随包状态 arena 释放。
fn appendAnnotationDiag(
    a: std.mem.Allocator,
    fid: common.FileId,
    range: common.TextRange,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
    comptime fmt: []const u8,
    args: anytype,
) PlatformError!void {
    try diags.append(a, .{
        .file = fid,
        .range = range,
        .severity = .err,
        .source = .name_res,
        .message = try std.fmt.allocPrint(a, fmt, args),
    });
}

/// 返回种类为 `kind` 的内置注解在同一位置第二次出现的源码区间；未出现两次时返回 `null`。
fn secondOccurrenceRange(annotations: []const common.Annotation, kind: builtin_ann.BuiltinAnnotation) ?common.TextRange {
    var seen = false;
    for (annotations) |annotation| {
        const annotation_kind = annotation.builtin orelse continue;
        if (annotation_kind != kind) continue;
        if (seen) return annotation.range;
        seen = true;
    }
    return null;
}

/// 判定同一位置的注解列表中是否含有种类为 `kind` 的内置注解。
///
/// 只统计 lowering 已按 feature 总表分类的注解，因此 feature 未启用时同名注解不计入。
fn hasBuiltinAnnotation(annotations: []const common.Annotation, kind: builtin_ann.BuiltinAnnotation) bool {
    for (annotations) |annotation| {
        if ((annotation.builtin orelse continue) == kind) return true;
    }
    return false;
}

/// 校验同一位置上的一批内置注解：可修饰位置、实参个数、模块范围与重复出现。
///
/// 只处理 lowering 已按 feature 总表分类的注解（`Annotation.builtin` 非空）；`@When` 的重复
/// 由 `platform/When.zig` 发射，这里排除，避免同一问题报两次。
///
/// 指针内存约定：`annotations` 仅作只读借用；诊断消息由 `a` 分配。
fn validateBuiltinAnnotations(
    db: *Database,
    a: std.mem.Allocator,
    fid: common.FileId,
    annotations: []const common.Annotation,
    target: builtin_ann.Target,
    in_std_module: bool,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
) PlatformError!void {
    var kinds: std.ArrayListUnmanaged(builtin_ann.BuiltinAnnotation) = .empty;
    for (annotations) |annotation| {
        if (annotation.path.len == 0) continue;
        const kind = annotation.builtin orelse continue;
        const spec = builtin_ann.findByName(annotation.path[annotation.path.len - 1].text) orelse continue;
        // cjcj 编译器允许 `@FastNative` 修饰带 `@NoHeapAlloc` 的顶层函数
        // （`packages/sema/src/FFI/CFFICheck.cj` 的 `CheckAnnoFastNative`），其余位置保持拒绝。
        const fast_native_on_managed_func = kind == .fast_native and target == .global_func and
            hasBuiltinAnnotation(annotations, .no_heap_alloc);
        if (!builtin_ann.allows(spec, target) and !fast_native_on_managed_func) {
            try appendAnnotationDiag(a, fid, annotation.range, diags, "注解 '@{s}' 不能修饰该声明", .{spec.name});
        }
        if (!builtin_ann.acceptsArgCount(effectiveArgRule(db, spec), annotation.args.len)) {
            try appendAnnotationDiag(a, fid, annotation.range, diags, "注解 '@{s}' 实参个数不合法", .{spec.name});
        }
        // `@C` 的布局实参只在 `cjcj/cffi:1.0` 启用时被接受。
        if (kind == .c and annotation.args.len > 0 and cLayoutEnabled(db)) {
            try validateCLayoutArgs(a, fid, annotation, target, diags);
        }
        if (spec.module_scope == .std_only and !in_std_module) {
            try appendAnnotationDiag(a, fid, annotation.range, diags, "注解 '@{s}' 只能在 std 模块使用", .{spec.name});
        }
        if (kind != .when) try kinds.append(a, kind);
    }
    const duplicate = builtin_ann.firstDuplicate(kinds.items) orelse return;
    const range = secondOccurrenceRange(annotations, duplicate) orelse return;
    try appendAnnotationDiag(a, fid, range, diags, "注解 '@{s}' 重复", .{builtin_ann.specOf(duplicate).name});
}

/// 判定当前 sema feature 表是否启用 `cjcj/cffi:1.0`（提供 `@C` 布局实参与 cjcj 方言注解）。
fn cLayoutEnabled(db: *const Database) bool {
    return db.sema_features.contains(.cjcj_cffi_1_0);
}

/// 返回内置注解 `spec` 在当前 sema feature 表下生效的实参规则。
///
/// 只影响 `@C` 的布局实参：feature 未启用时按不接收实参处理；其余规则与 feature 无关。
fn effectiveArgRule(db: *const Database, spec: *const builtin_ann.Spec) builtin_ann.ArgRule {
    return switch (spec.args) {
        .c_layout => if (cLayoutEnabled(db)) spec.args else .none,
        else => spec.args,
    };
}

/// 判定注解实参表达式是否为不带取值的 `packed` 标识符。
fn isPackedIdentifier(expr: *const common.HirExpr) bool {
    if (expr.* != .path) return false;
    const segments = expr.path.segments;
    if (segments.len != 1) return false;
    return !segments[0].name.is_raw and std.mem.eql(u8, segments[0].name.text, "packed");
}

/// 判定布局实参取值是否为 1 到 128 之间的 2 的幂的非负整数字面量。
fn isValidCLayoutValue(expr: *const common.HirExpr) bool {
    if (expr.* != .int_lit) return false;
    const magnitude = literal_mod.parseIntegerMagnitude(expr.int_lit.text) orelse return false;
    if (magnitude < 1 or magnitude > 128) return false;
    return std.math.isPowerOfTwo(@as(u8, @intCast(magnitude)));
}

/// 校验 `@C` 的 C 布局实参（`cjcj/cffi:1.0`）：只允许修饰 `struct` 声明，且只接受
/// `align: <值>`、`packed` 与 `packed: <值>`，同一参数不得重复。
///
/// `align`/`packed` 的取值必须为 1 到 128 之间的 2 的幂，其他命名参数、负数字面量、字符串等
/// 非法形态都按非法实参报告。
///
/// 指针内存约定：`annotation` 仅作只读借用；诊断消息由 `a` 分配。
fn validateCLayoutArgs(
    a: std.mem.Allocator,
    fid: common.FileId,
    annotation: common.Annotation,
    target: builtin_ann.Target,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
) PlatformError!void {
    if (target != .struct_decl) {
        try appendAnnotationDiag(a, fid, annotation.range, diags, "注解 '@C' 的布局实参只能修饰 struct 声明", .{});
        return;
    }

    var seen_align = false;
    var seen_packed = false;
    for (annotation.args) |arg| {
        if (arg.name) |name| {
            if (std.mem.eql(u8, name.text, "align")) {
                if (seen_align) {
                    try appendAnnotationDiag(a, fid, arg.range, diags, "注解 '@C' 的布局参数 align 重复", .{});
                    continue;
                }
                seen_align = true;
                if (!isValidCLayoutValue(arg.value)) {
                    try appendAnnotationDiag(a, fid, arg.range, diags, "注解 '@C' 的 align 值必须为 1 到 128 之间的 2 的幂", .{});
                }
                continue;
            }
            if (std.mem.eql(u8, name.text, "packed")) {
                if (seen_packed) {
                    try appendAnnotationDiag(a, fid, arg.range, diags, "注解 '@C' 的布局参数 packed 重复", .{});
                    continue;
                }
                seen_packed = true;
                if (!isValidCLayoutValue(arg.value)) {
                    try appendAnnotationDiag(a, fid, arg.range, diags, "注解 '@C' 的 packed 值必须为 1 到 128 之间的 2 的幂", .{});
                }
                continue;
            }
            try appendAnnotationDiag(a, fid, arg.range, diags, "注解 '@C' 不支持布局参数 {s}", .{name.text});
            continue;
        }

        // 位置实参只接受不带取值的 `packed`；`align` 必须写成命名参数。
        if (!isPackedIdentifier(arg.value)) {
            try appendAnnotationDiag(a, fid, arg.range, diags, "注解 '@C' 的布局实参只接受 'align: <值>' 或 'packed[: <值>]'", .{});
            continue;
        }
        if (seen_packed) {
            try appendAnnotationDiag(a, fid, arg.range, diags, "注解 '@C' 的布局参数 packed 重复", .{});
            continue;
        }
        seen_packed = true;
    }
}

/// 校验函数、构造器、终结器、`main` 与宏定义这些声明级形参上的内置注解。
///
/// 形参位置宏调用本身属于宏输入，其注解不在本路径校验。
///
/// 指针内存约定：`params` 仅作只读借用。
fn validateParamAnnotations(
    db: *Database,
    a: std.mem.Allocator,
    fid: common.FileId,
    params: []const common.Param,
    in_std_module: bool,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
) PlatformError!void {
    const ctx: when_mod.Context = .{ .db = db, .file = fid, .arena = a };
    for (params) |*param| {
        if (!try when_mod.isParamActive(ctx, param)) continue;
        const hp = unwrapHirParam(param.*) orelse continue;
        try validateBuiltinAnnotations(db, a, fid, hp.annotations, .param, in_std_module, diags);
    }
}

/// 校验容器成员上的内置注解；`@When` 过滤后的成员不参与校验。
///
/// 指针内存约定：`members` 仅作只读借用。
fn validateMemberAnnotations(
    db: *Database,
    a: std.mem.Allocator,
    fid: common.FileId,
    members: []const common.HirItem,
    in_std_module: bool,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
) PlatformError!void {
    const ctx: when_mod.Context = .{ .db = db, .file = fid, .arena = a };
    for (members) |*mem| {
        if (!try when_mod.isItemActive(ctx, mem)) continue;
        try validateItemAnnotations(db, a, fid, mem, .member, in_std_module, diags);
    }
}

/// 校验单个声明项及其子位置（成员、枚举构造器、`foreign` 成员、形参）上的内置注解。
///
/// 宏展开项（`.macro_expand`）包裹的声明与注解由宏展开路径负责，本路径跳过。
///
/// 指针内存约定：`item` 仅作只读借用，不转移所有权。
fn validateItemAnnotations(
    db: *Database,
    a: std.mem.Allocator,
    fid: common.FileId,
    item: *const common.HirItem,
    site: AnnotationDeclSite,
    in_std_module: bool,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
) PlatformError!void {
    if (builtinTargetOf(item, site)) |target| {
        const annotations: []const common.Annotation = switch (item.*) {
            inline else => |payload| payload.annotations,
        };
        try validateBuiltinAnnotations(db, a, fid, annotations, target, in_std_module, diags);
    }

    switch (item.*) {
        .func => |f| try validateParamAnnotations(db, a, fid, f.params, in_std_module, diags),
        .main => |m| try validateParamAnnotations(db, a, fid, m.params, in_std_module, diags),
        .init => |in| try validateParamAnnotations(db, a, fid, in.params, in_std_module, diags),
        .finalizer => |fin| try validateParamAnnotations(db, a, fid, fin.params, in_std_module, diags),
        .primary_ctor => |pc| try validateParamAnnotations(db, a, fid, pc.params, in_std_module, diags),
        .macro_ => |mc| try validateParamAnnotations(db, a, fid, mc.params, in_std_module, diags),
        .prop => |p| {
            for (p.accessors) |accessor| {
                try validateParamAnnotations(db, a, fid, accessor.params, in_std_module, diags);
            }
        },
        .class => |c| try validateMemberAnnotations(db, a, fid, c.members, in_std_module, diags),
        .struct_ => |s| try validateMemberAnnotations(db, a, fid, s.members, in_std_module, diags),
        .interface => |i| try validateMemberAnnotations(db, a, fid, i.members, in_std_module, diags),
        .extend_ => |ex| try validateMemberAnnotations(db, a, fid, ex.members, in_std_module, diags),
        .enum_ => |e| {
            const ctx: when_mod.Context = .{ .db = db, .file = fid, .arena = a };
            for (e.variants) |*variant| {
                if (!try when_mod.isVariantActive(ctx, variant)) continue;
                const ctor = unwrapEnumCtor(variant) orelse continue;
                try validateBuiltinAnnotations(db, a, fid, ctor.annotations, .enum_constructor, in_std_module, diags);
            }
            try validateMemberAnnotations(db, a, fid, e.members, in_std_module, diags);
        },
        .foreign => |fg| {
            const ctx: when_mod.Context = .{ .db = db, .file = fid, .arena = a };
            for (fg.members) |*mem| {
                if (!try when_mod.isItemActive(ctx, mem)) continue;
                if (mem.* != .func) continue;
                try validateBuiltinAnnotations(db, a, fid, mem.func.annotations, .foreign_func, in_std_module, diags);
            }
        },
        else => {},
    }
}

/// 校验表达式池中可达 Lambda 上的内置注解与 Lambda 形参注解。
///
/// 指针内存约定：`exprs` 仅作只读借用。
fn validateLambdaExpressions(
    db: *Database,
    a: std.mem.Allocator,
    fid: common.FileId,
    exprs: []const *const common.HirExpr,
    in_std_module: bool,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
) PlatformError!void {
    for (exprs) |expr| {
        if (expr.* != .lambda) continue;
        try validateBuiltinAnnotations(db, a, fid, expr.lambda.annotations, .lambda, in_std_module, diags);
        try validateParamAnnotations(db, a, fid, expr.lambda.params, in_std_module, diags);
    }
}

/// 校验单份已 lowering 文件的全部内置注解用法：导入声明、顶层声明、容器成员、枚举构造器、
/// `foreign` 成员、声明级形参与可达 Lambda 及其形参。
///
/// `@When` 过滤后的顶层项与成员不参与校验；重复求值使用静默上下文，诊断仍由登记路径发射，
/// 本函数只追加注解位置、实参个数、模块范围与重复出现的诊断。
///
/// 以下位置无法从 HIR 恢复，暂未校验：`features` 指令上的 `@NonProduct`（`HirFile.features`
/// 不保留注解，lowering 阶段已丢弃），以及 `.macro_expand` 包裹的声明与其前置注解。
fn validateFileAnnotations(
    db: *Database,
    a: std.mem.Allocator,
    fid: common.FileId,
    lowered: *const frontend.LoweredFile,
    in_std_module: bool,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
) PlatformError!void {
    for (lowered.hir_file.imports) |imp| {
        try validateBuiltinAnnotations(db, a, fid, imp.annotations, .import_decl, in_std_module, diags);
    }

    const ctx: when_mod.Context = .{ .db = db, .file = fid, .arena = a };
    for (lowered.hir_file.items, 0..) |*item, item_idx| {
        if (!try when_mod.isItemActive(ctx, item)) continue;
        try validateItemAnnotations(db, a, fid, item, .top_level, in_std_module, diags);
        if (item_idx >= lowered.lowered_items.len) continue;
        try validateLambdaExpressions(db, a, fid, lowered.lowered_items[item_idx].exprs, in_std_module, diags);
    }
}

/// 单层显式类型消解结果（区分成功、静默传递错误与各类具体诊断错误）。
pub const TypeResolveResult = union(enum) {
    ok: TypeId,
    /// 子节点已出错或循环别名已产生诊断，不再重复报错。
    err_silent,
    this_outside_type,
    invalid_varray_size,
    invalid_varray_element,
    invalid_raw_array_args,
    invalid_cpointer_args,
    invalid_cpointer_element,
    invalid_cfunc_args,
    invalid_cfunc_param,
    invalid_cfunc_ret_varray,
    invalid_cfunc_ctype,
    unexpected_type_args,
    wrong_type_arg_count,
    not_a_type,
    inaccessible_type,
    unknown_type,

    /// 返回当前消解结果对应的规范化 `TypeId`（非 `.ok` 时返回 `TypeInterner.err_ty`）。
    pub inline fn typeId(self: TypeResolveResult) TypeId {
        return switch (self) {
            .ok => |t| t,
            else => TypeInterner.err_ty,
        };
    }

    /// 返回对应的中文诊断提示；成功或静默传递错误返回 `null`。
    pub fn diagnosticMessage(self: TypeResolveResult) ?[]const u8 {
        return switch (self) {
            .ok, .err_silent => null,
            .this_outside_type => "This 类型只能出现在类型或 extend 声明内部",
            .invalid_varray_size => "VArray 长度必须为合法非负整数",
            .invalid_varray_element => "VArray 元素类型不能包含引用类型、枚举、普通 Lambda 或未实例化泛型",
            .invalid_raw_array_args => "RawArray 必须恰好包含 1 个类型实参",
            .invalid_cpointer_args => "CPointer 必须恰好包含 1 个类型实参",
            .invalid_cpointer_element => "CPointer 的元素类型必须满足 CType 约束且不能为 Float16",
            .invalid_cfunc_args => "CFunc 必须恰好包含 1 个函数类型实参",
            .invalid_cfunc_param => "CFunc 的形参类型不能为 Unit 或局部类型且必须满足 CType 约束",
            .invalid_cfunc_ret_varray => "CFunc 的返回类型不能为 VArray",
            .invalid_cfunc_ctype => "CFunc 的形参与返回类型必须满足 CType 约束",
            .unexpected_type_args => "非泛型类型不允许提供类型实参",
            .wrong_type_arg_count => "泛型类型实参个数与声明不匹配",
            .not_a_type => "该标识符不是类型声明",
            .inaccessible_type => "目标类型在当前作用域不可访问",
            .unknown_type => "未找到指定的类型名称",
        };
    }
};

/// 构造 `FuncItem` 的头部签名 `CallableHeaderSig`（含无函数体返回类型强校验）。
pub fn buildFuncHeaderSig(
    env: *const TypeResolveEnv,
    a: std.mem.Allocator,
    owner: ids.CallableRef,
    type_params: []const TypeParamRef,
    f: common.FuncItem,
    is_header_decl: bool,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
    fid: common.FileId,
) PlatformError!*const CallableHeaderSig {
    const params = try resolveCallableParams(env, a, f.params, diags, fid);
    const wbs = try resolveWhereBounds(env, a, f.where_clause);
    var explicit_ret: ?TypeId = null;
    if (f.ret_type) |rt| {
        explicit_ret = try resolveHirTypeInEnv(env, rt);
    } else if (f.body == null) {
        if (!is_header_decl) {
            try diags.append(a, .{
                .file = fid,
                .range = f.range,
                .severity = .err,
                .source = .name_res,
                .message = "无函数体声明必须显式标注返回类型",
            });
        }
        explicit_ret = TypeInterner.err_ty;
    }

    const sig = try a.create(CallableHeaderSig);
    sig.* = .{
        .owner = owner,
        .type_params = type_params,
        .where_bounds = wbs,
        .params = params,
        .is_variadic = f.is_variadic,
        .explicit_ret = explicit_ret,
    };
    return sig;
}

/// 消解形参列表为 `CallableParamSig` 切片（形参省略显式类型标注时发射诊断）。
pub fn resolveCallableParams(
    env: *const TypeResolveEnv,
    a: std.mem.Allocator,
    params: []const common.Param,
    diags: ?*std.ArrayListUnmanaged(common.Diagnostic),
    fid: common.FileId,
) PlatformError![]const CallableParamSig {
    var out: std.ArrayListUnmanaged(CallableParamSig) = .empty;
    for (params) |param| {
        if (!try when_mod.isParamActive(.{ .db = env.db, .file = fid, .arena = a }, &param)) continue;
        if (unwrapHirParam(param)) |hp| {
            const name_id = if (hp.name) |n| try env.db.strings.intern(n.text) else null;
            const pty = if (hp.ty) |t|
                try resolveHirTypeInEnv(env, t)
            else blk: {
                if (diags) |d_list| {
                    try d_list.append(a, .{
                        .file = fid,
                        .range = hp.range,
                        .severity = .err,
                        .source = .typeck,
                        .message = "函数或构造器形参缺少显式类型标注",
                    });
                }
                break :blk TypeInterner.err_ty;
            };
            try out.append(a, .{
                .name = name_id,
                .ty = pty,
                .is_named = hp.is_named,
                .has_default = hp.default_value != null,
                .is_raw = if (hp.name) |n| n.is_raw else false,
            });
        }
    }
    return try out.toOwnedSlice(a);
}

/// 消解可选 `WhereClause` 为 `GenericBoundSig` 切片。
pub fn resolveWhereBounds(
    env: *const TypeResolveEnv,
    a: std.mem.Allocator,
    wc: ?*const common.WhereClause,
) PlatformError![]const GenericBoundSig {
    const w = wc orelse return &.{};
    var out = try a.alloc(GenericBoundSig, w.constraints.len);
    for (w.constraints, 0..) |c, i| {
        const subj = try resolveHirTypeInEnv(env, c.subject);
        const bounds = try a.alloc(TypeId, c.bounds.len);
        for (c.bounds, 0..) |*b, j| {
            bounds[j] = try resolveHirTypeInEnv(env, b);
        }
        out[i] = .{ .subject = subj, .upper_bounds = bounds };
    }
    return out;
}

/// 在给定 `TypeResolveEnv` 下消解任意显式 `HirType` 节点为规范化 `TypeId`。
pub fn resolveHirTypeInEnv(env: *const TypeResolveEnv, ht: *const common.HirType) PlatformError!TypeId {
    return switch (ht.*) {
        .this => if (env.enclosing_this) |owner_def|
            try env.db.types.intern(.{ .class_this = owner_def })
        else
            TypeInterner.err_ty,
        .option => |opt| blk: {
            const inner = try resolveHirTypeInEnv(env, opt.inner);
            break :blk try resolveOptionSugar(env, inner);
        },
        .tuple => |tup| blk: {
            const elems = try env.db.gpa.alloc(TypeId, tup.elements.len);
            defer env.db.gpa.free(elems);
            for (tup.elements, 0..) |el, i| {
                elems[i] = try resolveHirTypeInEnv(env, el.ty);
            }
            const list = try env.db.types.internList(elems);
            break :blk try env.db.types.intern(.{ .tuple = list });
        },
        .func => |f| blk: {
            const params = try env.db.gpa.alloc(TypeId, f.params.len);
            defer env.db.gpa.free(params);
            for (f.params, 0..) |p, i| {
                params[i] = try resolveHirTypeInEnv(env, p.ty);
            }
            const ret = try resolveHirTypeInEnv(env, f.ret);
            const list = try env.db.types.internList(params);
            break :blk try env.db.types.intern(.{ .func = .{ .params = list, .ret = ret, .is_cfunc = false } });
        },
        .varray => |va| blk: {
            const elem = try resolveHirTypeInEnv(env, va.elem);
            const mag = literal_mod.parseIntegerMagnitude(va.size) orelse break :blk TypeInterner.err_ty;
            if (!builtin_type_mod.isValidVArrayLength(mag)) break :blk TypeInterner.err_ty;
            break :blk try env.db.types.intern(.{ .varray = .{ .elem = elem, .len = @intCast(mag) } });
        },
        .path => |p| blk: {
            if (p.segments.len == 0) break :blk TypeInterner.err_ty;
            const last_seg = p.segments[p.segments.len - 1];
            const args = try env.db.gpa.alloc(TypeId, last_seg.type_args.len);
            defer env.db.gpa.free(args);
            for (last_seg.type_args, 0..) |*ta, i| {
                args[i] = try resolveHirTypeInEnv(env, ta);
            }
            break :blk (try resolvePathTypeSingleLayer(env, p, args)).typeId();
        },
    };
}

/// 消解 `?T` 语法糖为 `Option<T>`：`KnownDefs` 已绑定时直用 `option_enum` 锚点；
/// 源码构建 `std.core` 期间锚点尚未绑定，此时按名称在当前环境中查找 `Option` 声明，
/// 否则 `std.core` 自身的 `?T` 声明会被消解为错误类型。
fn resolveOptionSugar(env: *const TypeResolveEnv, inner: TypeId) PlatformError!TypeId {
    if (inner == TypeInterner.err_ty) return TypeInterner.err_ty;
    const args = try env.db.types.internList(&.{inner});
    const opt_def = env.db.types.known.option_enum orelse blk: {
        const opt_name = try env.db.strings.intern("Option");
        const lookup = try lookupTypeDefDetailedInEnv(env, opt_name);
        break :blk lookup.def orelse return TypeInterner.err_ty;
    };
    return env.db.types.intern(.{ .nominal = .{ .def = opt_def, .args = args } });
}

/// 单层路径类型消解（调用方先消解末段类型实参 `resolved_args`），返回带精确失败原因的 `TypeResolveResult`。
pub fn resolvePathTypeSingleLayer(
    env: *const TypeResolveEnv,
    p: common.PathType,
    resolved_args: []const TypeId,
) PlatformError!TypeResolveResult {
    if (p.segments.len == 0) return .err_silent;
    const first = p.segments[0];
    const first_id = try env.db.strings.intern(first.name.text);

    // 1. 单段内建关键字与特殊互操作泛型
    if (p.segments.len == 1 and !first.name.is_raw) {
        if (PrimKind.fromKeyword(first.name.text)) |pk| {
            if (resolved_args.len > 0) return .unexpected_type_args;
            return .{ .ok = TypeInterner.prim(pk) };
        }
        if (std.mem.eql(u8, first.name.text, "This")) {
            if (resolved_args.len > 0) return .unexpected_type_args;
            return if (env.enclosing_this) |owner_def|
                .{ .ok = try env.db.types.intern(.{ .class_this = owner_def }) }
            else
                .this_outside_type;
        }
        // 用户声明与导入优先于内置名称，避免内置目录遮蔽同名的用户符号。
        const shadow = try lookupTypeDefDetailedInEnv(env, first_id);
        if (shadow.def == null and !shadow.non_type and !shadow.inaccessible) {
            if (env.db.builtinTypeDefByName(first.name.text)) |builtin_def| {
                if (try env.db.builtinTypeVisible(builtin_def, env.pkg_state.pkg_id)) {
                    const builtin_entry = try env.db.getDef(builtin_def);
                    switch (builtin_entry.builtin.?) {
                        .raw_array => {
                            if (resolved_args.len != 1) return .invalid_raw_array_args;
                            if (resolved_args[0] == TypeInterner.err_ty) return .err_silent;
                            return .{ .ok = try env.db.types.internRawArray(resolved_args[0]) };
                        },
                        .cpointer => {
                            if (resolved_args.len != 1) return .invalid_cpointer_args;
                            if (resolved_args[0] == TypeInterner.err_ty) return .err_silent;
                            if (!try builtin_type_mod.isValidCPointerElement(env.db, resolved_args[0])) return .invalid_cpointer_element;
                            return .{ .ok = try env.db.types.intern(.{ .cpointer = resolved_args[0] }) };
                        },
                        .cfunc => {
                            if (resolved_args.len != 1) return .invalid_cfunc_args;
                            if (resolved_args[0] == TypeInterner.err_ty) return .err_silent;
                            if (env.db.types.get(resolved_args[0]) != .func) return .invalid_cfunc_args;
                            if (try builtin_type_mod.cfuncViolation(env.db, resolved_args[0])) |violation| {
                                return switch (violation) {
                                    .param_unit, .param_local => .invalid_cfunc_param,
                                    .ret_varray => .invalid_cfunc_ret_varray,
                                    .param_not_ctype, .ret_not_ctype => .invalid_cfunc_ctype,
                                };
                            }
                            const fd = env.db.types.get(resolved_args[0]).func;
                            return .{ .ok = try env.db.types.intern(.{ .func = .{ .params = fd.params, .ret = fd.ret, .is_cfunc = true } }) };
                        },
                        .varray, .cstring => {},
                    }
                }
            }
        }
    }

    // 2. 单段：优先查找泛型形参
    if (p.segments.len == 1) {
        var si = env.type_param_scopes.len;
        while (si > 0) {
            si -= 1;
            const tps = env.type_param_scopes[si];
            for (tps.names, 0..) |nm, idx| {
                if (nm == first_id) {
                    if (resolved_args.len > 0) return .unexpected_type_args;
                    return .{ .ok = try env.db.types.intern(.{ .type_param = tps.refs[idx] }) };
                }
            }
        }
    }

    // 3. 解析目标类型 DefId（区分未找到、不可访问与非类型符号）
    var target_def: ?DefId = null;
    var found_inaccessible = false;
    var found_non_type = false;

    if (p.segments.len == 1) {
        const lookup = try lookupTypeDefDetailedInEnv(env, first_id);
        target_def = lookup.def;
        found_inaccessible = lookup.inaccessible;
        found_non_type = lookup.non_type;
    } else if (p.segments.len == 2) {
        const last_seg = p.segments[1];
        if (env.explicit_pkg_imports.get(first_id)) |tgt_pkg| {
            if (env.db.packageState(tgt_pkg)) |ps| {
                const rel = env.db.pkg_interner.relation(env.pkg_state.pkg_id, tgt_pkg);
                const type_name = try env.db.strings.intern(last_seg.name.text);
                for (ps.lookupTop(type_name)) |exp| {
                    if (!access_mod.isVisibleInRelation(exp.vis, rel)) {
                        if (isTypeDefKind(env.db, exp.def)) found_inaccessible = true;
                        continue;
                    }
                    if (isTypeDefKind(env.db, exp.def)) {
                        target_def = exp.def;
                        break;
                    }
                    found_non_type = true;
                }
            } else |_| {}
        }
    }

    const def = target_def orelse {
        if (found_inaccessible) return .inaccessible_type;
        if (found_non_type) return .not_a_type;
        return .unknown_type;
    };

    const def_entry = env.db.getDef(def) catch return .err_silent;
    const expected_tparams = def_entry.type_param_names.len;
    if (resolved_args.len != expected_tparams) {
        return if (expected_tparams == 0) .unexpected_type_args else .wrong_type_arg_count;
    }

    // 若目标是 type_alias，则按需展开目标类型并替换泛型形参（支持同包前向引用并截断循环别名）
    if (def_entry.kind == .type_alias) {
        const alias_target = if (def.pkg == env.pkg_state.pkg_id and env.local_alias_eval != null and env.local_alias_ctx != null)
            try env.local_alias_eval.?(env.local_alias_ctx.?, def)
        else
            env.db.typeAliasTargetOf(def) catch return .err_silent;
        if (alias_target == TypeInterner.err_ty) return .err_silent;
        if (resolved_args.len == 0) return .{ .ok = alias_target };
        const tah = env.db.typeAliasHeaderOf(def) catch return .{ .ok = alias_target };
        return .{ .ok = try subtype_mod.substituteNominalParams(env.db, alias_target, tah.type_params, resolved_args) };
    }

    const arg_list = try env.db.types.internList(resolved_args);
    return .{ .ok = try env.db.types.intern(.{ .nominal = .{ .def = def, .args = arg_list } }) };
}

/// 详细查找类型声明返回结果。
const TypeLookupDetail = struct {
    def: ?DefId = null,
    inaccessible: bool = false,
    non_type: bool = false,
};

/// 在 `TypeResolveEnv` 中查找类型声明，同时区分“不可访问”和“同名非类型符号”。
fn lookupTypeDefDetailedInEnv(env: *const TypeResolveEnv, name: InternedId) PlatformError!TypeLookupDetail {
    var detail: TypeLookupDetail = .{};
    // 1. 当前包顶层（含本文件 private 与包内非私有声明）
    for (env.pkg_state.lookupTop(name)) |exp| {
        if (env.exclude_type_alias) |excluded| {
            if (DefId.eql(exp.def, excluded)) continue;
        }
        if (exp.vis == .private) {
            if (exp.source_file == null or !common.FileId.eql(exp.source_file.?, env.file)) {
                if (isTypeDefKind(env.db, exp.def)) detail.inaccessible = true;
                continue;
            }
        }
        if (isTypeDefKind(env.db, exp.def)) {
            detail.def = exp.def;
            return detail;
        }
        detail.non_type = true;
    }
    // 2. 当前文件显式具名/别名导入
    if (env.explicit_imports.get(name)) |entries| {
        for (entries) |exp| {
            if (isTypeDefKind(env.db, exp.def)) {
                detail.def = exp.def;
                return detail;
            }
            detail.non_type = true;
        }
    }
    // 3. 当前文件通配符导入（含隐式 std.core）
    for (env.glob_import_pkgs) |gp| {
        const ps = env.db.packageState(gp) catch continue;
        const rel = env.db.pkg_interner.relation(env.pkg_state.pkg_id, gp);
        for (ps.lookupTop(name)) |exp| {
            if (!access_mod.isVisibleInRelation(exp.vis, rel)) {
                if (isTypeDefKind(env.db, exp.def)) detail.inaccessible = true;
                continue;
            }
            if (isTypeDefKind(env.db, exp.def)) {
                detail.def = exp.def;
                return detail;
            }
            detail.non_type = true;
        }
    }
    return detail;
}

/// 在 `TypeResolveEnv` 的作用域链（本包顶层 -> 显式导入 -> 通配符导入与 `std.core`）中查找首个可见类型声明 `DefId`。
pub fn lookupTypeDefInEnv(env: *const TypeResolveEnv, name: InternedId) PlatformError!?DefId {
    return (try lookupTypeDefDetailedInEnv(env, name)).def;
}

/// 判定给定 `DefId` 是否属于类型声明（`class`/`struct`/`enum`/`interface`/`type_alias`）。
fn isTypeDefKind(db: *Database, def: DefId) bool {
    const entry = db.getDef(def) catch return false;
    return switch (entry.kind) {
        .class_, .struct_, .enum_, .interface_, .type_alias => true,
        else => false,
    };
}

/// 构造宿主名义类型的自身模板类型 `Owner<T0, T1, ...>`（用于构造器返回类型）。
fn makeOwnerSelfType(db: *Database, owner_def: DefId, owner_refs: []const TypeParamRef) PlatformError!TypeId {
    if (owner_refs.len == 0) {
        return try db.types.intern(.{ .nominal = .{ .def = owner_def, .args = .empty } });
    }
    const arg_tys = try db.gpa.alloc(TypeId, owner_refs.len);
    defer db.gpa.free(arg_tys);
    for (owner_refs, 0..) |ref, i| {
        arg_tys[i] = try db.types.intern(.{ .type_param = ref });
    }
    const list = try db.types.internList(arg_tys);
    return try db.types.intern(.{ .nominal = .{ .def = owner_def, .args = list } });
}

/// 从带类型注解的绑定模式中提取第 `target_ordinal` 个绑定变量对应的子类型。
fn extractPatternTypeAt(db: *const Database, pat: *const common.HirPattern, ty: TypeId, target_ordinal: u32) ?TypeId {
    var cursor: u32 = 0;
    return extractPatternTypeRec(db, pat, ty, target_ordinal, &cursor);
}

/// 递归提取模式中第 `target` 个绑定变量对应的子类型。
fn extractPatternTypeRec(db: *const Database, pat: *const common.HirPattern, ty: TypeId, target: u32, cursor: *u32) ?TypeId {
    switch (pat.*) {
        .binding => {
            const cur = cursor.*;
            cursor.* += 1;
            return if (cur == target) ty else null;
        },
        .typed => |tp| {
            if (tp.name != null) {
                const cur = cursor.*;
                cursor.* += 1;
                return if (cur == target) ty else null;
            }
            return null;
        },
        .tuple => |tup| {
            const elems = if (db.types.get(ty) == .tuple) db.types.getList(db.types.get(ty).tuple) else &[_]TypeId{};
            for (tup.elements, 0..) |*el, i| {
                const sub_ty = if (i < elems.len) elems[i] else TypeInterner.err_ty;
                if (extractPatternTypeRec(db, el, sub_ty, target, cursor)) |found| return found;
            }
            return null;
        },
        else => return null,
    }
}

/// 构造 `TypeParamRef` 切片。
pub fn makeTypeParamRefs(a: std.mem.Allocator, owner: ids.CallableOrTypeOwner, count: usize) std.mem.Allocator.Error![]const TypeParamRef {
    if (count == 0) return &.{};
    const out = try a.alloc(TypeParamRef, count);
    for (0..count) |i| {
        out[i] = .{ .owner = owner, .index = @intCast(i) };
    }
    return out;
}

/// 将 `Name` 切片批量驻留为 `InternedId` 切片。
pub fn internNames(db: *Database, a: std.mem.Allocator, names: []const common.Name) std.mem.Allocator.Error![]const InternedId {
    if (names.len == 0) return &.{};
    const out = try a.alloc(InternedId, names.len);
    for (names, 0..) |n, i| {
        out[i] = try db.strings.intern(n.text);
    }
    return out;
}

/// 向 `defs_buf` 与 `file_def_list` 登记单个 `DefEntry` 并返回分配的 `DefId`。
fn appendDef(
    a: std.mem.Allocator,
    state: *PackageState,
    defs_buf: *std.ArrayListUnmanaged(DefEntry),
    file_def_list: *std.ArrayListUnmanaged(DefId),
    raw_entry: DefEntry,
) std.mem.Allocator.Error!DefId {
    var entry = raw_entry;
    const idx: u32 = @intCast(defs_buf.items.len);
    const id: DefId = .{ .pkg = state.pkg_id, .pkg_gen = state.generation, .idx = idx };
    entry.id = id;
    try defs_buf.append(a, entry);
    try file_def_list.append(a, id);
    return id;
}

/// 添加包顶层导出记录。
fn addTopExport(
    a: std.mem.Allocator,
    map: *std.AutoHashMapUnmanaged(InternedId, std.ArrayListUnmanaged(ExportEntry)),
    name: InternedId,
    def: DefId,
    vis: Visibility,
    file: common.FileId,
) std.mem.Allocator.Error!void {
    const gop = try map.getOrPut(a, name);
    if (!gop.found_existing) gop.value_ptr.* = .empty;
    try gop.value_ptr.append(a, .{
        .def = def,
        .exported_name = name,
        .vis = vis,
        .is_reexport = false,
        .source_file = file,
    });
}

/// 添加成员名称到宿主容器的反向索引记录。
fn addMemberOwner(
    a: std.mem.Allocator,
    map: *std.AutoHashMapUnmanaged(InternedId, std.ArrayListUnmanaged(DefId)),
    member_name: InternedId,
    owner_def: DefId,
) std.mem.Allocator.Error!void {
    const gop = try map.getOrPut(a, member_name);
    if (!gop.found_existing) gop.value_ptr.* = .empty;
    for (gop.value_ptr.items) |existing| {
        if (DefId.eql(existing, owner_def)) return;
    }
    try gop.value_ptr.append(a, owner_def);
}

/// 剥离外层宏包裹获取实际 `HirItem`；返回指针借用自入参 `item` 所属内存池，调用者不得释放。
pub fn unwrapMacroItem(item: *const common.HirItem) *const common.HirItem {
    var cur = item;
    while (cur.* == .macro_expand) {
        cur = cur.macro_expand.wrapped orelse break;
    }
    return cur;
}

/// 剥离外层参数宏获取底层 `HirParam`。
pub fn unwrapHirParam(param: common.Param) ?common.HirParam {
    var cur = param;
    while (cur == .macro_call) {
        const inner = cur.macro_call.param orelse return null;
        cur = inner.*;
    }
    return cur.param;
}

/// 剥离外层枚举变体宏获取底层 `EnumConstructor`；返回指针借用自入参 `variant` 所属内存池，调用者不得释放。
pub fn unwrapEnumCtor(variant: *const common.EnumVariant) ?*const common.EnumConstructor {
    var cur = variant;
    while (cur.* == .macro_call) {
        cur = cur.macro_call.constructor orelse return null;
    }
    return &cur.constructor;
}

/// 声明注解的派生结果。
///
/// `is_c` 与 `meta` 必须来自同一次扫描：`@C` 只体现在标志位上，`@CallingConv[CDECL]` 同时写两处。
const DeclarationAnnotations = struct {
    meta: AnnotationMeta = .{},
    is_c: bool = false,
};

/// 从声明上的注解列表推导编译标记元数据。
///
/// 只识别 lowering 已按 feature 总表分类的内置注解（读取 `Annotation.builtin`，不按名称文本匹配）；
/// `@When` 已完成条件过滤，其余不影响声明元数据的注解在此忽略。
/// 本阶段只做 best-effort 提取：参数形态不合法的部分被忽略且不产生诊断，重复与位置校验由后续阶段负责。
///
/// 指针内存约定：返回值的 `meta.attrs` 切片由 `a` 分配，随包状态 arena 释放。
fn annotationMetaFromAnnotations(
    db: *Database,
    a: std.mem.Allocator,
    fid: common.FileId,
    annotations: []const common.Annotation,
) PlatformError!DeclarationAnnotations {
    var derived: DeclarationAnnotations = .{};
    var attrs: std.ArrayListUnmanaged(InternedId) = .empty;
    for (annotations) |annotation| {
        if (annotation.builtin) |builtin| {
            switch (builtin) {
                .c => derived.is_c = true,
                .calling_conv => {
                    if (callingConvOf(annotation) == .cdecl) {
                        derived.meta.calling_conv = .cdecl;
                        derived.is_c = true;
                    }
                },
                .fast_native => derived.meta.is_fast_native = true,
                .intrinsic => derived.meta.is_intrinsic = true,
                .frozen => derived.meta.is_frozen = true,
                .const_safe => derived.meta.is_const_safe = true,
                .overflow_throwing => derived.meta.overflow = .throwing,
                .overflow_wrapping => derived.meta.overflow = .wrapping,
                .overflow_saturating => derived.meta.overflow = .saturating,
                .deprecated => derived.meta.deprecated = try deprecatedInfoOf(db, annotation),
                .attribute => try collectAttrs(db, a, annotation, &attrs),
                .annotation => {
                    derived.meta.is_annotation_class = true;
                    derived.meta.annotation_targets = annotationTargetsOf(db, fid, annotation);
                },
                .when,
                .ensure_prepared_to_mock,
                .non_product,
                .java,
                .java_mirror,
                .java_impl,
                .java_has_default,
                .objc,
                .objc_mirror,
                .objc_impl,
                .objc_init,
                .objc_optional,
                .foreign_name,
                .foreign_getter_name,
                .foreign_setter_name,
                // cjcj 方言注解只参与目标与实参校验，不影响声明元数据。
                .no_heap_alloc,
                .no_write_barrier,
                .no_write_barrier_rec,
                .no_stack_grow,
                .system_stack,
                => {},
            }
        } else {
            const raw_last: []const u8 = if (annotation.path.len > 0) annotation.path[annotation.path.len - 1].text else "";
            const last_name = if (raw_last.len > 0 and raw_last[0] == '!') raw_last[1..] else raw_last;
            if (std.mem.eql(u8, last_name, "APILevel")) {
                derived.meta.api_level_since = try apiLevelSinceOf(db, annotation);
                derived.meta.api_level_syscap = try apiLevelSyscapOf(db, annotation);
            } else if (std.mem.eql(u8, last_name, "Hide")) {
                derived.meta.has_hide = true;
                derived.meta.hide_checked = hideCheckedOf(annotation);
            }
        }
    }
    if (attrs.items.len > 0) derived.meta.attrs = try attrs.toOwnedSlice(a);
    return derived;
}

/// 提取自定义 `@APILevel` 的 `since` 版本文本。
fn apiLevelSinceOf(db: *Database, annotation: common.Annotation) PlatformError!?InternedId {
    for (annotation.args) |arg| {
        const name = arg.name orelse continue;
        if (!std.mem.eql(u8, name.text, "since")) continue;
        switch (arg.value.*) {
            .string_lit => |lit| return try db.strings.intern(stringLiteralText(lit)),
            else => return null,
        }
    }
    return null;
}

/// 提取自定义 `@APILevel` 的 `syscap` 实参文本。
fn apiLevelSyscapOf(db: *Database, annotation: common.Annotation) PlatformError!?InternedId {
    for (annotation.args) |arg| {
        const name = arg.name orelse continue;
        if (!std.mem.eql(u8, name.text, "syscap")) continue;
        switch (arg.value.*) {
            .string_lit => |lit| return try db.strings.intern(stringLiteralText(lit)),
            else => return null,
        }
    }
    return null;
}

/// 提取自定义 `@Hide` 的 `isChecked` 布尔实参，缺省为 `false`。
fn hideCheckedOf(annotation: common.Annotation) bool {
    for (annotation.args) |arg| {
        const name = arg.name orelse continue;
        if (!std.mem.eql(u8, name.text, "isChecked")) continue;
        switch (arg.value.*) {
            .bool_lit => |lit| return lit.value,
            else => return false,
        }
    }
    return false;
}

/// 提取 `@CallingConv` 的调用约定；本阶段只识别 `CDECL`，其他取值按未指定处理。
fn callingConvOf(annotation: common.Annotation) CallingConvention {
    const arg = firstPositionalArg(annotation) orelse return .none;
    const name = singleSegmentPathText(arg) orelse return .none;
    return if (std.mem.eql(u8, name, "CDECL")) .cdecl else .none;
}

/// 提取 `@Deprecated` 的 `message`、`since` 与 `strict` 实参；缺失或形态不合法的部分保持默认值。
///
/// 指针内存约定：返回值的驻留文本借用自 `db.strings`，调用者不得释放。
fn deprecatedInfoOf(db: *Database, annotation: common.Annotation) PlatformError!DeprecatedInfo {
    var info: DeprecatedInfo = .{};
    for (annotation.args) |arg| {
        const arg_name: ?[]const u8 = if (arg.name) |n| n.text else null;
        switch (arg.value.*) {
            .string_lit => |lit| {
                const text = stringLiteralText(lit);
                if (arg_name) |name| {
                    if (std.mem.eql(u8, name, "since")) {
                        info.since = try db.strings.intern(text);
                        continue;
                    }
                    if (!std.mem.eql(u8, name, "message")) continue;
                }
                if (info.message == null) info.message = try db.strings.intern(text);
            },
            .bool_lit => |lit| {
                const name = arg_name orelse continue;
                if (std.mem.eql(u8, name, "strict")) info.strict = lit.value;
            },
            else => {},
        }
    }
    return info;
}

/// 收集 `@Attribute` 的标识符与字符串字面量实参作为属性名；其他形态的属性实参在本阶段跳过。
fn collectAttrs(
    db: *Database,
    a: std.mem.Allocator,
    annotation: common.Annotation,
    attrs: *std.ArrayListUnmanaged(InternedId),
) PlatformError!void {
    for (annotation.args) |arg| {
        const text: []const u8 = switch (arg.value.*) {
            .string_lit => |lit| stringLiteralText(lit),
            .path => |path| if (path.segments.len == 1) path.segments[0].name.text else continue,
            else => continue,
        };
        try attrs.append(a, try db.strings.intern(text));
    }
}

/// 提取 `@Annotation` 的 `target` 数组实参为使用位置位掩码；支持 `AnnotationKind` 成员、
/// 同文件/依赖文件中的 `const` 变量初始化器与 `const func` 返回表达式（如 `foo()`、`b`）。
fn annotationTargetsOf(db: *Database, file: common.FileId, annotation: common.Annotation) u16 {
    for (annotation.args) |arg| {
        const name = arg.name orelse continue;
        if (!std.mem.eql(u8, name.text, "target")) continue;
        const elements = switch (arg.value.*) {
            .array_lit => |lit| lit.elements,
            else => return pkg_state_mod.annotation_targets_all,
        };
        var mask: u16 = 0;
        for (elements) |element| {
            if (annotationKindMemberText(element.value)) |element_name| {
                if (annotationTargetMaskOfName(element_name)) |m| {
                    mask |= m;
                    continue;
                }
            }
            if (evalConstTargetExpr(db, file, element.value, 0)) |m| {
                mask |= m;
                continue;
            }
            // 不可求值元素保持既有行为：校验阶段将报告非法 target 实参。
        }
        return mask;
    }
    return pkg_state_mod.annotation_targets_all;
}

/// 在指定文件顶层查找指定名称的 `const` 绑定初始化表达式或 `const func` 函数体，
/// 供注解 target 常量求值使用；返回值为借用自 lowered HIR 的只读指针。
fn findConstTargetDecl(db: *Database, file: common.FileId, name: []const u8) union(enum) { none, expr: *const common.HirExpr, body: *const common.BlockExpr } {
    const lf = db.lower(file) catch return .none;
    for (lf.hir_file.items) |*raw_item| {
        const item = unwrapMacroItem(raw_item);
        switch (item.*) {
            .binding => |b| {
                if (b.kind != .const_) continue;
                switch (b.pattern.*) {
                    .binding => |bp| {
                        if (std.mem.eql(u8, bp.name.text, name)) {
                            if (b.init) |init| return .{ .expr = init };
                        }
                    },
                    else => {},
                }
            },
            .func => |f| {
                var is_const = false;
                for (f.modifiers) |m| if (m == .const_) {
                    is_const = true;
                    break;
                };
                if (!is_const) continue;
                const fname = switch (f.name) {
                    .ident => |n| n.text,
                    .operator => continue,
                };
                if (!std.mem.eql(u8, fname, name)) continue;
                if (f.body) |body| return .{ .body = body };
            },
            else => {},
        }
    }
    return .none;
}

/// 对注解 target 元素表达式做有界常量求值（`AnnotationKind` 成员、常量变量、无参/常量实参 `const func` 调用、数组字面量）。
/// 无法求值返回 `null`，由调用方回退既有校验/解析逻辑；`depth` 限制递归深度避免循环常量。
fn evalConstTargetExpr(db: *Database, file: common.FileId, expr: *const common.HirExpr, depth: u8) ?u16 {
    if (depth > 16) return null;
    switch (expr.*) {
        .path => |p| {
            if (p.segments.len == 1) {
                const nm = p.segments[0].name.text;
                if (annotationTargetMaskOfName(nm)) |m| return m;
                switch (findConstTargetDecl(db, file, nm)) {
                    .expr => |init| return evalConstTargetExpr(db, file, init, depth + 1),
                    else => return null,
                }
            }
            if (annotationKindMemberText(expr)) |nm| return annotationTargetMaskOfName(nm);
            return null;
        },
        .field => {
            if (annotationKindMemberText(expr)) |nm| return annotationTargetMaskOfName(nm);
            return null;
        },
        .call => |c| {
            if (c.callee.* != .path or c.callee.path.segments.len != 1) return null;
            const fname = c.callee.path.segments[0].name.text;
            switch (findConstTargetDecl(db, file, fname)) {
                .body => |body| {
                    if (body.tail) |tail| return evalConstTargetExpr(db, file, tail, depth + 1);
                    for (body.stmts) |st| switch (st) {
                        .expr => |es| if (es.value.* == .return_expr) {
                            if (es.value.return_expr.value) |rv| return evalConstTargetExpr(db, file, rv, depth + 1);
                        },
                        else => {},
                    };
                    return null;
                },
                else => return null,
            }
        },
        .return_expr => |r| if (r.value) |v| return evalConstTargetExpr(db, file, v, depth + 1) else return null,
        .array_lit => |lit| {
            var mask: u16 = 0;
            for (lit.elements) |el| {
                const m = evalConstTargetExpr(db, file, el.value, depth + 1) orelse return null;
                mask |= m;
            }
            return mask;
        },
        else => return null,
    }
}

/// 提取 `AnnotationKind` 成员名文本，支持无限定写法（`MemberFunction`）以及
/// 限定写法（`AnnotationKind.MemberFunction`、`std.core.AnnotationKind.MemberFunction`）。
fn annotationKindMemberText(expr: *const common.HirExpr) ?[]const u8 {
    switch (expr.*) {
        .path => |p| {
            if (p.segments.len == 1) return p.segments[0].name.text;
            if (p.segments.len >= 2 and std.mem.eql(u8, p.segments[p.segments.len - 2].name.text, "AnnotationKind")) {
                return p.segments[p.segments.len - 1].name.text;
            }
            return null;
        },
        .field => |f| {
            switch (f.base.*) {
                .path => |p| {
                    if (p.segments.len >= 1 and std.mem.eql(u8, p.segments[p.segments.len - 1].name.text, "AnnotationKind")) {
                        return f.name.text;
                    }
                },
                .field => |bf| {
                    if (std.mem.eql(u8, bf.name.text, "AnnotationKind")) {
                        return f.name.text;
                    }
                },
                else => {},
            }
            return null;
        },
        else => return null,
    }
}

/// 返回 `std.core.AnnotationKind` 成员名对应的使用位置位掩码；不是已知成员名时返回 `null`。
fn annotationTargetMaskOfName(name: []const u8) ?u16 {
    const Target = pkg_state_mod.AnnotationTarget;
    const table = [_]struct { []const u8, Target }{
        .{ "Type", .type },
        .{ "Parameter", .parameter },
        .{ "Init", .init },
        .{ "MemberProperty", .member_property },
        .{ "MemberFunction", .member_function },
        .{ "MemberVariable", .member_variable },
        .{ "EnumConstructor", .enum_constructor },
        .{ "GlobalFunction", .global_function },
        .{ "GlobalVariable", .global_variable },
        .{ "Extension", .extension },
    };
    for (table) |entry| {
        if (std.mem.eql(u8, entry[0], name)) return pkg_state_mod.annotationTargetMask(entry[1]);
    }
    return null;
}

/// 取注解的第一个位置实参表达式；无位置实参时返回 `null`。
///
/// 指针内存约定：返回指针借用自 `annotation.args`，调用者不得释放。
fn firstPositionalArg(annotation: common.Annotation) ?*const common.HirExpr {
    for (annotation.args) |arg| {
        if (arg.name == null) return arg.value;
    }
    return null;
}

/// 取单段路径表达式的名字文本；不是单段路径表达式时返回 `null`。
///
/// 指针内存约定：返回切片借用自 `expr` 所属内存池，调用者不得释放。
fn singleSegmentPathText(expr: *const common.HirExpr) ?[]const u8 {
    const path = switch (expr.*) {
        .path => |p| p,
        else => return null,
    };
    return if (path.segments.len == 1) path.segments[0].name.text else null;
}

/// 提取字符串字面量的值文本；HIR 保存含引号的源码文本，此处按书写形式去掉包围引号。
fn stringLiteralText(lit: common.StringLit) []const u8 {
    const text = lit.text;
    return switch (lit.kind) {
        .single => if (text.len >= 2 and text[0] == '"' and text[text.len - 1] == '"') text[1 .. text.len - 1] else text,
        .multiline, .raw_multiline => if (text.len >= 6 and std.mem.startsWith(u8, text, "\"\"\"") and std.mem.endsWith(u8, text, "\"\"\"")) text[3 .. text.len - 3] else text,
    };
}

/// 从容器顶层 `HirItem` 按下标获取第 `member_idx` 个成员；返回指针借用自入参 `top` 所属内存池，调用者不得释放。
pub fn getContainerMember(top: *const common.HirItem, member_idx: u32) ?*const common.HirItem {
    const list: []const common.HirItem = switch (top.*) {
        .class => |c| c.members,
        .struct_ => |s| s.members,
        .enum_ => |e| e.members,
        .interface => |i| i.members,
        .extend_ => |ex| ex.members,
        else => return null,
    };
    return if (member_idx < list.len) unwrapMacroItem(&list[member_idx]) else null;
}

test "isIntrinsicAllowedPackage 按编译器集合判定 @Intrinsic 包" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const s_std = try db.strings.intern("std");
    const s_core = try db.strings.intern("core");
    const s_collection = try db.strings.intern("collection");
    const s_unittest = try db.strings.intern("unittest");
    const s_mock = try db.strings.intern("mock");
    const s_internal = try db.strings.intern("internal");

    const core_pkg = try db.pkg_interner.internPackage(null, &.{ s_std, s_core });
    try std.testing.expect(isIntrinsicAllowedPackage(&db, core_pkg));

    const mock_internal_pkg = try db.pkg_interner.internPackage(null, &.{ s_std, s_unittest, s_mock, s_internal });
    try std.testing.expect(isIntrinsicAllowedPackage(&db, mock_internal_pkg));

    const collection_pkg = try db.pkg_interner.internPackage(null, &.{ s_std, s_collection });
    try std.testing.expect(!isIntrinsicAllowedPackage(&db, collection_pkg));
}

test "非块 foreign 项的外层注解合并到成员 Def 元数据" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const src =
        \\package demo.foreign_meta
        \\
        \\@C
        \\@FastNative
        \\foreign func strlen(s: CString): Int64
    ;
    const f = try db.addWorkspaceFile("/demo/foreign_meta/meta.cj", src, .{});
    const pkg = try db.packageOfFile(f);
    const ps = try db.packageState(pkg);
    const name = try db.strings.intern("strlen");
    const exports = ps.lookupTop(name);
    try std.testing.expectEqual(@as(usize, 1), exports.len);
    const de = try db.getDef(exports[0].def);
    try std.testing.expect(de.flags.is_foreign);
    try std.testing.expect(de.flags.is_c);
    try std.testing.expect(de.annotation.is_fast_native);

    const diags = try db.allDiagnostics(gpa, f);
    defer gpa.free(diags);
    try std.testing.expectEqual(@as(usize, 0), diags.len);
}

test "@C 目标与泛型约束、@Intrinsic 包集合的端到端诊断" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    // 合法 @C 位置：foreign func、foreign 块、顶层函数与 struct。
    const cffi_src =
        \\package demo.cffi
        \\
        \\@C
        \\foreign func strlen(s: CString): Int64
        \\
        \\@C
        \\foreign {
        \\    func abs(x: Int32): Int32
        \\}
        \\
        \\@C
        \\func exported(x: Int32): Int32 {
        \\    return x
        \\}
        \\
        \\@C
        \\struct Point {
        \\    let x: Int32
        \\}
    ;
    const cffi_file = try db.addWorkspaceFile("/demo/cffi/cffi.cj", cffi_src, .{});
    const cffi_diags = try db.allDiagnostics(gpa, cffi_file);
    defer gpa.free(cffi_diags);
    for (cffi_diags) |d| std.debug.print("@C 合法声明意外诊断: {s}\n", .{d.message});
    try std.testing.expectEqual(@as(usize, 0), cffi_diags.len);

    // @C 函数不能泛型。
    const generic_src =
        \\package demo.cffi.generic
        \\
        \\@C
        \\func identity<T>(x: T): T {
        \\    return x
        \\}
    ;
    const generic_file = try db.addWorkspaceFile("/demo/cffi/generic.cj", generic_src, .{});
    const generic_diags = try db.allDiagnostics(gpa, generic_file);
    defer gpa.free(generic_diags);
    var generic_c_errors: usize = 0;
    for (generic_diags) |d| {
        if (std.mem.indexOf(u8, d.message, "@C 函数不能带泛型参数") != null) generic_c_errors += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), generic_c_errors);

    // @Intrinsic 在编译器允许包内通过，在集合外包报错。
    const intrinsic_allowed_src =
        \\protected package std.unittest.mock.internal
        \\
        \\@Intrinsic
        \\public unsafe func allowed<T>(x: T): T
    ;
    const intrinsic_allowed_file = try db.addWorkspaceFile("/std/unittest/mock/internal/allowed.cj", intrinsic_allowed_src, .{});
    const intrinsic_allowed_diags = try db.allDiagnostics(gpa, intrinsic_allowed_file);
    defer gpa.free(intrinsic_allowed_diags);
    for (intrinsic_allowed_diags) |d| std.debug.print("@Intrinsic 允许包意外诊断: {s}\n", .{d.message});
    try std.testing.expectEqual(@as(usize, 0), intrinsic_allowed_diags.len);

    const intrinsic_denied_src =
        \\package std.collection
        \\
        \\@Intrinsic
        \\public func denied(): Int64
    ;
    const intrinsic_denied_file = try db.addWorkspaceFile("/std/collection/denied.cj", intrinsic_denied_src, .{});
    const intrinsic_denied_diags = try db.allDiagnostics(gpa, intrinsic_denied_file);
    defer gpa.free(intrinsic_denied_diags);
    var denied_errors: usize = 0;
    for (intrinsic_denied_diags) |d| {
        if (std.mem.indexOf(u8, d.message, "@Intrinsic 只能声明在允许的标准库包中") != null) denied_errors += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), denied_errors);
}

test "@When 非活跃的同包宏调用不报宏定义与宏调用同包" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const macro_src =
        \\macro package demo.same
        \\
        \\macro Lazy(input: Tokens): Tokens {
        \\    input
        \\}
    ;
    _ = try db.addWorkspaceFile("/demo/same/m.cj", macro_src, .{});

    const inactive_src =
        \\macro package demo.same
        \\
        \\@When[os == "Windows"]
        \\@Lazy
        \\class InactiveC {}
    ;
    const inactive_file = try db.addWorkspaceFile("/demo/same/inactive.cj", inactive_src, .{});
    const inactive_diags = try db.allDiagnostics(gpa, inactive_file);
    defer gpa.free(inactive_diags);
    var same_pkg_errors: usize = 0;
    for (inactive_diags) |d| {
        if (std.mem.indexOf(u8, d.message, "宏定义与宏调用不能位于同一包") != null) same_pkg_errors += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), same_pkg_errors);

    const active_src =
        \\macro package demo.same
        \\
        \\@Lazy
        \\class ActiveC {}
    ;
    const active_file = try db.addWorkspaceFile("/demo/same/active2.cj", active_src, .{});
    const active_diags = try db.allDiagnostics(gpa, active_file);
    defer gpa.free(active_diags);
    same_pkg_errors = 0;
    for (active_diags) |d| {
        if (std.mem.indexOf(u8, d.message, "宏定义与宏调用不能位于同一包") != null) same_pkg_errors += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), same_pkg_errors);
}

/// 测试辅助：用外部启用表文本解析总表；列表非法时终止测试。
fn expectFeatureSet(text: []const u8) !common.features.FeatureSet {
    return common.features.resolveListOrError(text) catch error.UnexpectedFeatureOutcome;
}

/// 测试辅助：统计 `diags` 中包含 `needle` 的错误条数。
fn countErrorMentions(diags: []const common.Diagnostic, needle: []const u8) usize {
    var count: usize = 0;
    for (diags) |d| {
        if (d.severity != .err) continue;
        if (std.mem.indexOf(u8, d.message, needle) != null) count += 1;
    }
    return count;
}

test "@FastNative 允许修饰带 @NoHeapAlloc 的顶层函数" {
    const gpa = std.testing.allocator;
    const src =
        \\package demo.fastnative
        \\
        \\@FastNative
        \\func plain(value: Int64): Int64 {
        \\    return value
        \\}
        \\
        \\@NoHeapAlloc
        \\@FastNative
        \\func managed(value: Int64): Int64 {
        \\    return value
        \\}
        \\
        \\class Holder {
        \\    @NoHeapAlloc
        \\    @FastNative
        \\    func member(value: Int64): Int64 {
        \\        return value
        \\    }
        \\}
    ;

    // 默认总表：`@NoHeapAlloc` 不是内置注解，`@FastNative` 修饰普通函数仍报目标错误。
    var default_db = try Database.init(gpa, .{});
    defer default_db.deinit();
    const default_file = try default_db.addWorkspaceFile("/demo/fastnative/default.cj", src, .{});
    const default_diags = try default_db.allDiagnostics(gpa, default_file);
    defer gpa.free(default_diags);
    try std.testing.expectEqual(
        @as(usize, 1),
        countErrorMentions(default_diags, "注解 '@FastNative' 不能修饰该声明"),
    );

    // 启用 cjcj/cffi:1.0：带 `@NoHeapAlloc` 的顶层函数被放行，成员函数与无标记的普通函数仍报错。
    var enabled_db = try Database.init(gpa, .{ .features = try expectFeatureSet("cjcj/cffi:1.0") });
    defer enabled_db.deinit();
    const enabled_file = try enabled_db.addWorkspaceFile("/demo/fastnative/enabled.cj", src, .{});
    const enabled_diags = try enabled_db.allDiagnostics(gpa, enabled_file);
    defer gpa.free(enabled_diags);
    for (enabled_diags) |d| std.debug.print("@FastNative 探针意外诊断: {s}\n", .{d.message});
    try std.testing.expectEqual(
        @as(usize, 2),
        countErrorMentions(enabled_diags, "注解 '@FastNative' 不能修饰该声明"),
    );
}

test "@C 布局实参按 cjcj/cffi:1.0 门控并校验取值" {
    const gpa = std.testing.allocator;
    const legal_src =
        \\package demo.calign
        \\
        \\@C[align: 64]
        \\struct CacheLine {
        \\    let tag: UInt8
        \\}
        \\
        \\@C[packed]
        \\struct PackedOne {
        \\    let tag: UInt8
        \\}
        \\
        \\@C[packed: 8, align: 64]
        \\struct PackedAligned {
        \\    let tag: UInt8
        \\}
    ;
    const illegal_src =
        \\package demo.calign.bad
        \\
        \\@C[align: 3]
        \\struct NotPowerOfTwo {
        \\    let tag: UInt8
        \\}
        \\
        \\@C[align: 256]
        \\struct TooLarge {
        \\    let tag: UInt8
        \\}
        \\
        \\@C[packed: -8]
        \\struct Negative {
        \\    let tag: UInt8
        \\}
        \\
        \\@C[align: "64"]
        \\struct NotInteger {
        \\    let tag: UInt8
        \\}
        \\
        \\@C[align: 64]
        \\func onFunction(value: Int64): Int64 {
        \\    return value
        \\}
        \\
        \\@C[align: 64, align: 32]
        \\struct DuplicateAlign {
        \\    let tag: UInt8
        \\}
    ;

    // 默认总表：`@C` 不接收实参，三个带布局实参的声明各报一条个数错误。
    var default_db = try Database.init(gpa, .{});
    defer default_db.deinit();
    const default_file = try default_db.addWorkspaceFile("/demo/calign/default.cj", legal_src, .{});
    const default_diags = try default_db.allDiagnostics(gpa, default_file);
    defer gpa.free(default_diags);
    try std.testing.expectEqual(
        @as(usize, 3),
        countErrorMentions(default_diags, "注解 '@C' 实参个数不合法"),
    );

    // 启用 cjcj/cffi:1.0：合法形态零诊断，非法形态逐条报错。
    var enabled_db = try Database.init(gpa, .{ .features = try expectFeatureSet("cjcj/cffi:1.0") });
    defer enabled_db.deinit();
    const legal_file = try enabled_db.addWorkspaceFile("/demo/calign/legal.cj", legal_src, .{});
    const legal_diags = try enabled_db.allDiagnostics(gpa, legal_file);
    defer gpa.free(legal_diags);
    for (legal_diags) |d| std.debug.print("@C 合法布局实参意外诊断: {s}\n", .{d.message});
    try std.testing.expectEqual(@as(usize, 0), legal_diags.len);

    const illegal_file = try enabled_db.addWorkspaceFile("/demo/calign/illegal.cj", illegal_src, .{});
    const illegal_diags = try enabled_db.allDiagnostics(gpa, illegal_file);
    defer gpa.free(illegal_diags);
    for (illegal_diags) |d| std.debug.print("@C 非法布局实参诊断: {s}\n", .{d.message});
    try std.testing.expectEqual(@as(usize, 6), illegal_diags.len);
}
