// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 宏展开编排：根调用收集、逐根提交 provider、按顶层项组装合成源、登记展开记录与位置回溯。
//!
//! `Database` 只保留 `ensureExpansions`/`destroyExpansions`/`mapToOrigin` 三个一行转发入口，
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

/// 逐级向上映射；产物本身还可以是合成源（多级展开），因此映射结果需要继续回溯。
fn mapToOriginDepth(db: *Database, file: common.FileId, range: common.TextRange, depth: usize) ?expansion_mod.OriginLocation {
    if (depth > max_mapping_depth) return null;
    const origin = db.source.expansionOrigin(file) orelse return .{ .file = file, .range = range };
    const record = db.expansion_index.get(file) orelse
        return mapToOriginDepth(db, origin.file, origin.call_range, depth + 1);
    const mapped = expansion_mod.mapToOrigin(range, record.substitutions, origin.file) orelse return null;
    return mapToOriginDepth(db, mapped.file, mapped.range, depth + 1);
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

    if (expansionsMatch(db, fs, pending.items, resolutions)) {
        fs.expanded_version = src_version;
        return;
    }
    try rebuildExpansions(db, file, fs, src_version, item_count, pending.items, resolutions);
}

/// 过滤非活跃 `@When` 子树中的宏根调用，就地压缩 `groups` 并返回保留部分。
///
/// 条件编译先于宏展开：非活跃的顶层声明、嵌套声明、绑定语句、形参与枚举构造器整棵子树
/// 被编译器删除，其内部宏调用不能进入名字解析或 worker。宏展开项自身的注解按
/// `When.isItemActive` 求值，但它包裹的子树按编译器 `SKIP_CHILDREN` 规则不求值，
/// 因此先收集全部宏展开项区间并在求值时排除。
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
    defer inactive.deinit(db.gpa);
    var skip: std.ArrayListUnmanaged(common.TextRange) = .empty;
    defer skip.deinit(db.gpa);

    var kept: usize = 0;
    for (groups) |*group| {
        const li = lowered.lowered_items[group.caller_item.index()];
        inactive.clearRetainingCapacity();
        skip.clearRetainingCapacity();

        if (!try when_mod.isItemActive(when_ctx, li.item)) continue;

        // 第一遍：宏展开项包裹的子树不求值 @When（编译器对 MACRO_EXPAND_* 一律 SKIP_CHILDREN）。
        for (li.nodes) |node| {
            switch (node) {
                .item => |it| if (it.* == .macro_expand) try skip.append(db.gpa, it.range()),
                else => {},
            }
        }
        if (li.item.* == .macro_expand) try appendRangeOnce(db.gpa, &skip, li.item.range());

        // 第二遍：收集非活跃节点的区间。宏展开项自身先于包裹子树求值。
        for (li.nodes) |node| {
            // 已落在非活跃子树内的节点不再求值（编译器在条件编译阶段已删除整棵子树）。
            if (rangeInsideAny(node.range(), inactive.items)) continue;
            if (node == .item and node.item.* == .macro_expand) {
                // 处于外层宏输入子树中的嵌套宏展开项不求值（编译器 SKIP_CHILDREN）。
                if (rangeInsideOuter(node.item.range(), skip.items)) continue;
                if (!try when_mod.isItemActive(when_ctx, node.item)) {
                    try appendRangeOnce(db.gpa, &inactive, node.item.range());
                }
                continue;
            }
            if (rangeInsideAny(node.range(), skip.items)) continue;
            switch (node) {
                .item => |it| {
                    if (!try when_mod.isItemActive(when_ctx, it)) try inactive.append(db.gpa, it.range());
                },
                .stmt => |st| switch (st.*) {
                    .binding => |*b| {
                        if (!try when_mod.isBindingActive(when_ctx, b)) try inactive.append(db.gpa, b.range);
                    },
                    else => {},
                },
                .param => |p| {
                    if (!try when_mod.isParamActive(when_ctx, p)) try inactive.append(db.gpa, p.range());
                },
                .variant => |v| {
                    if (!try when_mod.isVariantActive(when_ctx, v)) try inactive.append(db.gpa, v.range());
                },
                else => {},
            }
        }

        if (inactive.items.len > 0) {
            const roots = try alloc.alloc(expansion_mod.RootCall, group.roots.len);
            var n: usize = 0;
            for (group.roots) |root| {
                if (rangeInsideAny(root.range, inactive.items)) continue;
                roots[n] = root;
                n += 1;
            }
            group.roots = roots[0..n];
            const calls = try alloc.alloc(expansion_mod.RootCall, group.calls.len);
            n = 0;
            for (group.calls) |call| {
                if (rangeInsideAny(call.range, inactive.items)) continue;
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

/// 判定 `inner` 是否完整落在 `outer` 内（半开区间）。
///
/// 指针内存约定：入参均为值结构，不涉及所有权。
inline fn rangeCovers(outer: common.TextRange, inner: common.TextRange) bool {
    return outer.start <= inner.start and inner.end <= outer.end;
}

/// 判定 `range` 是否完整落在任一区间内。
///
/// 指针内存约定：`ranges` 仅作只读借用，不转移所有权。
fn rangeInsideAny(range: common.TextRange, ranges: []const common.TextRange) bool {
    for (ranges) |outer| {
        if (rangeCovers(outer, range)) return true;
    }
    return false;
}

/// 判定 `range` 是否完整落在另一个严格更大的区间内；相同区间视为自身。
///
/// 指针内存约定：`outers` 仅作只读借用，不转移所有权。
fn rangeInsideOuter(range: common.TextRange, outers: []const common.TextRange) bool {
    for (outers) |outer| {
        if (!rangeCovers(outer, range)) continue;
        if (outer.start == range.start and outer.end == range.end) continue;
        return true;
    }
    return false;
}

/// 追加区间；已存在时不重复追加，供多路径重复收集的宏展开项去重。
///
/// 指针内存约定：`out` 由调用方提供并负责释放，`range` 为值结构。
fn appendRangeOnce(
    gpa: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(common.TextRange),
    range: common.TextRange,
) std.mem.Allocator.Error!void {
    for (out.items) |existing| {
        if (existing.start == range.start and existing.end == range.end) return;
    }
    try out.append(gpa, range);
}

/// 解析本文件全部宏调用名，产出本次展开使用的唯一一份解析结果表。
///
/// 单段调用名命中本包宏名时结果为 `.same_package`（编译器不允许宏定义与宏调用位于同一包）；
/// 非表达式、无括号调用未命中宏定义时，若命中同包或可见导入中的 `@Annotation` 类则标记为
/// `.custom_annotation`，不参与宏展开。
/// 解析结果由 `rebuildExpansions` 深拷贝进 `FileQueryState.macro_calls`，`expansionsMatch`
/// 命中时保留旧表，供 `resolveFile` 写早绑定与诊断。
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
                .found => |found| res.result = .{ .found = found.def },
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

/// 已有合成源是否与新结果逐项一致（文本相同、未支持标记相同，且解析结果表未变）。
///
/// 解析结果表也要比较：`expanded_version` 命中时保留旧表，而旧表对应的是上一次 lowering 的
/// `(item, hir)` 与名字区间，调用点改名但产物文本恰好不变时不能沿用它。
fn expansionsMatch(
    db: *Database,
    fs: *FileQueryState,
    pending: []const PendingExpansion,
    resolutions: []const file_state_mod.MacroCallResolution,
) bool {
    if (fs.macro_calls.len != resolutions.len) return false;
    for (fs.macro_calls, resolutions) |old, new| {
        if (old.item != new.item or old.hir != new.hir) return false;
        if (old.name_range.start != new.name_range.start or old.name_range.end != new.name_range.end) return false;
        if (!std.meta.eql(old.result, new.result)) return false;
    }

    var existing: usize = 0;
    for (fs.expansions) |slot| {
        if (slot != null) existing += 1;
    }
    if (existing != pending.len) return false;
    for (pending) |item| {
        if (item.caller_item.index() >= fs.expansions.len) return false;
        const record = fs.expansions[item.caller_item.index()] orelse return false;
        if (item.unsupported) {
            if (!common.FileId.eql(record.product_file, common.FileId.invalid)) return false;
            continue;
        }
        const text = db.source.content(record.product_file) catch return false;
        if (!std.mem.eql(u8, text, item.text)) return false;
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
    return .{ .text = text, .status = status, .diagnostics = diags.items };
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
/// `resolutions` 是本文件的宏调用名解析结果表，深拷贝进 `fs.macro_calls`，与 `expansions`
/// 同属 `expansion_arena`。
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

    const cloned_resolutions = try a.alloc(file_state_mod.MacroCallResolution, resolutions.len);
    @memcpy(cloned_resolutions, resolutions);

    const slots = try a.alloc(?*const ExpansionRecord, item_count);
    @memset(slots, null);

    for (pending, 0..) |item, index| {
        const record = try a.create(ExpansionRecord);
        if (item.unsupported) {
            record.* = .{
                .caller = file,
                .caller_item = item.caller_item,
                .product_file = common.FileId.invalid,
                .substitutions = try a.dupe(expansion_mod.Substitution, item.substitutions),
                .product_items = &.{},
                .diagnostics = try cloneDiagnostics(a, item.diagnostics),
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
            var residual = false;
            const product_diags = try collectProductDiagnostics(tmp, a, file, synthetic_lowered, item.substitutions, item.call_range, item.diagnostics, &anno_names, &residual);
            record.* = .{
                .caller = file,
                .caller_item = item.caller_item,
                .product_file = synthetic,
                .substitutions = try a.dupe(expansion_mod.Substitution, item.substitutions),
                .product_items = try collectProductItems(a, synthetic_lowered, item.substitutions),
                .diagnostics = product_diags,
                .replaces = !residual,
            };
            try db.expansion_index.put(db.gpa, synthetic, record);
        }
        if (item.caller_item.index() < slots.len) slots[item.caller_item.index()] = record;
    }

    fs.expansions = slots;
    fs.macro_calls = cloned_resolutions;
    fs.expanded_version = version;
}

/// 合并调用点诊断与产物里残留宏调用的诊断。
///
/// 编译器对重解析后仍含宏调用的产物报错并放弃替换（`HasMacroCallInNode`）；这里同样只报错、
/// 不再递归展开合成源。残留调用的区间按替换表映射回调用点，映射失败时退回本组的根调用区间。
///
/// 指针内存约定：返回值与其内部消息文本由 `a` 分配，随记录所在的展开内存池释放。
/// `residual_found` 返回产物里是否还有宏调用，供调用方标记记录不替换调用点声明。
/// 合并调用点诊断与产物里残留宏调用的诊断。
///
/// 编译器只检查宏体产出的新节点里是否还有宏调用（`HasMacroCallInNode`）；调用点输入里因为
/// 兄弟根失败而保留的调用不是产物残留，它已经由该根自己的失败诊断覆盖。因此这里只判定区间
/// 落在已完成替换的产物区间内的调用。残留调用的区间按替换表映射回调用点，映射失败时退回
/// 本组的根调用区间。
///
/// 指针内存约定：返回值与其内部消息文本由 `a` 分配，随记录所在的展开内存池释放。
/// `residual_found` 返回产物里是否还有宏调用，供调用方标记记录不替换调用点声明。
fn collectProductDiagnostics(
    tmp: std.mem.Allocator,
    a: std.mem.Allocator,
    file: common.FileId,
    lowered: *const frontend.LoweredFile,
    substitutions: []const expansion_mod.Substitution,
    fallback: common.TextRange,
    base: []const common.Diagnostic,
    anno_names: *const std.StringHashMapUnmanaged(void),
    residual_found: *bool,
) PlatformError![]const common.Diagnostic {
    const groups = try expansion_mod.collectRootCalls(tmp, lowered);
    var residual: usize = 0;
    for (groups) |group| {
        for (group.calls) |call| {
            if (expansion_mod.insideExpandedProduct(substitutions, call.range) and
                !(call.call.path.len == 1 and !call.call.has_parenthesis and anno_names.contains(call.call.path[0].text)))
            {
                residual += 1;
            }
        }
    }
    residual_found.* = residual != 0;

    const out = try a.alloc(common.Diagnostic, base.len + residual);
    try cloneDiagnosticsInto(a, out[0..base.len], base);
    var at: usize = base.len;
    for (groups) |group| {
        for (group.calls) |call| {
            if (!expansion_mod.insideExpandedProduct(substitutions, call.range)) continue;
            if (call.call.path.len == 1 and !call.call.has_parenthesis and anno_names.contains(call.call.path[0].text)) continue;
            const mapped = expansion_mod.mapToOrigin(call.range, substitutions, file) orelse
                expansion_mod.OriginLocation{ .file = file, .range = fallback };
            out[at] = .{
                .file = file,
                .range = mapped.range,
                .severity = .err,
                .source = .name_res,
                .message = "宏展开产物中不允许出现宏调用",
            };
            at += 1;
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
