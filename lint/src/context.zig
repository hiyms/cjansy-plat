// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 规则执行期间对 `analysis.Database` 的直接查询入口与缓存视图键类型。

const std = @import("std");
const common = @import("common");
const frontend = @import("frontend");
const analysis = @import("analysis");
const config_mod = @import("config.zig");
const directive_mod = @import("directive.zig");
const flow_mod = @import("flow.zig");
const registry_mod = @import("registry.zig");
const sink_mod = @import("sink.zig");

const Config = config_mod.Config;
const DirectiveStore = directive_mod.DirectiveStore;
const RuleRegistry = registry_mod.RuleRegistry;
const Sink = sink_mod.Sink;

/// 文件在数据库中的归类信息，取自 `common.File`、`PackageState` 与 `Source.expansionOrigin`。
pub const FileInfo = struct {
    file: common.FileId,
    version: u32,
    pkg_gen: u32,
    is_workspace: bool,
    is_view: bool,
    is_macro_generated: bool,
};

/// 浮点字面量的上下文类型与最小正次规格化数信息。
pub const FloatLiteralInfo = struct {
    ty_name: []const u8,
    min_subnormal: f64,
    min_subnormal_text: []const u8,
    underflows_to_zero: bool,
};

/// 枚举构造器或 Option 变体的形状，`def` 为 `analysis.DefId`。
pub const VariantInfo = struct {
    def: analysis.DefId,
    name: []const u8,
    payload_ty: ?analysis.TypeId,
    is_option_none: bool,
    is_option_some: bool,
};

/// 流分析中可独立判定未使用的可调用定义（含 lambda），`def` 在 lambda 分支取 lambda 的 HIR 标识。
pub const CallableDef = flow_mod.CallableDef;

/// 表达式求值期间由 `lint` 提供的局部值与调用求值回调，直接传递 `analysis.const_value.ConstValue`。
pub const ConstEnv = flow_mod.ConstEnv;

/// 函数级控制流与数据流视图，节点与事实由 `lint/src/flow/` 基于 `analysis` 查询构建。
pub const FlowView = struct {
    file: common.FileId,
    item: common.ItemId,
    cfg: ?*const flow_mod.Cfg = null,
    def_use: ?*const flow_mod.DefUse = null,
    const_domain: ?*const flow_mod.ConstDomainState = null,
    side_effects: ?[]const flow_mod.SideEffectFact = null,
    callable_defs: []const CallableDef = &.{},
    local_references: []const analysis.queries.Location = &.{},
};

/// 文件级 lint 派生视图缓存键，任一字段变化使该文件的全部派生 lint 视图失效。
pub const LintViewKey = struct {
    file_version: u32,
    pkg_gen: u32,
    sema_generation: u32,
    config_fingerprint: u64,
    rules_version_sum: u64,
};

/// 函数项或 lambda 项的 flow 缓存键；作为 `FileLintState.flow_cache` 的键。
pub const FlowCacheKey = struct {
    file: common.FileId,
    item: common.ItemId,
};

/// 读取文件的词法单元序列；必要时触发按需解析。
///
/// 指针与借用约定：返回切片借用自 `FileQueryState.tokens`，由数据库查询状态持有，
/// 生命周期持续到该文件被编辑、移除或重新解析；调用者不得释放，也不得在后续修改该文件的
/// 查询之后继续使用该切片。
///
/// 失败语义：解析失败按 `analysis.PlatformError` 原样透传（含文件不存在与重入查询）；
/// 解析成功后文件状态缺失返回 `error.InvalidFileId`。
pub fn tokensOf(db: *analysis.Database, file: common.FileId) analysis.PlatformError![]const common.Token {
    _ = try db.parse(file);
    const fs = db.file_states.get(file) orelse return error.InvalidFileId;
    return fs.tokens;
}

/// 读取文件的宏调用名解析结果；文件状态缺失时返回空切片。
///
/// 指针与借用约定：返回切片借用自 `FileQueryState.macro_calls`，生命周期持续到该文件被编辑、
/// 移除或重新解析；调用者不得释放。
pub fn expansionCallsOf(
    db: *analysis.Database,
    file: common.FileId,
) []const analysis.file_state.MacroCallResolution {
    const fs = db.file_states.get(file) orelse return &.{};
    return fs.macro_calls;
}

/// 解析文件在数据库中的规范化路径；合成源沿展开来源回溯到调用点路径，回溯深度上限为 8 层。
///
/// 文件不存在、无路径且无展开来源，或回溯超过上限时返回 `null`。
pub fn filePathOf(db: *analysis.Database, file: common.FileId) ?[]const u8 {
    var current = file;
    var depth: usize = 0;
    while (depth <= 8) : (depth += 1) {
        const source_file = db.source.get(current) orelse return null;
        if (source_file.path) |path| return path;
        const origin = source_file.origin orelse return null;
        current = origin.file;
    }
    return null;
}

/// 单文件 lint 缓存状态：诊断、视图缓存键、flow 视图缓存与专用 arena。
///
/// 所有字段仅受 lint 会话（`lint.Session`）管理：文件内容变更、语义失效、包重建或会话失效时
/// 整体重置；返回的 flow 视图、诊断切片与缓存键在重置后立即失效。
pub const FileLintState = struct {
    arena: std.heap.ArenaAllocator,
    diagnostics: []const common.Diagnostic = &.{},
    view_key: ?LintViewKey = null,
    flow_cache: std.AutoHashMapUnmanaged(FlowCacheKey, *const FlowView) = .empty,

    /// 初始化空文件 lint 状态；底层分配器为 `gpa`。
    pub fn init(gpa: std.mem.Allocator) FileLintState {
        return .{ .arena = .init(gpa) };
    }

    /// 释放 arena 并清空结构体。
    pub fn deinit(self: *FileLintState) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// 清空诊断、视图键与 flow 缓存并保留容量地重置 arena。
    pub fn reset(self: *FileLintState) void {
        self.diagnostics = &.{};
        self.view_key = null;
        self.flow_cache = .empty;
        _ = self.arena.reset(.retain_capacity);
    }
};

