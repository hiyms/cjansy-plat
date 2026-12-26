// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! lint 会话：持有文件级与包级 lint 缓存、按包调度 `.decl` 至 `.flow` 阶段规则，
//! 并向 `analysis.Database` 挂载前端钩子、诊断查询、快速修复与缓存失效桥接。
//!
//! 未调用 `attach` 时数据库视为未启用 lint；`Session` 的生命周期必须覆盖其挂载期间与
//! `Database` 的使用期，且应在 `Database.deinit` 之前调用 `Session.deinit`（`deinit` 会先解除桥接）。

const std = @import("std");
const common = @import("common");
const frontend = @import("frontend");
const analysis = @import("analysis");
const api_mod = @import("api.zig");
const config_mod = @import("config.zig");
const context_mod = @import("context.zig");
const directive_mod = @import("directive.zig");
const fix_api_mod = @import("fix/api.zig");
const hook_mod = @import("hook.zig");
const registry_mod = @import("registry.zig");
const runner_mod = @import("runner.zig");
const sink_mod = @import("sink.zig");

const Config = config_mod.Config;
const Database = analysis.Database;
const FileId = common.FileId;
const PackageId = analysis.PackageId;
const PackageLintCache = api_mod.PackageLintCache;
const PackageState = analysis.PackageState;
const PlatformError = analysis.PlatformError;
const RuleFailure = api_mod.RuleFailure;
const RuleRegistry = registry_mod.RuleRegistry;
const Sink = sink_mod.Sink;

/// 单个包的 lint 汇总缓存状态：专用 arena、缓存指针与包级诊断/失败记录。
pub const PackageLintState = struct {
    arena: std.heap.ArenaAllocator,
    cache: ?*const PackageLintCache = null,

    /// 以 `gpa` 初始化空包级缓存状态。`arena` 只承载包级 lint 缓存、包级诊断与规则失败记录。
    pub fn init(gpa: std.mem.Allocator) PackageLintState {
        return .{ .arena = .init(gpa) };
    }

    /// 释放包级缓存专用 arena。
    pub fn deinit(self: *PackageLintState) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// 重置包级缓存专用 arena 并清空缓存指针；保留 arena 容量供下次缓存复用。
    pub fn reset(self: *PackageLintState) void {
        self.cache = null;
        _ = self.arena.reset(.retain_capacity);
    }
};

/// 解析阶段文件级 lint 钩子的临时状态；由调用方提供 arena 分配，仅在一次 `Database.parse` 内有效。
const ParseHookState = struct {
    directives: directive_mod.DirectiveStore = .{},
    registry: RuleRegistry = undefined,
    sink: Sink = undefined,
};

