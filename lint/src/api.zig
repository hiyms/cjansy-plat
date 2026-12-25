// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! lint 规则的公共类型、元数据、诊断提交接口与规则执行上下文。

const std = @import("std");
const common = @import("common");
const frontend = @import("frontend");
const analysis = @import("analysis");
const config_mod = @import("config.zig");
const context_mod = @import("context.zig");
const registry_mod = @import("registry.zig");
const sink_mod = @import("sink.zig");

const Config = config_mod.Config;
const LintContext = context_mod.LintContext;
const RuleRegistry = registry_mod.RuleRegistry;
const Sink = sink_mod.Sink;

/// 检查器可插入的分析阶段，按流水线顺序排列；`.lex` 与 `.parse` 仅用于规则元数据与前端直接钩子归属，`.decl` 至 `.flow` 由 `runPhase` 调度。
pub const Phase = enum(u8) {
    lex,
    parse,
    decl,
    resolve,
    expand,
    typeck,
    package,
    flow,
};

/// 规则所属类别；完整标识由 `name()` 给出。
pub const Category = enum(u8) {
    unused,
    suspicious,
    deprecated,
    style,

    /// 返回带 `opencj::` 前缀的完整类别标识。
    pub inline fn name(self: Category) []const u8 {
        return switch (self) {
            .unused => "opencj::unused",
            .suspicious => "opencj::suspicious",
            .deprecated => "opencj::deprecated",
            .style => "opencj::style",
        };
    }

    /// 按完整类别标识解析；无法识别返回 `null`。
    pub fn fromName(full_name: []const u8) ?Category {
        if (!std.mem.startsWith(u8, full_name, "opencj::")) return null;
        return std.meta.stringToEnum(Category, full_name["opencj::".len..]);
    }
};

/// 配置解析后的规则级别，映射到 `common.Severity`。
pub const Level = enum(u8) {
    off,
    warning,
    err,

    /// 把 Level 映射为平台统一严重级别；`off` 返回 `null`。
    pub inline fn toSeverity(self: Level) ?common.Severity {
        return switch (self) {
            .off => null,
            .warning => .warning,
            .err => .err,
        };
    }
};

/// 内置规则标识的单一来源。
///
/// 规则模块导出的 `rule_id` 常量、注册表元数据与快速修复分派均引用本枚举，
/// 避免字符串在多处重复书写；枚举成员名与规则标识去掉 `opencj::` 前缀后的部分一致。
pub const RuleId = enum {
    style_confusing_newline,
    style_redundant_modifier,
    style_unsecure_unicode,
    suspicious_ignore_open,
    suspicious_conflict_import,
    suspicious_shadowed_import,
    deprecated_macro_usage,
    suspicious_capture_shadow_variable,
    deprecated_declaration_usage,
    suspicious_unreachable_pattern_sema,
    suspicious_float_literal_too_small,
    suspicious_useless_exception_type,
    unused_typealias_type_parameters,
    unused_import,
    unused_variable,
    unused_function,
    unused_function_main,
    unused_expression,
    unused_operator_result,
    suspicious_unreachable_block_in_expression,
    suspicious_unreachable_expression,
    suspicious_unreachable_expression_hint,
    suspicious_unreachable_subexpression,
    suspicious_unreachable_function,
    suspicious_unreachable_pattern_chir,
    style_const_naming,
    style_type_naming,
    style_lower_camel_naming,
    suspicious_redundant_var,

    /// 返回规则的完整 `opencj::` 标识字符串；返回切片为静态常量，调用方不得释放。
    pub fn text(self: RuleId) []const u8 {
        return switch (self) {
            .style_confusing_newline => "opencj::style_confusing_newline",
            .style_redundant_modifier => "opencj::style_redundant_modifier",
            .style_unsecure_unicode => "opencj::style_unsecure_unicode",
            .suspicious_ignore_open => "opencj::suspicious_ignore_open",
            .suspicious_conflict_import => "opencj::suspicious_conflict_import",
            .suspicious_shadowed_import => "opencj::suspicious_shadowed_import",
            .deprecated_macro_usage => "opencj::deprecated_macro_usage",
            .suspicious_capture_shadow_variable => "opencj::suspicious_capture_shadow_variable",
            .deprecated_declaration_usage => "opencj::deprecated_declaration_usage",
            .suspicious_unreachable_pattern_sema => "opencj::suspicious_unreachable_pattern_sema",
            .suspicious_float_literal_too_small => "opencj::suspicious_float_literal_too_small",
            .suspicious_useless_exception_type => "opencj::suspicious_useless_exception_type",
            .unused_typealias_type_parameters => "opencj::unused_typealias_type_parameters",
            .unused_import => "opencj::unused_import",
            .unused_variable => "opencj::unused_variable",
            .unused_function => "opencj::unused_function",
            .unused_function_main => "opencj::unused_function_main",
            .unused_expression => "opencj::unused_expression",
            .unused_operator_result => "opencj::unused_operator_result",
            .suspicious_unreachable_block_in_expression => "opencj::suspicious_unreachable_block_in_expression",
            .suspicious_unreachable_expression => "opencj::suspicious_unreachable_expression",
            .suspicious_unreachable_expression_hint => "opencj::suspicious_unreachable_expression_hint",
            .suspicious_unreachable_subexpression => "opencj::suspicious_unreachable_subexpression",
            .suspicious_unreachable_function => "opencj::suspicious_unreachable_function",
            .suspicious_unreachable_pattern_chir => "opencj::suspicious_unreachable_pattern_chir",
            .style_const_naming => "opencj::style_const_naming",
            .style_type_naming => "opencj::style_type_naming",
            .style_lower_camel_naming => "opencj::style_lower_camel_naming",
            .suspicious_redundant_var => "opencj::suspicious_redundant_var",
        };
    }

    /// 按完整规则标识解析枚举成员；前缀不符、未知标识或拼写错误返回 `null`。
    pub fn fromText(id: []const u8) ?RuleId {
        const prefix = "opencj::";
        if (!std.mem.startsWith(u8, id, prefix)) return null;
        return std.meta.stringToEnum(RuleId, id[prefix.len..]);
    }
};