/// 按 `FileId` 索引的文件级 lint 缓存表；键为带代次的 `common.FileId`，旧代次条目不再命中。
pub const FileLintCache = struct {
    gpa: std.mem.Allocator,
    states: std.AutoHashMapUnmanaged(common.FileId, *FileLintState) = .empty,

    /// 以 `gpa` 初始化空缓存表。
    pub fn init(gpa: std.mem.Allocator) FileLintCache {
        return .{ .gpa = gpa };
    }

    /// 释放全部文件状态与缓存表本身。
    pub fn deinit(self: *FileLintCache) void {
        var it = self.states.valueIterator();
        while (it.next()) |st| {
            st.*.deinit();
            self.gpa.destroy(st.*);
        }
        self.states.deinit(self.gpa);
        self.* = undefined;
    }

    /// 查询已存在的文件状态；不存在返回 `null`。
    pub fn get(self: *const FileLintCache, file: common.FileId) ?*FileLintState {
        return self.states.get(file);
    }

    /// 获取或新建文件状态；新建的状态由 `gpa` 分配并持有自己的 arena。
    pub fn getOrCreate(self: *FileLintCache, file: common.FileId) std.mem.Allocator.Error!*FileLintState {
        if (self.states.get(file)) |st| return st;
        const st = try self.gpa.create(FileLintState);
        errdefer self.gpa.destroy(st);
        st.* = FileLintState.init(self.gpa);
        errdefer st.deinit();
        try self.states.put(self.gpa, file, st);
        return st;
    }

    /// 重置指定文件的缓存字段并保留其 arena 容量；文件无缓存条目时静默返回。
    pub fn resetFile(self: *FileLintCache, file: common.FileId) void {
        const st = self.states.get(file) orelse return;
        st.reset();
    }

    /// 移除并销毁指定文件的缓存条目；文件无缓存条目时静默返回。
    pub fn removeFile(self: *FileLintCache, file: common.FileId) void {
        if (self.states.fetchRemove(file)) |kv| {
            kv.value.deinit();
            self.gpa.destroy(kv.value);
        }
    }

    /// 重置全部文件缓存条目的诊断、视图键与 flow 缓存并保留容量。
    pub fn resetAll(self: *FileLintCache) void {
        var it = self.states.valueIterator();
        while (it.next()) |st| st.*.reset();
    }
};