/// 单个 `Database` 的 lint 会话；显式挂载后生效，未挂载即不启用 lint。
pub const Session = struct {
    gpa: std.mem.Allocator,
    db: *Database,
    config: Config,
    file_cache: context_mod.FileLintCache,
    packages: std.AutoHashMapUnmanaged(PackageId, *PackageLintState) = .empty,
    attached: bool = false,

    /// 在目标数据库上创建未挂载的 lint 会话；`config` 整体复制并借用其中的文本切片与规则表。
    ///
    /// 调用方须保证 `config` 引用的切片在会话生命周期内有效；需要启用 lint 时调用 `attach`。
    pub fn init(gpa: std.mem.Allocator, db: *Database, config: Config) Session {
        return .{
            .gpa = gpa,
            .db = db,
            .config = config,
            .file_cache = context_mod.FileLintCache.init(gpa),
        };
    }

    /// 解除桥接（若当前挂载点指向本会话）、释放全部包级与文件级 lint 缓存。
    ///
    /// 必须在 `Database.deinit` 之前调用；重复调用安全。
    pub fn deinit(self: *Session) void {
        self.detach();
        self.clearPackageStates();
        self.packages.deinit(self.gpa);
        self.file_cache.deinit();
        self.* = undefined;
    }

    /// 销毁并移除全部包级 lint 状态条目，保留 `packages` 哈希表容量。
    fn clearPackageStates(self: *Session) void {
        var it = self.packages.valueIterator();
        while (it.next()) |state| {
            state.*.deinit();
            self.gpa.destroy(state.*);
        }
        self.packages.clearRetainingCapacity();
    }

    /// 移除并销毁指定包的 lint 状态条目；条目不存在时静默返回。
    fn dropPackageState(self: *Session, pkg: PackageId) void {
        if (self.packages.fetchRemove(pkg)) |kv| {
            kv.value.deinit();
            self.gpa.destroy(kv.value);
        }
    }

    /// 将本会话的桥接回调挂载到所属 `Database`；挂载后解析钩子、lint 诊断与修复转发生效。
    pub fn attach(self: *Session) void {
        self.db.lint_bridge = .{
            .ctx = @ptrCast(self),
            .parseHook = parseHookCallback,
            .fileDiagnostics = fileDiagnosticsCallback,
            .quickFix = quickFixCallback,
            .invalidateFile = invalidateFileCallback,
            .forgetFile = forgetFileCallback,
            .invalidatePackage = invalidatePackageCallback,
            .invalidateAll = invalidateAllCallback,
        };
        self.attached = true;
    }

    /// 若所属 `Database` 当前挂载的是本会话，则清除桥接。重复调用安全。
    pub fn detach(self: *Session) void {
        if (!self.attached) return;
        if (self.db.lint_bridge) |bridge| {
            if (bridge.ctx == @as(*anyopaque, @ptrCast(self))) self.db.lint_bridge = null;
        }
        self.attached = false;
    }

    /// 取得文件级 lint 缓存状态；文件尚未创建缓存时返回 `null`。
    pub fn fileState(self: *const Session, file: FileId) ?*context_mod.FileLintState {
        return self.file_cache.get(file);
    }

    /// 返回单文件 lint 诊断，必要时触发其所属包的完整 lint 调度。
    ///
    /// 返回切片借用自会话文件缓存，在文件缓存失效（源码编辑、文件移除、包缓存未命中重置、
    /// 语义失效、`gcTypes` 或会话 `deinit`）之前有效；调用方不得释放。
    pub fn fileDiagnostics(self: *Session, file: FileId) PlatformError![]const common.Diagnostic {
        return self.fileDiagnosticsFor(self.db, file);
    }

    /// 运行包级 lint 阶段调度（`.decl` 至 `.flow`）并缓存文件级与包级结果。
    ///
    /// 命中条件比较当前文件的 `LintViewKey` 与包级缓存的世代、配置指纹、规则版本和与包标识；
    /// 命中时直接返回既有缓存指针。未命中时重置包级专用缓存 arena 与包内各文件的 lint 缓存，
    /// 以临时内存池构造单个 `Sink`，按阶段顺序遍历包内工作区文件、宏展开合成源与全部顶层项
    /// 执行 `typeCheckItem` 与规则回调（规则表只展开一次并跨阶段复用）；包级诊断、规则失败记录
    /// 与 `PackageLintCache` 深拷贝进包级专用 arena，文件级诊断深拷贝进各文件 lint arena。
    /// 未启用（`config.enabled == false`）时仍在包级 arena 中建立空缓存，并为同包全部文件
    /// 写入空诊断与一致的 `view_key`，使启用与禁用路径的文件状态语义一致。
    ///
    /// 返回指针借用自该包专用 lint 缓存 arena：同一包后续命中缓存时保持同一指针，切换同包
    /// 不同文件不会重置该指针；以下事件发生时 arena 被 reset，指针立即失效：本包缓存未命中
    /// （文件版本、包世代、`sema_generation`、配置指纹或规则版本和变化）、源文件编辑/移除、
    /// 包结构重建、`purgeTransitiveInferredCaches`、`gcTypes`、`Database.deinit` 或会话 `deinit`。
    pub fn lintPackage(self: *Session, file: FileId) PlatformError!*const PackageLintCache {
        return self.lintPackageFor(self.db, file);
    }

    /// 取得或创建指定包的 lint 缓存状态。
    fn getOrCreatePackageState(self: *Session, pkg: PackageId) PlatformError!*PackageLintState {
        if (self.packages.get(pkg)) |state| return state;
        const state = try self.gpa.create(PackageLintState);
        errdefer self.gpa.destroy(state);
        state.* = PackageLintState.init(self.gpa);
        errdefer state.deinit();
        try self.packages.put(self.gpa, pkg, state);
        return state;
    }

    /// 取得单文件 lint 诊断（必要时运行包级 lint）的内部实现。
    fn fileDiagnosticsFor(self: *Session, db: *Database, file: FileId) PlatformError![]const common.Diagnostic {
        _ = try self.lintPackageFor(db, file);
        const state = self.file_cache.get(file) orelse return &.{};
        return state.diagnostics;
    }

    /// 按阶段调度单个包并写入包级与文件级缓存；语义与失效时机见 `lintPackage`。
    fn lintPackageFor(self: *Session, db: *Database, file: FileId) PlatformError!*const PackageLintCache {
        const rd = try db.resolve(file);
        const pkg = rd.pkg_id;
        const ps: *const PackageState = try db.packageState(pkg);
        const fs = db.file_states.get(file) orelse return error.InvalidFileId;
        const src_file = db.source.get(file) orelse return error.InvalidFileId;

        const config_fp = self.config.fingerprint();
        const builtin_registry = RuleRegistry.init(registry_mod.builtinRules());
        const rules_version_sum = builtin_registry.versionSum(&self.config);
        const current_key: context_mod.LintViewKey = .{
            .file_version = src_file.version,
            .pkg_gen = ps.generation,
            .sema_generation = fs.sema_generation,
            .config_fingerprint = config_fp,
            .rules_version_sum = rules_version_sum,
        };

        const pkg_state = try self.getOrCreatePackageState(pkg);
        if (pkg_state.cache) |cache| {
            if (cache.pkg_gen == ps.generation and cache.config_fingerprint == config_fp and
                cache.rules_version_sum == rules_version_sum and cache.pkg == pkg)
            {
                const file_state = try self.file_cache.getOrCreate(file);
                if (file_state.view_key) |stored| {
                    if (std.meta.eql(stored, current_key)) return cache;
                }
            }
        }

        // 缓存未命中：重置包级专用缓存 arena，并清空包内各相关文件的 lint 诊断、视图缓存与 arena。
        pkg_state.reset();
        self.file_cache.resetFile(file);
        var workspace_files: std.ArrayListUnmanaged(FileId) = .empty;
        defer workspace_files.deinit(self.gpa);
        for (ps.files) |fid| {
            const fsrc = db.source.get(fid) orelse continue;
            if (fsrc.kind != .workspace and fsrc.kind != .expansion) continue;
            if (!common.FileId.eql(fid, file)) self.file_cache.resetFile(fid);
            try workspace_files.append(self.gpa, fid);
        }

        // 会话临时内存池覆盖整个阶段调度与结果克隆过程；`lint_out` / `lint_failures` 的底层内存
        // 由 `session_alloc` 持有，必须在克隆进包级/文件级 arena 之后再释放。
        var session_arena = std.heap.ArenaAllocator.init(self.gpa);
        defer session_arena.deinit();
        const session_alloc = session_arena.allocator();
        var lint_out: std.ArrayListUnmanaged(common.Diagnostic) = .empty;
        var lint_failures: std.ArrayListUnmanaged(RuleFailure) = .empty;
        if (self.config.enabled) {
            var lint_registry = builtin_registry;
            const all_rules = lint_registry.allRules(self.gpa) catch |err| return mapLintError(err);
            defer self.gpa.free(all_rules);
            const lint_directives: directive_mod.DirectiveStore = .{};
            var lint_sink: Sink = .{
                .alloc = session_alloc,
                .config = &self.config,
                .directives = &lint_directives,
                .rules = &lint_registry,
                .out = &lint_out,
                .failures = &lint_failures,
                .db = db,
            };
            var lint_ctx: context_mod.LintContext = .{
                .db = db,
                .alloc = session_alloc,
                .config = &self.config,
                .rules = &lint_registry,
                .directives = &lint_directives,
                .sink = &lint_sink,
                .file_cache = &self.file_cache,
                .precomputed_config_fingerprint = config_fp,
                .precomputed_rules_version_sum = rules_version_sum,
            };

            for (workspace_files.items) |fid| {
                const fsrc = db.source.get(fid) orelse continue;
                const lowered = try db.lower(fid);
                const pctx: runner_mod.PhaseContext = .{
                    .lint_ctx = &lint_ctx,
                    .rules = &lint_registry,
                    .config = &self.config,
                    .directives = &lint_directives,
                    .file = fid,
                    .version = fsrc.version,
                    .source_text = fsrc.content(),
                    .line_index = &fsrc.line_index,
                    .hir = lowered,
                };
                runner_mod.runPhaseWithRules(session_alloc, .decl, &pctx, all_rules, &lint_sink) catch |err| return mapLintError(err);
            }

            for (workspace_files.items) |fid| {
                const fsrc = db.source.get(fid) orelse continue;
                const rd_file = try db.resolve(fid);
                const pctx: runner_mod.PhaseContext = .{
                    .lint_ctx = &lint_ctx,
                    .rules = &lint_registry,
                    .config = &self.config,
                    .directives = &lint_directives,
                    .file = fid,
                    .version = fsrc.version,
                    .source_text = fsrc.content(),
                    .line_index = &fsrc.line_index,
                    .resolve = rd_file,
                };
                runner_mod.runPhaseWithRules(session_alloc, .resolve, &pctx, all_rules, &lint_sink) catch |err| return mapLintError(err);
            }

            for (workspace_files.items) |fid| {
                const fsrc = db.source.get(fid) orelse continue;
                const fstate = db.file_states.get(fid) orelse continue;
                const pctx: runner_mod.PhaseContext = .{
                    .lint_ctx = &lint_ctx,
                    .rules = &lint_registry,
                    .config = &self.config,
                    .directives = &lint_directives,
                    .file = fid,
                    .version = fsrc.version,
                    .source_text = fsrc.content(),
                    .line_index = &fsrc.line_index,
                    .expansion = fstate.macro_calls,
                };
                runner_mod.runPhaseWithRules(session_alloc, .expand, &pctx, all_rules, &lint_sink) catch |err| return mapLintError(err);
            }

            for (workspace_files.items) |fid| {
                const lowered = try db.lower(fid);
                const item_count = lowered.lowered_items.len;
                for (0..item_count) |i| {
                    const item = common.ItemId.fromIndex(@intCast(i));
                    const tc = try db.typeCheckItem(.{ .file = fid, .item = item });
                    const fsrc = db.source.get(fid) orelse continue;
                    const pctx: runner_mod.PhaseContext = .{
                        .lint_ctx = &lint_ctx,
                        .rules = &lint_registry,
                        .config = &self.config,
                        .directives = &lint_directives,
                        .file = fid,
                        .version = fsrc.version,
                        .item = item,
                        .source_text = fsrc.content(),
                        .line_index = &fsrc.line_index,
                        .item_typeck = tc,
                    };
                    runner_mod.runPhaseWithRules(session_alloc, .typeck, &pctx, all_rules, &lint_sink) catch |err| return mapLintError(err);
                }
            }

            const ps_final: *const PackageState = try db.packageState(pkg);
            for (workspace_files.items) |fid| {
                const fsrc = db.source.get(fid) orelse continue;
                const pctx: runner_mod.PhaseContext = .{
                    .lint_ctx = &lint_ctx,
                    .rules = &lint_registry,
                    .config = &self.config,
                    .directives = &lint_directives,
                    .file = fid,
                    .version = fsrc.version,
                    .source_text = fsrc.content(),
                    .line_index = &fsrc.line_index,
                    .package = ps_final,
                };
                runner_mod.runPhaseWithRules(session_alloc, .package, &pctx, all_rules, &lint_sink) catch |err| return mapLintError(err);
            }

            for (workspace_files.items) |fid| {
                const fsrc = db.source.get(fid) orelse continue;
                const lowered = try db.lower(fid);
                for (0..lowered.lowered_items.len) |i| {
                    const item = common.ItemId.fromIndex(@intCast(i));
                    const view_opt = try lint_ctx.flowView(fid, item);
                    const view = view_opt orelse continue;
                    const pctx: runner_mod.PhaseContext = .{
                        .lint_ctx = &lint_ctx,
                        .rules = &lint_registry,
                        .config = &self.config,
                        .directives = &lint_directives,
                        .file = fid,
                        .version = fsrc.version,
                        .item = item,
                        .source_text = fsrc.content(),
                        .line_index = &fsrc.line_index,
                        .hir = lowered,
                        .flow = view,
                    };
                    runner_mod.runPhaseWithRules(session_alloc, .flow, &pctx, all_rules, &lint_sink) catch |err| return mapLintError(err);
                }
            }
        }

        const ps_final: *const PackageState = try db.packageState(pkg);
        const pkg_alloc = pkg_state.arena.allocator();
        const pkg_diags = try cloneLintDiagnostics(pkg_alloc, lint_out.items);
        const pkg_failures = try cloneRuleFailures(pkg_alloc, lint_failures.items);
        const cache = try pkg_alloc.create(PackageLintCache);
        cache.* = .{
            .pkg_gen = ps_final.generation,
            .config_fingerprint = config_fp,
            .rules_version_sum = rules_version_sum,
            .pkg = pkg,
            .diagnostics = pkg_diags,
            .failures = pkg_failures,
        };
        pkg_state.cache = cache;

        for (workspace_files.items) |fid| {
            const fstate = db.file_states.get(fid) orelse continue;
            const fsrc = db.source.get(fid) orelse continue;
            const state = try self.file_cache.getOrCreate(fid);
            try storeFileDiagnostics(state, lint_out.items, fid);
            state.view_key = .{
                .file_version = fsrc.version,
                .pkg_gen = ps_final.generation,
                .sema_generation = fstate.sema_generation,
                .config_fingerprint = config_fp,
                .rules_version_sum = rules_version_sum,
            };
        }

        if (!containsFile(workspace_files.items, file)) {
            const state = try self.file_cache.getOrCreate(file);
            try storeFileDiagnostics(state, lint_out.items, file);
            const fs_final = db.file_states.get(file) orelse return error.InvalidFileId;
            state.view_key = .{
                .file_version = src_file.version,
                .pkg_gen = ps_final.generation,
                .sema_generation = fs_final.sema_generation,
                .config_fingerprint = config_fp,
                .rules_version_sum = rules_version_sum,
            };
        }

        return cache;
    }

    /// 解析阶段桥接回调：在提供的 arena 中构造临时 `Sink` 并返回前端 lint 钩子。
    fn parseHookCallback(
        ctx: *anyopaque,
        db: *Database,
        file: FileId,
        alloc: std.mem.Allocator,
        out: *std.ArrayListUnmanaged(common.Diagnostic),
    ) PlatformError!?frontend.LintHook {
        _ = file;
        const self: *Session = @ptrCast(@alignCast(ctx));
        if (!self.config.enabled) return null;
        const state = try alloc.create(ParseHookState);
        state.* = .{
            .directives = .{},
            .registry = RuleRegistry.init(registry_mod.builtinRules()),
            .sink = undefined,
        };
        state.sink = .{
            .alloc = alloc,
            .config = &self.config,
            .directives = &state.directives,
            .rules = &state.registry,
            .out = out,
            .db = db,
        };
        return hook_mod.fromSink(&state.sink);
    }

    /// 单文件诊断查询桥接回调。
    fn fileDiagnosticsCallback(ctx: *anyopaque, db: *Database, file: FileId) PlatformError![]const common.Diagnostic {
        const self: *Session = @ptrCast(@alignCast(ctx));
        return self.fileDiagnosticsFor(db, file);
    }

    /// lint 快速修复转发桥接回调；analysis 侧已校验诊断所属文件、区间与合成源约束。
    fn quickFixCallback(
        ctx: *anyopaque,
        db: *Database,
        alloc: std.mem.Allocator,
        diagnostic: common.Diagnostic,
        source_text: []const u8,
    ) PlatformError![]common.QuickFix {
        _ = ctx;
        return fix_api_mod.quickFixValidated(alloc, diagnostic, db, source_text) catch |err| return mapQuickFixError(err);
    }

    /// 把 lint 修复错误集合映射为分析平台错误：内存耗尽与非法区间透传，其余按非法项处理。
    fn mapQuickFixError(err: api_mod.LintError) PlatformError {
        return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.InvalidRange => error.InvalidRange,
            error.InvalidRuleState, error.InvalidConfig => error.InvalidItemId,
        };
    }

    /// 文件级缓存失效桥接回调：原地重置缓存状态并保留 arena 容量。
    fn invalidateFileCallback(ctx: *anyopaque, file: FileId) void {
        const self: *Session = @ptrCast(@alignCast(ctx));
        self.file_cache.resetFile(file);
    }

    /// 文件移除桥接回调：释放该文件的 lint 缓存条目。
    fn forgetFileCallback(ctx: *anyopaque, file: FileId) void {
        const self: *Session = @ptrCast(@alignCast(ctx));
        self.file_cache.removeFile(file);
    }

    /// 包级缓存失效桥接回调：移除并销毁该包的 lint 状态条目与专用 arena，避免已销毁包的缓存长期占用内存。
    fn invalidatePackageCallback(ctx: *anyopaque, pkg: PackageId) void {
        const self: *Session = @ptrCast(@alignCast(ctx));
        self.dropPackageState(pkg);
    }

    /// 全量缓存失效桥接回调：销毁全部包级 lint 状态条目并重置文件级 lint 缓存。
    fn invalidateAllCallback(ctx: *anyopaque) void {
        const self: *Session = @ptrCast(@alignCast(ctx));
        self.clearPackageStates();
        self.file_cache.resetAll();
    }
};

