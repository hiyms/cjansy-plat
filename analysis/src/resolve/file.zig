// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 文件级词法早绑定（`resolveFile`）：构建九级词法作用域树、可见扩展索引、
//! 当前版本声明位置映射、显式类型消解与有序早绑定段级定位表。

const std = @import("std");
const common = @import("common");
const frontend = @import("frontend");
const ids = @import("../ids.zig");
const file_state_mod = @import("../db/FileState.zig");
const pkg_state_mod = @import("../db/PackageState.zig");
const db_mod = @import("../db/Database.zig");
const scope_mod = @import("scope.zig");
const package_mod = @import("package.zig");
const access_mod = @import("access.zig");
const type_interner_mod = @import("../interner/TypeInterner.zig");
const when_mod = @import("../platform/When.zig");
const member_lookup = @import("../typeck/MemberLookup.zig");
const literal_mod = @import("../typeck/literal.zig");
const builtin_type_mod = @import("../typeck/builtin_type.zig");
const subtype_mod = @import("../typeck/subtype.zig");
const expansion_mod = @import("../macro/Expansion.zig");
const macro_provider = @import("../macro/Provider.zig");

const CallableHeaderSig = pkg_state_mod.CallableHeaderSig;
const BuiltinExtendTarget = pkg_state_mod.BuiltinExtendTarget;
const Database = db_mod.Database;
const DefId = ids.DefId;
const DefSourceInfo = scope_mod.DefSourceInfo;
const EarlyCandidate = scope_mod.EarlyCandidate;
const ExportEntry = pkg_state_mod.ExportEntry;
const ExtendEntry = pkg_state_mod.ExtendEntry;
const FileResolveData = scope_mod.FileResolveData;
const InternedId = ids.InternedId;
const LocalSymId = ids.LocalSymId;
const LocalSymbol = scope_mod.LocalSymbol;
const PackageId = ids.PackageId;
const PackageState = pkg_state_mod.PackageState;
const PlatformError = file_state_mod.PlatformError;
const PrimKind = ids.PrimKind;
const ReferenceKind = ids.ReferenceKind;
const ResolvedIdentOccurrence = scope_mod.ResolvedIdentOccurrence;
const Scope = scope_mod.Scope;
const ScopeId = ids.ScopeId;
const ScopeKind = scope_mod.ScopeKind;
const SymbolKind = ids.SymbolKind;
const SymbolRef = ids.SymbolRef;
const TypeId = ids.TypeId;
const TypeListId = ids.TypeListId;
const TypeInterner = type_interner_mod.TypeInterner;
const TypeParamRef = ids.TypeParamRef;
const TypeParamScope = package_mod.TypeParamScope;
const TypeResolveEnv = package_mod.TypeResolveEnv;
const VisibleExtendIndex = scope_mod.VisibleExtendIndex;