/// 规则执行期间对 `analysis.Database` 的直接查询入口；借用数据库与各阶段内存池，不持有所有权。
pub const LintContext = struct {
    db: *analysis.Database,
    alloc: std.mem.Allocator,
    config: *const Config,
    rules: *const RuleRegistry,
    directives: *const DirectiveStore,
    sink: *Sink,
    /// 可选文件级 lint 缓存表；非空时 `flowView` 在对应状态 arena 中缓存视图，
    /// 为空时（单元测试直接构造上下文）只在传入的 `alloc` 中临时构建且不缓存。
    file_cache: ?*FileLintCache = null,
    /// 可选的预计算配置指纹；非空时 `flowView` 直接复用，避免逐项重复计算完整配置指纹。
    /// 设置后调用方须保证同一 `LintContext` 生命周期内 `config` 保持不变；为空时即时计算。
    precomputed_config_fingerprint: ?u64 = null,
    /// 可选的预计算规则版本和；非空时 `flowView` 直接复用，避免逐项重复遍历规则表。
    /// 设置后调用方须保证同一 `LintContext` 生命周期内 `rules` 与 `config` 保持不变；为空时即时计算。
    precomputed_rules_version_sum: ?u64 = null,

    /// 返回文件路径；合成源沿展开来源回溯到调用点路径，无法解析时返回 `null`。
    pub fn filePath(self: *const LintContext, file: common.FileId) ?[]const u8 {
        return filePathOf(self.db, file);
    }

    /// 读取文件版本与归类信息；文件不存在返回 `null`。
    pub fn fileInfo(
        self: *const LintContext,
        file: common.FileId,
    ) analysis.PlatformError!?FileInfo {
        const source_file = self.db.source.get(file) orelse return null;
        const pkg = try self.db.packageOfFile(file);
        const ps = try self.db.packageState(pkg);
        return .{
            .file = file,
            .version = source_file.version,
            .pkg_gen = ps.generation,
            .is_workspace = source_file.kind == .workspace,
            .is_view = source_file.kind == .view,
            .is_macro_generated = self.db.source.expansionOrigin(file) != null,
        };
    }

    /// 读取树降低产物；直接调用 `Database.lower`。
    pub fn lower(
        self: *const LintContext,
        file: common.FileId,
    ) analysis.PlatformError!*const frontend.LoweredFile {
        return self.db.lower(file);
    }

    /// 读取文件早绑定产物；直接调用 `Database.resolve`。
    pub fn resolve(
        self: *const LintContext,
        file: common.FileId,
    ) analysis.PlatformError!*const analysis.FileResolveData {
        return self.db.resolve(file);
    }

    /// 读取文件词法单元序列；借用自 `FileQueryState.tokens`，调用方不得释放。
    ///
    /// 失败语义与借用生命周期见模块级 `tokensOf`：解析失败原样透传 `analysis.PlatformError`，
    /// 解析成功后文件状态缺失返回 `error.InvalidFileId`。
    pub fn tokens(self: *const LintContext, file: common.FileId) analysis.PlatformError![]const common.Token {
        return tokensOf(self.db, file);
    }

    /// 读取文件宏调用名解析结果；借用自 `FileQueryState.macro_calls`，调用方不得释放。
    pub fn expansionCalls(self: *const LintContext, file: common.FileId) []const analysis.file_state.MacroCallResolution {
        return expansionCallsOf(self.db, file);
    }

    /// 读取单项类型检查产物；直接调用 `Database.typeCheckItem`。
    pub fn typeCheckItem(
        self: *const LintContext,
        file: common.FileId,
        item: common.ItemId,
    ) analysis.PlatformError!*const analysis.ItemTypeckData {
        return self.db.typeCheckItem(.{ .file = file, .item = item });
    }

    /// 读取包级声明目录；直接调用 `Database.packageState`。
    pub fn packageState(
        self: *const LintContext,
        pkg: analysis.PackageId,
    ) analysis.PlatformError!*const analysis.PackageState {
        return self.db.packageState(pkg);
    }

    /// 读取声明条目；直接调用 `Database.getDef`，世代不符返回 `error.InvalidDefId`。
    pub fn getDef(
        self: *const LintContext,
        def: analysis.DefId,
    ) analysis.PlatformError!*const analysis.DefEntry {
        return self.db.getDef(def);
    }

    /// 按 `HirId` 查询最终 `TypeId`；调用 `ItemTypeckData.typeOf`。
    pub fn typeOfHir(
        self: *const LintContext,
        file: common.FileId,
        item: common.ItemId,
        hir: common.HirId,
    ) analysis.PlatformError!?analysis.TypeId {
        const tc = try self.db.typeCheckItem(.{ .file = file, .item = item });
        return tc.typeOf(hir);
    }

    /// 查询可读类型名并调用 `analysis.literal.checkNumericLiteralRange` 取得浮点下溢事实。
    ///
    /// 返回切片借用自数据库的视图内存池与静态字符串表，调用者不得释放。
    pub fn floatLiteralInfo(
        self: *const LintContext,
        file: common.FileId,
        item: common.ItemId,
        hir: common.HirId,
    ) analysis.PlatformError!?FloatLiteralInfo {
        const lowered = try self.db.lower(file);
        const item_index = item.index();
        if (item_index >= lowered.lowered_items.len) return error.InvalidItemId;
        const lowered_item = lowered.lowered_items[item_index];
        const node = lowered_item.node(hir) orelse return null;
        const expr = switch (node) {
            .expr => |value| value,
            else => return null,
        };

        var text: []const u8 = undefined;
        var suffix: ?common.FloatSuffix = null;
        var is_negated = false;
        var literal_hir: common.HirId = hir;
        switch (expr.*) {
            .float_lit => |literal| {
                text = literal.text;
                suffix = literal.suffix;
            },
            .unary => |unary| {
                if (unary.op != .neg) return null;
                if (unary.operand.* != .float_lit) return null;
                text = unary.operand.float_lit.text;
                suffix = unary.operand.float_lit.suffix;
                is_negated = true;
                literal_hir = unary.operand.id();
            },
            else => return null,
        }

        const tc = try self.db.typeCheckItem(.{ .file = file, .item = item });
        var ty = tc.typeOf(hir) orelse tc.typeOf(literal_hir) orelse return null;
        const is_ideal_float = ty == analysis.TypeInterner.ideal_float_ty;
        if (is_ideal_float) {
            ty = if (suffix) |explicit| switch (explicit) {
                .f16 => analysis.TypeInterner.float16_ty,
                .f32 => analysis.TypeInterner.float32_ty,
                .f64 => analysis.TypeInterner.float64_ty,
            } else analysis.TypeInterner.float64_ty;
        }

        const type_data = self.db.types.get(ty);
        const prim: analysis.PrimKind = switch (type_data) {
            .prim => |kind| kind,
            .ideal_float => .float64,
            else => return null,
        };
        if (!prim.isFloat()) return null;
        const bounds = floatSubnormalBounds(prim) orelse return null;

        const type_view = try self.db.typeViewOf(file, ty, null);
        const status = analysis.literal.checkNumericLiteralRange(self.db.config.target, text, is_negated, ty);
        return .{
            .ty_name = if (is_ideal_float and suffix == null) "Float" else type_view.display,
            .min_subnormal = bounds.value,
            .min_subnormal_text = bounds.text,
            .underflows_to_zero = status == .float_underflow_to_zero,
        };
    }

    /// 在 `file` 的可见扩展上下文下判定 `sub <: sup`；直接调用 `analysis.subtype.isSubtype`。
    pub fn isSubtype(
        self: *const LintContext,
        file: common.FileId,
        sub: analysis.TypeId,
        sup: analysis.TypeId,
        opts: analysis.SubtypeOptions,
    ) analysis.PlatformError!bool {
        return analysis.subtype.isSubtype(self.db, file, sub, sup, opts);
    }

    /// 读取反向引用位置；直接调用 `Database.references`，返回切片由 `alloc` 分配并由调用者释放。
    pub fn referencesTo(
        self: *const LintContext,
        alloc: std.mem.Allocator,
        target: analysis.SymbolRef,
        include_decl: bool,
    ) analysis.PlatformError![]analysis.queries.Location {
        return self.db.references(alloc, target, include_decl);
    }

    /// 读取带引用性质的反向引用位置；直接调用 `Database.referencesWithKind`，返回切片由 `alloc` 分配并由调用者释放。
    pub fn referencesWithKindTo(
        self: *const LintContext,
        alloc: std.mem.Allocator,
        target: analysis.SymbolRef,
        include_decl: bool,
    ) analysis.PlatformError![]analysis.ReferenceUse {
        return self.db.referencesWithKind(alloc, target, include_decl);
    }

    /// 读取类型的无限定枚举构造器集合；返回切片由 `alloc` 分配，调用者负责释放。
    pub fn enumCtors(
        self: *const LintContext,
        alloc: std.mem.Allocator,
        file: common.FileId,
        ty: analysis.TypeId,
    ) analysis.PlatformError![]const analysis.DefId {
        _ = file;
        const type_data = self.db.types.get(ty);
        const def = switch (type_data) {
            .nominal => |nominal| nominal.def,
            else => return &.{},
        };
        const enum_def = (try self.db.enumDeclOf(def)) orelse return &.{};
        const entry = try self.db.getDef(enum_def);
        var variant_count: usize = 0;
        for (entry.members) |member| {
            const member_entry = try self.db.getDef(member);
            if (member_entry.kind == .enum_variant) variant_count += 1;
        }
        const variants = try alloc.alloc(analysis.DefId, variant_count);
        var idx: usize = 0;
        for (entry.members) |member| {
            const member_entry = try self.db.getDef(member);
            if (member_entry.kind != .enum_variant) continue;
            variants[idx] = member;
            idx += 1;
        }
        return variants;
    }

    /// 读取单个枚举构造器或 Option 变体的形状；返回值借用自数据库内部表，调用者不得释放。
    pub fn variantInfo(
        self: *const LintContext,
        def: analysis.DefId,
    ) analysis.PlatformError!?VariantInfo {
        const entry = try self.db.getDef(def);
        if (entry.kind != .enum_variant) return null;
        const ps = try self.db.packageState(def.pkg);
        var payload_ty: ?analysis.TypeId = null;
        if (ps.callable_headers.get(def.idx)) |signature| {
            if (signature.params.len == 1) payload_ty = signature.params[0].ty;
        }
        const known = self.db.types.known;
        const is_option_some = if (known.option_some) |known_def| analysis.DefId.eql(known_def, def) else false;
        const is_option_none = if (known.option_none) |known_def| analysis.DefId.eql(known_def, def) else false;
        return .{
            .def = def,
            .name = self.db.strings.get(entry.name),
            .payload_ty = payload_ty,
            .is_option_none = is_option_none,
            .is_option_some = is_option_some,
        };
    }

    /// 通过 `analysis.const_value` 与 lint 求值包装求值单个 HIR 表达式；`ConstEnv` 仅接入局部值查询，
    /// 不对普通函数或方法调用做跨函数常量折叠。
    pub fn evalExprConst(
        self: *const LintContext,
        file: common.FileId,
        item: common.ItemId,
        hir: common.HirId,
        expected_prim: ?analysis.PrimKind,
        env: *const ConstEnv,
    ) std.mem.Allocator.Error!?analysis.const_value.ConstValue {
        const lowered = self.db.lower(file) catch return null;
        if (item.index() >= lowered.lowered_items.len) return null;
        const lowered_item = lowered.lowered_items[item.index()];
        const node = lowered_item.node(hir) orelse return null;
        if (node != .expr) return null;
        return self.evalExprPtr(file, item, node.expr, expected_prim, env);
    }

    /// 在指定内存池中求值已定位的表达式指针；供 `flowView` 与 `evalExprConst` 共用。
    fn evalExprPtr(
        self: *const LintContext,
        file: common.FileId,
        item: common.ItemId,
        expr: *const common.HirExpr,
        expected_prim: ?analysis.PrimKind,
        env: ?*const ConstEnv,
    ) std.mem.Allocator.Error!?analysis.const_value.ConstValue {
        return flow_mod.const_domain.evalExprConst(self.alloc, self.db, file, item, expr, expected_prim, env);
    }

    /// 有界解释执行被调用函数体，全部返回路径得到同一精确值时返回该值。
    ///
    /// 该入口为独立的跨函数常量查询，不接入默认规则求值的调用回调；普通表达式中的
    /// 用户函数与方法调用不会自动触发它。
    pub fn callConstReturn(
        self: *const LintContext,
        def: analysis.DefId,
        args: []const analysis.const_value.ConstValue,
        env: *const ConstEnv,
    ) (analysis.PlatformError || std.mem.Allocator.Error)!?analysis.const_value.ConstValue {
        return flow_mod.const_domain.callConstReturn(self.db, self.alloc, def, args, env);
    }

    /// 按当前文件的 `LintViewKey` 与 `common.ItemId` 读取或构建 flow 视图。
    ///
    /// `file_cache` 非空时，视图与 flow 缓存表分配于对应 `FileLintState.arena`；视图键变化、
    /// `Database` 的 lint 失效通知或 lint 会话失效后旧视图失效，命中缓存时返回同一指针。
    /// `file_cache` 为空时视图分配于 `self.alloc` 且不写入缓存，调用方负责其生命周期。
    pub fn flowView(
        self: *const LintContext,
        file: common.FileId,
        item: common.ItemId,
    ) analysis.PlatformError!?*const FlowView {
        const db = self.db;
        const fs = db.file_states.get(file) orelse return error.InvalidFileId;
        const src_file = db.source.get(file) orelse return error.InvalidFileId;
        const rd = try db.resolve(file);
        const ps = try db.packageState(rd.pkg_id);
        const config_fp = self.precomputed_config_fingerprint orelse self.config.fingerprint();
        const rules_version_sum = self.precomputed_rules_version_sum orelse self.rules.versionSum(self.config);
        const current_key: LintViewKey = .{
            .file_version = src_file.version,
            .pkg_gen = ps.generation,
            .sema_generation = fs.sema_generation,
            .config_fingerprint = config_fp,
            .rules_version_sum = rules_version_sum,
        };
        const file_state: ?*FileLintState = if (self.file_cache) |cache| blk: {
            const st = try cache.getOrCreate(file);
            if (st.view_key == null or !std.meta.eql(st.view_key.?, current_key)) {
                st.reset();
                st.view_key = current_key;
            }
            break :blk st;
        } else null;

        const cache_key: FlowCacheKey = .{ .file = file, .item = item };
        if (file_state) |st| {
            if (st.flow_cache.get(cache_key)) |cached| return cached;
        }

        const lowered = try db.lower(file);
        if (item.index() >= lowered.lowered_items.len) return null;
        const lowered_item = lowered.lowered_items[item.index()];
        const tc = try db.typeCheckItem(.{ .file = file, .item = item });
        const alloc = if (file_state) |st| st.arena.allocator() else self.alloc;
        const local_ctx: LintContext = .{
            .db = db,
            .alloc = alloc,
            .config = self.config,
            .rules = self.rules,
            .directives = self.directives,
            .sink = self.sink,
        };
        var bridge: FlowEvalBridge = .{ .lint_ctx = &local_ctx, .file = file, .item = item };
        const evaluator: flow_mod.ExprEvaluator = .{
            .ctx = &bridge,
            .evalExpr = flowEvalExprCallback,
        };
        const artifacts = try flow_mod.flow.build(alloc, db, file, item, lowered_item, rd, tc, evaluator);
        const view = try alloc.create(FlowView);
        view.* = .{
            .file = file,
            .item = item,
            .cfg = artifacts.cfg,
            .def_use = artifacts.def_use,
            .const_domain = artifacts.const_domain,
            .side_effects = artifacts.side_effects,
            .callable_defs = artifacts.callable_defs,
            .local_references = artifacts.local_references,
        };
        if (file_state) |st| try st.flow_cache.put(alloc, cache_key, view);
        return view;
    }
};

