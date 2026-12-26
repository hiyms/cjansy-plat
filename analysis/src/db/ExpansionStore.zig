// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 宏展开编排：根调用收集、逐根提交 provider、按顶层项组装合成源、登记展开记录与位置回溯。
//!
//! `Database` 只保留 `ensureExpansions`/`destroyExpansions`/`mapToOrigin`/`mapToOriginExact` 四个一行转发入口，
//! 写路径与 `gcTypes`/`removeFile` 通过本文件推进与销毁合成源。

const std = @import("std");
const common = @import("common");
const frontend = @import("frontend");
const ids = @import("../ids.zig");
const file_state_mod = @import("FileState.zig");
const package_mod = @import("../resolve/package.zig");
const file_resolve_mod = @import("../resolve/file.zig");
const macro_mod = @import("../macro/Provider.zig");
const expansion_mod = @import("../macro/Expansion.zig");
const when_mod = @import("../platform/When.zig");
const db_mod = @import("Database.zig");

const Database = db_mod.Database;
const ExpansionRecord = expansion_mod.ExpansionRecord;
const FileQueryState = file_state_mod.FileQueryState;
const PackageId = ids.PackageId;
const PlatformError = file_state_mod.PlatformError;

/// 位置映射向上回溯的防御性层数上限：只拦截异常环路，不为展开层数限流。
const max_mapping_depth: usize = 8;

/// 展开期只读上下文：调用点文件的文本、词法单元、语法树与行列索引。
const ExpansionContext = struct {
    db: *Database,
    file: common.FileId,
    text: []const u8,
    tokens: []const common.Token,
    tree: common.SyntaxTree,
    line_index: *common.LineIndex,
};

/// 单个根调用的展开结果（临时内存池）。
const RootOutcome = struct {
    text: []const u8,
    status: expansion_mod.ExpansionStatus,
    diagnostics: []const common.Diagnostic,
    token_origins: []const expansion_mod.TokenOrigin = &.{},
};

/// 一个顶层项待登记的展开结果（临时内存池）。
const PendingExpansion = struct {
    caller_item: common.ItemId,
    /// 不创建合成源：本组没有任何根完成替换（未接入提供方、提供方失败、组装失败，
    /// 或本文件因「宏定义与宏调用同包」整批放弃展开），合成文本与原文逐字相同。
    unsupported: bool = false,
    text: []const u8 = "",
    substitutions: []const expansion_mod.Substitution = &.{},
    diagnostics: []const common.Diagnostic = &.{},
    /// 合成源来源信息。
    macro_name: []const u8 = "",
    call_range: common.TextRange = .{ .start = 0, .end = 0 },
};

/// 登记「本文件整批放弃展开」的空产物记录。
///
/// 宏定义与宏调用位于同一包时编译器整体放弃本包的宏展开
/// （`src/Macro/MacroExpansion.cpp:37-52`、`:412`）：既不提交 provider 也不生成合成源，调用点声明
/// 保持原样。诊断由 `buildPackageState` 统一发射，这里只登记空记录。
fn buildSkippedExpansion(
    alloc: std.mem.Allocator,
    group: expansion_mod.RootGroup,
    pending: *std.ArrayListUnmanaged(PendingExpansion),
) std.mem.Allocator.Error!void {
    try pending.append(alloc, .{ .caller_item = group.caller_item, .unsupported = true });
}

/// 在本次展开的解析结果表中查找调用点 `key` 对应的解析结果。
///
/// 指针内存约定：返回值是纯值结构，不持有内存。
fn findResolution(resolutions: []const file_state_mod.MacroCallResolution, key: common.HirKey) ?file_state_mod.MacroCallResolution {
    for (resolutions) |res| {
        if (res.item != key.item or res.hir != key.hir) continue;
        return res;
    }
    return null;
}

/// 判定解析结果表中是否有调用命中「宏定义与宏调用同包」。
fn hasSamePackageCall(resolutions: []const file_state_mod.MacroCallResolution) bool {
    for (resolutions) |res| {
        if (res.result == .same_package) return true;
    }
    return false;
}

/// 收集产物顶层项下标：区间包含（或等于）任一 `expanded` 替换区间的顶层项。
///
/// 两种形态都选中：产物是一个完整的顶层声明时，产物项区间与替换区间相等；成员级宏调用的
/// 产物落在容器声明内部时，顶层项区间包含替换区间。编译器同样以调用点声明为单位整体替换
/// （`src/Macro/MacroExpansion.cpp:232-249`）。下标天然去重：每个项只在外层循环出现一次。
fn collectProductItems(
    alloc: std.mem.Allocator,
    lowered: *const frontend.LoweredFile,
    substitutions: []const expansion_mod.Substitution,
) std.mem.Allocator.Error![]const common.ItemId {
    var items: std.ArrayListUnmanaged(common.ItemId) = .empty;
    for (lowered.hir_file.items, 0..) |*item, index| {
        const range = package_mod.unwrapMacroItem(item).range();
        for (substitutions) |sub| {
            if (sub.status != .expanded) continue;
            if (range.start >= sub.product_range.end or sub.product_range.start >= range.end) continue;
            try items.append(alloc, common.ItemId.fromIndex(@intCast(index)));
            break;
        }
    }
    return items.toOwnedSlice(alloc);
}

/// 销毁调用点文件的全部合成源，并作废它在本文件里的展开记录。
///
/// 合成源的文件状态、`expansion_index` 条目与 `common.Source` 槽位由 `destroySyntheticFile`
/// 一并移除，同时把调用点文件对应的记录置空并作废 `expanded_version`，等待写路径重建。
/// 收集阶段的分配失败向上返回，避免只销毁一部分合成源而留下指向已释放记录的索引。
pub fn destroyExpansions(db: *Database, caller: common.FileId) PlatformError!void {
    var synthetic: std.ArrayListUnmanaged(common.FileId) = .empty;
    defer synthetic.deinit(db.gpa);
    var it = db.source.iterator();
    while (it.next()) |entry| {
        const origin = db.source.expansionOrigin(entry.id) orelse continue;
        if (!common.FileId.eql(origin.file, caller)) continue;
        try synthetic.append(db.gpa, entry.id);
    }
    for (synthetic.items) |fid| try destroySyntheticFile(db, fid);
}

/// 预收集调用点文件关联的全部合成源后代（含多级展开，子项在前）并预留移除槽位容量。
///
/// 返回值由 `db.gpa` 分配，调用方使用完毕后通过 `db.gpa.free` 释放。本函数可分配失败，
/// 失败时已分配的内存全部释放，不修改 `Source` 或文件状态。成功后供
/// `destroyPreparedExpansions` 在提交阶段无分配地移除这些合成源。
///
/// 指针内存约定：返回切片由 `db.gpa` 分配，调用方不得在无分配提交期修改其中的 `FileId`。
pub fn prepareDestroyExpansions(db: *Database, caller: common.FileId) PlatformError![]const common.FileId {
    var out: std.ArrayListUnmanaged(common.FileId) = .empty;
    errdefer out.deinit(db.gpa);
    try collectExpansionDescendants(db, caller, &out);
    try db.source.reserveFreeSlots(out.items.len);
    return out.toOwnedSlice(db.gpa);
}

/// 递归收集 `parent` 的后代合成源，按子项在前的顺序追加到 `out`。
///
/// 指针内存约定：`out` 仅借用当前调用，通过 `db.gpa` 扩容。
fn collectExpansionDescendants(
    db: *Database,
    parent: common.FileId,
    out: *std.ArrayListUnmanaged(common.FileId),
) PlatformError!void {
    var direct: std.ArrayListUnmanaged(common.FileId) = .empty;
    defer direct.deinit(db.gpa);
    var it = db.source.iterator();
    while (it.next()) |entry| {
        const origin = db.source.expansionOrigin(entry.id) orelse continue;
        if (!common.FileId.eql(origin.file, parent)) continue;
        try direct.append(db.gpa, entry.id);
    }
    for (direct.items) |child| try collectExpansionDescendants(db, child, out);
    for (direct.items) |child| try out.append(db.gpa, child);
}

/// 按 `prepareDestroyExpansions` 产出的顺序无分配地移除合成源并清理调用点展开记录。
///
/// 前提：列表由 `prepareDestroyExpansions` 生成且期间没有新增或删除文件，槽位容量已预留。
/// 本函数不执行分配、不返回错误。
pub fn destroyPreparedExpansions(db: *Database, prepared: []const common.FileId) void {
    for (prepared) |fid| {
        if (db.expansion_index.get(fid)) |rec| {
            if (db.file_states.get(rec.caller)) |caller_fs| {
                if (rec.caller_item.index() < caller_fs.expansions.len) {
                    @constCast(caller_fs.expansions)[rec.caller_item.index()] = null;
                }
                caller_fs.expanded_version = null;
            }
        }
        _ = db.expansion_index.remove(fid);
        if (db.file_states.fetchRemove(fid)) |entry| {
            entry.value.deinit();
            db.gpa.destroy(entry.value);
        }
        db.notifyLintForgetFile(fid);
        db.source.removeReserved(fid);
    }
}

