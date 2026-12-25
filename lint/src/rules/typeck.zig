// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 类型检查与局部语义阶段规则：
//! - `opencj::suspicious_capture_shadow_variable`
//! - `opencj::deprecated_declaration_usage`
//! - `opencj::suspicious_unreachable_pattern_sema`
//! - `opencj::suspicious_float_literal_too_small`
//! - `opencj::suspicious_useless_exception_type`
//! - `opencj::unused_typealias_type_parameters`

const std = @import("std");
const common = @import("common");
const frontend = @import("frontend");
const analysis = @import("analysis");
const api = @import("../api.zig");
const config_mod = @import("../config.zig");
const context_mod = @import("../context.zig");
const directive_mod = @import("../directive.zig");
const pattern_mod = @import("../flow/pattern.zig");
const registry_mod = @import("../registry.zig");
const sink_mod = @import("../sink.zig");
const support = @import("support.zig");

const Config = config_mod.Config;
const DirectiveStore = directive_mod.DirectiveStore;
const LintContext = context_mod.LintContext;
const LintError = api.LintError;
const RuleContext = api.RuleContext;
const RuleRegistry = registry_mod.RuleRegistry;
const Sink = sink_mod.Sink;

/// 捕获遮蔽变量规则的规则标识。
pub const capture_rule_id = api.RuleId.suspicious_capture_shadow_variable.text();

/// 废弃声明使用规则的规则标识。
pub const declaration_usage_rule_id = api.RuleId.deprecated_declaration_usage.text();

/// 结构不可达模式规则的规则标识。
pub const unreachable_pattern_rule_id = api.RuleId.suspicious_unreachable_pattern_sema.text();

/// 浮点字面量下溢规则的规则标识。
pub const float_literal_rule_id = api.RuleId.suspicious_float_literal_too_small.text();

/// 冗余异常类型规则的规则标识。
pub const useless_exception_rule_id = api.RuleId.suspicious_useless_exception_type.text();

/// 类型别名未使用泛型形参规则的规则标识。
pub const typealias_type_params_rule_id = api.RuleId.unused_typealias_type_parameters.text();

/// 共享平台错误映射入口；实现位于 `support.zig`。
const mapPlatformError = support.mapPlatformError;

/// 当前类型检查项的共享上下文：项句柄、降级产物、源码范围与条件编译求值上下文。
const ItemScope = struct {
    lowered_item: frontend.LoweredItem,
    item_range: common.TextRange,

    /// 读取当前规则正在检查的项；项不存在或 `@When` 非活跃时返回 `null`，
    /// 项下标越界返回 `error.InvalidRuleState`。
    fn init(ctx: *RuleContext) LintError!?ItemScope {
        const lint_ctx = ctx.lint_ctx orelse return null;
        const item = ctx.item orelse return null;
        const lowered = lint_ctx.lower(ctx.file) catch |err| return mapPlatformError(err);
        if (item.index() >= lowered.lowered_items.len) return error.InvalidRuleState;
        const lowered_item = lowered.lowered_items[item.index()];
        const when_ctx: analysis.platform.Context = .{
            .db = lint_ctx.db,
            .file = ctx.file,
            .arena = ctx.alloc,
        };
        const active = analysis.platform.isItemActive(when_ctx, lowered_item.item) catch |err| return mapPlatformError(err);
        if (!active) return null;
        return .{
            .lowered_item = lowered_item,
            .item_range = lowered_item.item.range(),
        };
    }
};

/// 把合成源位置按展开替换表精确映射到调用点坐标；非合成源原样返回。
///
/// 合成源经 `mapToOriginExact` 映射，无法精确映射时返回 `null`，由调用方丢弃该诊断，
/// 保证消息坐标与最终诊断经 `mapToOriginExact` 改写后的位置一致。
fn mapDiagnosticPosition(
    db: *analysis.Database,
    file: common.FileId,
    offset: u32,
) ?struct { file: common.FileId, offset: u32 } {
    const mapped = db.mapToOriginExact(file, .{ .start = offset, .end = offset + 1 }) orelse return null;
    return .{ .file = mapped.file, .offset = mapped.range.start };
}

/// 把字节位置转换为 1 起算行列文本，格式为 `<line>:<column>`。
///
/// 指针内存约定：返回切片由 `alloc` 分配，调用者负责释放。
fn lineColumnAt(
    alloc: std.mem.Allocator,
    db: *analysis.Database,
    file: common.FileId,
    offset: u32,
) LintError![]const u8 {
    const pos = db.positionOf(file, offset) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidRange,
    };
    return std.fmt.allocPrint(alloc, "{d}:{d}", .{ pos.line + 1, pos.column + 1 }) catch return error.OutOfMemory;
}

/// 返回文件的可读路径；合成源沿展开来源回溯到带路径的调用点文件，无法解析时返回空串。
fn filePath(lint_ctx: *const LintContext, file: common.FileId) []const u8 {
    return lint_ctx.filePath(file) orelse "";
}

/// 判断类型是否已确定到可用于子类型与模式判定；错误类型、待定类型与类型形参返回 `false`。
fn isDefiniteType(lint_ctx: *const LintContext, ty: analysis.TypeId) bool {
    return switch (lint_ctx.db.types.get(ty)) {
        .err, .quest, .type_param, .class_this => false,
        else => true,
    };
}

/// 在 `file` 上下文下判定 `sub <: sup`；非内存错误按不成立处理以避免单条规则失败。
fn isSubtypeSafe(ctx: *RuleContext, lint_ctx: *const LintContext, sub: analysis.TypeId, sup: analysis.TypeId) LintError!bool {
    return lint_ctx.isSubtype(ctx.file, sub, sup, .{}) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
}

/// 读取显式类型节点的解析结果；`resolved_types` 未命中时退回项内节点类型。
fn resolvedTypeOf(
    rd: *const analysis.FileResolveData,
    item: common.ItemId,
    ht: *const common.HirType,
    tc: *const analysis.ItemTypeckData,
) ?analysis.TypeId {
    if (rd.resolved_types.get(.{ .item = item, .hir = ht.id() })) |ty| return ty;
    return tc.typeOf(ht.id());
}

/// 当前项的顶层声明 `DefId`；无法定位时返回 `null`。
fn itemTopDef(lint_ctx: *const LintContext, file: common.FileId, item: common.ItemId) ?analysis.DefId {
    const pkg = lint_ctx.db.packageOfFile(file) catch return null;
    const ps = lint_ctx.db.packageState(pkg) catch return null;
    const file_defs = ps.file_defs.get(file) orelse return null;
    for (file_defs) |def_id| {
        const entry = ps.getDef(def_id.idx) orelse continue;
        const orig = entry.origin orelse continue;
        if (orig != .top_item) continue;
        if (common.FileId.eql(orig.top_item.file, file) and orig.top_item.item == item) return def_id;
    }
    return null;
}

/// 引用候选记录：区间、目标声明与所在声明（成员方法等）。
const DeclRef = struct {
    range: common.TextRange,
    target: analysis.DefId,
    owner_def: ?analysis.DefId,
};

/// 判断区间列表中的任一区间是否包含字节位置 `offset`。
fn offsetInAnyRange(ranges: []const common.TextRange, offset: u32) bool {
    for (ranges) |range| {
        if (range.start <= offset and offset < range.end) return true;
    }
    return false;
}

/// 读取声明项上的注解切片。
fn itemAnnotations(item: *const common.HirItem) []const common.Annotation {
    return switch (item.*) {
        inline else => |*payload| payload.annotations,
    };
}

/// 判断注解列表中是否包含 `@Deprecated`。
fn hasDeprecatedAnnotation(annotations: []const common.Annotation) bool {
    for (annotations) |anno| {
        if (anno.path.len == 0) continue;
        const last = anno.path[anno.path.len - 1].text;
        if (common.annotation.kindOf(last) == .deprecated) return true;
    }
    return false;
}

/// 收集当前文件全部活跃声明项中带 `@Deprecated` 的声明区间，供词法废弃上下文判定。
fn collectDeprecatedDeclRanges(
    alloc: std.mem.Allocator,
    when_ctx: analysis.platform.Context,
    items: []const common.HirItem,
    out: *std.ArrayListUnmanaged(common.TextRange),
) LintError!void {
    for (items) |*item| {
        const active = analysis.platform.isItemActive(when_ctx, item) catch |err| return mapPlatformError(err);
        if (!active) continue;
        if (hasDeprecatedAnnotation(itemAnnotations(item))) {
            out.append(alloc, item.range()) catch return error.OutOfMemory;
        }
        switch (item.*) {
            .class => |*value| try collectDeprecatedDeclRanges(alloc, when_ctx, value.members, out),
            .struct_ => |*value| try collectDeprecatedDeclRanges(alloc, when_ctx, value.members, out),
            .enum_ => |*value| try collectDeprecatedDeclRanges(alloc, when_ctx, value.members, out),
            .interface => |*value| try collectDeprecatedDeclRanges(alloc, when_ctx, value.members, out),
            .extend_ => |*value| try collectDeprecatedDeclRanges(alloc, when_ctx, value.members, out),
            .foreign => |*value| try collectDeprecatedDeclRanges(alloc, when_ctx, value.members, out),
            .macro_expand => |*value| if (value.wrapped) |wrapped| {
                const wrapped_slice = [_]common.HirItem{wrapped.*};
                try collectDeprecatedDeclRanges(alloc, when_ctx, &wrapped_slice, out);
            },
            else => {},
        }
    }
}

/// 按区间起点升序排序引用候选；起点相同时按终点降序排列。
fn declRefLessThan(_: void, a: DeclRef, b: DeclRef) bool {
    if (a.range.start != b.range.start) return a.range.start < b.range.start;
    if (a.range.end != b.range.end) return a.range.end > b.range.end;
    return a.target.idx < b.target.idx;
}

/// 判断当前候选引用是否与已接受引用属于同一声明的重叠区间。
fn overlapsAccepted(accepted: []const DeclRef, candidate: DeclRef) bool {
    for (accepted) |existing| {
        if (!analysis.DefId.eql(existing.target, candidate.target)) continue;
        if (candidate.range.start < existing.range.end and existing.range.start < candidate.range.end) return true;
        if (candidate.range.start == existing.range.start and candidate.range.end == existing.range.end) return true;
    }
    return false;
}

/// 判断候选引用是否被同目标的更窄区间引用覆盖（如成员访问收窄到成员名时丢弃外层表达式区间）。
fn isWiderDuplicate(refs: []const DeclRef, idx: usize) bool {
    const candidate = refs[idx];
    for (refs, 0..) |other, j| {
        if (j == idx) continue;
        if (!analysis.DefId.eql(other.target, candidate.target)) continue;
        if (other.range.start == candidate.range.start and other.range.end == candidate.range.end) {
            if (j < idx) return true;
            continue;
        }
        if (candidate.range.start <= other.range.start and other.range.end <= candidate.range.end) return true;
    }
    return false;
}