/// flow 构建期表达式求值桥接上下文。
const FlowEvalBridge = struct {
    lint_ctx: *const LintContext,
    file: common.FileId,
    item: common.ItemId,
};

/// 固定点与 flow 构建阶段的表达式求值回调。
fn flowEvalExprCallback(
    raw: *anyopaque,
    expr: *const common.HirExpr,
    expected_prim: ?analysis.PrimKind,
    env: *const ConstEnv,
) std.mem.Allocator.Error!?analysis.const_value.ConstValue {
    const bridge: *FlowEvalBridge = @ptrCast(@alignCast(raw));
    return bridge.lint_ctx.evalExprPtr(bridge.file, bridge.item, expr, expected_prim, env);
}

/// 浮点类型最小正次规格化数的数值与消息文本。
const FloatSubnormalBounds = struct {
    value: f64,
    text: []const u8,
};

/// 返回 `prim` 对应的浮点最小正次规格化数；非浮点类型返回 `null`。
fn floatSubnormalBounds(prim: analysis.PrimKind) ?FloatSubnormalBounds {
    return switch (prim) {
        .float16 => .{ .value = 5.960464477539063e-8, .text = "5.960464477539063E-8" },
        .float32 => .{ .value = 1.40129846e-45, .text = "1.40129846E-45" },
        .float64 => .{ .value = 4.9406564584124654e-324, .text = "4.9406564584124654E-324" },
        else => null,
    };
}