/// 移除单个合成源，并同步作废它在调用点文件里的展开记录。
///
/// 合成源与展开记录是同一个不变量：产物本身还可以是别的合成源的调用点（多级展开），先递归
/// 移除后代；记录存在时把调用点文件的 `expansions[record.caller_item]` 置空并作废它的
/// `expanded_version`，让下一次写路径重建，避免留下指向已删除 `FileId` 的记录。
///
/// 收集后代的分配失败向上返回；`fid` 不是合成源时静默返回。
pub fn destroySyntheticFile(db: *Database, fid: common.FileId) PlatformError!void {
    if (db.source.expansionOrigin(fid) == null) return;
    const record = db.expansion_index.get(fid);

    var children: std.ArrayListUnmanaged(common.FileId) = .empty;
    defer children.deinit(db.gpa);
    var it = db.source.iterator();
    while (it.next()) |entry| {
        const origin = db.source.expansionOrigin(entry.id) orelse continue;
        if (!common.FileId.eql(origin.file, fid)) continue;
        try children.append(db.gpa, entry.id);
    }
    for (children.items) |child| try destroySyntheticFile(db, child);

    if (record) |rec| {
        if (db.file_states.get(rec.caller)) |caller_fs| {
            if (rec.caller_item.index() < caller_fs.expansions.len) {
                @constCast(caller_fs.expansions)[rec.caller_item.index()] = null;
            }
            caller_fs.expanded_version = null;
        }
    }

    _ = db.expansion_index.remove(fid);
    if (db.file_states.fetchRemove(fid)) |entry| {
        entry.value.deinit();
        db.gpa.destroy(entry.value);
    }
    // 合成源文件状态已被移除，同步通过统一通知入口让 lint 会话释放该文件的缓存条目。
    db.notifyLintForgetFile(fid);
    db.source.remove(fid) catch {};
    std.debug.assert(db.expansion_index.get(fid) == null);
}

/// 把文件内区间映射回调用点文件。
///
/// 非合成源按恒等映射返回；合成源按最近一次展开的替换表映射，替换表缺失时退回根调用区间。
/// 无法用单个区间表示时返回 `null`。
pub fn mapToOrigin(db: *Database, file: common.FileId, range: common.TextRange) ?expansion_mod.OriginLocation {
    return mapToOriginDepth(db, file, range, 0);
}

/// 严格映射：产物内区间必须由产物 token 精确映射，映射不唯一、只包含生成文本或缺失
/// `expansion_index` 记录时返回 `null`。
pub fn mapToOriginExact(db: *Database, file: common.FileId, range: common.TextRange) ?expansion_mod.OriginLocation {
    return mapToOriginDepthExact(db, file, range, 0);
}

/// 逐级向上映射；产物本身还可以是合成源（多级展开），因此映射结果需要继续回溯。
fn mapToOriginDepth(db: *Database, file: common.FileId, range: common.TextRange, depth: usize) ?expansion_mod.OriginLocation {
    if (depth > max_mapping_depth) return null;
    const origin = db.source.expansionOrigin(file) orelse return .{ .file = file, .range = range };
    const record = db.expansion_index.get(file) orelse
        return mapToOriginDepth(db, origin.file, origin.call_range, depth + 1);
    const mapped = expansion_mod.mapToOrigin(range, record.substitutions, origin.file) orelse return null;
    return mapToOriginDepth(db, mapped.file, mapped.range, depth + 1);
}

/// 逐级严格映射；任一产物内部区间无法按 token 原始位置精确表示时返回 `null`。
///
/// 缺失 `expansion_index` 记录时不能把任意区间回退成整个 `origin.call_range`：那会把 lint
/// 诊断扩大到宏调用全区间，违背逐级严格映射约定，因此直接返回 `null`。
fn mapToOriginDepthExact(db: *Database, file: common.FileId, range: common.TextRange, depth: usize) ?expansion_mod.OriginLocation {
    if (depth > max_mapping_depth) return null;
    const origin = db.source.expansionOrigin(file) orelse return .{ .file = file, .range = range };
    const record = db.expansion_index.get(file) orelse return null;
    const text: ?[]const u8 = db.fileContent(file) catch null;
    const mapped = expansion_mod.mapToOriginExact(range, record.substitutions, origin.file, text) orelse return null;
    return mapToOriginDepthExact(db, mapped.file, mapped.range, depth + 1);
}

/// 确保文件展开已完成：收集根调用、逐个提交 provider、按顶层项组装合成文本并登记合成源。
///
/// 只由写路径调用：`addWorkspaceFile`/`addExternalFile`（经 `attachNewFileState`）、`updateFile` 末尾、
/// `gcTypes` 的类型池重建之后，以及 `removeFile` 删除合成源后的调用点重建。读路径（`resolve`、
/// `packageState`、`typeCheckItem`、`allDiagnostics`）只消费已准备好的结果：`expanded_version == null`
/// 时 `buildPackageState` 返回 `error.ExpansionNotPrepared`。
///
/// `config.macro == null` 时内置宏仍然展开（不需要提供方），非内置根只写未接入提供方的
/// info 诊断，不创建合成源。产物里残留的宏调用不再递归展开，只报错（见 `collectProductDiagnostics`）。
pub fn ensureExpansions(db: *Database, file: common.FileId) PlatformError!void {
    const fs = db.file_states.get(file) orelse return error.InvalidFileId;
    const src = db.source.get(file) orelse return error.InvalidFileId;
    const src_version = src.version;
    if (fs.expanded_version) |version| if (version == src_version) return;

    const lowered = try db.lower(file);
    const item_count = lowered.hir_file.items.len;

    var tmp_state = std.heap.ArenaAllocator.init(db.gpa);
    defer tmp_state.deinit();
    const tmp = tmp_state.allocator();

    // `--compile-macro` 下宏调用不展开、不提交 worker，但属性 token 的转义/裸 `@`
    // 校验仍按编译器 `CheckAttrTokens` 执行（`macro_expand_invalid_attr_tokens`）。
    if (db.config.compile_macro) {
        var compile_pending: std.ArrayListUnmanaged(PendingExpansion) = .empty;
        var compile_groups = try expansion_mod.collectRootCalls(tmp, lowered);
        compile_groups = try filterInactiveGroups(db, tmp, file, lowered, compile_groups);
        for (compile_groups) |group| {
            for (group.roots) |root| {
                const attr_range = root.call.attributes orelse continue;
                var diags: std.ArrayListUnmanaged(common.Diagnostic) = .empty;
                const source_text = db.fileContent(file) catch "";
                for (fs.tokens, 0..) |tok, ti| {
                    if (tok.span.end <= attr_range.start or tok.span.start >= attr_range.end) continue;
                    if (tok.tag != .at and tok.tag != .at_excl) continue;
                    if (ti > 0 and fs.tokens[ti - 1].tag == .illegal and
                        std.mem.eql(u8, common.token.value(source_text, fs.tokens[ti - 1]).text, "\\") and
                        fs.tokens[ti - 1].span.end == tok.span.start) continue;
                    try diags.append(tmp, .{
                        .file = file,
                        .range = .{ .start = tok.span.start, .end = tok.span.end },
                        .severity = .err,
                        .source = .name_res,
                        .message = "macro attributes contain an unescaped `@`",
                    });
                    break;
                }
                if (diags.items.len == 0) continue;
                try compile_pending.append(tmp, .{
                    .caller_item = group.caller_item,
                    .unsupported = true,
                    .substitutions = &.{},
                    .diagnostics = diags.items,
                    .macro_name = try expansion_mod.macroFullName(tmp, root.call),
                    .call_range = root.range,
                });
            }
        }
        if (compile_pending.items.len == 0) {
            const had_expansions = fs.expansions.len != 0 or fs.macro_calls.len != 0;
            try destroyExpansions(db, file);
            fs.expansions = &.{};
            fs.macro_calls = &.{};
            fs.expanded_version = null;
            _ = fs.expansion_arena.reset(.retain_capacity);
            if (had_expansions and db.source.expansionOrigin(file) == null) {
                try db.invalidatePackageDecls(try db.packageOfFile(file));
            }
            fs.expanded_version = src_version;
            return;
        }
        try rebuildExpansions(db, file, fs, src_version, item_count, compile_pending.items, &.{});
        return;
    }

    // 展开过程中会创建合成源，`Source` 的槽位数组可能重新分配，槽位内部的 `File`
    // 随之搬家。文本与行号索引先复制到临时池，避免继续解引用旧指针。
    const text = try tmp.dupe(u8, src.content());
    var line_index: common.LineIndex = .{};
    defer line_index.deinit(db.gpa);

    var groups = try expansion_mod.collectRootCalls(tmp, lowered);
    // 条件编译先于宏展开：非活跃 @When 声明及其子树不参与宏调用解析与提交。
    groups = try filterInactiveGroups(db, tmp, file, lowered, groups);
    // 宏调用名在这里解析并落盘，是本文件唯一一次解析：展开与 `resolveFile` 都消费这份结果。
    // 没有宏调用的文件不扫描同包宏名，也不构造解析器。
    const resolutions: []const file_state_mod.MacroCallResolution = if (groups.len == 0)
        &.{}
    else
        try resolveMacroCallsForExpansion(db, tmp, file, try db.packageOfFile(file), groups);
    // 自定义注解不参与宏展开：从展开分组中剔除并重算根调用，保留在 `resolutions` 中供语义分析消费。
    groups = try filterCustomAnnotationGroups(tmp, groups, resolutions);
    var pending: std.ArrayListUnmanaged(PendingExpansion) = .empty;

    if (hasSamePackageCall(resolutions)) {
        for (groups) |group| try buildSkippedExpansion(tmp, group, &pending);
    } else {
        const ctx = ExpansionContext{
            .db = db,
            .file = file,
            .text = text,
            .tokens = fs.tokens,
            .tree = try db.parse(file),
            .line_index = &line_index,
        };
        // 未接入提供方时也要逐根走：内置宏不需要提供方，仍要展开；只有非内置根才报
        // 「未接入宏展开提供方」。
        for (groups) |group| {
            try buildGroupExpansion(db, tmp, db.config.macro, ctx, lowered, resolutions, group, &pending);
        }
    }

    if (expansionsMatch(db, tmp, fs, pending.items, resolutions)) {
        fs.expanded_version = src_version;
        return;
    }
    try rebuildExpansions(db, file, fs, src_version, item_count, pending.items, resolutions);
}