/// 文件级早绑定构建上下文（临时缓冲分配于 `db.gpa`，最终产物全部写入 `FileQueryState.sema_arena`）。
const FileResolver = struct {
    db: *Database,
    arena: std.mem.Allocator,
    file: common.FileId,
    pkg_state: *const PackageState,
    lowered: *const frontend.LoweredFile,

    scopes: std.ArrayListUnmanaged(Scope) = .empty,
    /// 各作用域直属局部符号索引列表（与 `scopes` 下标一一对应，避免嵌套子作用域破坏父作用域局部符号区间）。
    scope_local_lists: std.ArrayListUnmanaged(std.ArrayListUnmanaged(u32)) = .empty,
    locals: std.ArrayListUnmanaged(LocalSymbol) = .empty,
    local_callables: std.ArrayListUnmanaged(CallableHeaderSig) = .empty,
    def_source_infos: std.AutoHashMapUnmanaged(DefId, DefSourceInfo) = .empty,

    explicit_imports: std.AutoHashMapUnmanaged(InternedId, []const ExportEntry) = .empty,
    explicit_pkg_imports: std.AutoHashMapUnmanaged(InternedId, PackageId) = .empty,
    ambiguous_pkgs: std.AutoHashMapUnmanaged(InternedId, void) = .empty,
    ambiguous_names: std.AutoHashMapUnmanaged(InternedId, void) = .empty,
    glob_import_pkgs: std.ArrayListUnmanaged(PackageId) = .empty,
    visible_extends: VisibleExtendIndex = .{},

    resolved_types: std.AutoHashMapUnmanaged(common.HirKey, TypeId) = .empty,
    early_bindings: std.AutoHashMapUnmanaged(common.HirKey, SymbolRef) = .empty,
    early_overloads: std.AutoHashMapUnmanaged(common.HirKey, scope_mod.EarlyOverloadSet) = .empty,
    custom_annotations: std.AutoHashMapUnmanaged(common.HirKey, scope_mod.ResolvedCustomAnnotation) = .empty,
    item_extra_hir_counts: std.AutoHashMapUnmanaged(common.ItemId, u32) = .empty,
    occurrences: std.ArrayListUnmanaged(ResolvedIdentOccurrence) = .empty,
    diagnostics: std.ArrayListUnmanaged(common.Diagnostic) = .empty,

    /// 活跃泛型形参作用域链表（内层在尾部，查找时逆序匹配）。
    tp_scopes: std.ArrayListUnmanaged(TypeParamScope) = .empty,
    /// 当前封闭名义类型或扩展链（内层在尾部）。
    enclosing_defs: std.ArrayListUnmanaged(DefId) = .empty,
    /// 词法调用帧表（索引 0 为文件根帧，嵌套可调用体与 lambda 依次追加）。
    frames: std.ArrayListUnmanaged(scope_mod.FrameInfo) = .empty,
    /// 形参默认值表达式区间及其所属调用帧。
    default_value_ranges: std.ArrayListUnmanaged(scope_mod.DefaultValueRange) = .empty,
    /// 当前正在解析的调用帧序号。
    current_frame: u32 = 0,
    /// 正在解析目标类型的 `type_alias` 自身定义（从类型名查找中排除）。
    exclude_alias_def: ?DefId = null,
    /// 是否正在早绑定宏调用输入子树：置位时 `@When` 不求值、不诊断（编译器对 `MACRO_EXPAND_*`
    /// 一律 `SKIP_CHILDREN`）。仅顶层循环在处理 `.macro_expand` 项期间置位。
    skip_when: bool = false,
    /// 是否正在解析函数体内表达式位置上的类型节点（该位置禁用 `This`）。
    reject_this_type: bool = false,

    /// 释放临时缓冲容器（不释放已写入 `arena` 的产物）。
    fn deinit(self: *FileResolver) void {
        for (self.scope_local_lists.items) |*list| list.deinit(self.db.gpa);
        self.scope_local_lists.deinit(self.db.gpa);
        self.tp_scopes.deinit(self.db.gpa);
        self.enclosing_defs.deinit(self.db.gpa);
        self.frames.deinit(self.db.gpa);
        self.default_value_ranges.deinit(self.db.gpa);
    }

    /// 进入新的调用帧并返回帧序号；父帧取当前 `current_frame`，调用方负责在退出时恢复。
    /// `decl_scope` 为该可调用体声明所在的词法作用域下标，`own_scope` 为形参表与体共享的作用域下标。
    fn pushFrame(
        self: *FileResolver,
        range: common.TextRange,
        decl_scope: ?u32,
        own_scope: ?u32,
    ) std.mem.Allocator.Error!u32 {
        const idx: u32 = @intCast(self.frames.items.len);
        try self.frames.append(self.db.gpa, .{
            .parent = self.current_frame,
            .range = range,
            .decl_scope = decl_scope,
            .own_scope = own_scope,
        });
        return idx;
    }

    /// 压入新的词法作用域并返回其 `ScopeId`。
    fn pushScope(
        self: *FileResolver,
        kind: ScopeKind,
        parent: ?ScopeId,
        owner_def: ?DefId,
        range: common.TextRange,
        scope_level: i32,
    ) std.mem.Allocator.Error!ScopeId {
        const idx: u32 = @intCast(self.scopes.items.len);
        const sid: ScopeId = .{ .file = self.file, .idx = idx };
        try self.scope_local_lists.append(self.db.gpa, .empty);
        try self.scopes.append(self.arena, .{
            .id = sid,
            .kind = kind,
            .parent = parent,
            .owner_def = owner_def,
            .range = range,
            .scope_level = scope_level,
            .children_start = 0,
            .children_len = 0,
            .locals_start = 0,
            .locals_len = 0,
        });
        return sid;
    }

    /// 构造当前文件导入可见性只读视图，供解析阶段不触发 `db.resolve` 的可见性判定使用。
    fn importVisibilityView(self: *const FileResolver) access_mod.ImportVisibilityView {
        return .{
            .pkg_id = self.pkg_state.pkg_id,
            .explicit_imports = &self.explicit_imports,
            .explicit_pkg_imports = &self.explicit_pkg_imports,
            .glob_import_pkgs = self.glob_import_pkgs.items,
        };
    }

    /// 构造当前文件的条件编译求值上下文（带诊断收集器）。
    fn whenContext(self: *FileResolver) when_mod.Context {
        return .{ .db = self.db, .file = self.file, .arena = self.arena, .diags = &self.diagnostics, .skip_when = self.skip_when };
    }

    /// 构造当前上下文的 `TypeResolveEnv`。
    fn currentTypeEnv(self: *const FileResolver) TypeResolveEnv {
        const enc = if (self.enclosing_defs.items.len > 0)
            self.enclosing_defs.items[self.enclosing_defs.items.len - 1]
        else
            null;
        return .{
            .db = self.db,
            .pkg_state = self.pkg_state,
            .file = self.file,
            .explicit_imports = &self.explicit_imports,
            .explicit_pkg_imports = &self.explicit_pkg_imports,
            .glob_import_pkgs = self.glob_import_pkgs.items,
            .enclosing_this = enc,
            .exclude_type_alias = self.exclude_alias_def,
            .type_param_scopes = self.tp_scopes.items,
        };
    }

    /// 登记单条标识符段级定位记录（跳过空区间）。
    fn recordOcc(
        self: *FileResolver,
        range: common.TextRange,
        target: SymbolRef,
        kind: ReferenceKind,
        owner_def: ?DefId,
    ) std.mem.Allocator.Error!void {
        if (range.isEmpty()) return;
        try self.occurrences.append(self.arena, .{
            .range = range,
            .target = target,
            .kind = kind,
            .owner_def = owner_def,
        });
    }

    /// 解析表达式位置上的显式类型节点，保证 `This` 类型被拒绝。
    fn resolveExprTypeNode(self: *FileResolver, item_id: common.ItemId, ht: *const common.HirType) PlatformError!TypeId {
        const prev = self.reject_this_type;
        self.reject_this_type = true;
        defer self.reject_this_type = prev;
        return self.resolveTypeNode(item_id, ht);
    }

    /// 逐层消解单个 `HirType`、写入 `resolved_types`、记录类型路径段定位并在消解失败时发射诊断。
    fn resolveTypeNode(self: *FileResolver, item_id: common.ItemId, ht: *const common.HirType) PlatformError!TypeId {
        const env = self.currentTypeEnv();
        var ty: TypeId = TypeInterner.err_ty;

        switch (ht.*) {
            .this => {
                if (env.enclosing_this) |owner_def| {
                    if (self.reject_this_type) {
                        try self.diagnostics.append(self.arena, .{
                            .file = self.file,
                            .range = ht.range(),
                            .severity = .err,
                            .source = .parser,
                            .message = "函数体内不能显式使用 This 类型",
                        });
                    }
                    ty = try self.db.types.intern(.{ .class_this = owner_def });
                } else {
                    try self.diagnostics.append(self.arena, .{
                        .file = self.file,
                        .range = ht.range(),
                        .severity = .err,
                        .source = .typeck,
                        .message = "This 类型只能出现在类型或 extend 声明内部",
                    });
                }
            },
            .option => |o| {
                const inner = try self.resolveTypeNode(item_id, o.inner);
                ty = if (inner == TypeInterner.err_ty) TypeInterner.err_ty else try self.db.types.internOption(inner);
            },
            .tuple => |t| {
                const elems = try self.db.gpa.alloc(TypeId, t.elements.len);
                defer self.db.gpa.free(elems);
                for (t.elements, 0..) |el, i| {
                    elems[i] = try self.resolveTypeNode(item_id, el.ty);
                }
                ty = try self.db.types.intern(.{ .tuple = try self.db.types.internList(elems) });
            },
            .func => |f| {
                const params = try self.db.gpa.alloc(TypeId, f.params.len);
                defer self.db.gpa.free(params);
                for (f.params, 0..) |param, i| {
                    params[i] = try self.resolveTypeNode(item_id, param.ty);
                }
                const ret = try self.resolveTypeNode(item_id, f.ret);
                ty = try self.db.types.intern(.{ .func = .{
                    .params = try self.db.types.internList(params),
                    .ret = ret,
                    .is_cfunc = false,
                } });
            },
            .varray => |v| {
                const elem = try self.resolveTypeNode(item_id, v.elem);
                if (literal_mod.parseIntegerMagnitude(v.size)) |mag| {
                    if (builtin_type_mod.isValidVArrayLength(mag)) {
                        if (!try builtin_type_mod.isValidVArrayElement(self.db, elem)) {
                            try self.diagnostics.append(self.arena, .{
                                .file = self.file,
                                .range = v.range,
                                .severity = .err,
                                .source = .typeck,
                                .message = "VArray 元素类型不能包含引用类型、枚举、普通 Lambda 或未实例化泛型",
                            });
                        }
                        ty = try self.db.types.intern(.{ .varray = .{ .elem = elem, .len = @intCast(mag) } });
                    } else {
                        try self.diagnostics.append(self.arena, .{
                            .file = self.file,
                            .range = v.range,
                            .severity = .err,
                            .source = .typeck,
                            .message = "VArray 长度超出 Int64 非负整数范围",
                        });
                    }
                } else {
                    try self.diagnostics.append(self.arena, .{
                        .file = self.file,
                        .range = v.range,
                        .severity = .err,
                        .source = .typeck,
                        .message = "VArray 长度必须为合法非负整数",
                    });
                }
            },
            .path => |p| {
                if (p.segments.len > 0) {
                    const last_idx = p.segments.len - 1;
                    for (p.segments[0..last_idx]) |seg| {
                        for (seg.type_args) |*ta| _ = try self.resolveTypeNode(item_id, ta);
                    }
                    const last_seg = p.segments[last_idx];
                    const resolved_args = try self.db.gpa.alloc(TypeId, last_seg.type_args.len);
                    defer self.db.gpa.free(resolved_args);
                    for (last_seg.type_args, 0..) |*ta, i| {
                        resolved_args[i] = try self.resolveTypeNode(item_id, ta);
                    }

                    const res = try package_mod.resolvePathTypeSingleLayer(&env, p, resolved_args);
                    ty = res.typeId();
                    if (res.diagnosticMessage()) |msg| {
                        try self.diagnostics.append(self.arena, .{
                            .file = self.file,
                            .range = last_seg.name.range,
                            .severity = .err,
                            .source = .name_res,
                            .message = msg,
                        });
                    } else if (res == .ok) {
                        if (p.segments.len == 1) {
                            const seg = p.segments[0];
                            const seg_id = try self.db.strings.intern(seg.name.text);
                            const alias_hit: ?DefId = blk: {
                                if (try package_mod.lookupTypeDefInEnv(&env, seg_id)) |td| {
                                    if (self.db.getDef(td)) |de| {
                                        if (de.kind == .type_alias) break :blk td;
                                    } else |_| {}
                                }
                                break :blk null;
                            };
                            if (alias_hit) |ad| {
                                try self.recordOcc(seg.name.range, .{ .def = ad }, .type_ref, null);
                            } else switch (self.db.types.get(ty)) {
                                .prim => |pk| try self.recordOcc(seg.name.range, .{ .prim = pk }, .type_ref, null),
                                .nominal => |n| try self.recordOcc(seg.name.range, .{ .def = n.def }, .type_ref, null),
                                .type_param => |tp| try self.recordOcc(seg.name.range, .{ .type_param = tp }, .type_ref, null),
                                else => {},
                            }
                        } else if (p.segments.len >= 2) {
                            const first_id = try self.db.strings.intern(p.segments[0].name.text);
                            if (self.explicit_pkg_imports.get(first_id)) |tgt_pkg| {
                                try self.recordOcc(p.segments[0].name.range, .{ .pkg = tgt_pkg }, .type_ref, null);
                            }
                            if (self.db.types.get(ty) == .nominal) {
                                try self.recordOcc(last_seg.name.range, .{ .def = self.db.types.get(ty).nominal.def }, .type_ref, null);
                            }
                        }
                    }
                }
            },
        }

        try self.resolved_types.put(self.arena, .{ .item = item_id, .hir = ht.id() }, ty);
        return ty;
    }

    /// 在给定局部作用域链中按定义点顺序查找同名局部符号（检查重定义与可见位置）。
    fn addLocal(
        self: *FileResolver,
        scope_id: ScopeId,
        global_item: ids.GlobalItemId,
        kind: SymbolKind,
        name: common.Name,
        decl_key: common.HirKey,
        visible_from: u32,
        is_mut: bool,
        annotated_ty: ?TypeId,
        callable_sig_idx: ?u32,
        is_block_head: bool,
    ) PlatformError!LocalSymId {
        const name_id = try self.db.strings.intern(name.text);
        // 检查同一作用域内（或紧跟语句块头绑定）是否已声明同名非函数局部符号
        const loc_list = &self.scope_local_lists.items[scope_id.idx];
        for (loc_list.items) |prev_idx| {
            const prev = self.locals.items[prev_idx];
            if (prev.name == name_id and (kind != .func_ or prev.kind != .func_)) {
                try self.diagnostics.append(self.arena, .{
                    .file = self.file,
                    .range = name.range,
                    .severity = .err,
                    .source = .name_res,
                    .message = "同一作用域内重复定义标识符",
                    .related = try self.arena.dupe(common.RelatedInfo, &.{.{
                        .file = self.file,
                        .range = prev.name_range,
                        .message = "此前已在此处定义",
                    }}),
                });
                break;
            }
        }

        const idx: u32 = @intCast(self.locals.items.len);
        const sym_id: LocalSymId = .{ .global_item = global_item, .idx = idx };
        try self.locals.append(self.arena, .{
            .id = sym_id,
            .kind = kind,
            .name = name_id,
            .decl_key = decl_key,
            .name_range = name.range,
            .visible_from = visible_from,
            .is_mut = is_mut,
            .annotated_ty = annotated_ty,
            .callable_sig_idx = callable_sig_idx,
            .is_block_head_binding = is_block_head,
            .scope_idx = scope_id.idx,
        });
        try loc_list.append(self.db.gpa, idx);
        try self.recordOcc(name.range, .{ .local = sym_id }, .decl, null);
        return sym_id;
    }

    /// 局部符号查找结果（确定符号或重载候选集）；`found` 为 `false` 表示局部作用域链中无同名声明。
    const LocalLookupResult = struct {
        single: ?SymbolRef = null,
        candidates: []const EarlyCandidate = &.{},

        /// 是否在局部作用域链中命中至少一个同名声明。
        fn found(self: LocalLookupResult) bool {
            return self.single != null or self.candidates.len > 0;
        }
    };

    /// 沿局部作用域链自内向外查找同名局部符号（按定义点可见性过滤并收集函数重载）。
    fn lookupLocalSymbols(
        self: *FileResolver,
        scope_id: ScopeId,
        name_id: InternedId,
        use_offset: u32,
    ) PlatformError!LocalLookupResult {
        var cands: std.ArrayListUnmanaged(EarlyCandidate) = .empty;
        defer cands.deinit(self.db.gpa);

        var cur_opt: ?ScopeId = scope_id;
        while (cur_opt) |cur_id| {
            const s = self.scopes.items[cur_id.idx];
            const loc_indices = self.scope_local_lists.items[cur_id.idx].items;
            var i: usize = loc_indices.len;
            while (i > 0) {
                i -= 1;
                const loc = self.locals.items[loc_indices[i]];
                if (loc.name != name_id) continue;
                if (use_offset < loc.visible_from) continue;
                if (loc.kind == .func_) {
                    try cands.append(self.db.gpa, .{
                        .ref = .{ .local = loc.id },
                        .scope_level = s.scope_level,
                        .is_reexport = false,
                    });
                } else {
                    if (cands.items.len == 0) {
                        return .{ .single = .{ .local = loc.id } };
                    }
                    return .{ .candidates = try self.arena.dupe(EarlyCandidate, cands.items) };
                }
            }
            cur_opt = s.parent;
        }
        if (cands.items.len > 0) {
            return .{ .candidates = try self.arena.dupe(EarlyCandidate, cands.items) };
        }
        return .{};
    }

    /// 在活跃泛型形参作用域链中自内向外查找同名类型形参。
    fn lookupVisibleTypeParam(self: *const FileResolver, name_id: InternedId) ?TypeParamRef {
        var i = self.tp_scopes.items.len;
        while (i > 0) {
            i -= 1;
            const tps = self.tp_scopes.items[i];
            for (tps.names, 0..) |nm, idx| {
                if (nm == name_id) return tps.refs[idx];
            }
        }
        return null;
    }

    /// 判定扩展块对当前文件是否可见：同包直通；跨包要求扩展已导出（std.core 对包外类型的直接扩展豁免）且导出级别可见。
    fn isExtendVisibleToFile(self: *const FileResolver, ext_def: DefId, ext: ExtendEntry) bool {
        const rel = self.db.pkg_interner.relation(self.pkg_state.pkg_id, ext_def.pkg);
        if (rel == .same_package) return true;
        if (!access_mod.isExtendExported(self.db, ext)) return false;
        return access_mod.isVisibleInRelation(ext.export_vis, rel);
    }

    /// 从 `extend` 目标类型中提取具体化类型实参列表，用于替换同目标其它 extend 成员的泛型形参。
    fn extendTargetArgs(self: *FileResolver, target_ty: TypeId) PlatformError!ids.TypeListId {
        return switch (self.db.types.get(target_ty)) {
            .nominal => |n| n.args,
            .cpointer => |elem| try self.db.types.internList(&.{elem}),
            .raw_array => |elem| try self.db.types.internList(&.{elem}),
            .varray => |v| try self.db.types.internList(&.{v.elem}),
            else => .empty,
        };
    }

    /// 追加当前 `extend` 所实现接口（含父接口）的匹配成员候选，解析阶段只读取已构建的 `PackageState` 头表。
    fn appendExtendInterfaceMembers(
        self: *FileResolver,
        ext: ExtendEntry,
        ext_args: TypeListId,
        name_id: InternedId,
        cands: *std.ArrayListUnmanaged(EarlyCandidate),
        found_non_fn: *?DefId,
    ) PlatformError!void {
        if (ext.implemented_interfaces.len == 0) return;
        var worklist: std.ArrayListUnmanaged(TypeId) = .empty;
        defer worklist.deinit(self.db.gpa);
        var visited: std.AutoHashMapUnmanaged(DefId, void) = .empty;
        defer visited.deinit(self.db.gpa);
        const ext_arg_list = self.db.types.getList(ext_args);
        for (ext.implemented_interfaces) |iface_template| {
            const inst = try subtype_mod.substituteNominalParams(self.db, iface_template, ext.type_params, ext_arg_list);
            if (self.db.types.get(inst) == .nominal) try worklist.append(self.db.gpa, inst);
        }
        while (worklist.pop()) |iface_ty| {
            const iface_nom = self.db.types.get(iface_ty).nominal;
            if (visited.contains(iface_nom.def)) continue;
            try visited.put(self.db.gpa, iface_nom.def, {});
            const ps = self.db.packageState(iface_nom.def.pkg) catch |err| switch (err) {
                error.FileCompacted => return err,
                else => continue,
            };
            const iface_entry = ps.getDef(iface_nom.def.idx) orelse continue;
            const header = ps.nominal_headers.get(iface_nom.def.idx);
            for (iface_entry.members) |m_def| {
                const me = self.db.getDef(m_def) catch continue;
                if (me.declared_vis == .private) continue;
                if (me.name != name_id) continue;
                if (me.kind == .primary_ctor or me.kind == .constructor or me.kind == .finalizer) continue;
                if (me.kind == .method or me.kind == .func_) {
                    var duplicated = false;
                    for (cands.items) |existing| {
                        if (existing.ref == .def and DefId.eql(existing.ref.def, m_def)) {
                            duplicated = true;
                            break;
                        }
                    }
                    if (!duplicated) {
                        try cands.append(self.db.gpa, .{
                            .ref = .{ .def = m_def },
                            .scope_level = 1,
                            .is_reexport = false,
                            .member_type_params = if (header) |h| h.type_params else &.{},
                            .member_type_args = iface_nom.args,
                        });
                    }
                } else if (found_non_fn.* == null) {
                    found_non_fn.* = m_def;
                }
            }
            if (header) |h| {
                const iface_arg_list = self.db.types.getList(iface_nom.args);
                for (h.supertypes) |sup_template| {
                    const sup_inst = try subtype_mod.substituteNominalParams(self.db, sup_template, h.type_params, iface_arg_list);
                    if (self.db.types.get(sup_inst) == .nominal) try worklist.append(self.db.gpa, sup_inst);
                }
            }
        }
    }

    /// 追加 `ext_defs` 中匹配 `name_id` 的可见 extend 成员候选：函数成员带成员类型形参/目标实参映射加入重载候选，
    /// 首个非函数成员写入 `found_non_fn`；返回是否已找到非函数成员（调用方据此提前结束无限定查找）。
    fn appendExtendMembers(
        self: *FileResolver,
        ext_defs: []const DefId,
        exclude_ext: ?DefId,
        target_args: ids.TypeListId,
        name_id: InternedId,
        cands: *std.ArrayListUnmanaged(EarlyCandidate),
        found_non_fn: *?DefId,
    ) PlatformError!bool {
        for (ext_defs) |other_ext_def| {
            if (exclude_ext) |ex| {
                if (DefId.eql(ex, other_ext_def)) continue;
            }
            const other_oe = self.db.getDef(other_ext_def) catch |err| switch (err) {
                error.FileCompacted => return err,
                else => continue,
            };
            const other_ps = self.db.packageState(other_ext_def.pkg) catch |err| switch (err) {
                error.FileCompacted => return err,
                else => continue,
            };
            const other_ext = (other_ps.findExtend(other_ext_def) orelse continue).*;
            if (!self.isExtendVisibleToFile(other_ext_def, other_ext)) continue;
            const view = self.importVisibilityView();
            const other_rel = self.db.pkg_interner.relation(self.pkg_state.pkg_id, other_ext_def.pkg);
            // 同目标其它 extend 的接口成员按当前 extend 的目标实参实例化，使泛型形参映射到当前闭包。
            try self.appendExtendInterfaceMembers(other_ext, target_args, name_id, cands, found_non_fn);
            for (other_oe.members) |om_def| {
                const ome = self.db.getDef(om_def) catch continue;
                if (ome.kind == .primary_ctor or ome.kind == .constructor or ome.kind == .finalizer) continue;
                if (ome.name != name_id) continue;
                if (ome.declared_vis == .private) continue;
                if (!access_mod.isVisibleInRelation(ome.declared_vis, other_rel)) continue;
                if (!try access_mod.isExtendMemberAccessibleWithView(self.db, view, other_ext_def, om_def)) continue;
                if (ome.kind == .method or ome.kind == .func_) {
                    var duplicated = false;
                    for (cands.items) |existing| {
                        if (existing.ref == .def and DefId.eql(existing.ref.def, om_def)) {
                            duplicated = true;
                            break;
                        }
                    }
                    if (!duplicated) {
                        try cands.append(self.db.gpa, .{
                            .ref = .{ .def = om_def },
                            .scope_level = 1,
                            .is_reexport = false,
                            .member_type_params = other_ext.type_params,
                            .member_type_args = target_args,
                        });
                    }
                } else if (found_non_fn.* == null) {
                    found_non_fn.* = om_def;
                }
            }
        }
        return found_non_fn.* != null;
    }

    /// 在调用者已完成的局部作用域查找 `local` 未命中时，沿九级作用域链执行无限定名称查找，
    /// 返回早绑定结果（确定符号或重载候选集）。
    fn lookupUnqualified(
        self: *FileResolver,
        scope_id: ScopeId,
        name_id: InternedId,
        local: LocalLookupResult,
    ) PlatformError!LocalLookupResult {
        if (local.found()) return local;

        var cands: std.ArrayListUnmanaged(EarlyCandidate) = .empty;
        defer cands.deinit(self.db.gpa);

        // 1. 沿词法作用域链自内向外查找封闭类型及继承链中的可见成员
        var cur_opt: ?ScopeId = scope_id;
        while (cur_opt) |cur_id| {
            const s = self.scopes.items[cur_id.idx];
            // 经过类型或扩展体作用域时收集封闭类型及继承链中的可见成员（仅在 extend 内查找其他 extend 成员）
            if (s.kind == .type_or_extend_body) {
                if (s.owner_def) |owner_def| {
                    const owner_entry = self.db.getDef(owner_def) catch null;
                    if (owner_entry) |oe| {
                        var found_non_fn: ?DefId = null;
                        for (oe.members) |m_def| {
                            const me = self.db.getDef(m_def) catch continue;
                            if (me.kind == .primary_ctor or me.kind == .constructor or me.kind == .finalizer) continue;
                            if (me.name != name_id) continue;
                            if (me.kind == .method or me.kind == .func_) {
                                try cands.append(self.db.gpa, .{
                                    .ref = .{ .def = m_def },
                                    .scope_level = 1,
                                    .is_reexport = false,
                                });
                            } else if (found_non_fn == null) {
                                found_non_fn = m_def;
                            }
                        }
                        if (found_non_fn) |nf| {
                            if (cands.items.len == 0) return .{ .single = .{ .def = nf } };
                            return .{ .candidates = try self.arena.dupe(EarlyCandidate, cands.items) };
                        }
                        // 在 extend 体内部时，同时查找被扩展目标自身成员与同目标其它 extend 成员（支持无限定访问字段与方法）
                        var inheritance_root: ?DefId = null;
                        if (oe.kind == .extend_) {
                            if (self.pkg_state.findExtend(owner_def)) |ext| {
                                switch (ext.target_kind) {
                                    .nominal => |target_def| {
                                        if (self.db.getDef(target_def)) |target_oe| {
                                            for (target_oe.members) |tm_def| {
                                                const tme = self.db.getDef(tm_def) catch continue;
                                                if (tme.kind == .primary_ctor or tme.kind == .constructor or tme.kind == .finalizer) continue;
                                                if (tme.name != name_id) continue;
                                                if (tme.kind == .method or tme.kind == .func_) {
                                                    try cands.append(self.db.gpa, .{
                                                        .ref = .{ .def = tm_def },
                                                        .scope_level = 1,
                                                        .is_reexport = false,
                                                    });
                                                } else if (found_non_fn == null) {
                                                    found_non_fn = tm_def;
                                                }
                                            }
                                            if (found_non_fn == null) {
                                                const target_args = try self.extendTargetArgs(ext.target_ty);
                                                _ = try self.appendExtendMembers(
                                                    self.visible_extends.getForNominal(target_def),
                                                    owner_def,
                                                    target_args,
                                                    name_id,
                                                    &cands,
                                                    &found_non_fn,
                                                );
                                            }
                                            inheritance_root = target_def;
                                        } else |_| {}
                                    },
                                    .prim => |pk| {
                                        _ = try self.appendExtendMembers(
                                            self.visible_extends.getForPrim(pk),
                                            owner_def,
                                            .empty,
                                            name_id,
                                            &cands,
                                            &found_non_fn,
                                        );
                                    },
                                    .builtin => |bt| {
                                        const target_args = try self.extendTargetArgs(ext.target_ty);
                                        _ = try self.appendExtendMembers(
                                            self.visible_extends.getForBuiltin(bt),
                                            owner_def,
                                            target_args,
                                            name_id,
                                            &cands,
                                            &found_non_fn,
                                        );
                                    },
                                }
                                const ext_args = try self.extendTargetArgs(ext.target_ty);
                                try self.appendExtendInterfaceMembers(ext.*, ext_args, name_id, &cands, &found_non_fn);
                            }
                            if (found_non_fn) |nf| {
                                if (cands.items.len == 0) return .{ .single = .{ .def = nf } };
                                return .{ .candidates = try self.arena.dupe(EarlyCandidate, cands.items) };
                            }
                        } else {
                            inheritance_root = owner_def;
                        }
                        // 沿继承链递归查找父类与父接口成员
                        if (inheritance_root) |root_def| {
                            if (try member_lookup.collectInheritedForEarlyBind(self.db, self.db.gpa, &self.visible_extends, self.importVisibilityView(), root_def, name_id, &cands)) |nf| {
                                if (cands.items.len == 0) return .{ .single = .{ .def = nf } };
                                return .{ .candidates = try self.arena.dupe(EarlyCandidate, cands.items) };
                            }
                        }
                    }
                }
            }
            cur_opt = s.parent;
        }

        // 2. 当前包顶层作用域（scope_level = 0，本文件 private 与本包非私有共同参与重载）
        {
            var found_non_fn: ?DefId = null;
            for (self.pkg_state.lookupTop(name_id)) |exp| {
                if (exp.vis == .private) {
                    if (exp.source_file == null or !common.FileId.eql(exp.source_file.?, self.file)) continue;
                }
                const de = self.db.getDef(exp.def) catch continue;
                // 宏名只存在于宏命名空间，不作为普通值/函数解析。
                if (de.kind == .macro_) continue;
                if (de.kind == .func_ or de.kind == .method) {
                    try cands.append(self.db.gpa, .{
                        .ref = .{ .def = exp.def },
                        .scope_level = 0,
                        .is_reexport = exp.is_reexport,
                    });
                } else if (found_non_fn == null) {
                    found_non_fn = exp.def;
                }
            }
            if (found_non_fn) |nf| {
                if (cands.items.len == 0) return .{ .single = .{ .def = nf } };
                return .{ .candidates = try self.arena.dupe(EarlyCandidate, cands.items) };
            }
            if (cands.items.len == 1) {
                return .{ .single = cands.items[0].ref, .candidates = try self.arena.dupe(EarlyCandidate, cands.items) };
            }
            if (cands.items.len > 1) return .{ .candidates = try self.arena.dupe(EarlyCandidate, cands.items) };
        }

        // 3. 当前文件显式导入包名
        if (self.explicit_pkg_imports.get(name_id)) |imp_pkg| {
            if (cands.items.len == 0) return .{ .single = .{ .pkg = imp_pkg } };
        }

        // 4. 当前文件显式具名/别名导入（普通导入 scope_level = -1）
        if (self.explicit_imports.get(name_id)) |entries| {
            for (entries) |exp| {
                const de = self.db.getDef(exp.def) catch continue;
                if (de.kind == .macro_) continue;
                const level: i32 = if (exp.is_reexport) 0 else -1;
                if (de.kind == .func_ or de.kind == .method) {
                    try cands.append(self.db.gpa, .{
                        .ref = .{ .def = exp.def },
                        .scope_level = level,
                        .is_reexport = exp.is_reexport,
                    });
                } else {
                    var dup = false;
                    for (cands.items) |prev| {
                        if (prev.ref == .def and DefId.eql(prev.ref.def, exp.def)) dup = true;
                    }
                    if (!dup) try cands.append(self.db.gpa, .{
                        .ref = .{ .def = exp.def },
                        .scope_level = level,
                        .is_reexport = exp.is_reexport,
                    });
                }
            }
            if (cands.items.len == 1) return .{ .single = cands.items[0].ref };
            if (cands.items.len > 1) return .{ .candidates = try self.arena.dupe(EarlyCandidate, cands.items) };
        }

        // 5. 当前文件通配符导入（含隐式 std.core，scope_level = -1）
        {
            for (self.glob_import_pkgs.items) |gp| {
                const ps = self.db.packageState(gp) catch |err| switch (err) {
                    error.FileCompacted => return err,
                    else => continue,
                };
                const rel = self.db.pkg_interner.relation(self.pkg_state.pkg_id, gp);
                for (ps.lookupTop(name_id)) |exp| {
                    if (!access_mod.isVisibleInRelation(exp.vis, rel)) continue;
                    const de = self.db.getDef(exp.def) catch continue;
                    if (de.kind == .macro_) continue;
                    if (de.kind == .func_ or de.kind == .method) {
                        try cands.append(self.db.gpa, .{
                            .ref = .{ .def = exp.def },
                            .scope_level = -1,
                            .is_reexport = false,
                        });
                    } else {
                        var dup = false;
                        for (cands.items) |prev| {
                            if (prev.ref == .def and DefId.eql(prev.ref.def, exp.def)) dup = true;
                        }
                        if (!dup) try cands.append(self.db.gpa, .{
                            .ref = .{ .def = exp.def },
                            .scope_level = -1,
                            .is_reexport = false,
                        });
                    }
                }
            }
        }

        if (cands.items.len == 1) {
            return .{ .single = cands.items[0].ref, .candidates = try self.arena.dupe(EarlyCandidate, cands.items) };
        }
        if (cands.items.len > 1) {
            return .{ .candidates = try self.arena.dupe(EarlyCandidate, cands.items) };
        }
        return .{};
    }

    /// 判定条件表达式是否含 `&&` 链中的 `let` 解构节点。
    fn exprContainsLetDestructor(expr: *const common.HirExpr) bool {
        return switch (expr.*) {
            .let_destructor => true,
            .binary => |b| b.op == .logical_and and
                (exprContainsLetDestructor(b.lhs) or exprContainsLetDestructor(b.rhs)),
            else => false,
        };
    }

    /// 按源码顺序遍历 `if`/`while` 条件链：`&&` 左右两侧递归处理，遇 `let` 解构时先遍历值再绑定模式到当前分支作用域，
    /// 其余表达式按普通表达式遍历。`||` 及其他运算符整体走普通遍历，不绑定模式。
    fn walkConditionExpr(
        self: *FileResolver,
        item_id: common.ItemId,
        scope_id: ScopeId,
        expr: *const common.HirExpr,
    ) PlatformError!void {
        switch (expr.*) {
            .binary => |b| {
                if (b.op == .logical_and) {
                    try self.walkConditionExpr(item_id, scope_id, b.lhs);
                    try self.walkConditionExpr(item_id, scope_id, b.rhs);
                    return;
                }
            },
            .let_destructor => |ld| {
                try self.walkExpr(item_id, scope_id, ld.value);
                for (ld.patterns) |*pat| {
                    try self.bindPatternLocals(item_id, scope_id, pat, .{
                        .visible_from = ld.range.end,
                        .is_block_head = true,
                        .enum_ctor_patterns = true,
                    });
                }
                return;
            },
            else => {},
        }
        try self.walkExpr(item_id, scope_id, expr);
    }

    /// 遍历 `if`/`while` 条件并在引入 `let` 绑定时压入独立分支作用域，随后以对应作用域遍历分支体：
    /// 条件为表达式且含 `&&` 链内 `let` 解构时，在 `branch_scope_kind` 分支作用域内遍历条件并绑定模式；
    /// 条件直接为 `let` 解构时先在父作用域遍历取值表达式，再压入分支作用域绑定模式；
    /// 不含 `let` 时条件在父作用域遍历，分支体使用新建块作用域。
    fn walkConditionBranch(
        self: *FileResolver,
        item_id: common.ItemId,
        scope_id: ScopeId,
        condition: *const common.HirExpr,
        branch_scope_kind: ScopeKind,
        branch_range: common.TextRange,
        body: *const common.BlockExpr,
    ) PlatformError!void {
        const parent_level = self.scopes.items[scope_id.idx].scope_level;
        if (condition.* == .let_destructor) {
            const ld = condition.let_destructor;
            try self.walkExpr(item_id, scope_id, ld.value);
            const branch_scope = try self.pushScope(branch_scope_kind, scope_id, null, branch_range, parent_level + 1);
            for (ld.patterns) |*pat| {
                try self.bindPatternLocals(item_id, branch_scope, pat, .{
                    .visible_from = ld.range.end,
                    .is_block_head = true,
                    .enum_ctor_patterns = true,
                });
            }
            try self.walkBlock(item_id, branch_scope, body, false);
            return;
        }
        if (exprContainsLetDestructor(condition)) {
            const branch_scope = try self.pushScope(branch_scope_kind, scope_id, null, branch_range, parent_level + 1);
            try self.walkConditionExpr(item_id, branch_scope, condition);
            try self.walkBlock(item_id, branch_scope, body, false);
        } else {
            try self.walkExpr(item_id, scope_id, condition);
            try self.walkBlock(item_id, scope_id, body, true);
        }
    }

    /// 递归遍历表达式构建局部作用域、消解显式类型并记录早绑定。
    fn walkExpr(
        self: *FileResolver,
        item_id: common.ItemId,
        scope_id: ScopeId,
        expr: *const common.HirExpr,
    ) PlatformError!void {
        return self.walkExprUse(item_id, scope_id, expr, .read);
    }

    /// 按给定引用种类递归遍历表达式；赋值目标与调用被调用者由外层分派传入对应种类。
    fn walkExprUse(
        self: *FileResolver,
        item_id: common.ItemId,
        scope_id: ScopeId,
        expr: *const common.HirExpr,
        use: ReferenceKind,
    ) PlatformError!void {
        const global_item: ids.GlobalItemId = .{ .file = self.file, .item = item_id };
        switch (expr.*) {
            .path => |p| {
                if (p.segments.len == 0) return;
                const seg0 = p.segments[0];
                const seg0_use: ReferenceKind = if (p.segments.len == 1) use else .read;
                for (p.segments) |seg| {
                    for (seg.type_args) |*ta| _ = try self.resolveExprTypeNode(item_id, ta);
                }
                if (!seg0.name.is_raw) {
                    if (PrimKind.fromKeyword(seg0.name.text)) |pk| {
                        try self.early_bindings.put(self.arena, .{ .item = item_id, .hir = p.id }, .{ .prim = pk });
                        try self.recordOcc(seg0.name.range, .{ .prim = pk }, .type_ref, null);
                        return;
                    }
                    if (std.mem.eql(u8, seg0.name.text, "this") or std.mem.eql(u8, seg0.name.text, "super") or std.mem.eql(u8, seg0.name.text, "This")) {
                        if (self.enclosing_defs.items.len > 0) {
                            const enc = self.enclosing_defs.items[self.enclosing_defs.items.len - 1];
                            var target_ref: SymbolRef = .{ .def = enc };
                            // 若位于 extend 体中，`this` 指向被扩展目标类型以便 `this.` 补全与 `symbolAt` 定位准确识别接收者
                            if (self.db.getDef(enc)) |ee| {
                                if (ee.kind == .extend_) {
                                    if (self.pkg_state.findExtend(enc)) |ext| {
                                        target_ref = switch (ext.target_kind) {
                                            .nominal => |td| .{ .def = td },
                                            .prim => |pk| .{ .prim = pk },
                                            .builtin => .{ .def = enc },
                                        };
                                    }
                                }
                            } else |_| {}
                            try self.early_bindings.put(self.arena, .{ .item = item_id, .hir = p.id }, .{ .def = enc });
                            try self.recordOcc(seg0.name.range, target_ref, .read, enc);
                        }
                        return;
                    }
                }
                const seg0_id = try self.db.strings.intern(seg0.name.text);
                // 局部变量/形参优先于类型形参；类型形参优先于包顶层与导入（多段路径首段按类型形参限定符绑定）
                const local = try self.lookupLocalSymbols(scope_id, seg0_id, seg0.name.range.start);
                if (local.found()) {
                    if (local.single) |sym| {
                        try self.early_bindings.put(self.arena, .{ .item = item_id, .hir = p.id }, sym);
                        try self.recordOcc(seg0.name.range, sym, seg0_use, null);
                    }
                    if (local.candidates.len > 0) {
                        try self.early_overloads.put(self.arena, .{ .item = item_id, .hir = p.id }, .{ .candidates = local.candidates });
                    }
                    return;
                }
                if (self.lookupVisibleTypeParam(seg0_id)) |tp| {
                    try self.early_bindings.put(self.arena, .{ .item = item_id, .hir = p.id }, .{ .type_param = tp });
                    try self.recordOcc(seg0.name.range, .{ .type_param = tp }, .type_ref, null);
                    return;
                }
                // 带类型实参的路径按类型命名空间优先解析（避免同名全局变量遮蔽泛型类构造）。
                if (seg0.type_args.len > 0) {
                    const tenv = self.currentTypeEnv();
                    if (try package_mod.lookupTypeDefInEnv(&tenv, seg0_id)) |td| {
                        try self.early_bindings.put(self.arena, .{ .item = item_id, .hir = p.id }, .{ .def = td });
                        try self.recordOcc(seg0.name.range, .{ .def = td }, .type_ref, null);
                        return;
                    }
                }
                const res = try self.lookupUnqualified(scope_id, seg0_id, local);
                if (res.single) |sym| {
                    try self.early_bindings.put(self.arena, .{ .item = item_id, .hir = p.id }, sym);
                    try self.recordOcc(seg0.name.range, sym, seg0_use, null);
                    // 包限定路径继续向后消解第 2 段
                    if (sym == .pkg and p.segments.len >= 2) {
                        const seg1 = p.segments[1];
                        const seg1_id = try self.db.strings.intern(seg1.name.text);
                        if (self.db.packageState(sym.pkg)) |ps| {
                            const exps = ps.lookupTop(seg1_id);
                            if (exps.len == 1) {
                                const seg1_use: ReferenceKind = if (p.segments.len == 2) use else .read;
                                try self.recordOcc(seg1.name.range, .{ .def = exps[0].def }, seg1_use, null);
                            }
                        } else |_| {}
                    }
                }
                if (res.candidates.len > 0) {
                    try self.early_overloads.put(self.arena, .{ .item = item_id, .hir = p.id }, .{ .candidates = res.candidates });
                }
            },
            .field => |f| {
                try self.walkExpr(item_id, scope_id, f.base);
                for (f.type_args) |*ta| _ = try self.resolveExprTypeNode(item_id, ta);
            },
            .optional => |o| try self.walkExpr(item_id, scope_id, o.operand),
            .call => |c| {
                try self.walkExprUse(item_id, scope_id, c.callee, .call);
                for (c.args) |arg| try self.walkExpr(item_id, scope_id, arg.value);
                if (c.trailing_lambda) |tl| try self.walkExpr(item_id, scope_id, tl);
            },
            .index => |idx| {
                try self.walkExpr(item_id, scope_id, idx.base);
                for (idx.indices) |*i| try self.walkExpr(item_id, scope_id, i);
            },
            .inc_dec => |id_expr| try self.walkExprUse(item_id, scope_id, id_expr.operand, .read_write),
            .unary => |u| try self.walkExpr(item_id, scope_id, u.operand),
            .binary => |b| {
                try self.walkExpr(item_id, scope_id, b.lhs);
                try self.walkExpr(item_id, scope_id, b.rhs);
            },
            .let_destructor => |ld| try self.walkExpr(item_id, scope_id, ld.value),
            .assign => |asg| {
                const lhs_use: ReferenceKind = if (asg.op == .assign) .write else .read_write;
                try self.walkExprUse(item_id, scope_id, asg.lhs, lhs_use);
                try self.walkExpr(item_id, scope_id, asg.rhs);
            },
            .range_expr => |r| {
                if (r.start) |s| try self.walkExpr(item_id, scope_id, s);
                if (r.end) |e| try self.walkExpr(item_id, scope_id, e);
                if (r.step) |st| try self.walkExpr(item_id, scope_id, st);
            },
            .is_expr => |is_e| {
                try self.walkExpr(item_id, scope_id, is_e.operand);
                _ = try self.resolveExprTypeNode(item_id, is_e.ty);
            },
            .as_expr => |as_e| {
                try self.walkExpr(item_id, scope_id, as_e.operand);
                _ = try self.resolveExprTypeNode(item_id, as_e.ty);
            },
            .type_conv => |tc| {
                _ = try self.resolveExprTypeNode(item_id, tc.ty);
                try self.walkExpr(item_id, scope_id, tc.value);
            },
            .varray => |va| {
                _ = try self.resolveExprTypeNode(item_id, va.ty);
                for (va.args) |arg| try self.walkExpr(item_id, scope_id, arg.value);
                if (va.trailing_lambda) |tl| try self.walkExpr(item_id, scope_id, tl);
            },
            .tuple_lit => |t| {
                for (t.elements) |*el| try self.walkExprUse(item_id, scope_id, el, use);
            },
            .array_lit => |al| {
                for (al.elements) |el| try self.walkExpr(item_id, scope_id, el.value);
            },
            .str_interp => |si| {
                for (si.parts) |part| {
                    if (part == .interpolation) {
                        // 字符串插值的 `${...}` 构成独立词法作用域，内部声明的局部符号不污染外层块。
                        const parent_level = self.scopes.items[scope_id.idx].scope_level;
                        const interp_scope = try self.pushScope(.local_block, scope_id, null, part.interpolation.range, parent_level + 1);
                        try self.walkBlock(item_id, interp_scope, part.interpolation.body, false);
                    }
                }
            },
            .block => |*blk| try self.walkBlock(item_id, scope_id, blk, true),
            .if_expr => |ie| {
                try self.walkConditionBranch(item_id, scope_id, ie.condition, .if_let_branch, ie.then_branch.range, ie.then_branch);
                if (ie.else_branch) |eb| try self.walkExpr(item_id, scope_id, eb);
            },
            .match_expr => |me| {
                if (me.selector) |sel| try self.walkExpr(item_id, scope_id, sel);
                const parent_level = self.scopes.items[scope_id.idx].scope_level;
                for (me.cases) |mc| {
                    switch (mc) {
                        .pattern => |pc| {
                            const case_scope = try self.pushScope(.match_case, scope_id, null, pc.range, parent_level + 1);
                            for (pc.patterns) |*pat| {
                                try self.bindPatternLocals(item_id, case_scope, pat, .{
                                    .visible_from = pat.range().end,
                                    .is_block_head = true,
                                    .enum_ctor_patterns = true,
                                });
                            }
                            if (pc.guard) |g| try self.walkExpr(item_id, case_scope, g);
                            try self.walkBlock(item_id, case_scope, pc.body, false);
                        },
                        .expr => |ec| {
                            try self.walkExpr(item_id, scope_id, ec.value);
                            try self.walkBlock(item_id, scope_id, ec.body, true);
                        },
                    }
                }
            },
            .while_expr => |we| {
                try self.walkConditionBranch(item_id, scope_id, we.condition, .while_let_branch, we.body.range, we.body);
            },
            .do_while_expr => |dw| {
                try self.walkBlock(item_id, scope_id, dw.body, true);
                try self.walkExpr(item_id, scope_id, dw.condition);
            },
            .for_in_expr => |fi| {
                try self.walkExpr(item_id, scope_id, fi.iterable);
                const parent_level = self.scopes.items[scope_id.idx].scope_level;
                const for_scope = try self.pushScope(.for_in_body, scope_id, null, fi.range, parent_level + 1);
                try self.bindPatternLocals(item_id, for_scope, fi.pattern, .{
                    .visible_from = fi.iterable.range().end,
                    .is_block_head = true,
                });
                if (fi.guard) |g| try self.walkExpr(item_id, for_scope, g);
                try self.walkBlock(item_id, for_scope, fi.body, false);
            },
            .try_expr => |te| {
                const parent_level = self.scopes.items[scope_id.idx].scope_level;
                if (te.resources.len > 0) {
                    const res_scope = try self.pushScope(.try_resources, scope_id, null, te.body.range, parent_level + 1);
                    for (te.resources) |r| {
                        var ann_ty: ?TypeId = null;
                        if (r.ty) |rt| ann_ty = try self.resolveTypeNode(item_id, rt);
                        if (r.init) |init_e| try self.walkExpr(item_id, res_scope, init_e);
                        _ = try self.addLocal(res_scope, global_item, .variable, r.name, .{ .item = item_id, .hir = r.id }, r.range.end, false, ann_ty, null, true);
                    }
                    try self.walkBlock(item_id, res_scope, te.body, false);
                } else {
                    try self.walkBlock(item_id, scope_id, te.body, true);
                }
                for (te.clauses) |cl| {
                    switch (cl) {
                        .catch_ => |cc| {
                            const c_scope = try self.pushScope(.catch_or_handle_clause, scope_id, null, cc.range, parent_level + 1);
                            try self.bindPatternLocals(item_id, c_scope, cc.pattern, .{
                                .visible_from = cc.pattern.range().end,
                                .is_block_head = true,
                            });
                            try self.walkBlock(item_id, c_scope, cc.body, false);
                        },
                        .handle => |hc| {
                            const h_scope = try self.pushScope(.catch_or_handle_clause, scope_id, null, hc.range, parent_level + 1);
                            try self.bindPatternLocals(item_id, h_scope, hc.pattern, .{
                                .visible_from = hc.pattern.range().end,
                                .is_block_head = true,
                            });
                            try self.walkBlock(item_id, h_scope, hc.body, false);
                        },
                    }
                }
                if (te.finally) |fin| try self.walkBlock(item_id, scope_id, fin, true);
            },
            .throw_expr => |th| try self.walkExpr(item_id, scope_id, th.value),
            .return_expr => |ret| if (ret.value) |v| try self.walkExpr(item_id, scope_id, v),
            .lambda => |lam| {
                const parent_level = self.scopes.items[scope_id.idx].scope_level;
                const lam_scope = try self.pushScope(.param_list, scope_id, null, lam.range, parent_level + 1);
                const frame_idx = try self.pushFrame(lam.range, scope_id.idx, lam_scope.idx);
                const prev_frame = self.current_frame;
                self.current_frame = frame_idx;
                defer self.current_frame = prev_frame;
                for (lam.params) |param| {
                    if (!try when_mod.isParamActive(self.whenContext(), &param)) continue;
                    if (package_mod.unwrapHirParam(param)) |hp| {
                        var ann_ty: ?TypeId = null;
                        if (hp.ty) |pt| ann_ty = try self.resolveExprTypeNode(item_id, pt);
                        if (hp.name) |pn| {
                            _ = try self.addLocal(lam_scope, global_item, .param, pn, .{ .item = item_id, .hir = hp.id }, pn.range.end, false, ann_ty, null, true);
                        }
                    }
                }
                try self.walkBlock(item_id, lam_scope, lam.body, false);
            },
            .spawn => |sp| {
                if (sp.context) |ctx_e| try self.walkExpr(item_id, scope_id, ctx_e);
                try self.walkExpr(item_id, scope_id, sp.task);
            },
            .synchronized => |sy| {
                try self.walkExpr(item_id, scope_id, sy.mutex);
                try self.walkBlock(item_id, scope_id, sy.body, true);
            },
            .unsafe => |us| try self.walkBlock(item_id, scope_id, us.body, true),
            .quote => |q| {
                for (q.parts) |part| {
                    if (part == .interpolation) try self.walkExpr(item_id, scope_id, part.interpolation);
                }
            },
            .if_available => |ia| {
                for (ia.args) |arg| try self.walkExpr(item_id, scope_id, arg.value);
            },
            .perform => |pf| try self.walkExpr(item_id, scope_id, pf.value),
            .resume_expr => |re| {
                if (re.value) |v| try self.walkExpr(item_id, scope_id, v);
                if (re.modifier_value) |mv| try self.walkExpr(item_id, scope_id, mv);
            },
            else => {},
        }
    }

    /// 遍历语句块（`create_new_scope == false` 时与外层形参或模式条件共享同一作用域级别以检测同级重定义）。
    fn walkBlock(
        self: *FileResolver,
        item_id: common.ItemId,
        parent_scope: ScopeId,
        blk: *const common.BlockExpr,
        create_new_scope: bool,
    ) PlatformError!void {
        const global_item: ids.GlobalItemId = .{ .file = self.file, .item = item_id };
        const block_scope = if (create_new_scope) blk_s: {
            const parent_level = self.scopes.items[parent_scope.idx].scope_level;
            break :blk_s try self.pushScope(.local_block, parent_scope, null, blk.range, parent_level + 1);
        } else parent_scope;

        for (blk.stmts) |*stmt| {
            switch (stmt.*) {
                .binding => |b| {
                    if (!try when_mod.isBindingActive(self.whenContext(), &b)) continue;
                    var ann_ty: ?TypeId = null;
                    if (b.ty) |t| ann_ty = try self.resolveTypeNode(item_id, t);
                    if (b.init) |ie| try self.walkExpr(item_id, block_scope, ie);
                    // 绑定在初始化表达式结束后生效，避免 `let x = x + 1` 自绑定
                    const first_new_local: usize = self.locals.items.len;
                    try self.bindPatternLocals(item_id, block_scope, b.pattern, .{
                        .is_mut = b.kind == .var_,
                        .visible_from = b.range.end,
                    });
                    if (b.kind == .const_) {
                        for (self.locals.items[first_new_local..]) |*loc| loc.is_const_binding = true;
                    }
                    if (b.kind == .let_ and b.init == null) {
                        for (self.locals.items[first_new_local..]) |*loc| loc.is_uninitialized_let = true;
                    }
                    if (b.init == null) {
                        for (self.locals.items[first_new_local..]) |*loc| loc.is_uninitialized_binding = true;
                    }
                    if (ann_ty) |aty| {
                        // 单名绑定回填显式类型注解
                        if (b.pattern.* == .binding and self.locals.items.len > 0) {
                            self.locals.items[self.locals.items.len - 1].annotated_ty = aty;
                        }
                    }
                },
                .expr => |es| try self.walkExpr(item_id, block_scope, es.value),
                .item => |*local_item| {
                    if (!try when_mod.isItemActive(self.whenContext(), local_item)) continue;
                    if (local_item.* == .func) {
                        const f = local_item.func;
                        const fn_name = switch (f.name) {
                            .ident, .operator => |n| n,
                        };
                        const sig_idx: u32 = @intCast(self.local_callables.items.len);
                        // 局部函数从定义位置之后可见，在自身函数体内支持单函数自递归，禁止局部互递归
                        const fn_sym = try self.addLocal(block_scope, global_item, .func_, fn_name, .{ .item = item_id, .hir = f.id }, f.range.start, false, null, sig_idx, false);
                        const tp_names = try package_mod.internNames(self.db, self.arena, f.type_params);
                        const tp_refs = try package_mod.makeTypeParamRefs(self.arena, .{ .local = fn_sym }, tp_names.len);
                        if (tp_names.len > 0) {
                            try self.tp_scopes.append(self.db.gpa, .{ .names = tp_names, .refs = tp_refs });
                        }
                        defer if (tp_names.len > 0) {
                            _ = self.tp_scopes.pop();
                        };

                        const env = self.currentTypeEnv();
                        const sig = try package_mod.buildFuncHeaderSig(&env, self.arena, .{ .local = fn_sym }, tp_refs, f, false, &self.diagnostics, self.file);
                        try self.local_callables.append(self.arena, sig.*);

                        if (f.where_clause) |wc| {
                            for (wc.constraints) |c| {
                                _ = try self.resolveTypeNode(item_id, c.subject);
                                for (c.bounds) |*b| _ = try self.resolveTypeNode(item_id, b);
                            }
                        }
                        try self.walkFuncBody(item_id, block_scope, f.params, f.ret_type, f.body, f.range);
                    }
                },
            }
        }
        if (blk.tail) |tail| {
            try self.walkExpr(item_id, block_scope, tail);
        }
    }

    /// 建立函数类声明的返回类型与形参作用域，并按声参顺序绑定形参局部符号；返回形参作用域。
    /// `resolve_types` 为 false 时仅建立形参绑定而跳过类型标注解析（宏声明的参数类型沿用预置解析环境）。
    fn walkParamScope(
        self: *FileResolver,
        item_id: common.ItemId,
        parent_scope: ScopeId,
        params: []const common.Param,
        ret_type: ?*const common.HirType,
        body_range: common.TextRange,
        resolve_types: bool,
    ) PlatformError!ScopeId {
        const global_item: ids.GlobalItemId = .{ .file = self.file, .item = item_id };
        if (resolve_types) {
            if (ret_type) |rt| _ = try self.resolveTypeNode(item_id, rt);
        }
        const parent_level = self.scopes.items[parent_scope.idx].scope_level;
        const param_scope = try self.pushScope(.param_list, parent_scope, null, body_range, parent_level + 1);

        for (params) |param| {
            if (!try when_mod.isParamActive(self.whenContext(), &param)) continue;
            if (package_mod.unwrapHirParam(param)) |hp| {
                var ann_ty: ?TypeId = null;
                if (resolve_types) {
                    if (hp.ty) |pt| ann_ty = try self.resolveTypeNode(item_id, pt);
                }
                if (hp.default_value) |dv| {
                    try self.default_value_ranges.append(self.db.gpa, .{ .frame = self.current_frame, .range = dv.range() });
                    try self.walkExpr(item_id, param_scope, dv);
                }
                if (hp.name) |pn| {
                    _ = try self.addLocal(param_scope, global_item, .param, pn, .{ .item = item_id, .hir = hp.id }, pn.range.end, false, ann_ty, null, true);
                }
            }
        }
        return param_scope;
    }

    /// 遍历函数/构造器/入口形参表与函数体（形参按从左向右顺序可见，支持 `func f(x: Int64, y!: Int64 = x)`）。
    /// `callable_range` 为该可调用体声明的完整源码区间，作为新建调用帧的范围。
    fn walkFuncBody(
        self: *FileResolver,
        item_id: common.ItemId,
        parent_scope: ScopeId,
        params: []const common.Param,
        ret_type: ?*const common.HirType,
        body: ?*const common.BlockExpr,
        callable_range: common.TextRange,
    ) PlatformError!void {
        const frame_idx = try self.pushFrame(callable_range, parent_scope.idx, null);
        const prev_frame = self.current_frame;
        self.current_frame = frame_idx;
        defer self.current_frame = prev_frame;
        const body_range = if (body) |b| b.range else common.TextRange.zero;
        const param_scope = try self.walkParamScope(item_id, parent_scope, params, ret_type, body_range, true);
        self.frames.items[frame_idx].own_scope = param_scope.idx;
        if (body) |b| {
            try self.walkBlock(item_id, param_scope, b, false);
        }
    }

    /// 遍历宏声明的形参表与宏体表达式（宏体为任意表达式，不仅限于块）。
    /// `macro_range` 为宏声明的完整源码区间，作为新建调用帧的范围。
    fn walkMacroBody(
        self: *FileResolver,
        item_id: common.ItemId,
        parent_scope: ScopeId,
        params: []const common.Param,
        ret_type: ?*const common.HirType,
        body: *const common.HirExpr,
        macro_range: common.TextRange,
    ) PlatformError!void {
        const frame_idx = try self.pushFrame(macro_range, parent_scope.idx, null);
        const prev_frame = self.current_frame;
        self.current_frame = frame_idx;
        defer self.current_frame = prev_frame;
        const param_scope = try self.walkParamScope(item_id, parent_scope, params, ret_type, body.range(), false);
        self.frames.items[frame_idx].own_scope = param_scope.idx;
        try self.walkExpr(item_id, param_scope, body);
    }

    /// 模式局部符号绑定选项（替代多个同型布尔参数，明确各标志的语义）。
    const PatternBindMode = struct {
        /// 绑定变量是否可变（`var` 声明为 `true`，`let`/模式匹配为 `false`）。
        is_mut: bool = false,
        /// 绑定符号开始可见的字节偏移（通常为模式或初始化表达式末尾）。
        visible_from: u32,
        /// 绑定是否位于块头/分支头，参与与外层同级声明的重定义检查。
        is_block_head: bool = false,
        /// 是否把匹配可见枚举构造器的绑定名视为构造器模式而不创建局部符号。
        enum_ctor_patterns: bool = false,
    };

    /// 递归绑定模式中的局部变量；`mode.enum_ctor_patterns` 为 true 时把匹配可见枚举构造器的绑定名视为构造器模式，
    /// 不创建局部符号。声明绑定与 for-in 等名称位置始终创建局部符号。
    fn bindPatternLocals(
        self: *FileResolver,
        item_id: common.ItemId,
        scope_id: ScopeId,
        pat: *const common.HirPattern,
        mode: PatternBindMode,
    ) PlatformError!void {
        const global_item: ids.GlobalItemId = .{ .file = self.file, .item = item_id };
        switch (pat.*) {
            .binding => |bp| {
                if (mode.enum_ctor_patterns and try self.isVisibleEnumConstructor(bp.name)) return;
                _ = try self.addLocal(scope_id, global_item, .variable, bp.name, .{ .item = item_id, .hir = bp.id }, mode.visible_from, mode.is_mut, null, null, mode.is_block_head);
            },
            .tuple => |tp| {
                for (tp.elements) |*el| {
                    try self.bindPatternLocals(item_id, scope_id, el, mode);
                }
            },
            .enum_ => |ep| {
                for (ep.args) |*arg| {
                    try self.bindPatternLocals(item_id, scope_id, arg, mode);
                }
            },
            .typed => |tp| {
                const ty = try self.resolveTypeNode(item_id, tp.ty);
                if (tp.name) |n| {
                    _ = try self.addLocal(scope_id, global_item, .variable, n, .{ .item = item_id, .hir = tp.id }, mode.visible_from, mode.is_mut, ty, null, mode.is_block_head);
                }
            },
            .except_type, .command_type => |cp| {
                var first_ty: ?TypeId = null;
                for (cp.types) |*t| {
                    const rt = try self.resolveTypeNode(item_id, t);
                    if (first_ty == null) first_ty = rt;
                }
                if (cp.name) |n| {
                    _ = try self.addLocal(scope_id, global_item, .variable, n, .{ .item = item_id, .hir = cp.id }, mode.visible_from, false, first_ty, null, mode.is_block_head);
                }
            },
            .const_ => |cp| try self.walkExpr(item_id, scope_id, cp.value),
            .wildcard => {},
        }
    }

    /// 判定名称是否为当前文件可见的无限定枚举构造器：当前包、显式导入条目与通配符导入包（含隐式 std.core）。
    fn isVisibleEnumConstructor(self: *FileResolver, name: common.Name) PlatformError!bool {
        return isVisibleEnumCtorName(self.db, self.file, self.pkg_state, &self.explicit_imports, self.glob_import_pkgs.items, name);
    }
};