/// 把 lint 规则错误集合映射为分析平台错误；协议级错误按非法项返回，嵌入方不会因规则失败 panic。
///
/// `InvalidRuleState` 与 `InvalidConfig` 沿 `mapQuickFixError` 同一策略映射为 `InvalidItemId`；
/// 规则回调中的常规失败由 runner 记录为 `RuleFailure` 并写入 `PackageLintCache.failures`，
/// 不会走到该映射。
fn mapLintError(err: api_mod.LintError) PlatformError {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidRange => error.InvalidRange,
        error.InvalidRuleState, error.InvalidConfig => error.InvalidItemId,
    };
}

/// 判定文件列表是否已包含给定文件。
fn containsFile(files: []const FileId, file: FileId) bool {
    for (files) |fid| {
        if (common.FileId.eql(fid, file)) return true;
    }
    return false;
}

/// 将 `lint_out` 中属于 `file` 的诊断深拷贝进文件 lint 缓存 arena 并写入 `state.diagnostics`。
fn storeFileDiagnostics(
    state: *context_mod.FileLintState,
    lint_out: []const common.Diagnostic,
    file: FileId,
) std.mem.Allocator.Error!void {
    var count: usize = 0;
    for (lint_out) |diag| {
        if (common.FileId.eql(diag.file, file)) count += 1;
    }
    if (count == 0) {
        state.diagnostics = &.{};
        return;
    }
    const alloc = state.arena.allocator();
    const file_diags = try alloc.alloc(common.Diagnostic, count);
    var idx: usize = 0;
    for (lint_out) |diag| {
        if (!common.FileId.eql(diag.file, file)) continue;
        file_diags[idx] = try cloneLintDiagnostic(alloc, diag);
        idx += 1;
    }
    state.diagnostics = file_diags;
}