/// 过滤非活跃 `@When` 子树中的宏根调用，就地压缩 `groups` 并返回保留部分。
///
/// 条件编译先于宏展开：非活跃的顶层声明、嵌套声明、绑定语句、形参与枚举构造器整棵子树
/// 被编译器删除，其内部宏调用不能进入名字解析或 worker。非活跃区间由
/// `When.collectInactiveRanges` 统一收集，覆盖项、语句项、表达式、形参与枚举构造器位置的
/// 宏展开节点及其输入子树，并直接复用 `When.rangeInsideAny` 判断区间包含，避免与 `When`
/// 侧维护两套分叉的 `SKIP_CHILDREN` 判定与区间辅助函数。
///
/// 展开期求值静默（`Context.diags` 为 `null`），不发射诊断；包级消解与类型检查会再求值一次。
///
/// 指针内存约定：`groups` 与其中每个分组的 `calls`/`roots` 切片由 `alloc` 所属的临时内存池分配；
/// 本函数就地压缩分组顺序，存在非活跃调用时为该分组新分配 `roots`/`calls`（同样由 `alloc` 分配），
/// 旧切片随临时内存池统一释放，调用者不得单独释放。
fn filterInactiveGroups(
    db: *Database,
    alloc: std.mem.Allocator,
    file: common.FileId,
    lowered: *const frontend.LoweredFile,
    groups: []expansion_mod.RootGroup,
) PlatformError![]expansion_mod.RootGroup {
    const when_ctx: when_mod.Context = .{ .db = db, .file = file, .arena = alloc };
    var inactive: std.ArrayListUnmanaged(common.TextRange) = .empty;
    defer inactive.deinit(alloc);

    var kept: usize = 0;
    for (groups) |*group| {
        const li = lowered.lowered_items[group.caller_item.index()];
        inactive.clearRetainingCapacity();
        try when_mod.collectInactiveRanges(when_ctx, alloc, li, &inactive);

        if (inactive.items.len > 0) {
            const roots = try alloc.alloc(expansion_mod.RootCall, group.roots.len);
            var n: usize = 0;
            for (group.roots) |root| {
                if (when_mod.rangeInsideAny(root.range, inactive.items)) continue;
                roots[n] = root;
                n += 1;
            }
            group.roots = roots[0..n];
            const calls = try alloc.alloc(expansion_mod.RootCall, group.calls.len);
            n = 0;
            for (group.calls) |call| {
                if (when_mod.rangeInsideAny(call.range, inactive.items)) continue;
                calls[n] = call;
                n += 1;
            }
            group.calls = calls[0..n];
        }
        if (group.roots.len == 0) continue;
        groups[kept] = group.*;
        kept += 1;
    }
    return groups[0..kept];
}

/// 解析本文件全部宏调用名，产出本次展开使用的唯一一份解析结果表。
///
/// 单段调用名命中本包宏名时结果为 `.same_package`（编译器不允许宏定义与宏调用位于同一包）；
/// 非表达式、无括号调用未命中宏定义时，若命中同包或可见导入中的 `@Annotation` 类则标记为
/// `.custom_annotation`，不参与宏展开。
/// 解析结果由 `rebuildExpansions` 复制进 `FileQueryState.macro_calls`（命中宏定义时的声明原名
/// `symbol_name` 借用自 `StringInterner`，无需也不能由展开内存池释放），`expansionsMatch` 命中时
/// 保留旧表，供 `resolveFile` 写早绑定与诊断。
///
/// 指针内存约定：返回值由 `tmp` 分配，随本次展开的临时内存池释放。
fn resolveMacroCallsForExpansion(
    db: *Database,
    tmp: std.mem.Allocator,
    file: common.FileId,
    pkg: PackageId,
    groups: []const expansion_mod.RootGroup,
) PlatformError![]const file_state_mod.MacroCallResolution {
    var names = try package_mod.collectPackageMacroNames(db, tmp, pkg);
    defer names.deinit(tmp);
    var anno_names = try package_mod.collectPackageAnnotationNames(db, tmp, pkg);
    defer anno_names.deinit(tmp);

    var resolver = try file_resolve_mod.MacroResolver.init(db, tmp, file);
    defer resolver.deinit(db.gpa);

    var out: std.ArrayListUnmanaged(file_state_mod.MacroCallResolution) = .empty;
    for (groups) |group| {
        for (group.calls) |call| {
            const path = call.call.path;
            if (path.len == 0) continue;
            // 内置宏由 `prepareRoot` 直接换成字面量，不进解析表：否则 `resolveFile` 会把它
            // 报成「找不到宏定义」。编译器同样按 `BUILD_IN_MACROS` 先于宏定义查找处理内置宏
            // （`src/Macro/MacroEvaluation.cpp:393-420`）。
            if (expansion_mod.builtinMacro(path) != null) continue;
            const name_range = path[path.len - 1].range;
            var res: file_state_mod.MacroCallResolution = .{
                .item = call.caller_item,
                .hir = call.hir,
                .name_range = name_range,
                .result = .not_found,
            };
            // 只比较单段调用名：编译器的 `GetFullName()` 对同一包内宏声明就是裸标识符。
            if (path.len == 1 and names.contains(path[0].text)) {
                res.result = .same_package;
            } else switch (resolver.resolve(call.call)) {
                .found => |found| {
                    res.result = .{ .found = found.def };
                    // `symbol_name` 借用自 `StringInterner`（随 `Database.deinit` 释放），
                    // 生命周期覆盖整个数据库；解析临时池只持有切片本身，无需再次深拷贝。
                    res.symbol_name = found.symbol_name;
                },
                .ambiguous => res.result = .ambiguous,
                .expect_attributed => res.result = .expect_attributed,
                .expect_plain => res.result = .expect_plain,
                .not_found => {
                    if (!call.call.has_parenthesis) {
                        const is_same_pkg_anno = path.len == 1 and anno_names.contains(path[0].text);
                        if (is_same_pkg_anno or resolver.isCustomAnnotation(call.call)) {
                            res.result = .custom_annotation;
                        }
                    }
                },
            }
            try out.append(tmp, res);
        }
    }
    return out.items;
}

/// 从宏展开分组中剔除已判定为 `.custom_annotation` 的调用，并基于剩余调用重算根调用集合。
///
/// 指针内存约定：返回切片与重算后的 `calls`/`roots` 均分配在 `alloc` 临时池中，调用者不得单独释放。
fn filterCustomAnnotationGroups(
    alloc: std.mem.Allocator,
    groups: []expansion_mod.RootGroup,
    resolutions: []const file_state_mod.MacroCallResolution,
) std.mem.Allocator.Error![]expansion_mod.RootGroup {
    var kept: usize = 0;
    for (groups) |*group| {
        var has_custom = false;
        for (group.calls) |call| {
            if (findResolution(resolutions, .{ .item = call.caller_item, .hir = call.hir })) |res| {
                if (res.result == .custom_annotation) {
                    has_custom = true;
                    break;
                }
            }
        }
        if (!has_custom) {
            groups[kept] = group.*;
            kept += 1;
            continue;
        }
        const filtered_calls = try alloc.alloc(expansion_mod.RootCall, group.calls.len);
        var call_n: usize = 0;
        for (group.calls) |call| {
            if (findResolution(resolutions, .{ .item = call.caller_item, .hir = call.hir })) |res| {
                if (res.result == .custom_annotation) continue;
            }
            filtered_calls[call_n] = call;
            call_n += 1;
        }
        if (call_n == 0) continue;
        const remaining = filtered_calls[0..call_n];
        const filtered_roots = try alloc.alloc(expansion_mod.RootCall, call_n);
        var root_n: usize = 0;
        for (remaining) |call| {
            if (expansion_mod.isInsideOtherInput(call, remaining)) continue;
            filtered_roots[root_n] = call;
            root_n += 1;
        }
        if (root_n == 0) continue;
        group.calls = remaining;
        group.roots = filtered_roots[0..root_n];
        groups[kept] = group.*;
        kept += 1;
    }
    return groups[0..kept];
}