/// 判定名称是否为当前文件可见的无限定枚举构造器：当前包、包内任一文件导入的枚举构造器、
/// 当前文件显式导入条目（含指向枚举的类型别名）与通配符导入包（含隐式 std.core）。
///
/// 名字消解与类型检查共用此实现，避免两处枚举构造器可见性口径漂移。
///
/// 指针内存约定：`db`、`pkg_state`、`explicit_imports` 与 `glob_import_pkgs` 仅作只读借用，
/// 不转移所有权。
pub fn isVisibleEnumCtorName(
    db: *Database,
    file: common.FileId,
    pkg_state: *const PackageState,
    explicit_imports: *const std.AutoHashMapUnmanaged(InternedId, []const ExportEntry),
    glob_import_pkgs: []const PackageId,
    name: common.Name,
) PlatformError!bool {
    const name_id = try db.strings.intern(name.text);
    if (pkg_state.enum_ctors.get(name_id)) |ctors| {
        for (ctors) |ctor_def| {
            const de = pkg_state.getDef(ctor_def.idx) orelse continue;
            if (de.effective_vis == .private and (de.source_file == null or !common.FileId.eql(de.source_file.?, file))) continue;
            return true;
        }
    }
    // 包内任一文件导入的枚举类型，其构造器对整个包可见
    for (pkg_state.lookupImportedEnumCtors(name_id)) |ctor_def| {
        const de = db.getDef(ctor_def) catch continue;
        if (de.effective_vis == .private and (de.source_file == null or !common.FileId.eql(de.source_file.?, file))) continue;
        return true;
    }
    if (explicit_imports.get(name_id)) |entries| {
        for (entries) |exp| {
            const de = db.getDef(exp.def) catch continue;
            if (de.kind == .enum_variant) return true;
        }
    }
    // 显式导入的枚举类型（含别名导入与指向枚举的类型别名）展开其构造器为当前文件可见的无限定名称
    var imported_enum_it = explicit_imports.valueIterator();
    while (imported_enum_it.next()) |entries| {
        for (entries.*) |exp| {
            const enum_def = (try db.enumDeclOf(exp.def)) orelse continue;
            const enum_entry = db.getDef(enum_def) catch continue;
            for (enum_entry.members) |m_def| {
                const me = db.getDef(m_def) catch continue;
                if (me.kind == .enum_variant and me.name == name_id) return true;
            }
        }
    }
    for (glob_import_pkgs) |gp| {
        const ps = db.packageState(gp) catch |err| switch (err) {
            error.FileCompacted => return err,
            else => continue,
        };
        const rel = db.pkg_interner.relation(pkg_state.pkg_id, gp);
        const ctors = ps.enum_ctors.get(name_id) orelse continue;
        for (ctors) |ctor_def| {
            const de = ps.getDef(ctor_def.idx) orelse continue;
            if (!access_mod.isVisibleInRelation(de.effective_vis, rel)) continue;
            return true;
        }
    }
    return false;
}