/// 集合成员；只允许类别与规则，集合嵌套不成立。
pub const SetMember = union(enum) {
    category: Category,
    rule: []const u8,
};

/// 规则集合的静态定义；`name` 遵循 `opencj::set_<set>`，且只包含一个 `::`。
pub const Set = struct {
    name: []const u8,
    members: []const SetMember,
};

/// 单条规则的静态元数据。
pub const RuleMeta = struct {
    /// 稳定规则标识，形如 `opencj::unused_variable`，严格只包含一个 `::`，同时写入 `Diagnostic.id` 与 `DiagnosticSource.linter`。
    id: []const u8,
    /// cjc 诊断 kind，用于与 mismatches.json 回归比对；无对应 cjc 诊断的自定义规则为 `null`。
    cjc_kind: ?[]const u8,
    /// cjc 警告分组原值，用于回归比对与 `-Woff` cjc 组名兼容，不参与类别判定。
    cjc_warn_group: ?[]const u8,
    /// 除 `cjc_warn_group` 外额外接受的分组别名，供 `-Woff`/`-W` 匹配与回归工具使用。
    cjc_warn_group_aliases: []const []const u8 = &.{},
    /// 唯一所属类别。
    category: Category,
    /// 所属集合的完整标识列表，按 §3.1 集合表顺序排列；每条内置规则至少包含 `opencj::set_default`。
    sets: []const []const u8,
    /// 规则所需的最低阶段。
    min_phase: Phase,
    /// 默认级别，内置规则全部为 `.warning`。
    default_level: Level = .warning,
    /// 规则实现版本，参与缓存键的规则版本和；不参与诊断去重。
    version: u32 = 1,
    /// 是否提供快速修复方案。
    fixable: bool = false,
    /// 默认是否属于启用集合。
    default_enabled: bool = true,
};