/// 已有合成源是否与新结果逐项一致（文本、替换表、位置映射、诊断、来源区间与解析表均需相同）。
///
/// 解析结果表也要比较：`expanded_version` 命中时保留旧表，而旧表对应的是上一次 lowering 的
/// `(item, hir)` 与名字区间，调用点改名但产物文本恰好不变时不能沿用它。
///
/// 产物内不含单段无括号调用时，残留宏调用集合不依赖同包 `@Annotation` 类名集合，文本、替换表
/// 与基础诊断一致即可直接复用旧记录，不再重新推导残留诊断。仅当 `record.annotation_sensitive`
/// 为真时才加载当前注解名集合，并基于记录中保存的 `product_calls` 描述重新推导诊断与替换标志，
/// 避免匹配期重新 `lower` 合成源；诊断构造由 `deriveProductDiagnostics` 与重建路径共用。
fn expansionsMatch(
    db: *Database,
    tmp: std.mem.Allocator,
    fs: *FileQueryState,
    pending: []const PendingExpansion,
    resolutions: []const file_state_mod.MacroCallResolution,
) bool {
    if (fs.macro_calls.len != resolutions.len) return false;
    for (fs.macro_calls, resolutions) |old, new| {
        if (old.item != new.item or old.hir != new.hir) return false;
        if (old.name_range.start != new.name_range.start or old.name_range.end != new.name_range.end) return false;
        if (!std.mem.eql(u8, old.symbol_name, new.symbol_name)) return false;
        if (!std.meta.eql(old.result, new.result)) return false;
    }

    var existing: usize = 0;
    for (fs.expansions) |slot| {
        if (slot != null) existing += 1;
    }
    if (existing != pending.len) return false;

    var anno_names: std.StringHashMapUnmanaged(void) = .empty;
    defer anno_names.deinit(tmp);
    var anno_loaded = false;
    var anno_fingerprint: u64 = 0;

    for (pending) |item| {
        if (item.caller_item.index() >= fs.expansions.len) return false;
        const record = fs.expansions[item.caller_item.index()] orelse return false;
        if (!substitutionsEqual(record.substitutions, item.substitutions)) return false;
        if (record.base_diagnostic_count != item.diagnostics.len) return false;
        if (record.diagnostics.len < item.diagnostics.len) return false;
        if (!diagnosticsEqual(record.diagnostics[0..item.diagnostics.len], item.diagnostics)) return false;
        if (item.unsupported) {
            if (!common.FileId.eql(record.product_file, common.FileId.invalid)) return false;
            if (record.diagnostics.len != item.diagnostics.len) return false;
            continue;
        }
        const text = db.source.content(record.product_file) catch return false;
        if (!std.mem.eql(u8, text, item.text)) return false;
        const origin = db.source.expansionOrigin(record.product_file) orelse return false;
        if (origin.call_range.start != item.call_range.start or origin.call_range.end != item.call_range.end) return false;
        if (!std.mem.eql(u8, origin.macro_name, item.macro_name)) return false;

        // 产物不含受注解名集合影响的调用时，残留诊断与替换标志不会随注解类变化，直接复用。
        if (!record.annotation_sensitive) continue;

        if (!anno_loaded) {
            const pkg = db.packageOfFile(record.caller) catch return false;
            anno_names = package_mod.collectPackageAnnotationNames(db, tmp, pkg) catch return false;
            anno_fingerprint = annotationNamesFingerprint(&anno_names);
            anno_loaded = true;
        }
        if (record.annotation_names_fingerprint != anno_fingerprint) return false;

        var match_arena = std.heap.ArenaAllocator.init(db.gpa);
        defer match_arena.deinit();
        const derived = deriveProductDiagnostics(
            match_arena.allocator(),
            record.caller,
            record.substitutions,
            item.call_range,
            item.diagnostics,
            record.product_calls,
            &anno_names,
        ) catch return false;
        if (derived.annotation_sensitive != record.annotation_sensitive) return false;
        if (derived.replaces != record.replaces) return false;
        if (!diagnosticsEqual(record.diagnostics, derived.diagnostics)) return false;
    }
    return true;
}

/// 计算同包活跃自定义注解类名集合的稳定指纹（与插入顺序无关）。
///
/// 集合内容或大小变化都会改变结果：每个名字的 64 位哈希同时异或并按位旋转累加，
/// 既保证顺序无关，又降低不同名字集合产生相同指纹的概率。
fn annotationNamesFingerprint(names: *const std.StringHashMapUnmanaged(void)) u64 {
    var acc: u64 = names.count();
    var it = names.iterator();
    while (it.next()) |kv| {
        const h = std.hash.Wyhash.hash(0xA5A5_5A5A, kv.key_ptr.*);
        acc ^= h;
        acc +%= std.math.rotl(u64, h, 29);
    }
    return acc;
}

/// 产物中残留宏调用诊断的固定消息文本（重建与缓存匹配共用同一来源）。
const product_residual_call_message = "宏展开产物中不允许出现宏调用";

/// 产物内单段无括号调用命中当前同包 `@Annotation` 类名集合时按自定义注解处理，不计入残留。
inline fn isCustomAnnotationProductCall(
    call: expansion_mod.ProductCall,
    anno_names: *const std.StringHashMapUnmanaged(void),
) bool {
    const name = call.annotation_name orelse return false;
    return anno_names.contains(name);
}

/// 产物残留宏调用诊断的推导结果。
const ProductDiagnostics = struct {
    /// 基础诊断前缀 + 按当前注解名集合判定的残留宏调用诊断后缀，由调用方传入的分配器分配。
    diagnostics: []const common.Diagnostic,
    /// 产物中不存在残留宏调用，调用点声明可被产物替换。
    replaces: bool,
    /// 产物中存在单段无括号调用（可能被自定义注解类名消歧）。
    annotation_sensitive: bool,
};

/// 单一的产物残留诊断推导函数：重建记录与缓存匹配都通过本函数计算诊断后缀、`replaces`
/// 与 `annotation_sensitive`，避免两处维护重复的映射/消息构造逻辑。
///
/// `calls` 是产物内全部宏调用的描述（`product_range` 使用产物坐标）；`fallback` 是残留调用
/// 无法映射回调用点时使用的根调用区间。`base` 逐项深拷贝到 `a` 后追加残留诊断。
///
/// 指针内存约定：返回值切片及其文本由 `a` 分配，调用方不得单独释放；`base`、`calls`、
/// `substitutions` 与 `anno_names` 仅作只读借用。
fn deriveProductDiagnostics(
    a: std.mem.Allocator,
    file: common.FileId,
    substitutions: []const expansion_mod.Substitution,
    fallback: common.TextRange,
    base: []const common.Diagnostic,
    calls: []const expansion_mod.ProductCall,
    anno_names: *const std.StringHashMapUnmanaged(void),
) std.mem.Allocator.Error!ProductDiagnostics {
    var residual: usize = 0;
    var sensitive = false;
    for (calls) |call| {
        if (call.annotation_name != null) sensitive = true;
        if (isCustomAnnotationProductCall(call, anno_names)) continue;
        residual += 1;
    }

    const out = try a.alloc(common.Diagnostic, base.len + residual);
    try cloneDiagnosticsInto(a, out[0..base.len], base);
    var at: usize = base.len;
    for (calls) |call| {
        if (isCustomAnnotationProductCall(call, anno_names)) continue;
        const mapped = expansion_mod.mapToOrigin(call.range, substitutions, file) orelse
            expansion_mod.OriginLocation{ .file = file, .range = fallback };
        out[at] = .{
            .file = file,
            .range = mapped.range,
            .severity = .err,
            .source = .name_res,
            .message = try a.dupe(u8, product_residual_call_message),
        };
        at += 1;
    }
    return .{
        .diagnostics = out,
        .replaces = residual == 0,
        .annotation_sensitive = sensitive,
    };
}

/// 从产物 `lowered` 收集已完成替换区间内的全部宏调用描述。
///
/// `tmp` 用于临时分组收集；返回的描述切片与其中 `annotation_name` 文本由 `out_alloc` 分配，
/// 随记录所在的展开内存池释放。遍历顺序与 `collectRootCalls` 一致，保证残留诊断后缀顺序稳定。
fn collectProductCallDescriptors(
    tmp: std.mem.Allocator,
    out_alloc: std.mem.Allocator,
    lowered: *const frontend.LoweredFile,
    substitutions: []const expansion_mod.Substitution,
) std.mem.Allocator.Error![]const expansion_mod.ProductCall {
    const groups = try expansion_mod.collectRootCalls(tmp, lowered);
    var count: usize = 0;
    for (groups) |group| {
        for (group.calls) |call| {
            if (expansion_mod.insideExpandedProduct(substitutions, call.range)) count += 1;
        }
    }
    const out = try out_alloc.alloc(expansion_mod.ProductCall, count);
    var at: usize = 0;
    for (groups) |group| {
        for (group.calls) |call| {
            if (!expansion_mod.insideExpandedProduct(substitutions, call.range)) continue;
            const sensitive_name: ?[]const u8 = if (call.call.path.len == 1 and !call.call.has_parenthesis)
                try out_alloc.dupe(u8, call.call.path[0].text)
            else
                null;
            out[at] = .{ .range = call.range, .annotation_name = sensitive_name };
            at += 1;
        }
    }
    return out;
}

/// 比较两份替换表及其中全部 token 原始位置映射。
fn substitutionsEqual(a: []const expansion_mod.Substitution, b: []const expansion_mod.Substitution) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (x.call_range.start != y.call_range.start or x.call_range.end != y.call_range.end) return false;
        if (x.product_range.start != y.product_range.start or x.product_range.end != y.product_range.end) return false;
        if (x.status != y.status) return false;
        if (x.token_origins.len != y.token_origins.len) return false;
        for (x.token_origins, y.token_origins) |ox, oy| {
            if (ox.product_range.start != oy.product_range.start or ox.product_range.end != oy.product_range.end) return false;
            if (ox.origin_range.start != oy.origin_range.start or ox.origin_range.end != oy.origin_range.end) return false;
        }
    }
    return true;
}