/// 文件级词法早绑定入口：在 `FileQueryState.sema_arena` 中构建不可变 `FileResolveData`，返回指针借用自 `sema_arena`。
///
/// 读路径不推展开：宏展开由写路径（`addWorkspaceFile`/`addExternalFile`/`updateFile`/`gcTypes`）
/// 提前完成，`packageState` 会校验本包文件已准备好，未准备好返回 `error.ExpansionNotPrepared`。
pub fn resolveFile(db: *Database, file: common.FileId) PlatformError!*const FileResolveData {
    const fstate = db.file_states.get(file) orelse return error.InvalidFileId;
    const lowered = try db.lower(file);
    const pkg_id = try db.packageOfFile(file);
    const pkg_state = try db.packageState(pkg_id);
    const a = fstate.sema_arena.allocator();

    var resolver: FileResolver = .{
        .db = db,
        .arena = a,
        .file = file,
        .pkg_state = pkg_state,
        .lowered = lowered,
    };
    defer resolver.deinit();

    // 校验本文件生效的条件配置（内置键取值、cjc_version 格式与自定义键）
    // 合成源没有自己的条件配置，配置校验属于调用点文件。
    const origin = db.source.expansionOrigin(file);
    if (origin == null) try when_mod.validateFileConfig(resolver.whenContext());

    // 1. 收集文件级显式与通配符导入（含隐式 std.core.*）并记录导入段定位
    if (db.config.target.implicit_prelude) {
        if (db.types.known.std_core_pkg) |core_pkg| {
            if (core_pkg != pkg_id) try resolver.glob_import_pkgs.append(a, core_pkg);
        }
    }
    // 合成源文本里没有 `import`，导入项取自调用点文件。
    var bindings = if (origin) |org| blk: {
        const caller_lowered = try db.lower(org.file);
        break :blk try collectImportBindings(db, a, file, caller_lowered.hir_file.imports);
    } else try collectImportBindings(db, a, file, lowered.hir_file.imports);
    defer bindings.deinit(db.gpa);
    if (bindings.unresolved_imports) {
        try resolver.diagnostics.append(a, .{
            .file = file,
            .range = .{ .start = 0, .end = 1 },
            .severity = .err,
            .source = .parser,
            .message = "导入的目标包不存在",
        });
    }
    for (bindings.globs.items) |gp| try resolver.glob_import_pkgs.append(a, gp);
    {
        var it = bindings.explicit.iterator();
        while (it.next()) |kv| try resolver.explicit_imports.put(a, kv.key_ptr.*, kv.value_ptr.*);
        var pkg_it = bindings.explicit_pkgs.iterator();
        while (pkg_it.next()) |kv| try resolver.explicit_pkg_imports.put(a, kv.key_ptr.*, kv.value_ptr.*);
        var amb_it = bindings.ambiguous_pkgs.keyIterator();
        while (amb_it.next()) |k| resolver.ambiguous_pkgs.put(a, k.*, {}) catch return error.OutOfMemory;
        var amb_name_it = bindings.ambiguous_names.keyIterator();
        while (amb_name_it.next()) |k| resolver.ambiguous_names.put(a, k.*, {}) catch return error.OutOfMemory;
    }

    // 2. 构建当前文件 VisibleExtendIndex（本包 + 导入包 + 已引入类型所属包）
    {
        const SeenInfo = struct { defs: std.ArrayListUnmanaged(ids.DefId), all_callable: bool };
        var seen: std.AutoHashMapUnmanaged(InternedId, SeenInfo) = .empty;
        defer seen.deinit(db.gpa);
        for (resolver.glob_import_pkgs.items) |gp| {
            const gps = db.packageState(gp) catch |err| switch (err) {
                error.FileCompacted => return err,
                else => continue,
            };
            const rel = db.pkg_interner.relation(resolver.pkg_state.pkg_id, gp);
            var git = gps.top_exports.iterator();
            while (git.next()) |kv| {
                var has_local_decl = false;
                if (resolver.pkg_state.top_exports.get(kv.key_ptr.*)) |cur_entries| {
                    for (cur_entries) |ce| {
                        if (!ce.is_reexport) {
                            has_local_decl = true;
                            break;
                        }
                    }
                }
                if (has_local_decl) continue;
                var any_visible = false;
                for (kv.value_ptr.*) |ee| {
                    if (!access_mod.isVisibleInRelation(ee.vis, rel)) continue;
                    any_visible = true;
                    break;
                }
                if (!any_visible) continue;
                const gop = try seen.getOrPut(db.gpa, kv.key_ptr.*);
                if (!gop.found_existing) {
                    gop.value_ptr.* = .{ .defs = .empty, .all_callable = true };
                }
                for (kv.value_ptr.*) |ee| {
                    if (!access_mod.isVisibleInRelation(ee.vis, rel)) continue;
                    const ek = if (db.getDef(ee.def)) |fe| fe.kind else |_| null;
                    if (ek == null or (ek.? != .func_ and ek.? != .macro_)) gop.value_ptr.all_callable = false;
                    var exists = false;
                    for (gop.value_ptr.defs.items) |d| if (ids.DefId.eql(d, ee.def)) {
                        exists = true;
                        break;
                    };
                    if (!exists) try gop.value_ptr.defs.append(a, ee.def);
                }
            }
        }
        // 合并结果：仅当同一名称对应多个不同声明且并非全部为可调用重载时判二义性；
        // 多个包通过 public import 重导出同一声明（相同 DefId）不构成二义性。
        var seen_it = seen.iterator();
        while (seen_it.next()) |kv| {
            if (kv.value_ptr.defs.items.len > 1 and !kv.value_ptr.all_callable) {
                try resolver.ambiguous_names.put(a, kv.key_ptr.*, {});
            }
        }
    }
    try buildVisibleExtendIndex(&resolver);

    // 3. 建立本文件所有包级 DefId 的当前版本 DefSourceInfo 与声明标识符定位
    try collectFileDefSourceInfos(&resolver);

    // 4. 创建文件根包顶层作用域与根调用帧并遍历全部顶层声明项
    const content = try db.fileContent(file);
    const root_scope = try resolver.pushScope(.package_top, null, null, .{ .start = 0, .end = @intCast(content.len) }, 0);
    try resolver.frames.append(db.gpa, .{
        .parent = null,
        .range = .{ .start = 0, .end = @intCast(content.len) },
    });
    resolver.current_frame = 0;

    for (lowered.hir_file.items, 0..) |*item, idx| {
        if (!try when_mod.isItemActive(resolver.whenContext(), item)) continue;
        const item_id = common.ItemId.fromIndex(@intCast(idx));
        // 宏调用输入子树不求值 `@When`：早绑定仍在输入声明上进行，但条件不参与过滤。
        const prev_skip_when = resolver.skip_when;
        resolver.skip_when = prev_skip_when or item.* == .macro_expand;
        defer resolver.skip_when = prev_skip_when;
        try resolveTopItem(&resolver, root_scope, item_id, package_mod.unwrapMacroItem(item));
    }

    // 5. 宏调用名解析：结果写入早绑定表与段级定位，供 `symbolAt`、`references` 与展开共用。
    try resolveMacroCalls(&resolver);

    // 6. 自定义注解名称解析、早绑定与 `[...]` 实参表达式解析。
    try resolveCustomAnnotations(&resolver, lowered, root_scope);

    // 展平各作用域直属局部符号索引并回填精确的 locals_start / locals_len 连续区间
    var flat_indices: std.ArrayListUnmanaged(u32) = .empty;
    for (resolver.scopes.items, 0..) |*sc, s_idx| {
        const list = resolver.scope_local_lists.items[s_idx].items;
        sc.locals_start = @intCast(flat_indices.items.len);
        sc.locals_len = @intCast(list.len);
        try flat_indices.appendSlice(a, list);
    }

    // 对早绑定段级定位表按区间起点升序排列
    std.mem.sort(ResolvedIdentOccurrence, resolver.occurrences.items, {}, ResolvedIdentOccurrence.lessThan);

    const out = try a.create(FileResolveData);
    out.* = .{
        .file = file,
        .version = lowered.hir_file.version,
        .pkg_id = pkg_id,
        .module_id = pkg_state.module_id,
        .scopes = try resolver.scopes.toOwnedSlice(a),
        .locals = try resolver.locals.toOwnedSlice(a),
        .scope_local_indices = try flat_indices.toOwnedSlice(a),
        .local_callables = try resolver.local_callables.toOwnedSlice(a),
        .frames = try a.dupe(scope_mod.FrameInfo, resolver.frames.items),
        .default_value_ranges = try a.dupe(scope_mod.DefaultValueRange, resolver.default_value_ranges.items),
        .def_source_infos = resolver.def_source_infos,
        .explicit_imports = resolver.explicit_imports,
        .explicit_pkg_imports = resolver.explicit_pkg_imports,
        .ambiguous_pkgs = resolver.ambiguous_pkgs,
        .ambiguous_names = resolver.ambiguous_names,
        .glob_import_pkgs = try resolver.glob_import_pkgs.toOwnedSlice(a),
        .visible_extends = resolver.visible_extends,
        .resolved_types = resolver.resolved_types,
        .early_bindings = resolver.early_bindings,
        .early_overloads = resolver.early_overloads,
        .custom_annotations = resolver.custom_annotations,
        .item_extra_hir_counts = resolver.item_extra_hir_counts,
        .early_occurrences = try resolver.occurrences.toOwnedSlice(a),
        .diagnostics = try resolver.diagnostics.toOwnedSlice(a),
    };
    return out;
}