/// 判断引用种类是否属于实际使用（排除声明自身、导入记录与命名参数标签）。
fn isUsageReferenceKind(kind: analysis.ReferenceKind) bool {
    return switch (kind) {
        .decl, .import_ref, .named_arg => false,
        else => true,
    };
}

/// 废弃提示中的声明种类名称；枚举构造器名称按所属枚举动态生成，需要释放时由 `owned` 标记。
const DeprecatedKindName = struct {
    text: []const u8,
    owned: ?[]const u8 = null,
};

/// 返回与 cjc `GetKindfOfDeprecatedDeclaration` 一致的声明种类名称。
fn deprecatedKindName(
    alloc: std.mem.Allocator,
    lint_ctx: *const LintContext,
    entry: *const analysis.DefEntry,
) LintError!DeprecatedKindName {
    switch (entry.kind) {
        .func_, .method => {
            if (entry.flags.is_operator) return .{ .text = "operator" };
            return .{ .text = "function" };
        },
        .constructor, .primary_ctor => return .{ .text = "constructor" },
        .finalizer => return .{ .text = "function" },
        .class_ => return .{ .text = "class" },
        .struct_ => return .{ .text = "struct" },
        .enum_ => return .{ .text = "enum" },
        .interface_ => return .{ .text = "interface" },
        .type_alias => return .{ .text = "type alias" },
        .prop => return .{ .text = "property" },
        .field, .variable, .constant => return .{ .text = "variable" },
        .param => return .{ .text = "function parameter" },
        .type_param => return .{ .text = "type parameter" },
        .enum_variant => {
            if (entry.owner) |owner| {
                const owner_entry = lint_ctx.getDef(owner) catch |err| return mapPlatformError(err);
                const owner_name = lint_ctx.db.strings.get(owner_entry.name);
                const text = std.fmt.allocPrint(alloc, "enum '{s}' constructor", .{owner_name}) catch return error.OutOfMemory;
                return .{ .text = text, .owned = text };
            }
            return .{ .text = "enum constructor" };
        },
        .macro_ => return .{ .text = "macro" },
        .extend_ => return .{ .text = "extend" },
        .module => return .{ .text = "module" },
        .package => return .{ .text = "package" },
        .builtin_type => return .{ .text = "type" },
    }
}

/// 在文本末尾为字母或数字时补句点，与 cjc `ExtractArgumentsOfDeprecatedAnno` 拼接规则一致。
fn trailingPeriod(text: []const u8) []const u8 {
    if (text.len == 0) return "";
    return if (std.ascii.isAlphanumeric(text[text.len - 1])) "." else "";
}

/// 捕获遮蔽检查的目标变量声明（局部变量绑定或当前文件的包级变量绑定）。
const CaptureTarget = struct {
    /// 目标变量名（与局部符号表共用字符串驻留池）。
    name: analysis.InternedId,
    /// 目标声明所在的最内层词法作用域下标。
    scope_idx: u32,
    /// 目标声明名在源文件中的区间。
    name_range: common.TextRange,
    /// 目标整条声明语句的源码区间。
    decl_range: common.TextRange,
    /// 目标为局部符号时的符号标识；包级顶层绑定为 `null`。
    local_id: ?analysis.LocalSymId = null,
};

/// 类型检查回调：检测闭包或内层函数中实际捕获外层变量、却被中间作用域同名声明遮蔽的情形。
pub fn onTypeckCaptureShadow(ctx: *RuleContext, _: *anyopaque, _: *const analysis.ItemTypeckData) LintError!void {
    const lint_ctx = ctx.lint_ctx orelse return;
    _ = ctx.item orelse return;
    const scope = (try ItemScope.init(ctx)) orelse return;
    const rd = lint_ctx.resolve(ctx.file) catch |err| return mapPlatformError(err);
    const frames = rd.frames;
    if (frames.len == 0 or rd.scopes.len == 0) return;

    var decl_ranges = try collectBindingDeclRanges(ctx.alloc, scope.lowered_item);
    defer decl_ranges.deinit(ctx.alloc);

    for (rd.early_occurrences) |occ| {
        if (occ.range.start < scope.item_range.start or occ.range.end > scope.item_range.end) continue;
        if (!isValueUsageReferenceKind(occ.kind)) continue;
        const target = try captureTargetOf(
            ctx,
            lint_ctx,
            rd,
            occ.target,
            &decl_ranges,
        ) orelse continue;
        const re_frame = frameAtOffset(frames, occ.range.start) orelse continue;
        if (re_frame == 0) continue;

        const shadow = findShadowDeclaration(rd, target, re_frame, occ.range.start) orelse continue;
        const decl_range = decl_ranges.get(shadow.name_range.start) orelse shadow.name_range;
        const target_pos_info = mapDiagnosticPosition(lint_ctx.db, ctx.file, target.decl_range.start) orelse continue;
        const decl_pos_info = mapDiagnosticPosition(lint_ctx.db, ctx.file, decl_range.start) orelse continue;
        const target_path = filePath(lint_ctx, target_pos_info.file);
        const decl_path = filePath(lint_ctx, decl_pos_info.file);
        const target_pos = try lineColumnAt(ctx.alloc, lint_ctx.db, target_pos_info.file, target_pos_info.offset);
        defer ctx.alloc.free(target_pos);
        const decl_pos = try lineColumnAt(ctx.alloc, lint_ctx.db, decl_pos_info.file, decl_pos_info.offset);
        defer ctx.alloc.free(decl_pos);
        const var_name = lint_ctx.db.strings.get(target.name);
        const message = std.fmt.allocPrint(
            ctx.alloc,
            "the variable '{s}' actually captures this decl {s}:{s}, can not captures the decl {s}:{s}",
            .{ var_name, target_path, target_pos, decl_path, decl_pos },
        ) catch return error.OutOfMemory;
        defer ctx.alloc.free(message);

        const related = [_]common.RelatedInfo{
            .{ .file = ctx.file, .range = target.decl_range, .message = "declaration actually captured by the variable" },
            .{ .file = ctx.file, .range = decl_range, .message = "same-name declaration that cannot be captured" },
        };
        try ctx.emit(.{
            .rule_id = capture_rule_id,
            .file = ctx.file,
            .range = occ.range,
            .message = message,
            .related = &related,
        });
    }
}

/// 判断引用种类是否为变量值使用（排除声明、导入、命名参数标签与类型引用）。
fn isValueUsageReferenceKind(kind: analysis.ReferenceKind) bool {
    return switch (kind) {
        .decl, .import_ref, .named_arg, .type_ref => false,
        else => true,
    };
}

/// 根据引用目标类型构造捕获目标；仅接受局部变量绑定与当前文件的包级变量绑定。
fn captureTargetOf(
    ctx: *RuleContext,
    lint_ctx: *const LintContext,
    rd: *const analysis.FileResolveData,
    symbol: analysis.SymbolRef,
    decl_ranges: *const std.AutoHashMapUnmanaged(u32, common.TextRange),
) LintError!?CaptureTarget {
    switch (symbol) {
        .local => |sym_id| {
            if (!common.FileId.eql(sym_id.global_item.file, ctx.file)) return null;
            if (ctx.item == null or sym_id.global_item.item != ctx.item.?) return null;
            const local = rd.getLocal(sym_id.idx) orelse return null;
            if (!analysis.LocalSymId.eql(local.id, sym_id)) return null;
            if (local.kind != .variable and local.kind != .constant) return null;
            if (local.scope_idx >= rd.scopes.len) return null;
            const decl_range = decl_ranges.get(local.name_range.start) orelse local.name_range;
            return .{
                .name = local.name,
                .scope_idx = local.scope_idx,
                .name_range = local.name_range,
                .decl_range = decl_range,
                .local_id = local.id,
            };
        },
        .def => |def_id| {
            const entry = lint_ctx.getDef(def_id) catch return null;
            if (entry.owner != null) return null;
            if (entry.kind != .variable and entry.kind != .constant) return null;
            const info = rd.def_source_infos.get(def_id) orelse return null;
            if (!common.FileId.eql(info.file, ctx.file)) return null;
            const root_scope = rootPackageScopeIndex(rd.scopes) orelse return null;
            return .{
                .name = entry.name,
                .scope_idx = root_scope,
                .name_range = info.name_range,
                .decl_range = info.decl_range,
                .local_id = null,
            };
        },
        else => return null,
    }
}

/// 定位包含字节位置 `offset` 的最内层调用帧；帧区间按嵌套关系建立，后创建的嵌套帧优先。
fn frameAtOffset(frames: []const analysis.scope.FrameInfo, offset: u32) ?u32 {
    var best: ?u32 = null;
    for (frames, 0..) |frame, idx| {
        if (frame.range.start <= offset and offset <= frame.range.end) best = @intCast(idx);
    }
    return best;
}

/// 返回当前文件包级顶层作用域下标；未找到返回 `null`。
fn rootPackageScopeIndex(scopes: []const analysis.scope.Scope) ?u32 {
    for (scopes, 0..) |scope, idx| {
        if (scope.kind == .package_top and scope.parent == null) return @intCast(idx);
    }
    return null;
}

/// 判断作用域 `descendant_idx` 是否为 `ancestor_idx` 的严格后代（不含自身）。
///
/// 步数上限为 `scopes.len`，遇到自环或多节点循环时返回 `false` 以避免不终止。
fn scopeIsStrictDescendant(
    scopes: []const analysis.scope.Scope,
    ancestor_idx: u32,
    descendant_idx: u32,
) bool {
    if (ancestor_idx == descendant_idx) return false;
    if (ancestor_idx >= scopes.len or descendant_idx >= scopes.len) return false;
    var steps: usize = 0;
    var cur = scopes[descendant_idx].parent;
    while (cur) |parent| {
        steps += 1;
        if (steps > scopes.len) return false;
        if (parent.idx == ancestor_idx) return true;
        if (parent.idx >= scopes.len) return false;
        const next = scopes[parent.idx].parent;
        if (next) |n| {
            if (n.idx == parent.idx) return false;
        }
        cur = next;
    }
    return false;
}

/// 判断字节位置是否落在指定调用帧的形参默认值表达式内。
fn isDefaultValueOffset(rd: *const analysis.FileResolveData, frame: u32, offset: u32) bool {
    for (rd.default_value_ranges) |entry| {
        if (entry.frame != frame) continue;
        if (entry.range.start <= offset and offset < entry.range.end) return true;
    }
    return false;
}