/// 比较两份诊断切片的文件、区间、级别、来源与文本。
fn diagnosticsEqual(a: []const common.Diagnostic, b: []const common.Diagnostic) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| {
        if (!common.FileId.eql(x.file, y.file)) return false;
        if (x.range.start != y.range.start or x.range.end != y.range.end) return false;
        if (x.severity != y.severity) return false;
        if (std.meta.activeTag(x.source) != std.meta.activeTag(y.source)) return false;
        switch (x.source) {
            .linter => |lx| {
                if (!std.mem.eql(u8, lx, y.source.linter)) return false;
            },
            else => {},
        }
        if (!std.mem.eql(u8, x.message, y.message)) return false;
        if (x.related.len != y.related.len) return false;
        for (x.related, y.related) |rx, ry| {
            if (rx.range.start != ry.range.start or rx.range.end != ry.range.end) return false;
            if (!std.mem.eql(u8, rx.message, ry.message)) return false;
            if (rx.file == null or ry.file == null) {
                if (rx.file != null or ry.file != null) return false;
            } else if (!common.FileId.eql(rx.file.?, ry.file.?)) return false;
        }
    }
    return true;
}

/// 展开一个顶层项组并组装合成文本，分三步：准备每个根、提交需要提供方的根、按根顺序组装。
///
/// `resolutions` 是本文件宏调用名的解析结果表（由 `ensureExpansions` 生成），宏包绑定与根提交
/// 都从它查 `(item, hir)`，不再重新解析。`prov` 为 `null` 表示未接入展开提供方：内置宏仍展开，
/// 其余根只记 info 并保留调用点原文。
///
/// 同一顶层项的多个根先全部准备成请求再一起提交：实现方提供批量入口时它们被一次性交给引擎，
/// 各根在各自 worker 上并发展开（见 `expandRequests`）。
fn buildGroupExpansion(
    db: *Database,
    tmp: std.mem.Allocator,
    prov: ?macro_mod.Provider,
    ctx: ExpansionContext,
    lowered: *const frontend.LoweredFile,
    resolutions: []const file_state_mod.MacroCallResolution,
    group: expansion_mod.RootGroup,
    pending: *std.ArrayListUnmanaged(PendingExpansion),
) PlatformError!void {
    const item = package_mod.unwrapMacroItem(lowered.lowered_items[group.caller_item.index()].item);
    const item_range = expansion_mod.topItemRange(ctx.tree, item.range()) orelse item.range();

    var products: std.ArrayListUnmanaged(expansion_mod.RootProduct) = .empty;
    var diags: std.ArrayListUnmanaged(common.Diagnostic) = .empty;
    const bindings = try buildMacroBindings(db, tmp, ctx.file, resolutions, group.calls);

    // 准备阶段：不需要提供方的根在这里就产出结尾，其余根构造成请求。
    const preparations = try tmp.alloc(RootPreparation, group.roots.len);
    var requests: std.ArrayListUnmanaged(macro_mod.Request) = .empty;
    var request_roots: std.ArrayListUnmanaged(expansion_mod.RootCall) = .empty;
    for (group.roots, 0..) |root, index| {
        preparations[index] = try prepareRoot(db, tmp, prov, ctx, resolutions, bindings, group, root);
        switch (preparations[index]) {
            .request => |request| {
                try requests.append(tmp, request);
                try request_roots.append(tmp, root);
            },
            .outcome => {},
        }
    }

    // 提交阶段：本组的根一起提交，由引擎在各自 worker 上并发展开。
    const submitted = try tmp.alloc(RootOutcome, requests.items.len);
    if (requests.items.len != 0) {
        // `prepareRoot` 只在接入提供方时产出请求。
        try expandRequests(db, tmp, prov.?, ctx, request_roots.items, requests.items, submitted);
    }

    // 组装阶段：按根顺序还原产物与诊断。请求按根顺序收集，`submitted` 按请求顺序取用。
    var next_request: usize = 0;
    for (preparations, 0..) |preparation, index| {
        const outcome = switch (preparation) {
            .outcome => |outcome| outcome,
            .request => requested: {
                const outcome = submitted[next_request];
                next_request += 1;
                break :requested outcome;
            },
        };
        try products.append(tmp, .{
            .root = group.roots[index],
            .product_text = outcome.text,
            .status = outcome.status,
            .token_origins = outcome.token_origins,
        });
        try diags.appendSlice(tmp, outcome.diagnostics);
    }

    const assembly = expansion_mod.assembleSynthetic(tmp, ctx.text, group.caller_item, item_range, products.items) catch {
        try diags.append(tmp, .{
            .file = ctx.file,
            .range = item_range,
            .severity = .err,
            .source = .name_res,
            .message = "宏展开产物无法与调用点文本拼接",
        });
        try pending.append(tmp, .{
            .caller_item = group.caller_item,
            .unsupported = true,
            .substitutions = &.{},
            .diagnostics = diags.items,
        });
        return;
    };

    const first_root = group.roots[0];
    const first_name = try expansion_mod.macroFullName(tmp, first_root.call);
    try pending.append(tmp, .{
        .caller_item = group.caller_item,
        // 没有任何根完成替换时合成文本与原文逐字相同：再登记合成源只会让同一批
        // 调用被重新收集。
        .unsupported = assembly.substitutions.len == 0,
        .text = assembly.text,
        .substitutions = assembly.substitutions,
        .diagnostics = diags.items,
        .macro_name = first_name,
        .call_range = first_root.range,
    });
}

/// 根调用在提交前的准备结果。
const RootPreparation = union(enum) {
    /// 不需要提供方（内置宏、未接入提供方、解析不到宏定义、请求构造失败）：产物已产出。
    outcome: RootOutcome,
    /// 需要提供方展开：请求已按根构造好，等待提交。
    request: macro_mod.Request,
};

/// 准备一个根调用：不提交提供方的根直接产出结尾，其余根构造成请求。
///
/// `bindings` 是同一顶层项的宏名绑定表，按组算一次后随每个根的请求下发。解析不到宏定义
/// （歧义、未找到、同包）的根不提交 provider：`ambiguous`/`not_found` 的诊断由 `resolveFile` 从
/// `FileQueryState.macro_calls` 统一发射，`same_package` 的诊断由 `buildPackageState` 发射。
/// 内置宏在解析与 provider 调用之前直接产出字面量；`prov` 为 `null` 时非内置根只记 info。
fn prepareRoot(
    db: *Database,
    tmp: std.mem.Allocator,
    prov: ?macro_mod.Provider,
    ctx: ExpansionContext,
    resolutions: []const file_state_mod.MacroCallResolution,
    bindings: []const macro_mod.MacroBinding,
    group: expansion_mod.RootGroup,
    root: expansion_mod.RootCall,
) PlatformError!RootPreparation {
    var diags: std.ArrayListUnmanaged(common.Diagnostic) = .empty;
    const name_range = root.call.path[root.call.path.len - 1].range;

    // 内置宏不需要 provider，也不进宏名解析：先把调用点换成字面量
    // （`src/Macro/MacroEvaluation.cpp:393-420`）。
    if (expansion_mod.builtinMacro(root.call.path)) |builtin| {
        return .{ .outcome = try expandBuiltinRoot(db, tmp, ctx, root, builtin, name_range) };
    }
    if (prov == null) {
        // 未接入提供方是集成状态（`config.macro == null`），不是源码缺陷，因此不用 error。
        try diags.append(tmp, .{
            .file = ctx.file,
            .range = root.range,
            .severity = .info,
            .source = .name_res,
            .message = "未接入宏展开提供方，宏调用保持未展开",
        });
        return .{ .outcome = .{ .text = "", .status = .unsupported, .diagnostics = diags.items } };
    }

    const resolution = findResolution(resolutions, .{ .item = root.caller_item, .hir = root.hir }) orelse
        return .{ .outcome = .{ .text = "", .status = .failed, .diagnostics = diags.items } };
    const found = switch (resolution.result) {
        .found => |def| def,
        else => return .{ .outcome = .{ .text = "", .status = .failed, .diagnostics = diags.items } },
    };
    const macro_package = try db.packageFullName(tmp, found.pkg);

    const request_ctx: expansion_mod.RequestContext = .{
        .text = ctx.text,
        .tokens = ctx.tokens,
        .line_index = ctx.line_index,
        .index_alloc = db.gpa,
        .tree = ctx.tree,
        .file = ctx.file,
        .lexer_features = db.lexer_features,
    };
    const builtin = try builtinValues(db, tmp, ctx, root.range.start);
    var request = expansion_mod.buildRequest(tmp, request_ctx, macro_package, root, group.calls, bindings, builtin) catch {
        try diags.append(tmp, .{
            .file = ctx.file,
            .range = name_range,
            .severity = .err,
            .source = .name_res,
            .message = "宏调用请求无法构造",
        });
        return .{ .outcome = .{ .text = "", .status = .failed, .diagnostics = diags.items } };
    };
    if (db.getDef(found)) |def_entry| {
        request.root.symbol_name = db.strings.get(def_entry.name);
    } else |_| {}
    return .{ .request = request };
}