/// 把一组 lint 诊断深拷贝到 `alloc` 所属内存池，`message` 与 `related` 文本均独立托管。
fn cloneLintDiagnostics(
    alloc: std.mem.Allocator,
    items: []const common.Diagnostic,
) std.mem.Allocator.Error![]const common.Diagnostic {
    if (items.len == 0) return &.{};
    const out = try alloc.alloc(common.Diagnostic, items.len);
    for (items, 0..) |item, idx| {
        out[idx] = try cloneLintDiagnostic(alloc, item);
    }
    return out;
}

/// 深拷贝单条 lint 诊断的消息文本与关联位置文本。
fn cloneLintDiagnostic(
    alloc: std.mem.Allocator,
    item: common.Diagnostic,
) std.mem.Allocator.Error!common.Diagnostic {
    var cloned = item;
    cloned.message = try alloc.dupe(u8, item.message);
    if (item.related.len == 0) {
        cloned.related = &.{};
        return cloned;
    }
    const related = try alloc.alloc(common.RelatedInfo, item.related.len);
    for (item.related, 0..) |src, idx| {
        related[idx] = src;
        related[idx].message = try alloc.dupe(u8, src.message);
    }
    cloned.related = related;
    return cloned;
}

/// 把一组规则失败记录深拷贝到 `alloc` 所属内存池，`rule_id` 与 `message` 文本独立托管。
fn cloneRuleFailures(
    alloc: std.mem.Allocator,
    items: []const RuleFailure,
) std.mem.Allocator.Error![]const RuleFailure {
    if (items.len == 0) return &.{};
    const out = try alloc.alloc(RuleFailure, items.len);
    for (items, 0..) |item, idx| {
        out[idx] = .{
            .rule_id = try alloc.dupe(u8, item.rule_id),
            .phase = item.phase,
            .message = try alloc.dupe(u8, item.message),
            .range = item.range,
        };
    }
    return out;
}