/// 在指定作用域直属局部符号中查找同名遮蔽声明（仅匹配局部变量与形参，排除目标自身）。
fn findShadowInScope(
    rd: *const analysis.FileResolveData,
    scope_idx: u32,
    target: CaptureTarget,
) ?*const analysis.LocalSymbol {
    if (scope_idx >= rd.scopes.len) return null;
    const scope = rd.scopes[scope_idx];
    const start: usize = scope.locals_start;
    const end: usize = start + scope.locals_len;
    if (end > rd.scope_local_indices.len) return null;
    for (rd.scope_local_indices[start..end]) |local_idx| {
        if (local_idx >= rd.locals.len) continue;
        const local = &rd.locals[local_idx];
        if (local.name != target.name) continue;
        if (local.kind != .variable and local.kind != .param) continue;
        if (target.local_id) |excluded| {
            if (analysis.LocalSymId.eql(local.id, excluded)) continue;
        }
        return local;
    }
    return null;
}

/// 在引用所处的可调用体链上查找最内层同名遮蔽声明。
///
/// 默认参数值上下文先检查当前可调用体自身形参与函数体顶层作用域，再沿可调用体声明作用域向外查找；
/// 普通函数体引用只检查各层可调用体声明所在作用域。仅当目标声明作用域是候选作用域的严格祖先时
/// 才构成遮蔽，从而排除引用自身所在函数帧的同名声明与变量自身初始化器。
fn findShadowDeclaration(
    rd: *const analysis.FileResolveData,
    target: CaptureTarget,
    re_frame: u32,
    re_offset: u32,
) ?*const analysis.LocalSymbol {
    const frames = rd.frames;
    if (re_frame >= frames.len) return null;
    if (isDefaultValueOffset(rd, re_frame, re_offset)) {
        if (frames[re_frame].own_scope) |own_scope| {
            if (scopeIsStrictDescendant(rd.scopes, target.scope_idx, own_scope)) {
                if (findShadowInScope(rd, own_scope, target)) |shadow| return shadow;
            }
        }
    }
    var cur_frame: ?u32 = re_frame;
    while (cur_frame) |frame_idx| {
        if (frame_idx == 0) break;
        if (frame_idx >= frames.len) break;
        const decl_scope = frames[frame_idx].decl_scope orelse break;
        if (!scopeIsStrictDescendant(rd.scopes, target.scope_idx, decl_scope)) break;
        if (findShadowInScope(rd, decl_scope, target)) |shadow| return shadow;
        cur_frame = frames[frame_idx].parent;
    }
    return null;
}

/// 收集当前项内各绑定名起点到整条声明区间的映射。
fn collectBindingDeclRanges(
    alloc: std.mem.Allocator,
    item: frontend.LoweredItem,
) LintError!std.AutoHashMapUnmanaged(u32, common.TextRange) {
    var map: std.AutoHashMapUnmanaged(u32, common.TextRange) = .empty;
    errdefer map.deinit(alloc);
    for (item.nodes) |node| {
        switch (node) {
            .stmt => |st| switch (st.*) {
                .binding => |b| try recordPatternDeclRanges(alloc, &map, b.pattern, b.range),
                else => {},
            },
            .item => |it| switch (it.*) {
                .binding => |b| try recordPatternDeclRanges(alloc, &map, b.pattern, b.range),
                else => {},
            },
            .param => |param_ptr| {
                const hp = switch (param_ptr.*) {
                    .param => |value| value,
                    .macro_call => continue,
                };
                if (hp.name) |name| {
                    map.put(alloc, name.range.start, hp.range) catch return error.OutOfMemory;
                }
            },
            .pattern => |pat| try recordPatternDeclRangesIfAbsent(alloc, &map, pat, pat.range()),
            .resource => |r| map.put(alloc, r.name.range.start, r.range) catch return error.OutOfMemory,
            else => {},
        }
    }
    return map;
}

/// 递归收集模式内绑定名起点到所属整条声明区间的映射。
fn recordPatternDeclRanges(
    alloc: std.mem.Allocator,
    map: *std.AutoHashMapUnmanaged(u32, common.TextRange),
    pat: *const common.HirPattern,
    decl_range: common.TextRange,
) LintError!void {
    switch (pat.*) {
        .binding => |bp| map.put(alloc, bp.name.range.start, decl_range) catch return error.OutOfMemory,
        .typed => |tp| if (tp.name) |n| map.put(alloc, n.range.start, decl_range) catch return error.OutOfMemory,
        .tuple => |tp| for (tp.elements) |*el| try recordPatternDeclRanges(alloc, map, el, decl_range),
        .enum_ => |ep| for (ep.args) |*arg| try recordPatternDeclRanges(alloc, map, arg, decl_range),
        .except_type, .command_type => |cp| if (cp.name) |n| map.put(alloc, n.range.start, decl_range) catch return error.OutOfMemory,
        .wildcard, .const_ => {},
    }
}

/// 收集独立模式节点内绑定名到模式区间的映射；已由绑定语句登记的名字不覆盖。
fn recordPatternDeclRangesIfAbsent(
    alloc: std.mem.Allocator,
    map: *std.AutoHashMapUnmanaged(u32, common.TextRange),
    pat: *const common.HirPattern,
    decl_range: common.TextRange,
) LintError!void {
    switch (pat.*) {
        .binding => |bp| {
            if (!map.contains(bp.name.range.start)) {
                map.put(alloc, bp.name.range.start, decl_range) catch return error.OutOfMemory;
            }
        },
        .typed => |tp| if (tp.name) |n| {
            if (!map.contains(n.range.start)) {
                map.put(alloc, n.range.start, decl_range) catch return error.OutOfMemory;
            }
        },
        .tuple => |tp| for (tp.elements) |*el| try recordPatternDeclRangesIfAbsent(alloc, map, el, decl_range),
        .enum_ => |ep| for (ep.args) |*arg| try recordPatternDeclRangesIfAbsent(alloc, map, arg, decl_range),
        .except_type, .command_type => |cp| if (cp.name) |n| {
            if (!map.contains(n.range.start)) {
                map.put(alloc, n.range.start, decl_range) catch return error.OutOfMemory;
            }
        },
        .wildcard, .const_ => {},
    }
}

/// 类型检查回调：检测解析到带 `@Deprecated` 且 `strict == false` 声明的标识符引用。
pub fn onTypeckDeclarationUsage(ctx: *RuleContext, _: *anyopaque, tc: *const analysis.ItemTypeckData) LintError!void {
    const lint_ctx = ctx.lint_ctx orelse return;
    const item = ctx.item orelse return;
    const scope = (try ItemScope.init(ctx)) orelse return;
    const rd = lint_ctx.resolve(ctx.file) catch |err| return mapPlatformError(err);
    const top_def = itemTopDef(lint_ctx, ctx.file, item);
    const lowered = lint_ctx.lower(ctx.file) catch |err| return mapPlatformError(err);
    const when_ctx: analysis.platform.Context = .{
        .db = lint_ctx.db,
        .file = ctx.file,
        .arena = ctx.alloc,
    };
    var deprecated_ranges: std.ArrayListUnmanaged(common.TextRange) = .empty;
    defer deprecated_ranges.deinit(ctx.alloc);
    try collectDeprecatedDeclRanges(ctx.alloc, when_ctx, lowered.hir_file.items, &deprecated_ranges);

    var refs: std.ArrayListUnmanaged(DeclRef) = .empty;
    defer refs.deinit(ctx.alloc);

    for (rd.early_occurrences) |occ| {
        if (occ.range.start < scope.item_range.start or occ.range.end > scope.item_range.end) continue;
        if (!isUsageReferenceKind(occ.kind)) continue;
        const target_def = switch (occ.target) {
            .def => |def| def,
            else => continue,
        };
        try refs.append(ctx.alloc, .{
            .range = occ.range,
            .target = target_def,
            .owner_def = occ.owner_def orelse top_def,
        });
    }
    for (tc.late_occurrences) |occ| {
        if (occ.range.start < scope.item_range.start or occ.range.end > scope.item_range.end) continue;
        if (!isUsageReferenceKind(occ.kind)) continue;
        const target_def = switch (occ.target) {
            .def => |def| def,
            else => continue,
        };
        try refs.append(ctx.alloc, .{
            .range = occ.range,
            .target = target_def,
            .owner_def = occ.owner_def orelse top_def,
        });
    }
    std.mem.sort(DeclRef, refs.items, {}, declRefLessThan);

    var accepted: std.ArrayListUnmanaged(DeclRef) = .empty;
    defer accepted.deinit(ctx.alloc);

    for (refs.items, 0..) |candidate, idx| {
        if (overlapsAccepted(accepted.items, candidate)) continue;
        if (isWiderDuplicate(refs.items, idx)) continue;
        try accepted.append(ctx.alloc, candidate);

        const entry = lint_ctx.getDef(candidate.target) catch |err| return mapPlatformError(err);
        // 宏调用的废弃告警由展开阶段 `macro_usage` 统一发射；与 cjc 一致，语义阶段不再重复。
        if (entry.kind == .macro_) continue;
        const deprecated = entry.annotation.deprecated orelse continue;
        if (deprecated.strict) continue;
        if (candidate.owner_def) |owner| {
            if (analysis.DefId.eql(owner, candidate.target)) continue;
        }
        if (candidate.target.pkg == rd.pkg_id and offsetInAnyRange(deprecated_ranges.items, candidate.range.start)) continue;

        const name = lint_ctx.db.strings.get(entry.name);
        const kind_name = try deprecatedKindName(ctx.alloc, lint_ctx, entry);
        defer if (kind_name.owned) |owned| ctx.alloc.free(owned);
        const since_text: ?[]const u8 = if (deprecated.since) |sid| lint_ctx.db.strings.get(sid) else null;
        const custom_text: ?[]const u8 = if (deprecated.message) |mid| lint_ctx.db.strings.get(mid) else null;

        const message = try buildDeprecatedMessage(ctx.alloc, kind_name.text, name, since_text, custom_text);
        defer ctx.alloc.free(message);

        try ctx.emit(.{
            .rule_id = declaration_usage_rule_id,
            .file = ctx.file,
            .range = candidate.range,
            .message = message,
        });
    }
}