/// 文件导入绑定：显式导入的导出条目、包别名与通配符导入包。
const ImportBindings = struct {
    explicit: std.AutoHashMapUnmanaged(InternedId, []const ExportEntry) = .empty,
    explicit_pkgs: std.AutoHashMapUnmanaged(InternedId, PackageId) = .empty,
    ambiguous_pkgs: std.AutoHashMapUnmanaged(InternedId, void) = .empty,
    ambiguous_names: std.AutoHashMapUnmanaged(InternedId, void) = .empty,
    globs: std.ArrayListUnmanaged(PackageId) = .empty,
    unresolved_imports: bool = false,

    /// 释放导入绑定容器；内部切片分配在构建用的 `arena`。
    fn deinit(self: *ImportBindings, gpa: std.mem.Allocator) void {
        self.explicit.deinit(gpa);
        self.explicit_pkgs.deinit(gpa);
        self.ambiguous_pkgs.deinit(gpa);
        self.ambiguous_names.deinit(gpa);
        self.globs.deinit(gpa);
    }
};

/// 展平文件级导入并生成绑定表；同包导入不写入结果（同包名字直接查包导出表）。
///
/// `imports` 是导入项的来源：普通文件取自身 `hir_file.imports`，合成源取调用点文件的
/// 导入项（合成源文本里没有 `import`）。
fn collectImportBindings(
    db: *Database,
    arena: std.mem.Allocator,
    file: common.FileId,
    imports: []const common.ImportItem,
) PlatformError!ImportBindings {
    const caller_pkg = try db.packageOfFile(file);
    const ctx: when_mod.Context = .{ .db = db, .file = file, .arena = arena };
    var out = ImportBindings{};
    errdefer out.deinit(db.gpa);

    var flat_imps: std.ArrayListUnmanaged(package_mod.FlatImport) = .empty;
    for (imports) |imp| {
        try package_mod.flattenImportItem(ctx, arena, imp, null, null, &.{}, &flat_imps);
    }

    var exp_acc: std.AutoHashMapUnmanaged(InternedId, std.ArrayListUnmanaged(ExportEntry)) = .empty;
    // 列表缓冲分配在 `arena`，只释放映射自身的表。
    defer exp_acc.deinit(db.gpa);
    for (flat_imps.items) |fi| {
        const full_segs = if (fi.kind == .glob)
            fi.prefix
        else blk: {
            const tmp = try arena.alloc(InternedId, fi.prefix.len + 1);
            @memcpy(tmp[0..fi.prefix.len], fi.prefix);
            tmp[fi.prefix.len] = fi.target_name;
            break :blk tmp;
        };
        const as_pkg = package_mod.resolveImportPackage(db, fi.org, full_segs);
        const parent_pkg = if (fi.prefix.len > 0) package_mod.resolveImportPackage(db, fi.org, fi.prefix) else null;

        if (fi.kind == .glob) {
            if (as_pkg) |tp| {
                if (tp != caller_pkg) try out.globs.append(db.gpa, tp);
            } else {
                out.unresolved_imports = true;
            }
            continue;
        }
        const bind_name = if (fi.kind == .alias) fi.alias_name else fi.target_name;
        var matched_member = false;
        if (parent_pkg) |tp| {
            if (tp != caller_pkg) {
                if (db.packageState(tp)) |ts| {
                    const rel = db.pkg_interner.relation(caller_pkg, tp);
                    const entries = ts.lookupTop(fi.target_name);
                    if (entries.len > 0) {
                        matched_member = true;
                        for (entries) |e| {
                            if (!access_mod.isVisibleInRelation(e.vis, rel)) continue;
                            const gop = try exp_acc.getOrPut(db.gpa, bind_name);
                            if (!gop.found_existing) gop.value_ptr.* = .empty;
                            try gop.value_ptr.append(arena, .{
                                .def = e.def,
                                .exported_name = bind_name,
                                .vis = e.vis,
                                .is_reexport = fi.modifier != null and fi.modifier.? != .private,
                                .source_file = file,
                            });
                        }
                    }
                } else |_| {}
            }
        }
        // `import a.X` 同时可能命中包 `a` 的符号 `X` 与子包 `a.X`：两者都登记，
        // `@X` 走显式符号、`@X.X` 走包别名前缀，互不排斥。
        if (as_pkg) |ip| {
            if (ip != caller_pkg) {
                if (out.explicit_pkgs.get(bind_name)) |existing| {
                    if (existing != ip) try out.ambiguous_pkgs.put(db.gpa, bind_name, {});
                } else {
                    try out.explicit_pkgs.put(db.gpa, bind_name, ip);
                }
            }
        } else if (!matched_member) {
            out.unresolved_imports = true;
        }
    }
    var it = exp_acc.iterator();
    while (it.next()) |kv| {
        try out.explicit.put(db.gpa, kv.key_ptr.*, kv.value_ptr.items);
        var first_def: ?DefId = null;
        var all_callable = true;
        var multi_def = false;
        for (kv.value_ptr.items) |entry| {
            if (db.getDef(entry.def)) |de| {
                if (de.kind != .func_ and de.kind != .macro_) all_callable = false;
            } else |_| all_callable = false;
            if (first_def) |fd| {
                if (!ids.DefId.eql(fd, entry.def)) multi_def = true;
            } else {
                first_def = entry.def;
            }
        }
        if (multi_def and !all_callable) try out.ambiguous_names.put(db.gpa, kv.key_ptr.*, {});
    }
    return out;
}

/// 宏调用解析结果。
pub const MacroResolution = union(enum) {
    /// 解析到唯一的宏定义、所属包及声明原名末段。
    found: struct { def: DefId, package: PackageId, symbol_name: []const u8 },
    /// 恰好两个形参个数相同的同名候选。
    ambiguous,
    /// 单候选形参个数不符：调用无属性但定义需要属性参数。
    expect_attributed,
    /// 单候选形参个数不符：调用带属性但定义只接受普通输入。
    expect_plain,
    /// 没有候选。
    not_found,
};