test "mapLintError 将规则协议错误映射为平台错误且不 panic" {
    try std.testing.expect(mapLintError(error.OutOfMemory) == error.OutOfMemory);
    try std.testing.expect(mapLintError(error.InvalidRange) == error.InvalidRange);
    try std.testing.expect(mapLintError(error.InvalidRuleState) == error.InvalidItemId);
    try std.testing.expect(mapLintError(error.InvalidConfig) == error.InvalidItemId);
}

test "cloneRuleFailures 深拷贝失败记录文本" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var rule_buf = [_]u8{ 'r', '1' };
    var msg_buf = [_]u8{ 'b', 'o', 'o', 'm' };
    const items = [_]RuleFailure{.{
        .rule_id = rule_buf[0..],
        .phase = .flow,
        .message = msg_buf[0..],
        .range = .{ .start = 1, .end = 2 },
    }};
    const cloned = try cloneRuleFailures(alloc, &items);
    rule_buf[0] = 'X';
    msg_buf[0] = 'Y';
    try std.testing.expectEqual(@as(usize, 1), cloned.len);
    try std.testing.expectEqualStrings("r1", cloned[0].rule_id);
    try std.testing.expectEqualStrings("boom", cloned[0].message);
    try std.testing.expectEqual(api_mod.Phase.flow, cloned[0].phase);
    try std.testing.expectEqual(@as(?common.TextRange, .{ .start = 1, .end = 2 }), cloned[0].range);
    try std.testing.expectEqual(@as(usize, 0), (try cloneRuleFailures(alloc, &.{})).len);
}