test "filePathOf 与 LintContext.filePath 沿展开来源回溯并保留空值语义" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const origin_file = try db.addWorkspaceFile("/ctx/origin.cj", "func f(): Unit {}\n", .{});
    const synthetic = try db.source.addExpansion("let x = 1\n", .{
        .file = origin_file,
        .call_range = .{ .start = 0, .end = 1 },
        .macro_name = "M",
        .expansion_id = 0,
    }, .{});
    const unnamed = try db.addWorkspaceFile(null, "func g(): Unit {}\n", .{});
    const missing = common.FileId{ .index = 999, .generation = 0 };

    try std.testing.expectEqualStrings("/ctx/origin.cj", filePathOf(&db, origin_file).?);
    try std.testing.expectEqualStrings("/ctx/origin.cj", filePathOf(&db, synthetic).?);
    try std.testing.expect(filePathOf(&db, unnamed) == null);
    try std.testing.expect(filePathOf(&db, missing) == null);

    const config: Config = .{};
    const registry = RuleRegistry.init(&.{});
    const directives: DirectiveStore = .{};
    var out: std.ArrayListUnmanaged(common.Diagnostic) = .empty;
    var sink = Sink{ .alloc = gpa, .config = &config, .directives = &directives, .rules = &registry, .out = &out, .db = &db };
    const lint_ctx: LintContext = .{
        .db = &db,
        .alloc = gpa,
        .config = &config,
        .rules = &registry,
        .directives = &directives,
        .sink = &sink,
    };
    try std.testing.expectEqualStrings("/ctx/origin.cj", lint_ctx.filePath(synthetic).?);
    try std.testing.expect(lint_ctx.filePath(unnamed) == null);
}

test "LintContext 查询文件信息、声明、枚举构造器、浮点事实与引用" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\public enum Color {
        \\    | Red
        \\    | Blue(Int64)
        \\}
        \\
        \\public func f(): Float32 {
        \\    let x = 1e-60f32
        \\    x
        \\}
    ;
    const file = try db.addWorkspaceFile("/ctx/a.cj", src, .{});
    const config: Config = .{};
    const registry = RuleRegistry.init(&.{});
    const directives: DirectiveStore = .{};
    var out: std.ArrayListUnmanaged(common.Diagnostic) = .empty;
    var sink = Sink{
        .alloc = gpa,
        .config = &config,
        .directives = &directives,
        .rules = &registry,
        .out = &out,
        .db = &db,
    };
    const lint_ctx: LintContext = .{
        .db = &db,
        .alloc = gpa,
        .config = &config,
        .rules = &registry,
        .directives = &directives,
        .sink = &sink,
    };

    const info = (try lint_ctx.fileInfo(file)).?;
    try std.testing.expectEqual(file, info.file);
    try std.testing.expectEqual(@as(u32, 0), info.version);
    try std.testing.expect(info.is_workspace);
    try std.testing.expect(!info.is_view);
    try std.testing.expect(!info.is_macro_generated);
    try std.testing.expect(info.pkg_gen >= 1);

    const lowered = try lint_ctx.lower(file);
    try std.testing.expectEqual(@as(usize, 2), lowered.lowered_items.len);
    const rd = try lint_ctx.resolve(file);
    _ = rd;
    const tc = try lint_ctx.typeCheckItem(file, common.ItemId.fromIndex(1));
    _ = tc;
    const pkg = try db.packageOfFile(file);
    const ps = try lint_ctx.packageState(pkg);
    const color_name = try db.strings.intern("Color");
    const color_def = ps.lookupTop(color_name)[0].def;
    const color_entry = try lint_ctx.getDef(color_def);
    try std.testing.expectEqual(analysis.SymbolKind.enum_, color_entry.kind);

    const color_ty = try db.types.intern(.{ .nominal = .{ .def = color_def, .args = analysis.TypeListId.empty } });
    var ctors_arena = std.heap.ArenaAllocator.init(gpa);
    defer ctors_arena.deinit();
    const ctors = try lint_ctx.enumCtors(ctors_arena.allocator(), file, color_ty);
    try std.testing.expectEqual(@as(usize, 2), ctors.len);
    const red_info = (try lint_ctx.variantInfo(ctors[0])).?;
    try std.testing.expectEqualStrings("Red", red_info.name);
    try std.testing.expectEqual(@as(?analysis.TypeId, null), red_info.payload_ty);
    try std.testing.expect(!red_info.is_option_some and !red_info.is_option_none);
    const blue_info = (try lint_ctx.variantInfo(ctors[1])).?;
    try std.testing.expectEqualStrings("Blue", blue_info.name);
    try std.testing.expect(blue_info.payload_ty != null);

    try std.testing.expect(try lint_ctx.isSubtype(file, analysis.TypeInterner.int64_ty, analysis.TypeInterner.int64_ty, .{}));
    try std.testing.expectEqual(@as(usize, 0), lint_ctx.expansionCalls(file).len);
    _ = try lint_ctx.typeOfHir(file, common.ItemId.fromIndex(1), common.HirId.fromIndex(0));

    const func_item = common.ItemId.fromIndex(1);
    const lowered_item = lowered.lowered_items[func_item.index()];
    var found_float = false;
    for (lowered_item.nodes, 0..) |_, idx| {
        const hir = common.HirId.fromIndex(@intCast(idx));
        const node = lowered_item.node(hir) orelse continue;
        if (node != .expr) continue;
        if (node.expr.* != .float_lit) continue;
        const float_info = (try lint_ctx.floatLiteralInfo(file, func_item, hir)).?;
        try std.testing.expect(float_info.underflows_to_zero);
        try std.testing.expectEqualStrings("1.40129846E-45", float_info.min_subnormal_text);
        try std.testing.expect(std.mem.indexOf(u8, float_info.ty_name, "Float32") != null);
        found_float = true;
    }
    try std.testing.expect(found_float);

    const f_name = try db.strings.intern("f");
    const f_def = ps.lookupTop(f_name)[0].def;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const refs = try lint_ctx.referencesTo(arena.allocator(), .{ .def = f_def }, true);
    try std.testing.expect(refs.len >= 1);
}