/// 按 cjc 模板拼接 `<kind> '<name>' is deprecated<since><message>`。
fn buildDeprecatedMessage(
    alloc: std.mem.Allocator,
    kind_name: []const u8,
    name: []const u8,
    since_text: ?[]const u8,
    custom_text: ?[]const u8,
) LintError![]const u8 {
    const since_suffix: []const u8 = if (since_text) |since| blk: {
        break :blk std.fmt.allocPrint(alloc, " since {s}{s}", .{ since, trailingPeriod(since) }) catch return error.OutOfMemory;
    } else ".";
    defer if (since_text != null) alloc.free(since_suffix);
    const custom_suffix: []const u8 = if (custom_text) |text| blk: {
        break :blk std.fmt.allocPrint(alloc, " {s}{s}", .{ text, trailingPeriod(text) }) catch return error.OutOfMemory;
    } else "";
    defer if (custom_text != null) alloc.free(custom_suffix);
    return std.fmt.allocPrint(
        alloc,
        "{s} '{s}' is deprecated{s}{s}",
        .{ kind_name, name, since_suffix, custom_suffix },
    ) catch return error.OutOfMemory;
}

/// 类型检查回调：检测 `match` 分支或或模式子模式在结构上永远无法匹配的情形。
pub fn onTypeckUnreachablePattern(ctx: *RuleContext, _: *anyopaque, tc: *const analysis.ItemTypeckData) LintError!void {
    const lint_ctx = ctx.lint_ctx orelse return;
    const item = ctx.item orelse return;
    const scope = (try ItemScope.init(ctx)) orelse return;
    const rd = lint_ctx.resolve(ctx.file) catch |err| return mapPlatformError(err);

    for (scope.lowered_item.nodes) |node| {
        const expr = switch (node) {
            .expr => |e| e,
            else => continue,
        };
        if (expr.* != .match_expr) continue;
        const me = expr.match_expr;
        try checkMatchExpr(ctx, lint_ctx, rd, tc, item, &me);
    }
}

/// 模式常量字面量求值桥接上下文；无局部变量，仅求值字面量表达式。
const PatternLitBridge = struct {
    lint_ctx: *const LintContext,
    file: common.FileId,
    item: common.ItemId,
    env: context_mod.ConstEnv = undefined,

    /// 绑定自引用回调，必须在结构体地址稳定后调用。
    fn bind(self: *PatternLitBridge) void {
        self.env = .{
            .ptr = @ptrCast(self),
            .lookupLocal = lookupLocal,
        };
    }

    /// 字面量求值不使用局部常量表。
    fn lookupLocal(_: *anyopaque, _: []const u8) ?analysis.const_value.ConstValue {
        return null;
    }

    /// 求值模式中的常量字面量表达式。
    fn eval(ptr: *anyopaque, expr: *const common.HirExpr) std.mem.Allocator.Error!?analysis.const_value.ConstValue {
        const self: *PatternLitBridge = @ptrCast(@alignCast(ptr));
        return self.lint_ctx.evalExprConst(self.file, self.item, expr.id(), null, &self.env);
    }
};

/// 检查单个 `match` 表达式的分支模式可达性。
fn checkMatchExpr(
    ctx: *RuleContext,
    lint_ctx: *const LintContext,
    rd: *const analysis.FileResolveData,
    tc: *const analysis.ItemTypeckData,
    item: common.ItemId,
    me: *const common.MatchExpr,
) LintError!void {
    const selector = me.selector orelse return;
    const sel_ty = tc.typeOf(selector.id()) orelse return;
    switch (lint_ctx.db.types.get(sel_ty)) {
        .err, .quest => return,
        else => {},
    }

    var bridge: PatternLitBridge = .{ .lint_ctx = lint_ctx, .file = ctx.file, .item = item };
    bridge.bind();
    const pattern_ctx: pattern_mod.PatternContext = .{
        .db = lint_ctx.db,
        .file = ctx.file,
        .item = item,
        .rd = rd,
        .tc = tc,
        .evaluator = .{ .ctx = &bridge, .eval = PatternLitBridge.eval },
    };
    const decisions = pattern_mod.analyzeStructuralMatchCases(ctx.alloc, &pattern_ctx, me, sel_ty) catch return error.OutOfMemory;
    defer pattern_mod.deinitStructuralMatchCases(ctx.alloc, decisions);

    for (me.cases, 0..) |mc, idx| {
        const pc = switch (mc) {
            .pattern => |pattern_case| pattern_case,
            .expr => continue,
        };
        if (pc.patterns.len == 0) continue;
        const decision = decisions[idx];
        if (decision.case_unreachable) {
            const first = pc.patterns[0].range();
            const last = pc.patterns[pc.patterns.len - 1].range();
            try emitUnreachablePattern(ctx, .{ .start = first.start, .end = last.end });
            continue;
        }
        for (pc.patterns, 0..) |*pat, pat_idx| {
            if (pat_idx < decision.alternatives.len and decision.alternatives[pat_idx]) {
                try emitUnreachablePattern(ctx, pat.range());
            }
        }
    }
}

/// 发射 `unreachable pattern` 诊断。
fn emitUnreachablePattern(ctx: *RuleContext, range: common.TextRange) LintError!void {
    try ctx.emit(.{
        .rule_id = unreachable_pattern_rule_id,
        .file = ctx.file,
        .range = range,
        .message = "unreachable pattern",
    });
}

/// 类型检查回调：检测舍入后下溢归零或低于最小正次规格化数的浮点字面量。
pub fn onTypeckFloatLiteral(ctx: *RuleContext, _: *anyopaque, _: *const analysis.ItemTypeckData) LintError!void {
    const lint_ctx = ctx.lint_ctx orelse return;
    const item = ctx.item orelse return;
    const scope = (try ItemScope.init(ctx)) orelse return;

    var negated_literals: std.AutoHashMapUnmanaged(common.HirId, void) = .empty;
    defer negated_literals.deinit(ctx.alloc);

    for (scope.lowered_item.nodes) |node| {
        const expr = switch (node) {
            .expr => |e| e,
            else => continue,
        };
        if (expr.* != .unary) continue;
        const unary = expr.unary;
        if (unary.op != .neg) continue;
        if (unary.operand.* != .float_lit) continue;
        negated_literals.put(ctx.alloc, unary.operand.float_lit.id, {}) catch return error.OutOfMemory;
    }

    for (scope.lowered_item.nodes) |node| {
        const expr = switch (node) {
            .expr => |e| e,
            else => continue,
        };
        switch (expr.*) {
            .float_lit => |literal| {
                if (negated_literals.contains(literal.id)) continue;
                try checkFloatLiteralAt(ctx, lint_ctx, item, expr.id(), literal.range);
            },
            .unary => |unary| {
                if (unary.op != .neg) continue;
                if (unary.operand.* != .float_lit) continue;
                try checkFloatLiteralAt(ctx, lint_ctx, item, expr.id(), unary.operand.float_lit.range);
            },
            else => {},
        }
    }
}

/// 查询单个浮点字面量（或负号表达式）的上下文类型信息并在下溢时发射诊断。
fn checkFloatLiteralAt(
    ctx: *RuleContext,
    lint_ctx: *const LintContext,
    item: common.ItemId,
    hir: common.HirId,
    range: common.TextRange,
) LintError!void {
    const info = (lint_ctx.floatLiteralInfo(ctx.file, item, hir) catch |err| return mapPlatformError(err)) orelse return;
    if (!info.underflows_to_zero) return;
    const message = std.fmt.allocPrint(
        ctx.alloc,
        "magnitude of floating-point literal too small for type '{s}', minimum is {s}",
        .{ info.ty_name, info.min_subnormal_text },
    ) catch return error.OutOfMemory;
    defer ctx.alloc.free(message);
    try ctx.emit(.{
        .rule_id = float_literal_rule_id,
        .file = ctx.file,
        .range = range,
        .message = message,
    });
}

/// 类型检查回调：检测被前面 `catch` 子句类型覆盖的冗余异常类型模式。
pub fn onTypeckUselessException(ctx: *RuleContext, _: *anyopaque, tc: *const analysis.ItemTypeckData) LintError!void {
    const lint_ctx = ctx.lint_ctx orelse return;
    const item = ctx.item orelse return;
    const scope = (try ItemScope.init(ctx)) orelse return;
    const rd = lint_ctx.resolve(ctx.file) catch |err| return mapPlatformError(err);

    for (scope.lowered_item.nodes) |node| {
        const expr = switch (node) {
            .expr => |e| e,
            else => continue,
        };
        if (expr.* != .try_expr) continue;
        try checkTryExpr(ctx, lint_ctx, rd, tc, item, &expr.try_expr);
    }
}

/// 检查单个 `try` 表达式的 `catch` 子句异常类型冗余性。
fn checkTryExpr(
    ctx: *RuleContext,
    lint_ctx: *const LintContext,
    rd: *const analysis.FileResolveData,
    tc: *const analysis.ItemTypeckData,
    item: common.ItemId,
    te: *const common.TryExpr,
) LintError!void {
    var covered: std.ArrayListUnmanaged(analysis.TypeId) = .empty;
    defer covered.deinit(ctx.alloc);
    var wildcard_covered = false;

    for (te.clauses) |clause| {
        const cc = switch (clause) {
            .catch_ => |catch_clause| catch_clause,
            .handle => continue,
        };
        switch (cc.pattern.*) {
            .wildcard => {
                if (wildcard_covered or try coversExceptionRoot(lint_ctx, covered.items)) {
                    try ctx.emit(.{
                        .rule_id = useless_exception_rule_id,
                        .file = ctx.file,
                        .range = cc.pattern.range(),
                        .message = "useless exception type",
                    });
                } else {
                    wildcard_covered = true;
                }
            },
            .except_type => |cp| {
                if (wildcard_covered) {
                    for (cp.types) |*ty_node| try emitUselessExceptionType(ctx, ty_node.range());
                    continue;
                }
                for (cp.types) |*ty_node| {
                    const ty = resolvedTypeOf(rd, item, ty_node, tc) orelse continue;
                    if (!isDefiniteType(lint_ctx, ty)) continue;
                    var redundant = false;
                    for (covered.items) |prev| {
                        if (try isSubtypeSafe(ctx, lint_ctx, ty, prev)) {
                            redundant = true;
                            break;
                        }
                    }
                    if (redundant) {
                        try emitUselessExceptionType(ctx, ty_node.range());
                    } else {
                        try covered.append(ctx.alloc, ty);
                    }
                }
            },
            else => {},
        }
    }
}

/// 判断已覆盖类型集合是否包含 `Exception` 或 `Error` 根类型。
fn coversExceptionRoot(
    lint_ctx: *const LintContext,
    covered: []const analysis.TypeId,
) LintError!bool {
    const known = lint_ctx.db.types.known;
    const exc_def = known.exception_class;
    const err_def = known.error_class;
    for (covered) |ty| {
        const data = lint_ctx.db.types.get(ty);
        if (data != .nominal) continue;
        const def = data.nominal.def;
        if (exc_def) |root| {
            if (analysis.DefId.eql(def, root)) return true;
        }
        if (err_def) |root| {
            if (analysis.DefId.eql(def, root)) return true;
        }
    }
    return false;
}