/// 宏调用名解析器。
///
/// 按 `MACRO.md` 6.1 的查找顺序：包别名、显式导入、通配符导入、包顶层导出表。只使用调用点
/// 文件的 HIR 导入环境，不依赖 `FileResolveData`：展开发生在包状态建立之前。同包宏只在包
/// 状态已经存在时解析，避免在包构建中重入。
pub const MacroResolver = struct {
    db: *Database,
    caller_pkg: PackageId,
    bindings: ImportBindings,

    /// 读取调用点文件的导入环境；`bindings` 的内容分配在 `arena`。
    ///
    /// 合成源上的宏调用沿用根调用点文件的导入环境：产物文本里通常没有 `import`，但它展开
    /// 之后仍然处在该文件的词法环境里。
    pub fn init(db: *Database, arena: std.mem.Allocator, file: common.FileId) PlatformError!MacroResolver {
        var env_file = file;
        while (db.source.expansionOrigin(env_file)) |origin| env_file = origin.file;
        const lowered = try db.lower(env_file);
        return .{
            .db = db,
            .caller_pkg = try db.packageOfFile(file),
            .bindings = try collectImportBindings(db, arena, env_file, lowered.hir_file.imports),
        };
    }

    /// 释放导入绑定容器。
    pub fn deinit(self: *MacroResolver, gpa: std.mem.Allocator) void {
        self.bindings.deinit(gpa);
    }

    /// 解析宏调用名（按编译器 `MacroCallResolve.cpp:123-155` 决议并按 `DefId` 去重）：
    /// - 带 `[...]` 属性时取 2 形参版本，否则取 1 形参版本；
    /// - 恰好两个同形参个数候选报 `.ambiguous`（`sema_package_name_conflict`）；
    /// - 多于两个同形参个数候选不做二义判定；
    /// - 无匹配形参个数但存在唯一同名候选时分别报 `.expect_attributed` / `.expect_plain`。
    pub fn resolve(self: *const MacroResolver, call: *const common.MacroCall) MacroResolution {
        const path = call.path;
        if (path.len == 0) return .not_found;
        const db = self.db;
        const want_params: u8 = if (call.attributes != null) 2 else 1;

        var matched: std.ArrayListUnmanaged(DefId) = .empty;
        defer matched.deinit(db.gpa);
        var all_same_name: std.ArrayListUnmanaged(DefId) = .empty;
        defer all_same_name.deinit(db.gpa);

        if (path.len == 1) {
            const name = db.strings.intern(path[0].text) catch return .not_found;
            if (self.bindings.explicit.get(name)) |entries| {
                for (entries) |entry| {
                    if (!self.isMacro(entry.def)) continue;
                    self.collectCandidate(entry.def, want_params, &matched, &all_same_name);
                }
            }
            for (self.bindings.globs.items) |pkg| {
                self.collectInPackage(pkg, name, want_params, &matched, &all_same_name);
            }
            if (db.packageState(self.caller_pkg) catch null) |ps| {
                self.collectMacroInState(ps, name, want_params, &matched, &all_same_name);
            }
        } else {
            // 多段路径：前缀视作包路径，末段是宏名。
            const name = db.strings.intern(path[path.len - 1].text) catch return .not_found;
            const prefix = path[0 .. path.len - 1];

            if (prefix.len == 1) {
                const alias = db.strings.intern(prefix[0].text) catch return .not_found;
                if (self.bindings.explicit_pkgs.get(alias)) |pkg| {
                    self.collectInPackage(pkg, name, want_params, &matched, &all_same_name);
                }
            }

            var segs: std.ArrayListUnmanaged(InternedId) = .empty;
            defer segs.deinit(db.gpa);
            var ok = true;
            for (prefix) |seg| {
                const id = db.strings.intern(seg.text) catch {
                    ok = false;
                    break;
                };
                segs.append(db.gpa, id) catch {
                    ok = false;
                    break;
                };
            }
            if (ok) {
                if (package_mod.resolveImportPackage(db, null, segs.items)) |pkg| {
                    if (pkg != self.caller_pkg) self.collectInPackage(pkg, name, want_params, &matched, &all_same_name);
                }
            }
        }

        if (matched.items.len == 1) {
            const d = matched.items[0];
            return .{ .found = .{ .def = d, .package = d.pkg, .symbol_name = self.symbolNameOf(d) } };
        }
        if (matched.items.len == 2) return .ambiguous;
        if (matched.items.len > 2) {
            const d = matched.items[0];
            return .{ .found = .{ .def = d, .package = d.pkg, .symbol_name = self.symbolNameOf(d) } };
        }
        if (all_same_name.items.len == 1) {
            return if (want_params == 2) .expect_plain else .expect_attributed;
        }
        return .not_found;
    }

    /// 返回宏定义声明原名的末段（借用自 `StringInterner`）；无法读取定义时返回空串。
    fn symbolNameOf(self: *const MacroResolver, def: DefId) []const u8 {
        const ps = self.db.packages.get(def.pkg) orelse return "";
        const entry = ps.getDef(def.idx) orelse return "";
        return self.db.strings.get(entry.name);
    }

    /// 判定定义是否为宏。
    fn isMacro(self: *const MacroResolver, def: DefId) bool {
        const ps = self.db.packages.get(def.pkg) orelse return false;
        const entry = ps.getDef(def.idx) orelse return false;
        return entry.kind == .macro_;
    }

    /// 按 `DefId` 去重收集单个宏候选到 `all_same_name` 与（形参个数匹配时的）`matched`。
    fn collectCandidate(
        self: *const MacroResolver,
        def: DefId,
        want_params: u8,
        matched: *std.ArrayListUnmanaged(DefId),
        all_same_name: *std.ArrayListUnmanaged(DefId),
    ) void {
        const ps = self.db.packages.get(def.pkg) orelse return;
        const entry = ps.getDef(def.idx) orelse return;
        if (entry.kind != .macro_) return;
        for (all_same_name.items) |existing| {
            if (DefId.eql(existing, def)) return;
        }
        all_same_name.append(self.db.gpa, def) catch return;
        if (entry.macro_params == want_params) {
            matched.append(self.db.gpa, def) catch return;
        }
    }

    /// 在指定包导出表中收集同名宏候选。
    fn collectInPackage(
        self: *const MacroResolver,
        pkg: PackageId,
        name: InternedId,
        want_params: u8,
        matched: *std.ArrayListUnmanaged(DefId),
        all_same_name: *std.ArrayListUnmanaged(DefId),
    ) void {
        if (pkg == self.caller_pkg) return;
        const ps = self.db.packageState(pkg) catch return;
        self.collectMacroInState(ps, name, want_params, matched, all_same_name);
    }

    /// 在已构建的包状态中收集同名宏候选。
    fn collectMacroInState(
        self: *const MacroResolver,
        ps: *const PackageState,
        name: InternedId,
        want_params: u8,
        matched: *std.ArrayListUnmanaged(DefId),
        all_same_name: *std.ArrayListUnmanaged(DefId),
    ) void {
        for (ps.lookupTop(name)) |entry| {
            const def = self.db.getDef(entry.def) catch continue;
            if (def.kind != .macro_) continue;
            self.collectCandidate(entry.def, want_params, matched, all_same_name);
        }
    }

    /// 判定调用名是否命中当前文件导入环境或本包中由 `@Annotation` 修饰的自定义注解类。
    pub fn isCustomAnnotation(self: *const MacroResolver, call: *const common.MacroCall) bool {
        const path = call.path;
        if (path.len == 0) return false;
        const db = self.db;
        if (path.len == 1) {
            const name = db.strings.intern(path[0].text) catch return false;
            if (self.bindings.explicit.get(name)) |entries| {
                for (entries) |entry| {
                    if (self.isAnnotationClassDef(entry.def)) return true;
                }
            }
            for (self.bindings.globs.items) |pkg| {
                if (self.hasAnnotationClassInPackage(pkg, name)) return true;
            }
            if (db.packageState(self.caller_pkg) catch null) |ps| {
                if (self.hasAnnotationClassInState(ps, name)) return true;
            }
            return false;
        }
        const name = db.strings.intern(path[path.len - 1].text) catch return false;
        const prefix = path[0 .. path.len - 1];
        if (prefix.len == 1) {
            const alias = db.strings.intern(prefix[0].text) catch return false;
            if (self.bindings.explicit_pkgs.get(alias)) |pkg| {
                if (self.hasAnnotationClassInPackage(pkg, name)) return true;
            }
        }
        var segs: std.ArrayListUnmanaged(InternedId) = .empty;
        defer segs.deinit(db.gpa);
        for (prefix) |seg| {
            const id = db.strings.intern(seg.text) catch return false;
            segs.append(db.gpa, id) catch return false;
        }
        if (package_mod.resolveImportPackage(db, null, segs.items)) |pkg| {
            if (pkg == self.caller_pkg) {
                if (db.packages.get(pkg)) |ps| return self.hasAnnotationClassInState(ps, name);
                return false;
            }
            return self.hasAnnotationClassInPackage(pkg, name);
        }
        return false;
    }

    /// 判定定义是否为 `@Annotation` 修饰的自定义注解类（沿 `type_alias` 追到目标类）。
    fn isAnnotationClassDef(self: *const MacroResolver, def: DefId) bool {
        return annotationClassTargetOf(self.db, def) != null;
    }

    /// 判定指定外部包的导出表中是否存在同名自定义注解类。
    fn hasAnnotationClassInPackage(self: *const MacroResolver, pkg: PackageId, name: InternedId) bool {
        if (pkg == self.caller_pkg) return false;
        const ps = self.db.packageState(pkg) catch return false;
        return self.hasAnnotationClassInState(ps, name);
    }

    /// 判定已构建包状态中是否存在同名自定义注解类。
    fn hasAnnotationClassInState(self: *const MacroResolver, ps: *const PackageState, name: InternedId) bool {
        for (ps.lookupTop(name)) |entry| {
            if (self.isAnnotationClassDef(entry.def)) return true;
        }
        return false;
    }

    /// 收集当前文件可见的全部宏名绑定，供 worker 解析嵌套调用/别名与重导出。
    ///
    /// `name` 是调用点可见拼写（别名、重导出名或 `<包别名>.<宏名>`），
    /// `symbol_name` 是宏定义声明原名末段，`parameter_count` 为 1/2 形参版本。
    /// 同一可见名的不同包/不同形参候选全部保留，按 `(name, package, symbol_name, param_count)` 去重。
    pub fn collectVisibleBindings(
        self: *const MacroResolver,
        arena: std.mem.Allocator,
        out: *std.ArrayListUnmanaged(macro_provider.MacroBinding),
    ) PlatformError!void {
        const db = self.db;
        var exp_it = self.bindings.explicit.iterator();
        while (exp_it.next()) |kv| {
            const visible_name = db.strings.get(kv.key_ptr.*);
            for (kv.value_ptr.*) |entry| {
                try self.appendVisibleBinding(arena, out, visible_name, entry.def, entry.exported_name);
            }
        }
        for (self.bindings.globs.items) |pkg| {
            const ps = db.packageState(pkg) catch |err| switch (err) {
                error.FileCompacted => return err,
                else => continue,
            };
            var it = ps.top_exports.iterator();
            while (it.next()) |kv| {
                const exported = db.strings.get(kv.key_ptr.*);
                for (kv.value_ptr.*) |entry| {
                    try self.appendVisibleBinding(arena, out, exported, entry.def, entry.exported_name);
                }
            }
        }
        var pkg_it = self.bindings.explicit_pkgs.iterator();
        while (pkg_it.next()) |kv| {
            const alias = db.strings.get(kv.key_ptr.*);
            const pkg = kv.value_ptr.*;
            if (pkg == self.caller_pkg) continue;
            const ps = db.packageState(pkg) catch |err| switch (err) {
                error.FileCompacted => return err,
                else => continue,
            };
            var it = ps.top_exports.iterator();
            while (it.next()) |ekv| {
                const exported = db.strings.get(ekv.key_ptr.*);
                const qualified = try std.fmt.allocPrint(arena, "{s}.{s}", .{ alias, exported });
                for (ekv.value_ptr.*) |entry| {
                    try self.appendVisibleBinding(arena, out, qualified, entry.def, entry.exported_name);
                }
            }
        }
    }

    /// 把单个导出条目转换为可见绑定并去重追加。
    fn appendVisibleBinding(
        self: *const MacroResolver,
        arena: std.mem.Allocator,
        out: *std.ArrayListUnmanaged(macro_provider.MacroBinding),
        visible_name: []const u8,
        def: DefId,
        exported_name: InternedId,
    ) PlatformError!void {
        _ = exported_name;
        const db = self.db;
        const entry = db.getDef(def) catch |err| switch (err) {
            error.FileCompacted => return err,
            else => return,
        };
        if (entry.kind != .macro_) return;
        const symbol_name = db.strings.get(entry.name);
        const package_name = try db.packageFullName(arena, def.pkg);
        for (out.items) |existing| {
            if (std.mem.eql(u8, existing.name, visible_name) and
                std.mem.eql(u8, existing.package, package_name) and
                std.mem.eql(u8, existing.symbol_name, symbol_name) and
                existing.parameter_count == entry.macro_params) continue;
        }
        try out.append(arena, .{
            .name = visible_name,
            .symbol_name = symbol_name,
            .package = package_name,
            .parameter_count = entry.macro_params,
        });
    }
};

/// 从 `content` 中取出宏名区间文本；区间倒置或越界时返回 `null`。
fn macroNameSlice(content: []const u8, range: common.TextRange) ?[]const u8 {
    if (range.start > range.end or range.end > content.len) return null;
    return content[range.start..range.end];
}

/// 宏调用名早绑定：只消费 `FileQueryState.macro_calls`，不再自己解析。
///
/// 解析结果由写路径在 `ensureExpansions` 里一次性写入（`MacroCallResolution`），这里只把
/// `found` 写进早绑定表与段级定位、把 `ambiguous`/`not_found` 转成诊断。校验宏定义世代时
/// 使用解析时保存的声明原名 `symbol_name`，别名导入调用（`import p.M as N`）也能命中；
/// `refreshMacroDefId` 会按该名字在当前包声明表重定位新下标（声明顺序变化仍能命中），
/// 仅当宏声明已不存在或同名宏无法确定时才返回 `null`，此时该调用点不写早绑定与段级定位。
/// `same_package` 不在
/// 这里发诊断：宏定义与宏调用同包由 `buildPackageState` 统一报一次。
///
/// 合成源没有自己的展开推进，它的 `macro_calls` 为空：产物里残留的宏调用已由展开记录报错。
fn resolveMacroCalls(r: *FileResolver) PlatformError!void {
    const a = r.arena;
    const fs = r.db.file_states.get(r.file) orelse return error.InvalidFileId;
    const content = try r.db.fileContent(r.file);
    for (fs.macro_calls) |res| switch (res.result) {
        .found => |def| {
            // 使用解析时命中的声明原名校验世代；别名导入（`import p.M as N`）下调用点拼写
            // `N` 与声明原名不同，按调用点拼写比较会让早绑定与段级定位被静默丢弃。
            const expected_name = if (res.symbol_name.len != 0)
                res.symbol_name
            else
                macroNameSlice(content, res.name_range) orelse continue;
            if (try r.db.refreshMacroDefId(def, expected_name)) |current| {
                try r.early_bindings.put(a, .{ .item = res.item, .hir = res.hir }, .{ .def = current });
                try r.recordOcc(res.name_range, .{ .def = current }, .call, null);
            }
        },
        .ambiguous => try r.diagnostics.append(a, .{
            .id = "sema_package_name_conflict",
            .file = r.file,
            .range = res.name_range,
            .severity = .err,
            .source = .name_res,
            .message = "宏调用存在多个同名候选",
        }),
        .expect_attributed => try r.diagnostics.append(a, .{
            .id = "macro_expect_attributed_macro",
            .file = r.file,
            .range = res.name_range,
            .severity = .err,
            .source = .name_res,
            .message = "属性宏调用需要带属性参数的宏定义",
        }),
        .expect_plain => try r.diagnostics.append(a, .{
            .id = "macro_expect_plain_macro",
            .file = r.file,
            .range = res.name_range,
            .severity = .err,
            .source = .name_res,
            .message = "普通宏调用需要不带属性参数的宏定义",
        }),
        .not_found => try r.diagnostics.append(a, .{
            .id = "sema_undeclared_identifier",
            .file = r.file,
            .range = res.name_range,
            .severity = .err,
            .source = .name_res,
            .message = "找不到宏定义",
        }),
        .same_package, .custom_annotation => {},
    };
}