/// 无局部常量的空求值环境回调。
const EmptyConstEnv = struct {
    /// 不提供任何局部常量。
    fn lookup(_: *anyopaque, _: []const u8) ?analysis.const_value.ConstValue {
        return null;
    }
};

/// 单条局部常量绑定。
const TestLocalConst = struct {
    name: []const u8,
    value: analysis.const_value.ConstValue,
};

/// 固定局部常量表的环境回调上下文。
const LocalConstEnv = struct {
    values: []const TestLocalConst,

    /// 按名称查询测试局部常量。
    fn lookup(ptr: *anyopaque, name: []const u8) ?analysis.const_value.ConstValue {
        const self: *LocalConstEnv = @ptrCast(@alignCast(ptr));
        for (self.values) |item| {
            if (std.mem.eql(u8, item.name, name)) return item.value;
        }
        return null;
    }
};

/// 在 `lowered_item` 中按起始字节位置查找覆盖区间最宽的表达式节点。
fn findExprAtStart(lowered_item: frontend.LoweredItem, start: u32) ?*const common.HirExpr {
    var best: ?*const common.HirExpr = null;
    for (lowered_item.exprs) |expr| {
        const range = expr.range();
        if (range.start != start) continue;
        if (best) |current| {
            if (range.end > current.range().end) best = expr;
        } else {
            best = expr;
        }
    }
    return best;
}

/// 按名称从包状态取得顶层声明标识；未找到返回 `null`。
fn topDefByName(db: *analysis.Database, ps: *const analysis.PackageState, name: []const u8) ?analysis.DefId {
    const name_id = db.strings.intern(name) catch return null;
    const exports = ps.lookupTop(name_id);
    return if (exports.len == 1) exports[0].def else null;
}

test "LintContext.evalExprConst 求值算术、包常量与局部环境" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\let G = 1 + 2
        \\func calc(): Int64 {
        \\    let x = 7
        \\    x + G
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/eval.cj", src, .{});
    const item = common.ItemId.fromIndex(1);
    const lowered = try db.lower(file);
    const start: u32 = @intCast(std.mem.indexOf(u8, src, "x + G").?);
    const expr = findExprAtStart(lowered.lowered_items[item.index()], start) orelse return error.TestUnexpectedResult;
    const config: Config = .{};
    const registry = RuleRegistry.init(&.{});
    const directives: DirectiveStore = .{};
    var out: std.ArrayListUnmanaged(common.Diagnostic) = .empty;
    var sink = Sink{ .alloc = gpa, .config = &config, .directives = &directives, .rules = &registry, .out = &out, .db = &db };
    const lint_ctx: LintContext = .{ .db = &db, .alloc = gpa, .config = &config, .rules = &registry, .directives = &directives, .sink = &sink };

    const locals = [_]TestLocalConst{.{
        .name = "x",
        .value = .{ .int = analysis.const_value.IntValue.fromI128(7, .int64, .default, db.config.target) },
    }};
    var local_ctx = LocalConstEnv{ .values = &locals };
    const env: ConstEnv = .{ .ptr = &local_ctx, .lookupLocal = LocalConstEnv.lookup };
    const value = (try lint_ctx.evalExprConst(file, item, expr.id(), null, &env)).?;
    try std.testing.expectEqual(@as(i128, 10), value.int.toI128(db.config.target));

    var empty_ctx: u8 = 0;
    const empty_env: ConstEnv = .{ .ptr = &empty_ctx, .lookupLocal = EmptyConstEnv.lookup };
    const simple_src = "func one(): Int64 { 1 + 2 * 3 }\n";
    const simple_file = try db.addWorkspaceFile("/flow/simple.cj", simple_src, .{});
    const simple_lowered = try db.lower(simple_file);
    const simple_start: u32 = @intCast(std.mem.indexOf(u8, simple_src, "1 + 2").?);
    const simple_expr = findExprAtStart(simple_lowered.lowered_items[0], simple_start) orelse return error.TestUnexpectedResult;
    const simple_value = (try lint_ctx.evalExprConst(simple_file, common.ItemId.fromIndex(0), simple_expr.id(), null, &empty_env)).?;
    try std.testing.expectEqual(@as(i128, 7), simple_value.int.toI128(db.config.target));
}