/// 在异常类型节点区间发射 `useless exception type` 诊断。
fn emitUselessExceptionType(ctx: *RuleContext, range: common.TextRange) LintError!void {
    if (range.start >= range.end) return;
    try ctx.emit(.{
        .rule_id = useless_exception_rule_id,
        .file = ctx.file,
        .range = range,
        .message = "useless exception type",
    });
}

/// 类型检查回调：检测泛型 `type` 别名中未出现在目标类型里的类型形参。
pub fn onTypeckTypeAliasTypeParams(ctx: *RuleContext, _: *anyopaque, _: *const analysis.ItemTypeckData) LintError!void {
    const lint_ctx = ctx.lint_ctx orelse return;
    const item_id = ctx.item orelse return;
    const scope = (try ItemScope.init(ctx)) orelse return;
    const item = switch (scope.lowered_item.item.*) {
        .type_alias => |alias_item| alias_item,
        else => return,
    };
    if (item.type_params.len == 0) return;

    const def = itemTopDef(lint_ctx, ctx.file, item_id) orelse return;
    const header = lint_ctx.db.typeAliasHeaderOf(def) catch |err| return mapPlatformError(err);
    if (header.type_params.len != item.type_params.len) return;

    const used = ctx.alloc.alloc(bool, item.type_params.len) catch return error.OutOfMemory;
    defer ctx.alloc.free(used);
    @memset(used, false);

    collectUsedTypeAliasParams(lint_ctx.db, header.target, header.type_params, used);

    var unused_count: usize = 0;
    for (used) |flag| {
        if (!flag) unused_count += 1;
    }
    if (unused_count == 0) return;

    var names_buf: std.ArrayListUnmanaged(u8) = .empty;
    defer names_buf.deinit(ctx.alloc);
    var first = true;
    for (item.type_params, 0..) |param, idx| {
        if (used[idx]) continue;
        if (!first) names_buf.appendSlice(ctx.alloc, ",") catch return error.OutOfMemory;
        first = false;
        const item_name = std.fmt.allocPrint(ctx.alloc, "Generics-{s}", .{param.text}) catch return error.OutOfMemory;
        defer ctx.alloc.free(item_name);
        names_buf.appendSlice(ctx.alloc, item_name) catch return error.OutOfMemory;
    }
    const message = std.fmt.allocPrint(
        ctx.alloc,
        "type arg(s) {s} are not used",
        .{names_buf.items},
    ) catch return error.OutOfMemory;
    defer ctx.alloc.free(message);

    const start = item.range.start;
    const single_end = @min(start + 1, ctx.source_text.len);
    try ctx.emit(.{
        .rule_id = typealias_type_params_rule_id,
        .file = ctx.file,
        .range = .{ .start = start, .end = @max(start, single_end) },
        .message = message,
    });
}

/// 判断语义类型是否为给定声明形参之一并标记为已使用。
fn markTypeParamUsed(db: *analysis.Database, ty: analysis.TypeId, type_params: []const analysis.TypeParamRef, used: []bool) void {
    switch (db.types.get(ty)) {
        .type_param => |tp| {
            for (type_params, 0..) |param, idx| {
                if (analysis.TypeParamRef.eql(tp, param)) used[idx] = true;
            }
        },
        else => {},
    }
}

/// 按 cjc `GetTyArgsRecursive` 语义递归遍历语义类型的全部类型实参并标记形参使用。
///
/// 根类型自身不进入集合，因此 `type A<T> = T` 的裸类型形参保持未使用。
pub fn collectUsedTypeAliasParams(
    db: *analysis.Database,
    target: analysis.TypeId,
    type_params: []const analysis.TypeParamRef,
    used: []bool,
) void {
    collectTypeArgsOf(db, target, type_params, used);
}

/// 收集指定语义类型的直接类型实参及其实参的递归类型实参。
fn collectTypeArgsOf(
    db: *analysis.Database,
    ty: analysis.TypeId,
    type_params: []const analysis.TypeParamRef,
    used: []bool,
) void {
    switch (db.types.get(ty)) {
        .nominal => |nominal| {
            for (db.types.getList(nominal.args)) |arg| {
                markTypeParamUsed(db, arg, type_params, used);
                collectTypeArgsOf(db, arg, type_params, used);
            }
        },
        .tuple => |list| {
            for (db.types.getList(list)) |elem| {
                markTypeParamUsed(db, elem, type_params, used);
                collectTypeArgsOf(db, elem, type_params, used);
            }
        },
        .func => |func| {
            for (db.types.getList(func.params)) |param| {
                markTypeParamUsed(db, param, type_params, used);
                collectTypeArgsOf(db, param, type_params, used);
            }
            markTypeParamUsed(db, func.ret, type_params, used);
            collectTypeArgsOf(db, func.ret, type_params, used);
        },
        .cpointer, .raw_array => |elem| {
            markTypeParamUsed(db, elem, type_params, used);
            collectTypeArgsOf(db, elem, type_params, used);
        },
        .varray => |value| {
            markTypeParamUsed(db, value.elem, type_params, used);
            collectTypeArgsOf(db, value.elem, type_params, used);
        },
        else => {},
    }
}

/// 共享测试用诊断发射器状态；实现位于 `support.zig`。
const TestSink = support.TestSink;

test "capture_shadow_variable 在默认参数值帧捕获外层变量时发射诊断" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func b() {
        \\  var myVar: Int64 = 6
        \\  func a(x!: Int64 = myVar) {
        \\    var myVar: Int64 = -6
        \\    x
        \\  }
        \\  a()
        \\}
        \\
    ;
    const file = try db.addWorkspaceFile("/cap/default_param.cj", src, .{});
    const lowered = try db.lower(file);
    const item = common.ItemId.fromIndex(0);
    const tc = try db.typeCheckItem(.{ .file = file, .item = item });

    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    var sink = state.sink();
    var state_marker: u8 = 0;
    const lint_ctx: LintContext = .{
        .db = &db,
        .alloc = gpa,
        .config = &state.config,
        .rules = &state.registry,
        .directives = &state.directives,
        .sink = &sink,
    };
    var rc: RuleContext = .{
        .alloc = gpa,
        .lint_ctx = &lint_ctx,
        .sink = &sink,
        .config = &state.config,
        .rules = &state.registry,
        .rule_id = capture_rule_id,
        .phase = .typeck,
        .file = file,
        .version = 0,
        .item = item,
        .source_text = src,
        .state = @ptrCast(&state_marker),
    };

    try onTypeckCaptureShadow(&rc, &state_marker, tc);
    try std.testing.expectEqual(@as(usize, 1), state.out.items.len);
    const ref_start: u32 = @intCast(std.mem.indexOf(u8, src, "= myVar").? + 2);
    try std.testing.expectEqual(common.TextRange{ .start = ref_start, .end = ref_start + 5 }, state.out.items[0].range);
    try std.testing.expectEqualStrings(capture_rule_id, state.out.items[0].id.?);
    try std.testing.expect(std.mem.startsWith(u8, state.out.items[0].message, "the variable 'myVar' actually captures this decl "));
    try std.testing.expect(std.mem.indexOf(u8, state.out.items[0].message, ":2:3, can not captures the decl ") != null);
    try std.testing.expect(std.mem.endsWith(u8, state.out.items[0].message, ":4:5"));
    try std.testing.expectEqual(@as(usize, 2), state.out.items[0].related.len);
    _ = lowered;
}

test "capture_shadow_variable 忽略无中间同名声明的普通闭包捕获" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func outer() {
        \\  var x: Int64 = 1
        \\  func inner(): Int64 {
        \\    var z = x * 3
        \\    z
        \\  }
        \\  inner()
        \\}
        \\
    ;
    const file = try db.addWorkspaceFile("/cap/no_shadow.cj", src, .{});
    const item = common.ItemId.fromIndex(0);
    const tc = try db.typeCheckItem(.{ .file = file, .item = item });

    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    var sink = state.sink();
    var state_marker: u8 = 0;
    const lint_ctx: LintContext = .{
        .db = &db,
        .alloc = gpa,
        .config = &state.config,
        .rules = &state.registry,
        .directives = &state.directives,
        .sink = &sink,
    };
    var rc: RuleContext = .{
        .alloc = gpa,
        .lint_ctx = &lint_ctx,
        .sink = &sink,
        .config = &state.config,
        .rules = &state.registry,
        .rule_id = capture_rule_id,
        .phase = .typeck,
        .file = file,
        .version = 0,
        .item = item,
        .source_text = src,
        .state = @ptrCast(&state_marker),
    };
    try onTypeckCaptureShadow(&rc, &state_marker, tc);
    try std.testing.expectEqual(@as(usize, 0), state.out.items.len);
}

test "capture_shadow_variable 在中间调用帧存在同名声明时发射诊断" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func outer() {
        \\  var x: Int64 = 1
        \\  func foo() {
        \\    func bar(): Int64 {
        \\      var z = x * 3
        \\      z
        \\    }
        \\    bar()
        \\    var x: Int64 = 2
        \\    x
        \\  }
        \\  foo()
        \\}
        \\
    ;
    const file = try db.addWorkspaceFile("/cap/intermediate.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runTypeckRuleAllItems(&db, file, src, &state, capture_rule_id, onTypeckCaptureShadow);
    try std.testing.expectEqual(@as(usize, 1), state.out.items.len);
    const ref_start: u32 = @intCast(std.mem.indexOf(u8, src, "x * 3").?);
    try std.testing.expectEqual(common.TextRange{ .start = ref_start, .end = ref_start + 1 }, state.out.items[0].range);
    try std.testing.expect(std.mem.indexOf(u8, state.out.items[0].message, ":2:3, can not captures the decl ") != null);
    try std.testing.expect(std.mem.endsWith(u8, state.out.items[0].message, ":9:5"));
}

test "capture_shadow_variable 支持包级顶层变量目标且不报告引用所在函数内同名声明" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\let x = 4
        \\func f() {
        \\    print(x)
        \\    func f1() {
        \\        print(x)
        \\    }
        \\    let f2 = {
        \\        => print(x)
        \\    }
        \\    let x = 99
        \\    f1()
        \\    f2()
        \\}
        \\
    ;
    const file = try db.addWorkspaceFile("/cap/top_level.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runTypeckRuleAllItems(&db, file, src, &state, capture_rule_id, onTypeckCaptureShadow);
    try std.testing.expectEqual(@as(usize, 2), state.out.items.len);
    for (state.out.items) |diag| {
        try std.testing.expect(std.mem.indexOf(u8, diag.message, ":1:1, can not captures the decl ") != null);
        try std.testing.expect(std.mem.endsWith(u8, diag.message, ":10:5"));
    }
    const first_ref: u32 = @intCast(std.mem.indexOf(u8, src, "print(x)").? + "print(".len);
    const f1_ref: u32 = @intCast(std.mem.indexOfPos(u8, src, first_ref + 1, "print(x)").? + "print(".len);
    try std.testing.expectEqual(common.TextRange{ .start = f1_ref, .end = f1_ref + 1 }, state.out.items[0].range);
    const lambda_ref: u32 = @intCast(std.mem.indexOfPos(u8, src, f1_ref + 1, "print(x)").? + "print(".len);
    try std.testing.expectEqual(common.TextRange{ .start = lambda_ref, .end = lambda_ref + 1 }, state.out.items[1].range);
}