/// 解析本文件所有已标记为 `.custom_annotation` 的自定义注解应用点：
/// 解析目标 `@Annotation` 类、校验跨包可见性、写入早绑定与段级定位，并解析降低 `[...]` 实参列表。
fn resolveCustomAnnotations(
    r: *FileResolver,
    lowered: *const frontend.LoweredFile,
    root_scope: ScopeId,
) PlatformError!void {
    const a = r.arena;
    const fs = r.db.file_states.get(r.file) orelse return error.InvalidFileId;
    if (fs.macro_calls.len == 0) return;

    const source_text = try r.db.fileContent(r.file);
    const access_ctx: ids.AccessContext = .{
        .module_id = r.pkg_state.module_id,
        .pkg_id = r.pkg_state.pkg_id,
        .file_id = r.file,
    };

    for (fs.macro_calls) |res| {
        if (res.result != .custom_annotation) continue;
        const item_idx = res.item.index();
        if (item_idx >= lowered.lowered_items.len) continue;
        const li = &lowered.lowered_items[item_idx];
        const node = li.node(res.hir) orelse continue;
        const call: *const common.MacroCall = switch (node) {
            .item => |it| if (it.* == .macro_expand) &it.macro_expand.call else continue,
            .stmt => |st| if (st.* == .item and st.item == .macro_expand) &st.item.macro_expand.call else continue,
            .expr => |e| if (e.* == .macro_call) &e.macro_call.call else continue,
            .param => |p| if (p.* == .macro_call) &p.macro_call.call else continue,
            .variant => |v| if (v.* == .macro_call) &v.macro_call.call else continue,
            else => continue,
        };

        const resolved_def = try resolveCustomAnnotationDef(r, call.path);
        const key: common.HirKey = .{ .item = res.item, .hir = res.hir };
        if (resolved_def) |def_id| {
            if (!try access_mod.checkAccess(r.db, def_id, access_ctx)) {
                try r.diagnostics.append(a, .{
                    .id = "sema_inaccessible_symbol",
                    .file = r.file,
                    .range = res.name_range,
                    .severity = .err,
                    .source = .name_res,
                    .message = "自定义注解类在当前作用域不可访问",
                });
            }
            try r.early_bindings.put(a, key, .{ .def = def_id });
            try r.recordOcc(res.name_range, .{ .def = def_id }, .type_ref, null);
        }

        var args_slice: []const common.HirCallArg = &.{};
        var has_parse_error = false;
        if (call.attributes) |attr_range| {
            const base_hir: u32 = r.item_extra_hir_counts.get(res.item) orelse @intCast(li.nodes.len);
            const lowered_args = try frontend.parseAndLowerAnnotationArgs(
                r.db.gpa,
                a,
                r.file,
                source_text,
                attr_range,
                r.db.feature_set,
                base_hir,
            );
            args_slice = lowered_args.args;
            has_parse_error = lowered_args.has_parse_error;
            if (lowered_args.next_hir_index > base_hir) {
                try r.item_extra_hir_counts.put(a, res.item, lowered_args.next_hir_index);
            }
            for (args_slice) |arg| {
                try r.walkExpr(res.item, root_scope, arg.value);
            }
        }

        try r.custom_annotations.put(a, key, .{
            .def = resolved_def,
            .name_range = res.name_range,
            .args = args_slice,
            .has_brackets = call.attributes != null,
            .has_arg_parse_error = has_parse_error,
        });
    }
}

/// 按当前文件导入环境与本包符号表解析自定义注解路径指向的 `@Annotation` 类 `DefId`。
fn resolveCustomAnnotationDef(r: *FileResolver, path: []const common.Name) PlatformError!?DefId {
    if (path.len == 0) return null;
    const db = r.db;
    if (path.len == 1) {
        const name = try db.strings.intern(path[0].text);
        if (findAnnotationClassInState(db, r.pkg_state, name)) |d| return d;
        if (r.explicit_imports.get(name)) |entries| {
            for (entries) |entry| {
                if (annotationClassTargetOf(db, entry.def)) |target| return target;
            }
        }
        for (r.glob_import_pkgs.items) |pkg| {
            const ps = db.packageState(pkg) catch |err| switch (err) {
                error.FileCompacted => return err,
                else => continue,
            };
            if (findAnnotationClassInState(db, ps, name)) |d| return d;
        }
        return null;
    }

    const name = try db.strings.intern(path[path.len - 1].text);
    const prefix = path[0 .. path.len - 1];
    if (prefix.len == 1) {
        const alias = try db.strings.intern(prefix[0].text);
        if (r.explicit_pkg_imports.get(alias)) |pkg| {
            try r.recordOcc(prefix[0].range, .{ .pkg = pkg }, .type_ref, null);
            const ps = db.packageState(pkg) catch |err| switch (err) {
                error.FileCompacted => return err,
                else => return null,
            };
            return findAnnotationClassInState(db, ps, name);
        }
    }
    var segs: std.ArrayListUnmanaged(InternedId) = .empty;
    defer segs.deinit(db.gpa);
    for (prefix) |seg| {
        try segs.append(db.gpa, try db.strings.intern(seg.text));
    }
    if (package_mod.resolveImportPackage(db, null, segs.items)) |pkg| {
        const ps = db.packageState(pkg) catch |err| switch (err) {
            error.FileCompacted => return err,
            else => return null,
        };
        return findAnnotationClassInState(db, ps, name);
    }
    return null;
}

/// 沿 `type_alias` 链解析定义最终指向的 `@Annotation` 类；不是注解类或循环别名返回 `null`。
///
/// 最多跟随 32 层；用已访问数组防护自引用/循环别名，不分配堆内存。
fn annotationClassTargetOf(db: *Database, def_id: DefId) ?DefId {
    var cur = def_id;
    var visited: [32]DefId = undefined;
    var depth: usize = 0;
    while (depth < 32) : (depth += 1) {
        for (visited[0..depth]) |v| {
            if (DefId.eql(v, cur)) return null;
        }
        visited[depth] = cur;
        const entry = db.getDef(cur) catch return null;
        if (entry.kind == .type_alias) {
            const target_ty = db.typeAliasTargetOf(cur) catch return null;
            const data = db.types.get(target_ty);
            if (data != .nominal) return null;
            cur = data.nominal.def;
            continue;
        }
        if (entry.kind == .class_ and entry.annotation.is_annotation_class) return cur;
        return null;
    }
    return null;
}

/// 判定 `def_id` 是否为 `@Annotation` 修饰的自定义注解类（含类型别名目标）。
fn isDefAnnotationClass(db: *Database, def_id: DefId) bool {
    return annotationClassTargetOf(db, def_id) != null;
}

/// 在包状态 `ps` 的顶层符号表中查找名为 `name` 的自定义注解类。
fn findAnnotationClassInState(db: *Database, ps: *const PackageState, name: InternedId) ?DefId {
    for (ps.lookupTop(name)) |entry| {
        if (annotationClassTargetOf(db, entry.def)) |target| return target;
    }
    return null;
}

/// 收集当前文件可见扩展并按目标类型分组写入 `VisibleExtendIndex`。
fn buildVisibleExtendIndex(r: *FileResolver) PlatformError!void {
    const a = r.arena;
    var candidate_pkgs: std.AutoHashMapUnmanaged(PackageId, void) = .empty;
    defer candidate_pkgs.deinit(r.db.gpa);

    try candidate_pkgs.put(r.db.gpa, r.pkg_state.pkg_id, {});
    // `std.core` 是每个仓颉源码文件隐式可见的基础包，其直接扩展即使未显式 import 也应参与成员查找。
    if (r.db.types.known.std_core_pkg) |core_pkg| {
        if (core_pkg != r.pkg_state.pkg_id) try candidate_pkgs.put(r.db.gpa, core_pkg, {});
    }
    // 包级直接依赖中声明的扩展对整个包的源码文件可见（`public import` 重导出类型时尤其需要）。
    for (r.pkg_state.direct_deps) |dep| try candidate_pkgs.put(r.db.gpa, dep, {});
    for (r.glob_import_pkgs.items) |gp| {
        try candidate_pkgs.put(r.db.gpa, gp, {});
        try addExportDefPackages(r.db, r.db.gpa, &candidate_pkgs, gp);
    }
    var pkg_it = r.explicit_pkg_imports.valueIterator();
    while (pkg_it.next()) |p| {
        try candidate_pkgs.put(r.db.gpa, p.*, {});
        try addExportDefPackages(r.db, r.db.gpa, &candidate_pkgs, p.*);
    }
    var exp_it = r.explicit_imports.valueIterator();
    while (exp_it.next()) |entries| {
        for (entries.*) |e| try addDefPackages(r.db, r.db.gpa, &candidate_pkgs, e.def);
    }

    var nom_acc: std.AutoHashMapUnmanaged(DefId, std.ArrayListUnmanaged(DefId)) = .empty;
    defer {
        var it = nom_acc.valueIterator();
        while (it.next()) |list| list.deinit(r.db.gpa);
        nom_acc.deinit(r.db.gpa);
    }
    var prim_acc: [@typeInfo(PrimKind).@"enum".field_names.len]std.ArrayListUnmanaged(DefId) = @splat(.empty);
    defer {
        for (&prim_acc) |*list| list.deinit(r.db.gpa);
    }
    var builtin_acc: [@typeInfo(BuiltinExtendTarget).@"enum".field_names.len]std.ArrayListUnmanaged(DefId) = @splat(.empty);
    defer {
        for (&builtin_acc) |*list| list.deinit(r.db.gpa);
    }

    var p_it = candidate_pkgs.keyIterator();
    while (p_it.next()) |p_ptr| {
        const ps = r.db.packageState(p_ptr.*) catch |err| switch (err) {
            error.FileCompacted => return err,
            else => continue,
        };
        const is_same = p_ptr.* == r.pkg_state.pkg_id;
        for (ps.extends) |ext| {
            // std.core 对包外可见类型的直接扩展默认导出（构建 std.core 时 KnownDefs 尚未绑定，is_exported 会偏低）
            if (!is_same and !access_mod.isExtendExported(r.db, ext)) continue;
            switch (ext.target_kind) {
                .nominal => |tdef| {
                    const gop = try nom_acc.getOrPut(r.db.gpa, tdef);
                    if (!gop.found_existing) gop.value_ptr.* = .empty;
                    try gop.value_ptr.append(r.db.gpa, ext.def);
                },
                .prim => |pk| {
                    try prim_acc[@backingInt(pk)].append(r.db.gpa, ext.def);
                },
                .builtin => |bt| {
                    try builtin_acc[@backingInt(bt)].append(r.db.gpa, ext.def);
                },
            }
        }
    }

    var na_it = nom_acc.iterator();
    while (na_it.next()) |kv| {
        try r.visible_extends.by_nominal.put(a, kv.key_ptr.*, try a.dupe(DefId, kv.value_ptr.items));
    }
    for (prim_acc, 0..) |list, idx| {
        if (list.items.len > 0) {
            r.visible_extends.by_prim[idx] = try a.dupe(DefId, list.items);
        }
    }
    for (builtin_acc, 0..) |list, idx| {
        if (list.items.len > 0) {
            r.visible_extends.by_builtin[idx] = try a.dupe(DefId, list.items);
        }
    }
}

/// 把 `pkg` 顶层导出条目（含 `public import` 重导出与 `public type` 别名重导出）的定义包
/// 加入扩展候选包集合。
///
/// 编译器判定扩展可见性要求被扩展类型以名字被导入、其约束上界可见，且接口扩展至少有一个继承接口可见
/// （`ImportManager::IsExtendAccessible`），不要求扩展声明包被直接 import。因此 `public import` 把
/// `demo.lex.Kind` 重导出、或 `public type Alias = demo.lex.Kind` 把类型别名重导出后，`demo.lex`
/// 中针对 `Kind` 的扩展必须参与候选。
///
/// 指针内存约定：`db` 与 `set` 仅作读写借用，不转移所有权。
fn addExportDefPackages(
    db: *Database,
    gpa: std.mem.Allocator,
    set: *std.AutoHashMapUnmanaged(PackageId, void),
    pkg: PackageId,
) PlatformError!void {
    const ps = try db.packageState(pkg);
    var it = ps.top_exports.valueIterator();
    while (it.next()) |entries| {
        for (entries.*) |entry| try addDefPackages(db, gpa, set, entry.def);
    }
}

/// 追加单个声明的定义包；声明为类型别名时一并追加其展开目标的名义类型定义包。
///
/// 指针内存约定：`db` 与 `set` 仅作读写借用，不转移所有权。
fn addDefPackages(
    db: *Database,
    gpa: std.mem.Allocator,
    set: *std.AutoHashMapUnmanaged(PackageId, void),
    def_id: DefId,
) PlatformError!void {
    try set.put(gpa, def_id.pkg, {});
    const def_pkg = try db.packageState(def_id.pkg);
    const header = def_pkg.type_alias_headers.get(def_id.idx) orelse return;
    switch (db.types.get(header.target)) {
        .nominal => |nom| try set.put(gpa, nom.def.pkg, {}),
        else => {},
    }
}

/// 为当前文件内的每个包级 `DefId` 建立精确的当前版本 `DefSourceInfo` 并写入声明标识符定位。
fn collectFileDefSourceInfos(r: *FileResolver) PlatformError!void {
    const file_defs = r.pkg_state.file_defs.get(r.file) orelse return;
    for (file_defs) |def_id| {
        const entry = r.pkg_state.getDef(def_id.idx) orelse continue;
        const origin = entry.origin orelse continue;
        const info = extractDefSourceInfo(r.db, origin) orelse continue;
        try r.def_source_infos.put(r.arena, def_id, info);
        try r.recordOcc(info.name_range, .{ .def = def_id }, .decl, entry.owner);
    }
}

/// 通过稳定结构路径 `DefOrigin` 从来源文件的当前版本 `LoweredFile` 提取 `DefSourceInfo`。
///
/// 来源文件可能是调用点文件，也可能是合成源；返回的 `file` 就是两个区间所在的坐标系。
pub fn extractDefSourceInfo(db: *Database, origin: pkg_state_mod.DefOrigin) ?DefSourceInfo {
    const file = origin.fileId();
    const lowered = db.lower(file) catch return null;
    switch (origin) {
        .top_item => |ti| {
            if (ti.item.index() >= lowered.lowered_items.len) return null;
            const item = package_mod.unwrapMacroItem(lowered.lowered_items[ti.item.index()].item);
            return .{
                .file = file,
                .hir_key = .{ .item = ti.item, .hir = item.id() },
                .name_range = itemNameRange(item),
                .decl_range = item.range(),
            };
        },
        .member => |mi| {
            if (mi.item.index() >= lowered.lowered_items.len) return null;
            const top = package_mod.unwrapMacroItem(lowered.lowered_items[mi.item.index()].item);
            const mem = package_mod.getContainerMember(top, mi.member_idx) orelse return null;
            return .{
                .file = file,
                .hir_key = .{ .item = mi.item, .hir = mem.id() },
                .name_range = itemNameRange(mem),
                .decl_range = mem.range(),
            };
        },
        .enum_variant => |ev| {
            if (ev.item.index() >= lowered.lowered_items.len) return null;
            const top = package_mod.unwrapMacroItem(lowered.lowered_items[ev.item.index()].item);
            if (top.* != .enum_ or ev.variant_idx >= top.enum_.variants.len) return null;
            const ctor = package_mod.unwrapEnumCtor(&top.enum_.variants[ev.variant_idx]) orelse return null;
            return .{
                .file = file,
                .hir_key = .{ .item = ev.item, .hir = ctor.id },
                .name_range = ctor.name.range,
                .decl_range = ctor.range,
            };
        },
        .primary_ctor_field => |pcf| {
            if (pcf.item.index() >= lowered.lowered_items.len) return null;
            const top = package_mod.unwrapMacroItem(lowered.lowered_items[pcf.item.index()].item);
            const mem = package_mod.getContainerMember(top, pcf.member_idx) orelse return null;
            if (mem.* != .primary_ctor or pcf.param_idx >= mem.primary_ctor.params.len) return null;
            const hp = package_mod.unwrapHirParam(mem.primary_ctor.params[pcf.param_idx]) orelse return null;
            return .{
                .file = file,
                .hir_key = .{ .item = pcf.item, .hir = hp.id },
                .name_range = if (hp.name) |n| n.range else hp.range,
                .decl_range = hp.range,
            };
        },
        .foreign_member => |fm| {
            if (fm.item.index() >= lowered.lowered_items.len) return null;
            const top = package_mod.unwrapMacroItem(lowered.lowered_items[fm.item.index()].item);
            if (top.* != .foreign or fm.member_idx >= top.foreign.members.len) return null;
            const mem = &top.foreign.members[fm.member_idx];
            return .{
                .file = file,
                .hir_key = .{ .item = fm.item, .hir = mem.id() },
                .name_range = itemNameRange(mem),
                .decl_range = mem.range(),
            };
        },
        .binding_var => |bv| {
            if (bv.item.index() >= lowered.lowered_items.len) return null;
            const top = package_mod.unwrapMacroItem(lowered.lowered_items[bv.item.index()].item);
            const b_item = if (bv.member_idx) |midx|
                package_mod.getContainerMember(top, midx) orelse return null
            else
                top;
            if (b_item.* != .binding) return null;
            var cursor: u32 = 0;
            const name_r = findPatternNameRangeAt(b_item.binding.pattern, bv.pat_ordinal, &cursor) orelse b_item.range();
            return .{
                .file = file,
                .hir_key = .{ .item = bv.item, .hir = b_item.id() },
                .name_range = name_r,
                .decl_range = b_item.range(),
            };
        },
    }
}

/// 提取单个 `HirItem` 的名称区间。
fn itemNameRange(item: *const common.HirItem) common.TextRange {
    return switch (item.*) {
        .class => |c| c.name.range,
        .struct_ => |s| s.name.range,
        .enum_ => |e| e.name.range,
        .interface => |i| i.name.range,
        .type_alias => |ta| ta.name.range,
        .prop => |p| p.name.range,
        .func => |f| switch (f.name) {
            .ident, .operator => |n| n.range,
        },
        .primary_ctor => |pc| pc.name.range,
        .init => |i| i.name_range,
        .finalizer => |f| f.name_range,
        .macro_ => |mc| mc.name.range,
        else => item.range(),
    };
}