test "LintContext.callConstReturn 跨函数常量返回、分支汇合与豁免" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func alwaysTrue(): Bool { true }
        \\func sameReturns(x: Bool): Bool {
        \\    if (x) { return true } else { return true }
        \\}
        \\func diffReturns(x: Bool): Bool {
        \\    if (x) { return true } else { return false }
        \\}
        \\var g = 1
        \\func mutates(): Bool {
        \\    g = 2
        \\    true
        \\}
        \\func sameUnknown(): Bool {
        \\    if (mutates()) { return true } else { return true }
        \\}
        \\func diffUnknown(): Bool {
        \\    if (mutates()) { return true } else { return false }
        \\}
        \\func withDefault(x!: Int64 = 1): Bool { true }
        \\func generic<T>(x: T): Bool { true }
        \\func rec(n: Int64): Bool {
        \\    if (n > 0) { return rec(n - 1) } else { return true }
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/calls.cj", src, .{});
    const pkg = try db.packageOfFile(file);
    const ps = try db.packageState(pkg);
    const config: Config = .{};
    const registry = RuleRegistry.init(&.{});
    const directives: DirectiveStore = .{};
    var out: std.ArrayListUnmanaged(common.Diagnostic) = .empty;
    var sink = Sink{ .alloc = gpa, .config = &config, .directives = &directives, .rules = &registry, .out = &out, .db = &db };
    const lint_ctx: LintContext = .{ .db = &db, .alloc = gpa, .config = &config, .rules = &registry, .directives = &directives, .sink = &sink };
    var empty_ctx: u8 = 0;
    const env: ConstEnv = .{ .ptr = &empty_ctx, .lookupLocal = EmptyConstEnv.lookup };

    const true_arg = [_]analysis.const_value.ConstValue{.{ .bool_ = true }};
    const false_arg = [_]analysis.const_value.ConstValue{.{ .bool_ = false }};
    const int_arg = [_]analysis.const_value.ConstValue{.{ .int = analysis.const_value.IntValue.fromI128(3, .int64, .default, db.config.target) }};

    const always_def = topDefByName(&db, ps, "alwaysTrue").?;
    const always_val = (try lint_ctx.callConstReturn(always_def, &.{}, &env)).?;
    try std.testing.expect(always_val.bool_);

    const same_def = topDefByName(&db, ps, "sameReturns").?;
    try std.testing.expect((try lint_ctx.callConstReturn(same_def, &true_arg, &env)).?.bool_);
    try std.testing.expect((try lint_ctx.callConstReturn(same_def, &false_arg, &env)).?.bool_);

    const diff_def = topDefByName(&db, ps, "diffReturns").?;
    try std.testing.expect((try lint_ctx.callConstReturn(diff_def, &true_arg, &env)).?.bool_);
    try std.testing.expect(!(try lint_ctx.callConstReturn(diff_def, &false_arg, &env)).?.bool_);

    const mutates_def = topDefByName(&db, ps, "mutates").?;
    try std.testing.expectEqual(@as(?analysis.const_value.ConstValue, null), try lint_ctx.callConstReturn(mutates_def, &.{}, &env));

    const same_unknown_def = topDefByName(&db, ps, "sameUnknown").?;
    try std.testing.expect((try lint_ctx.callConstReturn(same_unknown_def, &.{}, &env)).?.bool_);
    const diff_unknown_def = topDefByName(&db, ps, "diffUnknown").?;
    try std.testing.expectEqual(@as(?analysis.const_value.ConstValue, null), try lint_ctx.callConstReturn(diff_unknown_def, &.{}, &env));

    const default_def = topDefByName(&db, ps, "withDefault").?;
    try std.testing.expectEqual(@as(?analysis.const_value.ConstValue, null), try lint_ctx.callConstReturn(default_def, &.{}, &env));
    const generic_def = topDefByName(&db, ps, "generic").?;
    try std.testing.expectEqual(@as(?analysis.const_value.ConstValue, null), try lint_ctx.callConstReturn(generic_def, &int_arg, &env));
    const rec_def = topDefByName(&db, ps, "rec").?;
    try std.testing.expectEqual(@as(?analysis.const_value.ConstValue, null), try lint_ctx.callConstReturn(rec_def, &int_arg, &env));
}

test "LintContext.evalExprConst 求值 Option 空合并、常量模式匹配与 is 判定" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const core_src =
        \\package std.core
        \\public interface Any {}
        \\public open class Object <: Any {}
        \\public enum Option<T> {
        \\    Some(T)
        \\    | None
        \\}
    ;
    _ = try db.addWorkspaceFile("/std/core/core.cj", core_src, .{});
    const src =
        \\package app
        \\import std.core.*
        \\func someCoalesce(): Int64 { Some(1) ?? 2 }
        \\func noneCoalesce(): Int64 { None ?? 2 }
        \\func matchConst(x: Int64): Int64 {
        \\    match (x) {
        \\        case 1 => 10
        \\        case _ => 20
        \\    }
        \\}
        \\func isCheck(): Bool { 1 is Int64 }
        \\func matchBind(): Int64 {
        \\    match (Some(1)) {
        \\        case Some(v) => v
        \\        case None => 0
        \\    }
        \\}
        \\func ifLet(): Int64 {
        \\    if (let Some(v) <- Some(2)) { v } else { 0 }
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/option.cj", src, .{});
    const lowered = try db.lower(file);
    var eval_arena = std.heap.ArenaAllocator.init(gpa);
    defer eval_arena.deinit();
    const config: Config = .{};
    const registry = RuleRegistry.init(&.{});
    const directives: DirectiveStore = .{};
    var out: std.ArrayListUnmanaged(common.Diagnostic) = .empty;
    var sink = Sink{ .alloc = gpa, .config = &config, .directives = &directives, .rules = &registry, .out = &out, .db = &db };
    const lint_ctx: LintContext = .{ .db = &db, .alloc = eval_arena.allocator(), .config = &config, .rules = &registry, .directives = &directives, .sink = &sink };

    const some_start: u32 = @intCast(std.mem.indexOf(u8, src, "Some(1)").?);
    const some_expr = findExprAtStart(lowered.lowered_items[0], some_start) orelse return error.TestUnexpectedResult;
    var empty_ctx: u8 = 0;
    const empty_env: ConstEnv = .{ .ptr = &empty_ctx, .lookupLocal = EmptyConstEnv.lookup };
    try std.testing.expectEqual(@as(?analysis.const_value.ConstValue, null), try lint_ctx.evalExprConst(file, common.ItemId.fromIndex(0), some_expr.id(), null, &empty_env));

    const none_start: u32 = @intCast(std.mem.indexOf(u8, src, "None ?? 2").?);
    const none_expr = findExprAtStart(lowered.lowered_items[1], none_start) orelse return error.TestUnexpectedResult;
    const none_val = (try lint_ctx.evalExprConst(file, common.ItemId.fromIndex(1), none_expr.id(), null, &empty_env)).?;
    try std.testing.expectEqual(@as(i128, 2), none_val.int.toI128(db.config.target));

    const match_start: u32 = @intCast(std.mem.indexOf(u8, src, "match (x)").?);
    const match_expr = findExprAtStart(lowered.lowered_items[2], match_start) orelse return error.TestUnexpectedResult;
    const locals_one = [_]TestLocalConst{.{
        .name = "x",
        .value = .{ .int = analysis.const_value.IntValue.fromI128(1, .int64, .default, db.config.target) },
    }};
    var local_ctx_one = LocalConstEnv{ .values = &locals_one };
    const env_one: ConstEnv = .{ .ptr = &local_ctx_one, .lookupLocal = LocalConstEnv.lookup };
    const match_one = (try lint_ctx.evalExprConst(file, common.ItemId.fromIndex(2), match_expr.id(), null, &env_one)).?;
    try std.testing.expectEqual(@as(i128, 10), match_one.int.toI128(db.config.target));
    const locals_two = [_]TestLocalConst{.{
        .name = "x",
        .value = .{ .int = analysis.const_value.IntValue.fromI128(2, .int64, .default, db.config.target) },
    }};
    var local_ctx_two = LocalConstEnv{ .values = &locals_two };
    const env_two: ConstEnv = .{ .ptr = &local_ctx_two, .lookupLocal = LocalConstEnv.lookup };
    const match_two = (try lint_ctx.evalExprConst(file, common.ItemId.fromIndex(2), match_expr.id(), null, &env_two)).?;
    try std.testing.expectEqual(@as(i128, 20), match_two.int.toI128(db.config.target));

    const is_start: u32 = @intCast(std.mem.indexOf(u8, src, "1 is Int64").?);
    const is_expr = findExprAtStart(lowered.lowered_items[3], is_start) orelse return error.TestUnexpectedResult;
    const is_val = (try lint_ctx.evalExprConst(file, common.ItemId.fromIndex(3), is_expr.id(), null, &empty_env)).?;
    try std.testing.expect(is_val.bool_);

    const match_bind_start: u32 = @intCast(std.mem.indexOf(u8, src, "match (Some(1))").?);
    const match_bind_expr = findExprAtStart(lowered.lowered_items[4], match_bind_start) orelse return error.TestUnexpectedResult;
    const match_bind_val = (try lint_ctx.evalExprConst(file, common.ItemId.fromIndex(4), match_bind_expr.id(), null, &empty_env)).?;
    try std.testing.expectEqual(@as(i128, 1), match_bind_val.int.toI128(db.config.target));

    const if_let_start: u32 = @intCast(std.mem.indexOf(u8, src, "if (let Some(v)").?);
    const if_let_expr = findExprAtStart(lowered.lowered_items[5], if_let_start) orelse return error.TestUnexpectedResult;
    const if_let_val = (try lint_ctx.evalExprConst(file, common.ItemId.fromIndex(5), if_let_expr.id(), null, &empty_env)).?;
    try std.testing.expectEqual(@as(i128, 2), if_let_val.int.toI128(db.config.target));
}