test "capture_shadow_variable 排除变量自身初始化器并报告外层变量捕获" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\let c = 1
        \\func foo() {
        \\    let a = 1
        \\    let b = 2
        \\    func foo2() {
        \\        var a = a + c
        \\        var y = a + b
        \\        y
        \\    }
        \\    let c = 1
        \\    foo2()
        \\}
        \\
    ;
    const file = try db.addWorkspaceFile("/cap/self_init.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runTypeckRuleAllItems(&db, file, src, &state, capture_rule_id, onTypeckCaptureShadow);
    try std.testing.expectEqual(@as(usize, 1), state.out.items.len);
    const c_ref: u32 = @intCast(std.mem.indexOf(u8, src, "a + c").? + "a + ".len);
    try std.testing.expectEqual(common.TextRange{ .start = c_ref, .end = c_ref + 1 }, state.out.items[0].range);
    try std.testing.expect(std.mem.indexOf(u8, state.out.items[0].message, "the variable 'c' actually captures this decl ") != null);
    try std.testing.expect(std.mem.indexOf(u8, state.out.items[0].message, ":1:1, can not captures the decl ") != null);
    try std.testing.expect(std.mem.endsWith(u8, state.out.items[0].message, ":10:5"));
}

test "capture_shadow_variable 默认参数值中多次捕获包级变量均报告同名形参" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\var a: Int64 = 1
        \\func foo(a!: Int64 = a + a): Int64 {
        \\    a
        \\}
        \\
    ;
    const file = try db.addWorkspaceFile("/cap/default_param_raw.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runTypeckRuleAllItems(&db, file, src, &state, capture_rule_id, onTypeckCaptureShadow);
    try std.testing.expectEqual(@as(usize, 2), state.out.items.len);
    for (state.out.items) |diag| {
        try std.testing.expect(std.mem.indexOf(u8, diag.message, ":1:1, can not captures the decl ") != null);
        try std.testing.expect(std.mem.endsWith(u8, diag.message, ":2:10"));
    }
}

test "declaration_usage 对废弃函数与类引用发射带种类与 since 的消息" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    _ = try db.addWorkspaceFile(
        "/dep/lib.cj",
        "package lib\n@Deprecated[\"Use newF\", since: \"1.2.3\"]\npublic func oldF(): Unit {}\n@Deprecated[\"Old class\", strict: false]\npublic class OldC {}\n@Deprecated[\"err\", strict: true]\npublic func hardF(): Unit {}\n",
        .{},
    );
    const src =
        \\package app
        \\import lib.*
        \\func run(): Unit {
        \\    oldF()
        \\    let x: OldC = OldC()
        \\    hardF()
        \\}
        \\
    ;
    const file = try db.addWorkspaceFile("/dep/use.cj", src, .{});
    const lowered = try db.lower(file);
    _ = lowered;
    const item = common.ItemId.fromIndex(0);
    const tc = try db.typeCheckItem(.{ .file = file, .item = item });

    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    var sink = state.sink();
    var state_marker: u8 = 0;
    const lint_ctx: LintContext = .{
        .db = &db,
        .alloc = gpa,
        .config = &state.config,
        .rules = &state.registry,
        .directives = &state.directives,
        .sink = &sink,
    };
    var rc: RuleContext = .{
        .alloc = gpa,
        .lint_ctx = &lint_ctx,
        .sink = &sink,
        .config = &state.config,
        .rules = &state.registry,
        .rule_id = declaration_usage_rule_id,
        .phase = .typeck,
        .file = file,
        .version = 0,
        .item = item,
        .source_text = src,
        .state = @ptrCast(&state_marker),
    };
    try onTypeckDeclarationUsage(&rc, &state_marker, tc);
    try std.testing.expect(state.out.items.len >= 2);
    var found_old_f = false;
    var found_old_c = false;
    for (state.out.items) |diag| {
        try std.testing.expectEqualStrings(declaration_usage_rule_id, diag.id.?);
        if (std.mem.startsWith(u8, diag.message, "function 'oldF' is deprecated since 1.2.3. Use newF.")) found_old_f = true;
        if (std.mem.startsWith(u8, diag.message, "class 'OldC' is deprecated. Old class.")) found_old_c = true;
        try std.testing.expect(std.mem.indexOf(u8, diag.message, "hardF") == null);
    }
    try std.testing.expect(found_old_f);
    try std.testing.expect(found_old_c);
}

test "declaration_usage 对构造器、运算符与枚举构造器输出 cjc 种类名" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const lib_src =
        \\package lib
        \\@Deprecated["old class"]
        \\public class C {
        \\    @Deprecated["old ctor"]
        \\    public init() {}
        \\    @Deprecated["old op"]
        \\    public operator func +(rhs: C): C { this }
        \\}
        \\@Deprecated["old enum"]
        \\public enum E {
        \\    | @Deprecated["old variant"] A
        \\}
        \\
    ;
    _ = try db.addWorkspaceFile("/dep/types.cj", lib_src, .{});
    const src =
        \\package app
        \\import lib.*
        \\func run(c: C): Unit {
        \\    let x = C()
        \\    let y = c + c
        \\    let z = E.A
        \\    x
        \\    y
        \\    z
        \\}
        \\
    ;
    const file = try db.addWorkspaceFile("/dep/use_types.cj", src, .{});
    const item = common.ItemId.fromIndex(0);
    const tc = try db.typeCheckItem(.{ .file = file, .item = item });
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runTypeckRuleAllItems(&db, file, src, &state, declaration_usage_rule_id, struct {
        /// 测试用类型检查回调转发器。
        fn call(ctx: *RuleContext, raw: *anyopaque, data: *const analysis.ItemTypeckData) LintError!void {
            return onTypeckDeclarationUsage(ctx, raw, data);
        }
    }.call);
    _ = tc;
    var saw_ctor = false;
    var saw_operator = false;
    var saw_enum_ctor = false;
    for (state.out.items) |diag| {
        if (std.mem.indexOf(u8, diag.message, "constructor 'init' is deprecated") != null) saw_ctor = true;
        if (std.mem.indexOf(u8, diag.message, "operator '+' is deprecated") != null) saw_operator = true;
        if (std.mem.indexOf(u8, diag.message, "enum 'E' constructor 'A' is deprecated") != null) saw_enum_ctor = true;
    }
    try std.testing.expect(saw_ctor);
    try std.testing.expect(saw_operator);
    try std.testing.expect(saw_enum_ctor);
}

test "declaration_usage 跳过同包废弃声明内部的使用" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\package lib
        \\@Deprecated["old"]
        \\public func oldF(): Unit {}
        \\@Deprecated["wrapper"]
        \\public func wrapper(): Unit { oldF() }
        \\
    ;
    const file = try db.addWorkspaceFile("/dep/internal.cj", src, .{});
    const item = common.ItemId.fromIndex(1);
    const tc = try db.typeCheckItem(.{ .file = file, .item = item });

    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    var sink = state.sink();
    var state_marker: u8 = 0;
    const lint_ctx: LintContext = .{
        .db = &db,
        .alloc = gpa,
        .config = &state.config,
        .rules = &state.registry,
        .directives = &state.directives,
        .sink = &sink,
    };
    var rc: RuleContext = .{
        .alloc = gpa,
        .lint_ctx = &lint_ctx,
        .sink = &sink,
        .config = &state.config,
        .rules = &state.registry,
        .rule_id = declaration_usage_rule_id,
        .phase = .typeck,
        .file = file,
        .version = 0,
        .item = item,
        .source_text = src,
        .state = @ptrCast(&state_marker),
    };
    try onTypeckDeclarationUsage(&rc, &state_marker, tc);
    try std.testing.expectEqual(@as(usize, 0), state.out.items.len);
}

test "float_literal_too_small 对 Float16 与 Float32 下溢字面量发射诊断" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func f(): Unit {
        \\  let a: Float16 = 1.9604645e-8
        \\  let b: Float32 = 0.4012984643E-45
        \\  let c: Float32 = 1.0e-30
        \\}
        \\
    ;
    const file = try db.addWorkspaceFile("/flt/a.cj", src, .{});
    const item = common.ItemId.fromIndex(0);
    const tc = try db.typeCheckItem(.{ .file = file, .item = item });

    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    var sink = state.sink();
    var state_marker: u8 = 0;
    const lint_ctx: LintContext = .{
        .db = &db,
        .alloc = gpa,
        .config = &state.config,
        .rules = &state.registry,
        .directives = &state.directives,
        .sink = &sink,
    };
    var rc: RuleContext = .{
        .alloc = gpa,
        .lint_ctx = &lint_ctx,
        .sink = &sink,
        .config = &state.config,
        .rules = &state.registry,
        .rule_id = float_literal_rule_id,
        .phase = .typeck,
        .file = file,
        .version = 0,
        .item = item,
        .source_text = src,
        .state = @ptrCast(&state_marker),
    };
    try onTypeckFloatLiteral(&rc, &state_marker, tc);
    try std.testing.expectEqual(@as(usize, 2), state.out.items.len);
    try std.testing.expectEqualStrings(
        "magnitude of floating-point literal too small for type 'Float16', minimum is 5.960464477539063E-8",
        state.out.items[0].message,
    );
    try std.testing.expectEqualStrings(
        "magnitude of floating-point literal too small for type 'Float32', minimum is 1.40129846E-45",
        state.out.items[1].message,
    );
}

