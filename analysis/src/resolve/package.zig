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
                    const tgt_state = db.packageState(tgt_pkg) catch continue;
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
                            if (top_export_lists.contains(kv.key_ptr.*)) continue;
                            for (kv.value_ptr.*) |entry| {
                                if (!access_mod.isVisibleInRelation(entry.vis, rel)) continue;
                                if (!imp_vis.isNoMoreOpenThan(entry.vis)) continue;
                                const gop = try top_export_lists.getOrPut(a, kv.key_ptr.*);
                                if (!gop.found_existing) gop.value_ptr.* = .empty;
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
                } else |_| {}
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
                    } else |_| {}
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
                    const enum_entry = db.getDef(enum_def) catch continue;
                    for (enum_entry.members) |m_def| {
                        const me = db.getDef(m_def) catch continue;
                        if (me.kind != .enum_variant) continue;
                        try appendImportedEnumCtor(a, &imported_acc, me.name, m_def);
                    }
                }
            }
            for (bundle.globs.items) |gp| {
                const gp_state = db.packageState(gp) catch continue;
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

    // 5. 校验本包名义类型的继承合法性与循环继承
    try validateNominalInheritance(db, a, state, &diags);

    // 5a. eager 构建包内名义成员模型并执行覆写、实现完整性与泛型约束检查
    try nominal_model_mod.buildPackageModels(db, state, &diags);
    try nominal_override_mod.checkPackageOverrides(db, state, &diags);
    try nominal_completeness_mod.checkPackageCompleteness(db, state, &diags);
    try nominal_generic_mod.checkPackageGenerics(db, state, &diags);

    // 5b. 校验 `@C` 结构体、`@Annotation` 类、`@C` 函数与 `@Intrinsic` 声明的编译标记约束
    try validateCStructDeclarations(db, a, state, &diags);
    try validateCFuncDeclarations(db, a, state, &diags);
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
/// `LoweredFile`（位于对应 `FileQueryState.ast_hir_arena`），随这些文件的内容变更失效。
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
/// `LoweredFile`（位于对应 `FileQueryState.ast_hir_arena`），随这些文件的内容变更失效。
pub fn collectPackageAnnotationNames(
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
        const lowered = try db.lower(entry.id);
        for (lowered.hir_file.items) |*item| {
            if (!try when_mod.isItemActive(.{ .db = db, .file = entry.id, .arena = alloc }, item)) continue;
            const unwrapped = unwrapMacroItem(item);
            if (unwrapped.* != .class) continue;
            const cls = unwrapped.class;
            var has_annotation = false;
            for (cls.annotations) |anno| {
                if (anno.builtin == .annotation) {
                    has_annotation = true;
                    break;
                }
            }
            if (has_annotation) {
                try names.put(alloc, cls.name.text, {});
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
        try attributeNewDefs(a, defs_buf, before, temp.items, caller, &caller_file_defs, top_exports);
    }

    try state.file_defs.put(a, caller, try caller_file_defs.toOwnedSlice(a));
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
                try registerTopItem(db, a, state, fid, st, item_id, w, true, is_header_file, defs_buf, file_def_list, top_exports, enum_ctors, member_owners);
            }
        },
        .class => |c| {
            const vis = Visibility.fromModifiers(c.modifiers, .internal);
            const name_id = try db.strings.intern(c.name.text);
            const tps = try internNames(db, a, c.type_params);
            const doc = try extractDocAtRange(db, st, c.range);
            const mods = try a.dupe(common.Modifier, c.modifiers);
            var flags = (pkg_state_mod.ModifierSet{ .written = mods }).flags(true, false);
            const annotation = try annotationMetaFromAnnotations(db, a, c.annotations);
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
            const annotation = try annotationMetaFromAnnotations(db, a, s.annotations);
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
            const annotation = try annotationMetaFromAnnotations(db, a, i.annotations);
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
            const annotation = try annotationMetaFromAnnotations(db, a, e.annotations);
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
                    const v_annotation = try annotationMetaFromAnnotations(db, a, ctor.annotations);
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
            const annotation = try annotationMetaFromAnnotations(db, a, ex.annotations);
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
            const annotation = try annotationMetaFromAnnotations(db, a, ta.annotations);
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
            const annotation = try annotationMetaFromAnnotations(db, a, f.annotations);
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
            const annotation = try annotationMetaFromAnnotations(db, a, m.annotations);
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
            const annotation = try annotationMetaFromAnnotations(db, a, b.annotations);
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
                    const annotation = try annotationMetaFromAnnotations(db, a, merged_annotations);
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
            const annotation = try annotationMetaFromAnnotations(db, a, mc.annotations);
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
            const annotation = try annotationMetaFromAnnotations(db, a, f.annotations);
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
            const annotation = try annotationMetaFromAnnotations(db, a, p.annotations);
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
            const annotation = try annotationMetaFromAnnotations(db, a, in.annotations);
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
            const annotation = try annotationMetaFromAnnotations(db, a, pc.annotations);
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
            const annotation = try annotationMetaFromAnnotations(db, a, fin.annotations);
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
            const annotation = try annotationMetaFromAnnotations(db, a, b.annotations);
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

/// 校验本包名义类型的直接父类型种类合法性与循环继承关系。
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
                        try nominal_attrs_mod.checkSuperEdge(a, diags, fid, decl_range, state.pkg_id, &entry, super_entry, is_object);
                    } else if (super_entry.kind == .interface_) {
                        try nominal_attrs_mod.checkSuperEdge(a, diags, fid, decl_range, state.pkg_id, &entry, super_entry, false);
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
                        try nominal_attrs_mod.checkSuperEdge(a, diags, fid, decl_range, state.pkg_id, &entry, super_entry, false);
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
        try validateAnnotationTargetArg(a, fid, try topItemAnnotations(db, entry), diags);
    }
}

/// 校验 `@Annotation` 声明的 `target` 实参形态：只允许一个命名实参 `target`，
/// 其值必须是 `AnnotationKind` 成员名组成的数组字面量。
fn validateAnnotationTargetArg(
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
    annotations: []const common.Annotation,
) PlatformError!DeclarationAnnotations {
    var derived: DeclarationAnnotations = .{};
    var attrs: std.ArrayListUnmanaged(InternedId) = .empty;
    for (annotations) |annotation| {
        switch (annotation.builtin orelse continue) {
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
                derived.meta.annotation_targets = annotationTargetsOf(annotation);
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
    }
    if (attrs.items.len > 0) derived.meta.attrs = try attrs.toOwnedSlice(a);
    return derived;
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

/// 提取 `@Annotation` 的 `target` 数组实参为使用位置位掩码；省略 `target` 时允许全部位置。
fn annotationTargetsOf(annotation: common.Annotation) u16 {
    for (annotation.args) |arg| {
        const name = arg.name orelse continue;
        if (!std.mem.eql(u8, name.text, "target")) continue;
        const elements = switch (arg.value.*) {
            .array_lit => |lit| lit.elements,
            else => return pkg_state_mod.annotation_targets_all,
        };
        var mask: u16 = 0;
        for (elements) |element| {
            const element_name = annotationKindMemberText(element.value) orelse continue;
            mask |= annotationTargetMaskOfName(element_name) orelse continue;
        }
        return mask;
    }
    return pkg_state_mod.annotation_targets_all;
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