test "LintContext.flowView 构建视图、缓存命中与更新失效后重建" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func f(flag: Bool): Int64 {
        \\    let y = 1 + 2
        \\    if (true) {
        \\        return y
        \\    } else {
        \\        return 0
        \\    }
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/view.cj", src, .{});
    const config: Config = .{};
    const registry = RuleRegistry.init(&.{});
    const directives: DirectiveStore = .{};
    var out: std.ArrayListUnmanaged(common.Diagnostic) = .empty;
    var sink = Sink{ .alloc = gpa, .config = &config, .directives = &directives, .rules = &registry, .out = &out, .db = &db };
    var file_cache = FileLintCache.init(gpa);
    defer file_cache.deinit();
    const lint_ctx: LintContext = .{
        .db = &db,
        .alloc = gpa,
        .config = &config,
        .rules = &registry,
        .directives = &directives,
        .sink = &sink,
        .file_cache = &file_cache,
    };
    const item = common.ItemId.fromIndex(0);
    const view = (try lint_ctx.flowView(file, item)).?;
    try std.testing.expect(view.cfg != null);
    try std.testing.expect(view.def_use != null);
    try std.testing.expect(view.const_domain != null);
    try std.testing.expect(view.side_effects != null);
    try std.testing.expect(view.cfg.?.graphs.len == 1);
    try std.testing.expect(view.cfg.?.branches.len >= 1);
    try std.testing.expect(view.local_references.len > 0);

    var found_if = false;
    for (view.cfg.?.branches, 0..) |branch, idx| {
        if (branch.kind != .if_branch) continue;
        found_if = true;
        const decision = view.const_domain.?.branchDecision(@intCast(idx)).?;
        try std.testing.expect(decision.known);
        try std.testing.expect(decision.bool_result.?);
        if (branch.else_block) |else_id| {
            try std.testing.expect(!view.const_domain.?.isBlockReachable(else_id));
        }
    }
    try std.testing.expect(found_if);

    const cached = (try lint_ctx.flowView(file, item)).?;
    try std.testing.expectEqual(@as(*const FlowView, view), cached);

    const edit_start: u32 = @intCast(std.mem.indexOf(u8, src, "1 + 2").?);
    try db.updateFile(file, &.{.{
        .range = .{ .start = edit_start, .end = edit_start + 5 },
        .new_text = "1 + 3",
    }});
    const rebuilt = (try lint_ctx.flowView(file, item)).?;
    try std.testing.expect(rebuilt != view);
    const state = file_cache.get(file) orelse return error.MissingFileState;
    try std.testing.expectEqual(@as(usize, 1), state.flow_cache.count());
}

test "tokensOf 与 LintContext.tokens 返回借用切片并保留缺失语义" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src = "func f(): Unit {}\n";
    const file = try db.addWorkspaceFile("/context/tokens.cj", src, .{});

    const tokens = try tokensOf(&db, file);
    try std.testing.expect(tokens.len > 0);
    try std.testing.expectEqual(common.TokenTag.end, tokens[tokens.len - 1].tag);
    const fs = db.file_states.get(file) orelse return error.MissingFileState;
    try std.testing.expectEqual(fs.tokens.ptr, tokens.ptr);
    try std.testing.expectEqual(fs.tokens.len, tokens.len);
    try std.testing.expectEqual(@as(usize, 0), expansionCallsOf(&db, file).len);

    var config: Config = .{};
    var registry = RuleRegistry.init(registry_mod.builtinRules());
    var directives: DirectiveStore = .{};
    var out: std.ArrayListUnmanaged(common.Diagnostic) = .empty;
    defer out.deinit(gpa);
    var sink = Sink{
        .alloc = gpa,
        .config = &config,
        .directives = &directives,
        .rules = &registry,
        .out = &out,
        .db = &db,
    };
    const lint_ctx: LintContext = .{
        .db = &db,
        .alloc = gpa,
        .config = &config,
        .rules = &registry,
        .directives = &directives,
        .sink = &sink,
    };
    const method_tokens = try lint_ctx.tokens(file);
    try std.testing.expectEqual(tokens.ptr, method_tokens.ptr);
    try std.testing.expectEqual(tokens.len, method_tokens.len);
    try std.testing.expectEqual(@as(usize, 0), lint_ctx.expansionCalls(file).len);

    const missing = common.FileId{ .index = 9999, .generation = 0 };
    try std.testing.expectError(error.InvalidFileId, tokensOf(&db, missing));
    try std.testing.expectError(error.InvalidFileId, lint_ctx.tokens(missing));
}