test "useless_exception_type 对前面已捕获 Exception 后的通配捕获发射诊断" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func f(): Unit {
        \\  try {
        \\  } catch (e: Exception) {
        \\  } catch (_) {
        \\  }
        \\}
        \\
    ;
    const file = try db.addWorkspaceFile("/exc/a.cj", src, .{});
    const item = common.ItemId.fromIndex(0);
    const tc = try db.typeCheckItem(.{ .file = file, .item = item });

    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    var sink = state.sink();
    var state_marker: u8 = 0;
    const lint_ctx: LintContext = .{
        .db = &db,
        .alloc = gpa,
        .config = &state.config,
        .rules = &state.registry,
        .directives = &state.directives,
        .sink = &sink,
    };
    var rc: RuleContext = .{
        .alloc = gpa,
        .lint_ctx = &lint_ctx,
        .sink = &sink,
        .config = &state.config,
        .rules = &state.registry,
        .rule_id = useless_exception_rule_id,
        .phase = .typeck,
        .file = file,
        .version = 0,
        .item = item,
        .source_text = src,
        .state = @ptrCast(&state_marker),
    };
    try onTypeckUselessException(&rc, &state_marker, tc);
    try std.testing.expectEqual(@as(usize, 1), state.out.items.len);
    try std.testing.expectEqualStrings("useless exception type", state.out.items[0].message);
    const underscore_start: u32 = @intCast(std.mem.indexOf(u8, src, "(_)").? + 1);
    try std.testing.expectEqual(common.TextRange{ .start = underscore_start, .end = underscore_start + 1 }, state.out.items[0].range);
}

test "typealias_type_parameters 报告未使用形参并保留声明顺序" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\type Arr<T> = Array<Int8>
        \\type Pair<T, U> = Array<U>
        \\type Used<T> = T
        \\
    ;
    const file = try db.addWorkspaceFile("/ta/a.cj", src, .{});
    const lowered = try db.lower(file);
    try std.testing.expectEqual(@as(usize, 3), lowered.lowered_items.len);

    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    var sink = state.sink();
    var state_marker: u8 = 0;
    const lint_ctx: LintContext = .{
        .db = &db,
        .alloc = gpa,
        .config = &state.config,
        .rules = &state.registry,
        .directives = &state.directives,
        .sink = &sink,
    };

    for (0..3) |idx| {
        const item = common.ItemId.fromIndex(@intCast(idx));
        const tc = try db.typeCheckItem(.{ .file = file, .item = item });
        var rc: RuleContext = .{
            .alloc = gpa,
            .lint_ctx = &lint_ctx,
            .sink = &sink,
            .config = &state.config,
            .rules = &state.registry,
            .rule_id = typealias_type_params_rule_id,
            .phase = .typeck,
            .file = file,
            .version = 0,
            .item = item,
            .source_text = src,
            .state = @ptrCast(&state_marker),
        };
        try onTypeckTypeAliasTypeParams(&rc, &state_marker, tc);
    }

    try std.testing.expectEqual(@as(usize, 3), state.out.items.len);
    try std.testing.expectEqualStrings("type arg(s) Generics-T are not used", state.out.items[0].message);
    try std.testing.expectEqualStrings("type arg(s) Generics-T are not used", state.out.items[1].message);
    try std.testing.expectEqualStrings("type arg(s) Generics-T are not used", state.out.items[2].message);
}

/// 类型检查回调函数指针类型，供测试循环调用单个规则。
const TypeckCallback = *const fn (*RuleContext, *anyopaque, *const analysis.ItemTypeckData) LintError!void;

/// 在测试中对文件的全部顶层项依次调用指定类型检查规则。
fn runTypeckRuleAllItems(
    db: *analysis.Database,
    file: common.FileId,
    source: []const u8,
    state: *TestSink,
    rule_id: []const u8,
    callback: TypeckCallback,
) LintError!void {
    const lowered = db.lower(file) catch |err| return mapPlatformError(err);
    var sink = state.sink();
    var state_marker: u8 = 0;
    const lint_ctx: LintContext = .{
        .db = db,
        .alloc = state.arena.allocator(),
        .config = &state.config,
        .rules = &state.registry,
        .directives = &state.directives,
        .sink = &sink,
    };
    for (0..lowered.lowered_items.len) |idx| {
        const item = common.ItemId.fromIndex(@intCast(idx));
        const tc = db.typeCheckItem(.{ .file = file, .item = item }) catch |err| return mapPlatformError(err);
        var rc: RuleContext = .{
            .alloc = state.arena.allocator(),
            .lint_ctx = &lint_ctx,
            .sink = &sink,
            .config = &state.config,
            .rules = &state.registry,
            .rule_id = rule_id,
            .phase = .typeck,
            .file = file,
            .version = 0,
            .item = item,
            .source_text = source,
            .state = @ptrCast(&state_marker),
        };
        try callback(&rc, &state_marker, tc);
    }
}

test "unreachable_pattern_sema 检测类型不兼容模式与已覆盖通配分支" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func f(x: Int64): Int64 {
        \\  let r: Int64 = match (x) {
        \\    case _: Bool => 0
        \\    case _: Int64 => 1
        \\    case _ => 2
        \\  }
        \\  r
        \\}
        \\
    ;
    const file = try db.addWorkspaceFile("/pat/typed.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runTypeckRuleAllItems(&db, file, src, &state, unreachable_pattern_rule_id, onTypeckUnreachablePattern);
    try std.testing.expectEqual(@as(usize, 2), state.out.items.len);
    for (state.out.items) |diag| {
        try std.testing.expectEqualStrings(unreachable_pattern_rule_id, diag.id.?);
        try std.testing.expectEqualStrings("unreachable pattern", diag.message);
    }
    const bool_pattern_start: u32 = @intCast(std.mem.indexOf(u8, src, "_: Bool").?);
    try std.testing.expectEqual(bool_pattern_start, state.out.items[0].range.start);
    const last_wildcard: u32 = @intCast(std.mem.indexOf(u8, src, "case _ => 2").? + 5);
    try std.testing.expectEqual(common.TextRange{ .start = last_wildcard, .end = last_wildcard + 1 }, state.out.items[1].range);
}

test "unreachable_pattern_sema 检测 Option 类型模式后的通配分支" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func g(o: ?Unit): Int64 {
        \\  match (o) {
        \\    case _: ?Unit => 0
        \\    case _ => 1
        \\  }
        \\}
        \\
    ;
    const file = try db.addWorkspaceFile("/pat/option.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runTypeckRuleAllItems(&db, file, src, &state, unreachable_pattern_rule_id, onTypeckUnreachablePattern);
    try std.testing.expectEqual(@as(usize, 1), state.out.items.len);
    const wildcard_start: u32 = @intCast(std.mem.indexOf(u8, src, "case _ => 1").? + 5);
    try std.testing.expectEqual(common.TextRange{ .start = wildcard_start, .end = wildcard_start + 1 }, state.out.items[0].range);
}

test "unreachable_pattern_sema 检测或模式不可达子模式且守卫分支不覆盖后续分支" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func h(x: Int64): Int64 {
        \\  match (x) {
        \\    case _ | 1 => 0
        \\  }
        \\}
        \\func g(x: Int64): Int64 {
        \\  match (x) {
        \\    case 2 where x > 0 => 1
        \\    case _ => 2
        \\  }
        \\}
        \\
    ;
    const file = try db.addWorkspaceFile("/pat/or_pattern.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runTypeckRuleAllItems(&db, file, src, &state, unreachable_pattern_rule_id, onTypeckUnreachablePattern);
    try std.testing.expectEqual(@as(usize, 1), state.out.items.len);
    const const_one_start: u32 = @intCast(std.mem.indexOf(u8, src, "_ | 1").? + 4);
    try std.testing.expectEqual(common.TextRange{ .start = const_one_start, .end = const_one_start + 1 }, state.out.items[0].range);
}

test "unreachable_pattern_sema 在枚举构造器全部覆盖后标记后续分支不可达" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\enum Color {
        \\  | Red
        \\  | Blue
        \\}
        \\func k(c: Color): Int64 {
        \\  match (c) {
        \\    case Red => 0
        \\    case Blue => 1
        \\    case _ => 2
        \\  }
        \\}
        \\func d(c: Color): Int64 {
        \\  match (c) {
        \\    case Red => 0
        \\    case Red => 1
        \\    case _ => 2
        \\  }
        \\}
        \\
    ;
    const file = try db.addWorkspaceFile("/pat/enum_exhaust.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runTypeckRuleAllItems(&db, file, src, &state, unreachable_pattern_rule_id, onTypeckUnreachablePattern);
    try std.testing.expectEqual(@as(usize, 2), state.out.items.len);
    const wildcard_start: u32 = @intCast(std.mem.indexOf(u8, src, "case _ => 2").? + 5);
    try std.testing.expectEqual(common.TextRange{ .start = wildcard_start, .end = wildcard_start + 1 }, state.out.items[0].range);
    const dup_red_start: u32 = @intCast(std.mem.indexOf(u8, src, "case Red => 1").? + 5);
    try std.testing.expectEqual(common.TextRange{ .start = dup_red_start, .end = dup_red_start + 3 }, state.out.items[1].range);
}

test "unreachable_pattern_sema 按载荷区分同名重载枚举构造器" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\enum Over {
        \\  | Tag
        \\  | Tag(Int64)
        \\}
        \\func f(e: Over): Int64 {
        \\  match (e) {
        \\    case Tag => 0
        \\    case Tag(x) => x
        \\  }
        \\}
        \\
    ;
    const file = try db.addWorkspaceFile("/pat/enum_overload.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runTypeckRuleAllItems(&db, file, src, &state, unreachable_pattern_rule_id, onTypeckUnreachablePattern);
    try std.testing.expectEqual(@as(usize, 0), state.out.items.len);
}

test "unreachable_pattern_sema 报告布尔常量模式覆盖与或模式重复子模式" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func f(x: Bool): Int64 {
        \\  match (x) {
        \\    case true | false => 1
        \\    case _ => 2
        \\  }
        \\}
        \\func g(x: Bool): Int64 {
        \\  match (x) {
        \\    case false | false => 0
        \\    case true | true => 1
        \\    case _ => 2
        \\  }
        \\}
        \\
    ;
    const file = try db.addWorkspaceFile("/pat/bool_const.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runTypeckRuleAllItems(&db, file, src, &state, unreachable_pattern_rule_id, onTypeckUnreachablePattern);
    try std.testing.expectEqual(@as(usize, 4), state.out.items.len);
    const f_wild: u32 = @intCast(std.mem.indexOf(u8, src, "case _ => 2").? + 5);
    try std.testing.expectEqual(f_wild, state.out.items[0].range.start);
    const dup_false: u32 = @intCast(std.mem.indexOf(u8, src, "false | false").? + "false | ".len);
    try std.testing.expectEqual(dup_false, state.out.items[1].range.start);
    const dup_true: u32 = @intCast(std.mem.indexOf(u8, src, "true | true").? + "true | ".len);
    try std.testing.expectEqual(dup_true, state.out.items[2].range.start);
    const g_start: u32 = @intCast(std.mem.indexOf(u8, src, "func g").?);
    const g_wild: u32 = @intCast(std.mem.indexOfPos(u8, src, g_start, "case _ => 2").? + 5);
    try std.testing.expectEqual(g_wild, state.out.items[3].range.start);
}