/// 查找绑定模式中第 `target` 个绑定名称的源码区间。
fn findPatternNameRangeAt(pat: *const common.HirPattern, target: u32, cursor: *u32) ?common.TextRange {
    switch (pat.*) {
        .binding => |bp| {
            const c = cursor.*;
            cursor.* += 1;
            return if (c == target) bp.name.range else null;
        },
        .typed => |tp| {
            if (tp.name) |n| {
                const c = cursor.*;
                cursor.* += 1;
                return if (c == target) n.range else null;
            }
            return null;
        },
        .tuple => |tup| {
            for (tup.elements) |*el| {
                if (findPatternNameRangeAt(el, target, cursor)) |r| return r;
            }
            return null;
        },
        else => return null,
    }
}

/// 递归早绑定单个顶层声明项及其内部成员与函数体。
fn resolveTopItem(
    r: *FileResolver,
    root_scope: ScopeId,
    item_id: common.ItemId,
    item: *const common.HirItem,
) PlatformError!void {
    const def_opt = findDefForTopItem(r.pkg_state, r.file, item_id);

    switch (item.*) {
        .class => |c| {
            const def_id = def_opt orelse return;
            try resolveContainerItem(r, root_scope, item_id, def_id, c.range, null, c.supertypes, c.where_clause, &.{}, c.members);
        },
        .struct_ => |s| {
            const def_id = def_opt orelse return;
            try resolveContainerItem(r, root_scope, item_id, def_id, s.range, null, s.interfaces, s.where_clause, &.{}, s.members);
        },
        .enum_ => |e| {
            const def_id = def_opt orelse return;
            try resolveContainerItem(r, root_scope, item_id, def_id, e.range, null, e.interfaces, e.where_clause, e.variants, e.members);
        },
        .interface => |i| {
            const def_id = def_opt orelse return;
            try resolveContainerItem(r, root_scope, item_id, def_id, i.range, null, i.interfaces, i.where_clause, &.{}, i.members);
        },
        .extend_ => |ex| {
            const def_id = def_opt orelse return;
            try resolveContainerItem(r, root_scope, item_id, def_id, ex.range, ex.target, ex.interfaces, ex.where_clause, &.{}, ex.members);
        },
        .type_alias => |ta| {
            const def_id = def_opt orelse return;
            const entry = r.pkg_state.getDef(def_id.idx) orelse return;
            const refs = try package_mod.makeTypeParamRefs(r.arena, .{ .def = def_id }, entry.type_param_names.len);
            if (entry.type_param_names.len > 0) {
                try r.tp_scopes.append(r.db.gpa, .{ .names = entry.type_param_names, .refs = refs });
            }
            defer if (entry.type_param_names.len > 0) {
                _ = r.tp_scopes.pop();
            };
            const prev_exclude = r.exclude_alias_def;
            r.exclude_alias_def = def_id;
            defer r.exclude_alias_def = prev_exclude;
            _ = try r.resolveTypeNode(item_id, ta.target);
        },
        .func => |f| {
            const def_id = def_opt orelse return;
            const entry = r.pkg_state.getDef(def_id.idx) orelse return;
            const refs = try package_mod.makeTypeParamRefs(r.arena, .{ .def = def_id }, entry.type_param_names.len);
            if (entry.type_param_names.len > 0) {
                try r.tp_scopes.append(r.db.gpa, .{ .names = entry.type_param_names, .refs = refs });
            }
            defer if (entry.type_param_names.len > 0) {
                _ = r.tp_scopes.pop();
            };
            if (f.where_clause) |wc| {
                for (wc.constraints) |c| {
                    _ = try r.resolveTypeNode(item_id, c.subject);
                    for (c.bounds) |*b| _ = try r.resolveTypeNode(item_id, b);
                }
            }
            try r.walkFuncBody(item_id, root_scope, f.params, f.ret_type, f.body, f.range);
        },
        .main => |m| {
            try r.walkFuncBody(item_id, root_scope, m.params, m.ret_type, m.body, m.range);
        },
        .macro_ => |mc| {
            try r.walkMacroBody(item_id, root_scope, mc.params, mc.ret_type, mc.body, mc.range);
        },
        .binding => |b| {
            if (b.ty) |t| _ = try r.resolveTypeNode(item_id, t);
            if (b.init) |ie| try r.walkExpr(item_id, root_scope, ie);
        },
        .foreign => |fg| {
            for (fg.members) |*mem| {
                if (!try when_mod.isItemActive(r.whenContext(), mem)) continue;
                if (mem.* == .func) {
                    const f = mem.func;
                    try r.walkFuncBody(item_id, root_scope, f.params, f.ret_type, null, f.range);
                }
            }
        },
        else => {},
    }
}

/// 递归早绑定容器（`class`/`struct`/`enum`/`interface`/`extend`）及其全部成员。
fn resolveContainerItem(
    r: *FileResolver,
    root_scope: ScopeId,
    item_id: common.ItemId,
    def_id: DefId,
    range: common.TextRange,
    extend_target: ?*const common.HirType,
    supers: []const common.HirType,
    where_clause: ?*const common.WhereClause,
    variants: []const common.EnumVariant,
    members: []const common.HirItem,
) PlatformError!void {
    const entry = r.pkg_state.getDef(def_id.idx) orelse return;
    const refs = try package_mod.makeTypeParamRefs(r.arena, .{ .def = def_id }, entry.type_param_names.len);
    if (entry.type_param_names.len > 0) {
        try r.tp_scopes.append(r.db.gpa, .{ .names = entry.type_param_names, .refs = refs });
    }
    defer if (entry.type_param_names.len > 0) {
        _ = r.tp_scopes.pop();
    };

    try r.enclosing_defs.append(r.db.gpa, def_id);
    defer _ = r.enclosing_defs.pop();

    if (extend_target) |et| _ = try r.resolveTypeNode(item_id, et);

    const body_scope = try r.pushScope(.type_or_extend_body, root_scope, def_id, range, 1);

    for (supers) |*st_ty| _ = try r.resolveTypeNode(item_id, st_ty);
    if (where_clause) |wc| {
        for (wc.constraints) |c| {
            _ = try r.resolveTypeNode(item_id, c.subject);
            for (c.bounds) |*b| _ = try r.resolveTypeNode(item_id, b);
        }
    }
    for (variants) |*v| {
        if (!try when_mod.isVariantActive(r.whenContext(), v)) continue;
        if (package_mod.unwrapEnumCtor(v)) |ctor| {
            for (ctor.payload) |pl| {
                if (pl == .ty) {
                    _ = try r.resolveTypeNode(item_id, pl.ty.ty);
                }
            }
        }
    }

    for (members, 0..) |*mem, m_idx| {
        if (!try when_mod.isItemActive(r.whenContext(), mem)) continue;
        const actual_mem = package_mod.unwrapMacroItem(mem);
        switch (actual_mem.*) {
            .func => |f| {
                const m_def = findDefForMember(r.pkg_state, r.file, item_id, @intCast(m_idx));
                var pushed = false;
                if (m_def) |md| {
                    if (r.pkg_state.getDef(md.idx)) |me| {
                        if (me.type_param_names.len > 0) {
                            const m_refs = try package_mod.makeTypeParamRefs(r.arena, .{ .def = md }, me.type_param_names.len);
                            try r.tp_scopes.append(r.db.gpa, .{ .names = me.type_param_names, .refs = m_refs });
                            pushed = true;
                        }
                    }
                }
                defer if (pushed) {
                    _ = r.tp_scopes.pop();
                };
                if (f.where_clause) |wc| {
                    for (wc.constraints) |c| {
                        _ = try r.resolveTypeNode(item_id, c.subject);
                        for (c.bounds) |*b| _ = try r.resolveTypeNode(item_id, b);
                    }
                }
                try r.walkFuncBody(item_id, body_scope, f.params, f.ret_type, f.body, f.range);
            },
            .init => |in| try r.walkFuncBody(item_id, body_scope, in.params, null, in.body, in.range),
            .primary_ctor => |pc| try r.walkFuncBody(item_id, body_scope, pc.params, null, pc.body, pc.range),
            .finalizer => |fin| try r.walkFuncBody(item_id, body_scope, fin.params, null, fin.body, fin.range),
            .prop => |p| {
                const pty = try r.resolveTypeNode(item_id, p.ty);
                for (p.accessors) |acc| {
                    const global_item: ids.GlobalItemId = .{ .file = r.file, .item = item_id };
                    const acc_scope = try r.pushScope(.param_list, body_scope, null, acc.range, 2);
                    const frame_idx = try r.pushFrame(acc.range, body_scope.idx, acc_scope.idx);
                    const prev_frame = r.current_frame;
                    r.current_frame = frame_idx;
                    defer r.current_frame = prev_frame;
                    for (acc.params) |param| {
                        if (!try when_mod.isParamActive(r.whenContext(), &param)) continue;
                        if (package_mod.unwrapHirParam(param)) |hp| {
                            if (hp.name) |pn| {
                                _ = try r.addLocal(acc_scope, global_item, .param, pn, .{ .item = item_id, .hir = hp.id }, pn.range.end, false, pty, null, true);
                            }
                        }
                    }
                    try r.walkBlock(item_id, acc_scope, acc.body, false);
                }
            },
            .binding => |b| {
                if (b.ty) |t| _ = try r.resolveTypeNode(item_id, t);
                if (b.init) |ie| try r.walkExpr(item_id, body_scope, ie);
            },
            else => {},
        }
    }
}

/// 按 `(file, item_id)` 查找顶层声明对应的 `DefId`。
///
/// 产物项的 `item` 下标可能与调用点项重合，必须同时比较来源文件。
fn findDefForTopItem(ps: *const PackageState, file: common.FileId, item_id: common.ItemId) ?DefId {
    const file_defs = ps.file_defs.get(file) orelse return null;
    for (file_defs) |def_id| {
        const entry = ps.getDef(def_id.idx) orelse continue;
        if (entry.origin) |orig| {
            if (orig == .top_item and common.FileId.eql(orig.top_item.file, file) and orig.top_item.item == item_id) return def_id;
        }
    }
    return null;
}

/// 按 `(file, item_id, member_idx)` 查找容器成员对应的 `DefId`。
fn findDefForMember(ps: *const PackageState, file: common.FileId, item_id: common.ItemId, member_idx: u32) ?DefId {
    const file_defs = ps.file_defs.get(file) orelse return null;
    for (file_defs) |def_id| {
        const entry = ps.getDef(def_id.idx) orelse continue;
        if (entry.origin) |orig| {
            if (orig == .member and common.FileId.eql(orig.member.file, file) and orig.member.item == item_id and orig.member.member_idx == member_idx) return def_id;
        }
    }
    return null;
}

test "跨包宏调用解析到宏定义" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const macro_src =
        \\macro package demo.macros
        \\
        \\public macro Derive(input: Tokens): Tokens {
        \\    input
        \\}
    ;
    const macro_file = try db.addWorkspaceFile("/macros/m.cj", macro_src, .{});
    const macro_pkg = try db.packageOfFile(macro_file);

    const caller_src =
        \\package app
        \\
        \\import demo.macros.*
        \\
        \\@Derive
        \\public class C {}
    ;
    const caller = try db.addWorkspaceFile("/app/a.cj", caller_src, .{});
    _ = try db.packageState(try db.packageOfFile(caller));

    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const lowered = try db.lower(caller);
    var resolver = try MacroResolver.init(&db, arena, caller);
    defer resolver.deinit(gpa);
    const groups = try expansion_mod.collectRootCalls(arena, lowered);

    var found: usize = 0;
    for (groups) |group| {
        for (group.calls) |call| {
            switch (resolver.resolve(call.call)) {
                .found => |res| {
                    found += 1;
                    try std.testing.expectEqual(macro_pkg, res.package);
                    const ps = db.packages.get(res.package) orelse return error.MissingPackage;
                    const entry = ps.getDef(res.def.idx) orelse return error.MissingDef;
                    try std.testing.expectEqual(SymbolKind.macro_, entry.kind);
                },
                .ambiguous => return error.UnexpectedAmbiguous,
                .expect_attributed, .expect_plain => return error.UnexpectedArityMismatch,
                .not_found => return error.UnexpectedNotFound,
            }
        }
    }
    try std.testing.expectEqual(@as(usize, 1), found);
}

test "别名导入宏调用写早绑定与段级定位" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    _ = try db.addWorkspaceFile(
        "/macros/alias_m.cj",
        "macro package demo.macros\n\npublic macro Derive(input: Tokens): Tokens {\n    input\n}\n",
        .{},
    );
    const caller_src =
        \\package app
        \\
        \\import demo.macros.Derive as Alias
        \\
        \\@Alias
        \\public class C {}
    ;
    const caller = try db.addWorkspaceFile("/app/alias_macro.cj", caller_src, .{});
    const fs = db.file_states.get(caller) orelse return error.InvalidFileId;
    try std.testing.expectEqual(@as(usize, 1), fs.macro_calls.len);
    const res = fs.macro_calls[0];
    const macro_def = switch (res.result) {
        .found => |def| def,
        else => return error.TestUnexpectedResult,
    };
    try std.testing.expectEqualStrings("Derive", res.symbol_name);

    const rd = try db.resolve(caller);
    var has_occ = false;
    for (rd.early_occurrences) |occ| {
        if (occ.range.start == res.name_range.start and occ.range.end == res.name_range.end) {
            has_occ = true;
            try std.testing.expectEqual(SymbolRef{ .def = macro_def }, occ.target);
        }
    }
    try std.testing.expect(has_occ);

    const view = (try db.symbolAt(caller, res.name_range.start)) orelse return error.TestExpectedSymbolView;
    try std.testing.expectEqual(SymbolRef{ .def = macro_def }, view.target);
    try std.testing.expectEqualStrings("Derive", view.name);

    const refs = try db.references(gpa, .{ .def = macro_def }, false);
    defer gpa.free(refs);
    var found_ref = false;
    for (refs) |loc| {
        if (loc.range.start == res.name_range.start and loc.range.end == res.name_range.end) found_ref = true;
    }
    try std.testing.expect(found_ref);
}

test "public import 重导出类型的定义包扩展参与可见扩展索引" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const lex_src =
        \\package demo.lex
        \\
        \\public enum Kind {
        \\    | A
        \\    | B
        \\}
        \\
        \\extend Kind <: Equatable<Kind> {
        \\    public operator func ==(right: Kind): Bool {
        \\        return true
        \\    }
        \\}
    ;
    const lex_file = try db.addWorkspaceFile("/demo/lex/k.cj", lex_src, .{});

    const ast_src =
        \\package demo.ast
        \\
        \\public import demo.lex.*
    ;
    _ = try db.addWorkspaceFile("/demo/ast/a.cj", ast_src, .{});

    // 第三方包声明了 Kind 的扩展但未被 use 包导入；候选包集合不得把它拉进来。
    const ext_src =
        \\package demo.ext
        \\
        \\import demo.lex.*
        \\
        \\extend Kind {
        \\    public func extra(): Int64 {
        \\        return 0
        \\    }
        \\}
    ;
    _ = try db.addWorkspaceFile("/demo/ext/e.cj", ext_src, .{});

    const use_src =
        \\package demo.use
        \\
        \\import demo.ast.*
        \\
        \\public func eq(a: Kind, b: Kind): Bool {
        \\    return a == b
        \\}
    ;
    const use_file = try db.addWorkspaceFile("/demo/use/u.cj", use_src, .{});

    const lex_pkg = try db.packageOfFile(lex_file);
    const lex_state = try db.packageState(lex_pkg);
    const kind_entries = lex_state.lookupTop(try db.strings.intern("Kind"));
    try std.testing.expectEqual(@as(usize, 1), kind_entries.len);
    const kind_def = kind_entries[0].def;

    const rd = try resolveFile(&db, use_file);
    const ext_defs = rd.visible_extends.getForNominal(kind_def);
    try std.testing.expectEqual(@as(usize, 1), ext_defs.len);
    const ext_entry = lex_state.findExtend(ext_defs[0]) orelse return error.MissingExtend;
    try std.testing.expectEqual(kind_def, ext_entry.target_kind.nominal);
}

test "public type 别名重导出类型的定义包扩展参与可见扩展索引" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const lex_src =
        \\package demo.alias.lex
        \\
        \\public enum Kind {
        \\    | A
        \\    | B
        \\}
        \\
        \\extend Kind <: Equatable<Kind> {
        \\    public operator func ==(right: Kind): Bool {
        \\        return true
        \\    }
        \\}
    ;
    const lex_file = try db.addWorkspaceFile("/demo/alias/lex/k.cj", lex_src, .{});

    const alias_src =
        \\package demo.alias.bridge
        \\
        \\import demo.alias.lex.*
        \\
        \\public type KindAlias = Kind
    ;
    _ = try db.addWorkspaceFile("/demo/alias/bridge/a.cj", alias_src, .{});

    const use_src =
        \\package demo.alias.use
        \\
        \\import demo.alias.bridge.*
        \\
        \\public func eq(a: KindAlias, b: KindAlias): Bool {
        \\    return a == b
        \\}
    ;
    const use_file = try db.addWorkspaceFile("/demo/alias/use/u.cj", use_src, .{});

    const lex_pkg = try db.packageOfFile(lex_file);
    const lex_state = try db.packageState(lex_pkg);
    const kind_def = lex_state.lookupTop(try db.strings.intern("Kind"))[0].def;

    const rd = try resolveFile(&db, use_file);
    try std.testing.expectEqual(@as(usize, 1), rd.visible_extends.getForNominal(kind_def).len);
}