/// 单条规则的行为集合；`.lex` 与 `.parse` 规则由前端直接钩子调用规则辅助函数，不设置阶段回调；`.decl` 至 `.flow` 阶段回调可选，runner 只调用与当前阶段匹配的回调。
pub const Rule = struct {
    meta: RuleMeta,
    callbacks: *const Callbacks,
    state_layout: StateLayout = .{ .size = 0, .@"align" = 1 },

    /// 规则私有状态的布局描述，由 runner 统一分配和释放。
    pub const StateLayout = struct {
        size: usize,
        @"align": u29,
    };

    /// 规则在各阶段可注册的回调；未实现的阶段保持 `null`。
    pub const Callbacks = struct {
        /// 在规则开始时创建规则私有状态，指针由 runner 按 `state_layout` 分配。
        init: ?*const fn (ctx: *RuleContext, state: *anyopaque) LintError!void = null,
        /// 处理声明形态产物。
        onDecl: ?*const fn (ctx: *RuleContext, state: *anyopaque, lowered: *const frontend.LoweredFile) LintError!void = null,
        /// 处理名称绑定产物；可直接读取 `early_occurrences`、`scopes`、`locals`、`explicit_imports`。
        onResolve: ?*const fn (ctx: *RuleContext, state: *anyopaque, rd: *const analysis.FileResolveData) LintError!void = null,
        /// 处理宏展开产物；调用点解析结果来自 `FileQueryState.macro_calls`。
        onExpand: ?*const fn (
            ctx: *RuleContext,
            state: *anyopaque,
            calls: []const analysis.file_state.MacroCallResolution,
        ) LintError!void = null,
        /// 处理单项类型检查产物；通过 `typeOf`、`late_occurrences`、`outgoing_refs` 读取事实。
        onTypeck: ?*const fn (ctx: *RuleContext, state: *anyopaque, tc: *const analysis.ItemTypeckData) LintError!void = null,
        /// 处理包级汇总产物；可直接读取 `defs`、`top_exports`、`enum_ctors`、`files`。
        onPackage: ?*const fn (ctx: *RuleContext, state: *anyopaque, ps: *const analysis.PackageState) LintError!void = null,
        /// 处理函数级控制流与数据流产物。
        onFlow: ?*const fn (ctx: *RuleContext, state: *anyopaque, view: *const context_mod.FlowView) LintError!void = null,
        /// 阶段结束时释放规则私有状态内的动态资源；状态内存本身由 runner 释放。
        finish: ?*const fn (ctx: *RuleContext, state: *anyopaque) void = null,
    };
};

/// 规则执行过程中允许返回的失败集合，直接复用前端 lint 钩子错误集合作为唯一来源；
/// 单条规则失败只记录 `RuleFailure`。
pub const LintError = frontend.lint_hook.Error;

/// 单条规则失败记录；失败隔离，不影响其他规则。
pub const RuleFailure = struct {
    rule_id: []const u8,
    phase: Phase,
    message: []const u8,
    range: ?common.TextRange = null,
};