/// 提交本组的根请求，按请求顺序把根产物填进 `outcomes`。
///
/// `requests.len > 1` 且实现方提供批量入口时一次提交全部根：引擎按会话派发，同一批会话在各自
/// worker 上并发执行，宿主侧因此拿到与编译器 `MultiMacroCalls` 等价的兄弟根并行
/// （`macro-rt/DESIGN.md` §9、§11）。没提供批量入口或只有一个根时逐根提交，产物语义与批量入口
/// 一致：单个根的会话级失败只影响该根。
///
/// 批量入口的整体性失败（内存耗尽、worker 池不可用）为这一批的每个根各记一条 error 诊断，
/// 状态记为 `.failed`。不退回逐根重跑：重跑会把同一批会话再提交一次，宏体的副作用可能执行两遍。
fn expandRequests(
    db: *Database,
    tmp: std.mem.Allocator,
    provider: macro_mod.Provider,
    ctx: ExpansionContext,
    roots: []const expansion_mod.RootCall,
    requests: []const macro_mod.Request,
    outcomes: []RootOutcome,
) PlatformError!void {
    std.debug.assert(roots.len == requests.len and outcomes.len == requests.len);
    if (requests.len > 1) {
        if (provider.vtable.expand_many) |expand_many| {
            const products = try tmp.alloc(macro_mod.Product, requests.len);
            expand_many(provider.ptr, db, requests, products) catch |err| {
                if (err == error.MacroTerminated) {
                    db.macro_terminated_cleanly = true;
                    for (outcomes, roots) |*outcome, root| {
                        outcome.* = try providerTerminatedOutcome(tmp, ctx, root);
                    }
                    return;
                }
                for (outcomes, roots) |*outcome, root| outcome.* = try providerFailureOutcome(tmp, ctx, root, err);
                return;
            };
            for (products, roots, 0..) |product, root, index| {
                outcomes[index] = try productToOutcome(db, tmp, ctx, root, product);
            }
            return;
        }
    }
    for (requests, roots, 0..) |request, root, index| {
        outcomes[index] = try expandRequest(db, tmp, provider, ctx, root, request);
    }
}

/// 提交单个根请求并转换成根产物；提交失败按 `providerFailureOutcome` 处理。
fn expandRequest(
    db: *Database,
    tmp: std.mem.Allocator,
    provider: macro_mod.Provider,
    ctx: ExpansionContext,
    root: expansion_mod.RootCall,
    request: macro_mod.Request,
) PlatformError!RootOutcome {
    const product = provider.vtable.expand(provider.ptr, db, request) catch |err| {
        if (err == error.MacroTerminated) {
            db.macro_terminated_cleanly = true;
            return providerTerminatedOutcome(tmp, ctx, root);
        }
        return providerFailureOutcome(tmp, ctx, root, err);
    };
    return productToOutcome(db, tmp, ctx, root, product);
}

/// provider 整体失败时一个根的产物：一条带错误名的 error 诊断，状态 `.failed`。
fn providerFailureOutcome(
    tmp: std.mem.Allocator,
    ctx: ExpansionContext,
    root: expansion_mod.RootCall,
    err: macro_mod.Error,
) PlatformError!RootOutcome {
    var diags: std.ArrayListUnmanaged(common.Diagnostic) = .empty;
    try diags.append(tmp, .{
        .file = ctx.file,
        .range = root.range,
        .severity = .err,
        .source = .name_res,
        .message = try std.fmt.allocPrint(tmp, "宏展开失败：{s}", .{@errorName(err)}),
    });
    return .{ .text = "", .status = .failed, .diagnostics = diags.items };
}

/// 宏体主动结束执行进程时一个根的产物：不产生诊断，也不替换调用点文本。
fn providerTerminatedOutcome(
    tmp: std.mem.Allocator,
    ctx: ExpansionContext,
    root: expansion_mod.RootCall,
) PlatformError!RootOutcome {
    _ = tmp;
    _ = ctx;
    _ = root;
    return .{ .text = "", .status = .failed, .diagnostics = &.{} };
}

/// 一个根的 provider 产物转换成根产物：向下传递该根的展开状态、失败原因与宏体诊断。
fn productToOutcome(
    db: *Database,
    tmp: std.mem.Allocator,
    ctx: ExpansionContext,
    root: expansion_mod.RootCall,
    product: macro_mod.Product,
) PlatformError!RootOutcome {
    var diags: std.ArrayListUnmanaged(common.Diagnostic) = .empty;
    var status: expansion_mod.ExpansionStatus = .expanded;
    for (product.calls) |call| {
        if (call.range.start != root.range.start or call.range.end != root.range.end) continue;
        if (call.status == .failed) {
            status = .failed;
            if (call.reason) |reason| {
                try diags.append(tmp, .{
                    .file = ctx.file,
                    .range = root.range,
                    .severity = .err,
                    .source = .name_res,
                    .message = try std.fmt.allocPrint(tmp, "宏展开失败：{s}", .{reason}),
                });
            }
        } else if (call.status == .skipped) {
            status = .failed;
        }
    }
    for (product.diagnostics) |diag| {
        const range = try positionRange(db, ctx.file, diag.begin, diag.end);
        try diags.append(tmp, .{
            .file = ctx.file,
            .range = range,
            .severity = diag.severity,
            .source = .name_res,
            .message = if (diag.hint.len == 0)
                try tmp.dupe(u8, diag.message)
            else
                try std.fmt.allocPrint(tmp, "{s}（{s}）", .{ diag.message, diag.hint }),
        });
    }

    // provider 的产物文本只在下次 `expand`/`expand_many` 前有效，必须复制到本次展开的内存池。
    const text = if (status == .expanded) try tmp.dupe(u8, product.product_text) else "";
    const origins = if (status == .expanded)
        try convertProductTokenOrigins(db, tmp, ctx, root, product.product_tokens)
    else
        &.{};
    return .{ .text = text, .status = status, .diagnostics = diags.items, .token_origins = origins };
}

/// 把 provider 返回的产物 token 坐标换算成调用点文件区间。
///
/// 只接受 `file_id` 为 `0` 或等于调用点文件标识（`ctx.file.index`）的 token；其它文件的 token
/// 即使行列落在 `root.range` 内也不进入映射（`macro-rt` 已将外部文件位置改写为调用点起点，
/// 此处为自定义 provider 直接构造的 `ProductTokenOrigin` 补充同一约束）。再按起点与标签命中调用点
/// 词法单元表且完整落在 `root.range` 内的 token 才保留；宏体生成、位置回退到调用点起点的 token、
/// 位置无效或产物区间倒置的 token 不进入映射，让对应诊断沿用整个根调用区间的粗略映射。
/// 返回值在写入替换表前按 `product_range.start` 升序排序，满足 `Substitution.token_origins`
/// 的升序不变量。
///
/// 指针内存约定：返回值由 `tmp` 分配，随本次展开的临时内存池释放。
fn convertProductTokenOrigins(
    db: *Database,
    tmp: std.mem.Allocator,
    ctx: ExpansionContext,
    root: expansion_mod.RootCall,
    product_tokens: []const macro_mod.ProductTokenOrigin,
) PlatformError![]const expansion_mod.TokenOrigin {
    if (product_tokens.len == 0) return &.{};
    var origins: std.ArrayListUnmanaged(expansion_mod.TokenOrigin) = .empty;
    for (product_tokens) |token| {
        if (token.file_id != 0 and token.file_id != ctx.file.index) continue;
        if (token.line <= 0 or token.column <= 0) continue;
        if (token.product_range.start > token.product_range.end) continue;
        const position: common.Position = .{
            .line = @intCast(token.line - 1),
            .column = @intCast(token.column - 1),
        };
        const offset = db.source.offsetOf(ctx.file, position) catch continue;
        if (offset < root.range.start or offset >= root.range.end) continue;
        const source_token = callerTokenAt(ctx.tokens, offset, token.tag) orelse continue;
        if (source_token.span.start < root.range.start or source_token.span.end > root.range.end) continue;
        try origins.append(tmp, .{
            .product_range = token.product_range,
            .origin_range = .{ .start = source_token.span.start, .end = source_token.span.end },
        });
    }
    std.mem.sort(expansion_mod.TokenOrigin, origins.items, {}, expansion_mod.tokenOriginOrder);
    return origins.items;
}

/// 在调用点词法单元表中按起点与标签查找 token；不存在时返回 `null`。
fn callerTokenAt(tokens: []const common.Token, offset: u32, tag: common.TokenTag) ?common.Token {
    var lo: usize = 0;
    var hi: usize = tokens.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (tokens[mid].span.start < offset) lo = mid + 1 else hi = mid;
    }
    while (lo < tokens.len and tokens[lo].span.start == offset) : (lo += 1) {
        if (tokens[lo].tag == tag) return tokens[lo];
    }
    return null;
}

/// 展开内置宏：把调用点直接换成字面量，不进入宏名解析与 provider。
///
/// 与编译器 `HandleBeforeMacroCallEval`（`src/Macro/MacroEvaluation.cpp:393-420`）一致：根调用带
/// `[...]` 属性时记一条 error，带 `(...)` 实参时再记一条 error，但仍照常产出字面量。
/// `sourcePackage` 取本文件所属包的全名，`sourceFile` 取调用点文件的路径（合成源回溯到最外层
/// 调用点，没有路径时为空串），`sourceLine` 取 `@` 所在行号。产物是源码文本，因此字符串值
/// 必须按字面量转义。
fn expandBuiltinRoot(
    db: *Database,
    tmp: std.mem.Allocator,
    ctx: ExpansionContext,
    root: expansion_mod.RootCall,
    builtin: expansion_mod.BuiltinMacro,
    name_range: common.TextRange,
) PlatformError!RootOutcome {
    var diags: std.ArrayListUnmanaged(common.Diagnostic) = .empty;
    if (root.call.attributes != null) {
        try diags.append(tmp, .{
            .file = ctx.file,
            .range = name_range,
            .severity = .err,
            .source = .name_res,
            .message = "内置宏不支持属性参数",
        });
    }
    // 括号里有实参才算带参数：`@sourceLine()` 是合法的调用写法，编译器按 `args.empty()`
    // 判定（`src/Macro/MacroEvaluation.cpp:397-399`）。
    if (root.call.has_parenthesis and expansion_mod.hasArgumentTokens(ctx.tokens, root.call.input)) {
        try diags.append(tmp, .{
            .file = ctx.file,
            .range = name_range,
            .severity = .err,
            .source = .name_res,
            .message = "内置宏不支持参数",
        });
    }

    const text = switch (builtin) {
        .source_package => try cangjieStringLiteral(tmp, try db.packageFullName(tmp, try db.packageOfFile(ctx.file))),
        .source_file => try cangjieStringLiteral(tmp, callSitePath(db, ctx.file) orelse ""),
        .source_line => try std.fmt.allocPrint(tmp, "{d}", .{try lineOfOffset(db, ctx, root.range.start)}),
    };
    return .{ .text = text, .status = .expanded, .diagnostics = diags.items };
}