test "unreachable_pattern_sema 按装箱子类型判定函数与元组类型模式不可达" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\interface I {}
        \\struct A <: I {}
        \\func f(x: I) {}
        \\func h() {
        \\  match (f) {
        \\    case _: (A) -> Unit => ()
        \\    case _ => ()
        \\  }
        \\  match ((1, (1, A()))) {
        \\    case _: (Int64, (Int64, I)) => ()
        \\    case _ => ()
        \\  }
        \\}
        \\
    ;
    const file = try db.addWorkspaceFile("/pat/boxed_type.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runTypeckRuleAllItems(&db, file, src, &state, unreachable_pattern_rule_id, onTypeckUnreachablePattern);
    try std.testing.expectEqual(@as(usize, 2), state.out.items.len);
    const func_pat: u32 = @intCast(std.mem.indexOf(u8, src, "_: (A) -> Unit").?);
    try std.testing.expectEqual(func_pat, state.out.items[0].range.start);
    const tuple_pat: u32 = @intCast(std.mem.indexOf(u8, src, "_: (Int64, (Int64, I))").?);
    try std.testing.expectEqual(tuple_pat, state.out.items[1].range.start);
}

test "unreachable_pattern_sema 在泛型未实例化上下文中保守跳过类型模式不可达" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func test1<M>(x: M): Bool {
        \\  match (x) {
        \\    case _: ?M => false
        \\    case _: M => true
        \\    case _ => false
        \\  }
        \\}
        \\
    ;
    const file = try db.addWorkspaceFile("/pat/generic_type.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runTypeckRuleAllItems(&db, file, src, &state, unreachable_pattern_rule_id, onTypeckUnreachablePattern);
    try std.testing.expectEqual(@as(usize, 1), state.out.items.len);
    const last_wild: u32 = @intCast(std.mem.indexOf(u8, src, "case _ => false").? + 5);
    try std.testing.expectEqual(last_wild, state.out.items[0].range.start);
}

test "declaration_usage 对废弃成员访问收窄到字段名区间" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\class C {
        \\  @Deprecated["old field"]
        \\  public var oldField: Int64 = 0
        \\}
        \\func g(c: C): Int64 { c.oldField }
        \\
    ;
    const file = try db.addWorkspaceFile("/dep/member.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runTypeckRuleAllItems(&db, file, src, &state, declaration_usage_rule_id, onTypeckDeclarationUsage);
    try std.testing.expectEqual(@as(usize, 1), state.out.items.len);
    const field_start: u32 = @intCast(std.mem.indexOf(u8, src, "c.oldField").? + 2);
    try std.testing.expectEqual(common.TextRange{ .start = field_start, .end = field_start + @as(u32, @intCast("oldField".len)) }, state.out.items[0].range);
    try std.testing.expectEqualStrings("variable 'oldField' is deprecated. old field.", state.out.items[0].message);
}

test "declaration_usage 对废弃方法调用收窄到方法名区间" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\class C {
        \\  @Deprecated["old method"]
        \\  public func oldMethod(): Unit {}
        \\  public func run(): Unit { oldMethod() }
        \\}
        \\func g(c: C): Unit { c.oldMethod() }
        \\
    ;
    const file = try db.addWorkspaceFile("/dep/method.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runTypeckRuleAllItems(&db, file, src, &state, declaration_usage_rule_id, onTypeckDeclarationUsage);
    try std.testing.expectEqual(@as(usize, 2), state.out.items.len);
    const method_name_start: u32 = @intCast(std.mem.lastIndexOf(u8, src, "oldMethod").?);
    try std.testing.expectEqual(common.TextRange{ .start = method_name_start, .end = method_name_start + @as(u32, @intCast("oldMethod".len)) }, state.out.items[1].range);
}

test "float_literal_too_small 支持负号字面量且跳过未下溢字面量" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func f(): Unit {
        \\  let a: Float16 = -1.9604645e-8
        \\  let b: Float64 = 1.0e-300
        \\}
        \\
    ;
    const file = try db.addWorkspaceFile("/flt/neg.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runTypeckRuleAllItems(&db, file, src, &state, float_literal_rule_id, onTypeckFloatLiteral);
    try std.testing.expectEqual(@as(usize, 1), state.out.items.len);
    const lit_start: u32 = @intCast(std.mem.indexOf(u8, src, "1.9604645e-8").?);
    try std.testing.expectEqual(common.TextRange{ .start = lit_start, .end = lit_start + @as(u32, @intCast("1.9604645e-8".len)) }, state.out.items[0].range);
}

test "useless_exception_type 对重复类型捕获与已捕获后通配捕获发射诊断" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func f(): Unit {
        \\  try {
        \\  } catch (e: Exception) {
        \\  } catch (e2: Exception) {
        \\  } catch (_) {
        \\  }
        \\}
        \\
    ;
    const file = try db.addWorkspaceFile("/exc/dup.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runTypeckRuleAllItems(&db, file, src, &state, useless_exception_rule_id, onTypeckUselessException);
    try std.testing.expectEqual(@as(usize, 2), state.out.items.len);
    for (state.out.items) |diag| {
        try std.testing.expectEqualStrings("useless exception type", diag.message);
    }
}

test "useless_exception_type 忽略前面仅捕获具体子类异常后的通配捕获" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\class MyException <: Exception {}
        \\func f(): Unit {
        \\  try {
        \\  } catch (e: MyException) {
        \\  } catch (_) {
        \\  }
        \\}
        \\
    ;
    const file = try db.addWorkspaceFile("/exc/subtype.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runTypeckRuleAllItems(&db, file, src, &state, useless_exception_rule_id, onTypeckUselessException);
    try std.testing.expectEqual(@as(usize, 0), state.out.items.len);
}

test "declaration_usage 无自定义消息时不追加尾随空格并跳过废弃初始化器上下文" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\package p
        \\@Deprecated
        \\var a: Int64 = 0
        \\@Deprecated
        \\var b: Int64 = a
        \\func use(): Int64 { a }
        \\@Deprecated
        \\class C {
        \\    public func m(): Int64 { a }
        \\}
        \\
    ;
    const file = try db.addWorkspaceFile("/dep/init.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runTypeckRuleAllItems(&db, file, src, &state, declaration_usage_rule_id, onTypeckDeclarationUsage);
    try std.testing.expectEqual(@as(usize, 1), state.out.items.len);
    try std.testing.expectEqualStrings("variable 'a' is deprecated.", state.out.items[0].message);
    const use_ref: u32 = @intCast(std.mem.indexOf(u8, src, "{ a }").? + 2);
    try std.testing.expectEqual(common.TextRange{ .start = use_ref, .end = use_ref + 1 }, state.out.items[0].range);
}

test "typealias_type_parameters 沿别名链展开并替换形参后判断未使用形参" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\class Type<T, K> {
        \\    public init(a: T, b: K) {}
        \\}
        \\type A1<T> = Type<Rune, T>
        \\type B1<X> = A1<X>
        \\type C1<x> = B1<Int64>
        \\type A2<T, K> = Type<Rune, T>
        \\type B2<X> = A2<Int64, X>
        \\
    ;
    const file = try db.addWorkspaceFile("/ta/chain.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runTypeckRuleAllItems(&db, file, src, &state, typealias_type_params_rule_id, onTypeckTypeAliasTypeParams);
    try std.testing.expectEqual(@as(usize, 3), state.out.items.len);
    try std.testing.expectEqualStrings("type arg(s) Generics-x are not used", state.out.items[0].message);
    try std.testing.expectEqualStrings("type arg(s) Generics-K are not used", state.out.items[1].message);
    try std.testing.expectEqualStrings("type arg(s) Generics-X are not used", state.out.items[2].message);
}

test "scopeIsStrictDescendant 对多节点循环与自环终止且保留正常祖先判定" {
    const file = common.FileId{ .index = 9, .generation = 0 };
    const Helper = struct {
        /// 构造测试用作用域节点，父指针以文件内下标表示。
        fn make(f: common.FileId, idx: u32, parent_idx: ?u32) analysis.Scope {
            return .{
                .id = .{ .file = f, .idx = idx },
                .kind = .local_block,
                .parent = if (parent_idx) |p| .{ .file = f, .idx = p } else null,
                .owner_def = null,
                .range = .zero,
                .scope_level = 0,
                .children_start = 0,
                .children_len = 0,
                .locals_start = 0,
                .locals_len = 0,
            };
        }
    };
    const scopes = [_]analysis.Scope{
        Helper.make(file, 0, null),
        Helper.make(file, 1, 2),
        Helper.make(file, 2, 1),
        Helper.make(file, 3, 3),
        Helper.make(file, 4, null),
        Helper.make(file, 5, 4),
    };
    try std.testing.expect(!scopeIsStrictDescendant(&scopes, 0, 1));
    try std.testing.expect(!scopeIsStrictDescendant(&scopes, 0, 3));
    try std.testing.expect(scopeIsStrictDescendant(&scopes, 4, 5));
    try std.testing.expect(!scopeIsStrictDescendant(&scopes, 4, 4));
}

test "typealias_type_parameters 拼接多个未使用形参且不把成员类型名当作形参" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\package demo
        \\public class T {}
        \\type Pair<T, U> = Array<U>
        \\type Both<T, U> = Int64
        \\type Member<T> = demo.T
        \\
    ;
    const file = try db.addWorkspaceFile("/ta/multi.cj", src, .{});
    var state: TestSink = undefined;
    state.init();
    defer state.deinit();
    try runTypeckRuleAllItems(&db, file, src, &state, typealias_type_params_rule_id, onTypeckTypeAliasTypeParams);
    try std.testing.expectEqual(@as(usize, 3), state.out.items.len);
    try std.testing.expectEqualStrings("type arg(s) Generics-T are not used", state.out.items[0].message);
    try std.testing.expectEqualStrings("type arg(s) Generics-T,Generics-U are not used", state.out.items[1].message);
    try std.testing.expectEqualStrings("type arg(s) Generics-T are not used", state.out.items[2].message);
}

test "mapDiagnosticPosition 非合成源恒等映射并丢弃无法精确映射的合成源位置" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src = "func f(): Unit {}\n";
    const file = try db.addWorkspaceFile("/typeck/pos.cj", src, .{});
    const pos = mapDiagnosticPosition(&db, file, 3) orelse return error.TestExpectedPosition;
    try std.testing.expect(common.FileId.eql(file, pos.file));
    try std.testing.expectEqual(@as(u32, 3), pos.offset);

    const synthetic = try db.source.addExpansion("let x = 1\n", .{
        .file = file,
        .call_range = .{ .start = 0, .end = 1 },
        .macro_name = "M",
        .expansion_id = 0,
    }, .{});
    try std.testing.expect(mapDiagnosticPosition(&db, synthetic, 0) == null);
}