/// 一次规则执行的只读上下文，所有指针与切片借用自调用方的阶段内存池。
pub const RuleContext = struct {
    alloc: std.mem.Allocator,
    lint_ctx: ?*const LintContext = null,
    sink: *Sink,
    config: *const Config,
    rules: *const RuleRegistry,
    rule_id: []const u8,
    phase: Phase,
    file: common.FileId,
    version: u32,
    item: ?common.ItemId = null,
    source_text: []const u8,
    /// 可选的可写行索引缓存；调用方保证其可写且生命周期覆盖规则执行期，`positionOf` 会更新其惰性换行缓存。
    line_index: ?*common.LineIndex = null,
    /// `line_index` 惰性换行缓存使用的分配器；必须与 `LineIndex.deinit` 使用的分配器一致。
    /// 为 `null` 时优先回退到 `lint_ctx.db.gpa`，无 `lint_ctx` 时回退到 `self.alloc`。
    line_index_alloc: ?std.mem.Allocator = null,
    state: *anyopaque,

    /// 把字节位置转换为 `common.Position` 行列（0 起算行号、按字节计的列号）；`line_index` 为 null 时按行边界扫描。
    ///
    /// 指针内存约定：`line_index` 为非空时直接调用 `LineIndex.positionOf` 并更新其惰性换行缓存，
    /// 调用方须保证该索引可写；缓存分配使用 `line_index_alloc`（默认回退到所属数据库分配器），
    /// 必须与 `LineIndex.deinit` 的分配器一致。
    pub fn positionOf(self: *const RuleContext, offset: u32) (std.mem.Allocator.Error || error{InvalidPosition})!common.Position {
        if (self.line_index) |line_index| {
            const alloc = self.lineIndexAlloc();
            return line_index.positionOf(alloc, self.source_text, offset);
        }
        if (offset > self.source_text.len) return error.InvalidPosition;
        var line: u32 = 0;
        var line_start: u32 = 0;
        var i: u32 = 0;
        while (i < offset) : (i += 1) {
            if (self.source_text[i] == '\n') {
                line += 1;
                line_start = i + 1;
            }
        }
        return .{ .line = line, .column = offset - line_start };
    }

    /// 发射一条 lint 诊断，级别、抑制与去重由 `sink` 统一处理；规则须将 `diag.file` 填为 `self.file`。
    pub fn emit(self: *RuleContext, diag: LintDiagnostic) LintError!void {
        return self.sink.emit(diag);
    }

    /// 判断当前规则在给定区间是否被配置或指令关闭；基础级别为 `null` 的规则不进入执行，指令仅作用于已启用规则。
    pub fn isSuppressed(self: *const RuleContext, range: common.TextRange) bool {
        const meta = blk: {
            const rule = self.rules.byId(self.rule_id) orelse return true;
            break :blk rule.meta;
        };
        const path = self.pathOfFile();
        const base_level = self.config.effectiveLevel(&meta, path) orelse return true;
        const resolved = self.sink.directives.resolve(self.rules, &meta, self.file, range, base_level);
        return self.config.capLint(resolved) == null;
    }

    /// 查询当前项内 `HirId` 对应的最终 `TypeId`；`lint_ctx` 为 null 时返回 `null`。
    pub fn typeOfHir(
        self: *const RuleContext,
        hir: common.HirId,
    ) analysis.PlatformError!?analysis.TypeId {
        const lint_ctx = self.lint_ctx orelse return null;
        const item = self.item orelse return null;
        return lint_ctx.typeOfHir(self.file, item, hir);
    }

    /// 读取给定字节位置处的符号视图；`lint_ctx` 为 null 时返回 `null`。
    pub fn symbolAt(
        self: *const RuleContext,
        offset: u32,
    ) analysis.PlatformError!?analysis.SymbolView {
        const lint_ctx = self.lint_ctx orelse return null;
        return lint_ctx.db.symbolAt(self.file, offset);
    }

    /// 读取指定符号的跨文件引用位置；`lint_ctx` 为 null 时返回空切片；返回切片须由调用者释放。
    pub fn referencesTo(
        self: *const RuleContext,
        alloc: std.mem.Allocator,
        target: analysis.SymbolRef,
        include_decl: bool,
    ) analysis.PlatformError![]analysis.queries.Location {
        const lint_ctx = self.lint_ctx orelse return alloc.alloc(analysis.queries.Location, 0);
        return lint_ctx.referencesTo(alloc, target, include_decl);
    }

    /// 返回 `positionOf` 使用的行索引缓存分配器；显式配置优先，否则回退到数据库分配器或 `self.alloc`。
    fn lineIndexAlloc(self: *const RuleContext) std.mem.Allocator {
        if (self.line_index_alloc) |alloc| return alloc;
        if (self.lint_ctx) |lint_ctx| return lint_ctx.db.gpa;
        return self.alloc;
    }

    /// 从 `lint_ctx` 的数据库取得当前文件路径；合成源沿展开来源回溯到调用点路径。
    fn pathOfFile(self: *const RuleContext) ?[]const u8 {
        const lint_ctx = self.lint_ctx orelse return null;
        return lint_ctx.filePath(self.file);
    }
};

/// 三种修复适用场景，与 `analysis/LINT.md` 及 `common.QuickFix` 共用同一枚举。
pub const Applicability = common.Applicability;

/// 单个候选修复方案，编辑区间均针对同一文件当前文本。
pub const Fix = struct {
    message: []const u8,
    edits: []const common.Edit,
    applicability: Applicability = .maybe_incorrect,
};

/// 规则提交的原始诊断，尚未应用级别覆盖与抑制。
///
/// `fixes` 为预留字段：当前无内置规则填充，`Sink.emit` 也不收集规则自报的候选修复；
/// 快速修复统一由 `lint.fix.quickFix` 按规则标识与诊断重新推导。保留该字段以兼容公开结构体。
pub const LintDiagnostic = struct {
    rule_id: []const u8,
    file: common.FileId,
    range: common.TextRange,
    message: []const u8,
    related: []const common.RelatedInfo = &.{},
    fixes: []const Fix = &.{},
};

/// 修复条目与触发诊断的关联键；保留公开类型兼容，当前会话结果中的 `fixes` 恒为空切片。
pub const FixEntry = struct {
    rule_id: []const u8,
    file: common.FileId,
    range: common.TextRange,
    fixes: []const Fix,
};

/// 一次 lint 会话的结果。
pub const LintResult = struct {
    diagnostics: []const common.Diagnostic,
    /// 预留的修复条目通道，当前恒为空切片；快速修复按诊断重新推导。
    fixes: []const FixEntry = &.{},
    failures: []const RuleFailure,
};