/// 内置宏在请求里的取值，供 `Expansion.expandBuiltinAttrs` 展开属性列表里的同名调用。
///
/// `at_offset` 是根调用 `@` 在调用点文件中的偏移。
///
/// 指针内存约定：返回的 `package` 与 `file` 由 `tmp` 分配，随本次展开的临时内存池释放。
fn builtinValues(
    db: *Database,
    tmp: std.mem.Allocator,
    ctx: ExpansionContext,
    at_offset: u32,
) PlatformError!expansion_mod.BuiltinValues {
    return .{
        .package = try db.packageFullName(tmp, try db.packageOfFile(ctx.file)),
        .file = callSitePath(db, ctx.file) orelse "",
        .line = try lineOfOffset(db, ctx, at_offset),
    };
}

/// 调用点文件的磁盘路径；合成源向上回溯到最外层调用点文件。
///
/// 合成源没有磁盘路径（`common.Source.addExpansion` 不登记路径），因此逐级跟随
/// `Source.expansionOrigin` 直到找到带路径的文件。
///
/// 指针内存约定：返回值借用自 `Source` 的文件记录，文件被移除前有效。
fn callSitePath(db: *Database, file: common.FileId) ?[]const u8 {
    var cur = file;
    var depth: usize = 0;
    while (depth <= max_mapping_depth) : (depth += 1) {
        const f = db.source.get(cur) orelse return null;
        if (f.path) |path| return path;
        const origin = f.origin orelse return null;
        cur = origin.file;
    }
    return null;
}

/// 调用点文件偏移对应的 1 基行号。
fn lineOfOffset(db: *Database, ctx: ExpansionContext, offset: u32) PlatformError!u32 {
    return (try ctx.line_index.lineOf(db.gpa, ctx.text, offset)) + 1;
}

/// 把 `text` 写成仓颉单行字符串字面量（含首尾双引号）。
///
/// 转义 `\`、`"` 与前四个控制字符，其余控制字符写成 `\u{...}`；其它字节原样保留（源码是
/// UTF-8，逐字节复制仍然是合法的字面量内容）。
///
/// 指针内存约定：返回值由 `alloc` 分配，调用方负责释放。
fn cangjieStringLiteral(alloc: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    try out.append(alloc, '"');
    for (text) |c| switch (c) {
        '\\' => try out.appendSlice(alloc, "\\\\"),
        '"' => try out.appendSlice(alloc, "\\\""),
        '\n' => try out.appendSlice(alloc, "\\n"),
        '\r' => try out.appendSlice(alloc, "\\r"),
        '\t' => try out.appendSlice(alloc, "\\t"),
        else => if (c < 0x20 or c == 0x7f)
            try out.print(alloc, "\\u{{{x}}}", .{c})
        else
            try out.append(alloc, c),
    };
    try out.append(alloc, '"');
    return out.toOwnedSlice(alloc);
}

/// 把宏体上报的 1 基行列区间换算成调用点文件的字节区间。
///
/// 指针内存约定：返回值是纯值结构，不持有内存。
///
/// 行列越界或小于 1 说明 worker 与调用点文件对坐标的理解不一致，属内部错误：
/// 返回 `error.InvalidPosition`，不退回到宏名区间。
fn positionRange(
    db: *Database,
    file: common.FileId,
    begin: macro_mod.Position,
    end: macro_mod.Position,
) PlatformError!common.TextRange {
    if (begin.line < 1 or begin.column < 1 or end.line < 1 or end.column < 1) return error.InvalidPosition;
    const start = try db.offsetOf(file, .{
        .line = @intCast(begin.line - 1),
        .column = @intCast(begin.column - 1),
    });
    const stop = try db.offsetOf(file, .{
        .line = @intCast(end.line - 1),
        .column = @intCast(end.column - 1),
    });
    if (stop < start) return error.InvalidPosition;
    return .{ .start = start, .end = stop };
}

/// 为同一顶层项内的全部调用构造「宏全名 → 宏包」绑定，随请求下发给 worker。
///
/// 只从解析结果表取已解析到宏定义的调用；解析不到（歧义、未找到、同包）的调用不产生绑定：
/// 它们展开时会在 worker 侧因宏包缺失而失败，嵌套调用若要真正展开就必须先解析成功。
///
/// 指针内存约定：返回切片与其内容由 `tmp` 分配，随本次展开的内存池释放。
fn buildMacroBindings(
    db: *Database,
    tmp: std.mem.Allocator,
    file: common.FileId,
    resolutions: []const file_state_mod.MacroCallResolution,
    calls: []const expansion_mod.RootCall,
) PlatformError![]const macro_mod.MacroBinding {
    var out: std.ArrayListUnmanaged(macro_mod.MacroBinding) = .empty;
    var resolver = try file_resolve_mod.MacroResolver.init(db, tmp, file);
    defer resolver.deinit(db.gpa);
    try resolver.collectVisibleBindings(tmp, &out);
    for (calls) |call| {
        const resolution = findResolution(resolutions, .{ .item = call.caller_item, .hir = call.hir }) orelse continue;
        const found = switch (resolution.result) {
            .found => |def| def,
            else => continue,
        };
        const entry = db.getDef(found) catch continue;
        const symbol_name = db.strings.get(entry.name);
        const package_name = try db.packageFullName(tmp, found.pkg);
        const full_name = try expansion_mod.macroFullName(tmp, call.call);
        var exists = false;
        for (out.items) |existing| {
            if (std.mem.eql(u8, existing.name, full_name) and
                std.mem.eql(u8, existing.package, package_name) and
                std.mem.eql(u8, existing.symbol_name, symbol_name) and
                existing.parameter_count == entry.macro_params)
            {
                exists = true;
                break;
            }
        }
        if (!exists) try out.append(tmp, .{
            .name = full_name,
            .package = package_name,
            .symbol_name = symbol_name,
            .parameter_count = entry.macro_params,
        });
    }
    return out.items;
}

/// 登记展开结果：先销毁本文件的旧合成源，再失效包声明，最后重置 arena 重建。
///
/// 工作区与外部文件还要失效本包及下游的包声明（新产物的声明集会变）；合成源是别的文件展开的
/// 产物，包声明由调用点文件负责，因此它只销毁自己和后代。
///
/// `resolutions` 是本文件的宏调用名解析结果表，元素数组复制进 `fs.macro_calls`（与 `expansions`
/// 同属 `expansion_arena`）；其中 `symbol_name` 文本借用自全局 `StringInterner`，随数据库释放。
fn rebuildExpansions(
    db: *Database,
    file: common.FileId,
    fs: *FileQueryState,
    version: u32,
    item_count: usize,
    pending: []const PendingExpansion,
    resolutions: []const file_state_mod.MacroCallResolution,
) PlatformError!void {
    const pkg = try db.packageOfFile(file);
    try destroyExpansions(db, file);
    if (db.source.expansionOrigin(file) == null) try db.invalidatePackageDecls(pkg);

    fs.expansions = &.{};
    fs.macro_calls = &.{};
    fs.expanded_version = null;
    _ = fs.expansion_arena.reset(.retain_capacity);
    const a = fs.expansion_arena.allocator();
    const caller_extra = (db.source.get(file) orelse return error.InvalidFileId).extra;

    var tmp_state = std.heap.ArenaAllocator.init(db.gpa);
    defer tmp_state.deinit();
    const tmp = tmp_state.allocator();
    var anno_names = try @import("../resolve/package.zig").collectPackageAnnotationNames(db, tmp, pkg);
    defer anno_names.deinit(tmp);
    const anno_fingerprint = annotationNamesFingerprint(&anno_names);

    // `symbol_name` 借用自 `StringInterner`（生命周期覆盖整个 `Database`），
    // 复制元素本身即可，无需把声明名文本再深拷贝进 `expansion_arena`。
    const cloned_resolutions = try a.dupe(file_state_mod.MacroCallResolution, resolutions);

    const slots = try a.alloc(?*const ExpansionRecord, item_count);
    @memset(slots, null);

    for (pending, 0..) |item, index| {
        const record = try a.create(ExpansionRecord);
        if (item.unsupported) {
            record.* = .{
                .caller = file,
                .caller_item = item.caller_item,
                .product_file = common.FileId.invalid,
                .substitutions = try cloneSubstitutions(a, item.substitutions),
                .product_items = &.{},
                .diagnostics = try cloneDiagnostics(a, item.diagnostics),
                .base_diagnostic_count = @intCast(item.diagnostics.len),
            };
        } else {
            const synthetic = try db.source.addExpansion(item.text, .{
                .file = file,
                .call_range = item.call_range,
                .macro_name = item.macro_name,
                .expansion_id = @intCast(index),
            }, caller_extra);
            const synthetic_state = try db.createFileState(synthetic);
            synthetic_state.last_pkg = pkg;
            _ = try db.parse(synthetic);
            const synthetic_lowered = try db.lower(synthetic);
            const product_calls = try collectProductCallDescriptors(tmp, a, synthetic_lowered, item.substitutions);
            const derived = try deriveProductDiagnostics(
                a,
                file,
                item.substitutions,
                item.call_range,
                item.diagnostics,
                product_calls,
                &anno_names,
            );
            record.* = .{
                .caller = file,
                .caller_item = item.caller_item,
                .product_file = synthetic,
                .substitutions = try cloneSubstitutions(a, item.substitutions),
                .product_items = try collectProductItems(a, synthetic_lowered, item.substitutions),
                .diagnostics = derived.diagnostics,
                .replaces = derived.replaces,
                .base_diagnostic_count = @intCast(item.diagnostics.len),
                .annotation_sensitive = derived.annotation_sensitive,
                .annotation_names_fingerprint = anno_fingerprint,
                .product_calls = product_calls,
            };
            try db.expansion_index.put(db.gpa, synthetic, record);
        }
        if (item.caller_item.index() < slots.len) slots[item.caller_item.index()] = record;
    }

    fs.expansions = slots;
    fs.macro_calls = cloned_resolutions;
    fs.expanded_version = version;
}