/// 包级 lint 汇总缓存，分配于 lint 会话持有的包级缓存专用 arena；
/// 缓存未命中或生命周期失效时随所属 arena 整体 reset，调用者不得释放。
pub const PackageLintCache = struct {
    pkg_gen: u32,
    config_fingerprint: u64,
    rules_version_sum: u64,
    pkg: analysis.PackageId,
    diagnostics: []const common.Diagnostic,
    /// 预留的修复条目通道，当前恒为空切片；快速修复按诊断重新推导。
    fixes: []const FixEntry = &.{},
    /// 本次包级调度中被隔离记录的规则失败，深拷贝自会话级 `Sink.failures`。
    failures: []const RuleFailure = &.{},
};

test "RuleContext.positionOf 跨分配器使用 line_index_alloc 与 LineIndex.deinit 一致" {
    const directive_mod = @import("directive.zig");
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const config: Config = .{};
    const directives: directive_mod.DirectiveStore = .{};
    const registry = RuleRegistry.init(&.{});
    var out: std.ArrayListUnmanaged(common.Diagnostic) = .empty;
    var sink = sink_mod.Sink{
        .alloc = arena.allocator(),
        .config = &config,
        .directives = &directives,
        .rules = &registry,
        .out = &out,
    };
    const lint_ctx: LintContext = .{
        .db = &db,
        .alloc = arena.allocator(),
        .config = &config,
        .rules = &registry,
        .directives = &directives,
        .sink = &sink,
    };
    const meta = RuleMeta{
        .id = "opencj::unused_variable",
        .cjc_kind = "chir_dce_unused_variable",
        .cjc_warn_group = "unused",
        .category = .unused,
        .sets = &.{registry_mod.SetName.default},
        .min_phase = .flow,
    };
    var state_marker: u8 = 0;
    const source_text = "ab\ncd";

    // 显式 line_index_alloc：positionOf 使用测试分配器分配缓存，deinit 用同一分配器释放，
    // 不因 RuleContext.alloc 为 arena 而发生跨分配器释放。
    var line_index = common.LineIndex{};
    defer line_index.deinit(gpa);
    var rc: RuleContext = .{
        .alloc = arena.allocator(),
        .lint_ctx = &lint_ctx,
        .sink = &sink,
        .config = &config,
        .rules = &registry,
        .rule_id = meta.id,
        .phase = .flow,
        .file = common.FileId{ .index = 1, .generation = 0 },
        .version = 0,
        .source_text = source_text,
        .line_index = &line_index,
        .line_index_alloc = gpa,
        .state = @ptrCast(&state_marker),
    };
    const explicit_pos = try rc.positionOf(3);
    try std.testing.expectEqual(@as(u32, 1), explicit_pos.line);
    try std.testing.expectEqual(@as(u32, 0), explicit_pos.column);

    // 未显式指定 line_index_alloc 时回退到 lint_ctx.db.gpa。
    var fallback_index = common.LineIndex{};
    defer fallback_index.deinit(gpa);
    rc.line_index = &fallback_index;
    rc.line_index_alloc = null;
    const fallback_pos = try rc.positionOf(4);
    try std.testing.expectEqual(@as(u32, 1), fallback_pos.line);
    try std.testing.expectEqual(@as(u32, 1), fallback_pos.column);
}