/// 深拷贝替换表及其每个替换的 token 原始位置映射。
///
/// 指针内存约定：返回值与嵌套切片均由 `a` 分配，随 `ExpansionRecord` 所在的展开内存池释放。
fn cloneSubstitutions(
    a: std.mem.Allocator,
    items: []const expansion_mod.Substitution,
) std.mem.Allocator.Error![]const expansion_mod.Substitution {
    const out = try a.alloc(expansion_mod.Substitution, items.len);
    for (items, 0..) |item, index| {
        out[index] = item;
        if (item.token_origins.len != 0) {
            out[index].token_origins = try a.dupe(expansion_mod.TokenOrigin, item.token_origins);
        }
    }
    return out;
}

/// 深拷贝诊断到目标分配器：`message` 与 `related[].message` 一并复制。
///
/// 待登记的诊断来自展开期的临时内存池与 provider 自持内存，两者在记录存活期内都不再保证有效，
/// 因此记录里的诊断必须自带文本。
fn cloneDiagnostics(a: std.mem.Allocator, items: []const common.Diagnostic) std.mem.Allocator.Error![]const common.Diagnostic {
    const out = try a.alloc(common.Diagnostic, items.len);
    try cloneDiagnosticsInto(a, out, items);
    return out;
}

/// 把诊断逐项深拷贝进 `out`（长度必须等于 `items.len`）。
///
/// 指针内存约定：`out` 由调用方提供，其中的消息文本由 `a` 分配，随记录所在的展开内存池释放。
fn cloneDiagnosticsInto(a: std.mem.Allocator, out: []common.Diagnostic, items: []const common.Diagnostic) std.mem.Allocator.Error!void {
    for (items, 0..) |item, i| {
        out[i] = item;
        out[i].message = try a.dupe(u8, item.message);
        if (item.related.len == 0) continue;
        const related = try a.alloc(common.RelatedInfo, item.related.len);
        for (item.related, 0..) |rel, j| {
            related[j] = rel;
            related[j].message = try a.dupe(u8, rel.message);
        }
        out[i].related = related;
    }
}

test "内置宏字符串字面量转义反斜杠、引号与控制字符" {
    const gpa = std.testing.allocator;
    const literal = try cangjieStringLiteral(gpa, "a\\b\"c\nd\re\tf\x01g");
    defer gpa.free(literal);
    try std.testing.expectEqualStrings("\"a\\\\b\\\"c\\nd\\re\\tf\\u{1}g\"", literal);
}

test "严格映射在缺失展开记录时返回 null 而普通映射保留回退" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const caller = try db.addWorkspaceFile("/strict/missing.cj", "public class Base {}", .{});
    const synthetic = try db.source.addExpansion("public class Product {}", .{
        .file = caller,
        .call_range = .{ .start = 0, .end = 10 },
        .macro_name = "strict.M",
        .expansion_id = 0,
    }, .{});
    _ = try db.createFileState(synthetic);

    const loose = db.mapToOrigin(synthetic, .{ .start = 2, .end = 5 }) orelse return error.TestExpectedOrigin;
    try std.testing.expect(common.FileId.eql(caller, loose.file));
    try std.testing.expectEqual(common.TextRange{ .start = 0, .end = 10 }, loose.range);
    try std.testing.expect(db.mapToOriginExact(synthetic, .{ .start = 2, .end = 5 }) == null);
}

test "非活跃 @When 声明里的宏调用不参与展开解析" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const inactive_src =
        \\package demo.inactive
        \\
        \\@When[os == "Windows"]
        \\class InactiveC {
        \\    @UnknownDeclMacro()
        \\    func f() {}
        \\}
    ;
    const inactive_file = try db.addWorkspaceFile("/demo/inactive.cj", inactive_src, .{});
    const inactive_diags = try db.allDiagnostics(gpa, inactive_file);
    defer gpa.free(inactive_diags);
    try std.testing.expectEqual(@as(usize, 0), inactive_diags.len);
    const inactive_fs = db.file_states.get(inactive_file) orelse return error.MissingFileState;
    try std.testing.expectEqual(@as(usize, 0), inactive_fs.macro_calls.len);

    const active_src =
        \\package demo.active
        \\
        \\class ActiveC {
        \\    @UnknownDeclMacro()
        \\    func f() {}
        \\}
    ;
    const active_file = try db.addWorkspaceFile("/demo/active.cj", active_src, .{});
    const active_diags = try db.allDiagnostics(gpa, active_file);
    defer gpa.free(active_diags);
    var not_found: usize = 0;
    for (active_diags) |d| {
        if (std.mem.indexOf(u8, d.message, "找不到宏定义") != null) not_found += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), not_found);
    const active_fs = db.file_states.get(active_file) orelse return error.MissingFileState;
    try std.testing.expectEqual(@as(usize, 1), active_fs.macro_calls.len);
}

test "活跃声明内被 @When 过滤的成员宏调用不参与展开解析" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const inactive_member_src =
        \\package demo.member.inactive
        \\
        \\class HostC {
        \\    @When[os == "Windows"]
        \\    @UnknownMemberMacro()
        \\    func f() {}
        \\}
    ;
    const inactive_file = try db.addWorkspaceFile("/demo/member_inactive.cj", inactive_member_src, .{});
    const inactive_diags = try db.allDiagnostics(gpa, inactive_file);
    defer gpa.free(inactive_diags);
    try std.testing.expectEqual(@as(usize, 0), inactive_diags.len);
    const inactive_fs = db.file_states.get(inactive_file) orelse return error.MissingFileState;
    try std.testing.expectEqual(@as(usize, 0), inactive_fs.macro_calls.len);

    const active_member_src =
        \\package demo.member.active
        \\
        \\class HostC {
        \\    @UnknownMemberMacro()
        \\    func f() {}
        \\}
    ;
    const active_file = try db.addWorkspaceFile("/demo/member_active.cj", active_member_src, .{});
    const active_diags = try db.allDiagnostics(gpa, active_file);
    defer gpa.free(active_diags);
    var not_found: usize = 0;
    for (active_diags) |d| {
        if (std.mem.indexOf(u8, d.message, "找不到宏定义") != null) not_found += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), not_found);
    const active_fs = db.file_states.get(active_file) orelse return error.MissingFileState;
    try std.testing.expectEqual(@as(usize, 1), active_fs.macro_calls.len);
}

test "语句位置宏展开项自身的 @When 决定宏调用是否参与展开" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const inactive_src =
        \\package demo.stmt_inactive
        \\
        \\func f(): Unit {
        \\    @When[os == "Windows"]
        \\    @UnknownStmtMacro()
        \\}
    ;
    const inactive_file = try db.addWorkspaceFile("/demo/stmt_inactive.cj", inactive_src, .{});
    const inactive_fs = db.file_states.get(inactive_file) orelse return error.MissingFileState;
    try std.testing.expectEqual(@as(usize, 0), inactive_fs.macro_calls.len);

    const active_src =
        \\package demo.stmt_active
        \\
        \\func f(): Unit {
        \\    @When[os == "Linux"]
        \\    @UnknownStmtMacro()
        \\}
    ;
    const active_file = try db.addWorkspaceFile("/demo/stmt_active.cj", active_src, .{});
    const active_fs = db.file_states.get(active_file) orelse return error.MissingFileState;
    try std.testing.expectEqual(@as(usize, 1), active_fs.macro_calls.len);
    try std.testing.expect(active_fs.macro_calls[0].result == .not_found);
}

test "宏输入子树内的 @When 不误删外层与嵌套宏调用" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    // 形参默认值中的 `@Inner()` 位于形参宏输入子树内；其外层 `@When` 不应被求值，
    // 否则整棵形参区间被判非活跃并连带删除内部宏调用。
    const param_src =
        \\package demo.param_input
        \\
        \\func f(@Param @When[os == "Windows"] x: Int64 = @Inner()): Unit {}
    ;
    const param_file = try db.addWorkspaceFile("/demo/param_input.cj", param_src, .{});
    const param_fs = db.file_states.get(param_file) orelse return error.MissingFileState;
    try std.testing.expectEqual(@as(usize, 2), param_fs.macro_calls.len);
}