test "Category 与 Level 映射及 RuleContext 位置与抑制查询" {
    const directive_mod = @import("directive.zig");
    try std.testing.expectEqual(Category.unused, Category.fromName("opencj::unused").?);
    try std.testing.expectEqual(Category.style, Category.fromName("opencj::style").?);
    try std.testing.expect(Category.fromName("unused") == null);
    try std.testing.expect(Category.fromName("opencj::nope") == null);
    try std.testing.expectEqual(@as(?common.Severity, null), Level.off.toSeverity());
    try std.testing.expectEqual(@as(?common.Severity, .warning), Level.warning.toSeverity());
    try std.testing.expectEqual(@as(?common.Severity, .err), Level.err.toSeverity());

    const meta = RuleMeta{
        .id = "opencj::unused_variable",
        .cjc_kind = "chir_dce_unused_variable",
        .cjc_warn_group = "unused",
        .category = .unused,
        .sets = &.{registry_mod.SetName.default},
        .min_phase = .flow,
    };
    const callbacks: Rule.Callbacks = .{};
    const rule = Rule{
        .meta = meta,
        .callbacks = &callbacks,
        .state_layout = .{ .size = 0, .@"align" = 1 },
    };
    const dynamic_rules = [_]Rule{rule};
    const registry = RuleRegistry{ .builtin = &.{}, .dynamic = &dynamic_rules };
    const directives: directive_mod.DirectiveStore = .{};
    var config: Config = .{};
    var out: std.ArrayListUnmanaged(common.Diagnostic) = .empty;
    var sink = sink_mod.Sink{
        .alloc = std.testing.allocator,
        .config = &config,
        .directives = &directives,
        .rules = &registry,
        .out = &out,
    };
    defer {
        for (out.items) |item| {
            std.testing.allocator.free(item.message);
            for (item.related) |related| std.testing.allocator.free(related.message);
            std.testing.allocator.free(item.related);
        }
        out.deinit(std.testing.allocator);
        if (sink.seen) |map| {
            map.deinit(std.testing.allocator);
            std.testing.allocator.destroy(map);
        }
    }

    var state_marker: u8 = 0;
    const source_text = "ab\ncd\nef";
    var line_index = common.LineIndex{};
    defer line_index.deinit(std.testing.allocator);
    var rc: RuleContext = .{
        .alloc = std.testing.allocator,
        .sink = &sink,
        .config = &config,
        .rules = &registry,
        .rule_id = meta.id,
        .phase = .flow,
        .file = common.FileId{ .index = 1, .generation = 0 },
        .version = 0,
        .source_text = source_text,
        .line_index = &line_index,
        .state = @ptrCast(&state_marker),
    };
    const pos0 = try rc.positionOf(0);
    try std.testing.expectEqual(@as(u32, 0), pos0.line);
    try std.testing.expectEqual(@as(u32, 0), pos0.column);
    const pos3 = try rc.positionOf(3);
    try std.testing.expectEqual(@as(u32, 1), pos3.line);
    try std.testing.expectEqual(@as(u32, 0), pos3.column);
    const pos8 = try rc.positionOf(8);
    try std.testing.expectEqual(@as(u32, 2), pos8.line);
    try std.testing.expectEqual(@as(u32, 2), pos8.column);
    try std.testing.expectError(error.InvalidPosition, rc.positionOf(9));
    rc.line_index = null;
    const pos5 = try rc.positionOf(5);
    try std.testing.expectEqual(@as(u32, 1), pos5.line);
    try std.testing.expectEqual(@as(u32, 2), pos5.column);

    try std.testing.expect((try rc.typeOfHir(common.HirId.fromIndex(0))) == null);
    try std.testing.expect((try rc.symbolAt(0)) == null);
    var ref_arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer ref_arena.deinit();
    const refs = try rc.referencesTo(ref_arena.allocator(), .{ .prim = .int64 }, false);
    try std.testing.expectEqual(@as(usize, 0), refs.len);

    try rc.emit(.{
        .rule_id = meta.id,
        .file = rc.file,
        .range = .{ .start = 0, .end = 2 },
        .message = "hello",
    });
    try std.testing.expectEqual(@as(usize, 1), out.items.len);
    try std.testing.expect(!rc.isSuppressed(.{ .start = 0, .end = 2 }));
    config.enabled = false;
    try std.testing.expect(rc.isSuppressed(.{ .start = 0, .end = 2 }));
}

test "RuleId 标识往返、唯一性与未知拼写拒绝" {
    const field_names = @typeInfo(RuleId).@"enum".field_names;
    try std.testing.expectEqual(@as(usize, 29), field_names.len);
    var seen: [field_names.len][]const u8 = undefined;
    inline for (field_names, 0..) |field_name, index| {
        const key: RuleId = @field(RuleId, field_name);
        const text = key.text();
        try std.testing.expect(std.mem.startsWith(u8, text, "opencj::"));
        try std.testing.expectEqual(key, RuleId.fromText(text).?);
        for (seen[0..index]) |existing| {
            try std.testing.expect(!std.mem.eql(u8, existing, text));
        }
        seen[index] = text;
    }
    try std.testing.expect(RuleId.fromText("opencj::unused_variabel") == null);
    try std.testing.expect(RuleId.fromText("unused_variable") == null);
    try std.testing.expect(RuleId.fromText("opencj::") == null);
    try std.testing.expectEqual(@as(?RuleId, .unused_variable), RuleId.fromText("opencj::unused_variable"));
}
