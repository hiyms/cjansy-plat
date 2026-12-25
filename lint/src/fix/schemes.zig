// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 按规则标识重新推导候选快速修复方案，产出编辑与适用度判定。

const std = @import("std");
const common = @import("common");
const frontend = @import("frontend");
const analysis = @import("analysis");
const api = @import("../api.zig");
const config_mod = @import("../config.zig");
const context_mod = @import("../context.zig");
const directive_mod = @import("../directive.zig");
const flow_mod = @import("../flow.zig");
const imports_mod = @import("imports.zig");
const ranges_mod = @import("../ranges.zig");
const lex_rules = @import("../rules/lex.zig");
const naming_rules = @import("../rules/naming.zig");
const package_rules = @import("../rules/package.zig");
const resolve_rules = @import("../rules/resolve.zig");
const support = @import("../rules/support.zig");
const typeck_rules = @import("../rules/typeck.zig");
const flow_rules = @import("../rules/flow.zig");
const registry_mod = @import("../registry.zig");
const sink_mod = @import("../sink.zig");

const Applicability = api.Applicability;
const BinaryOp = common.BinaryOp;
const DefId = analysis.DefId;
const HirExpr = common.HirExpr;
const HirItem = common.HirItem;
const HirPattern = common.HirPattern;
const HirStmt = common.HirStmt;
const LintError = api.LintError;
const TextRange = common.TextRange;

/// 单个候选修复方案：面向用户的说明、按 `(start, end)` 升序且互不重叠的编辑与适用度。
pub const Scheme = common.QuickFixScheme;

/// 候选修复方案列表。
pub const SchemeList = common.QuickFixSchemeList;

/// 设置方案说明：先复制 `description`，再释放旧的自有说明。
pub const setSchemeDescription = common.setQuickFixDescription;

/// 释放单个方案的说明、编辑文本与编辑列表。
pub const deinitScheme = common.deinitQuickFixScheme;

/// 释放方案列表及其全部方案。
pub const deinitSchemes = common.deinitQuickFixSchemes;

/// 共享快速修复平台错误映射入口；实现位于 `rules/support.zig`，保留 `InvalidRange` 透传。
const mapPlatformError = support.mapFixPlatformError;

/// 判断两个区间是否相等。
inline fn rangeEqual(a: TextRange, b: TextRange) bool {
    return a.start == b.start and a.end == b.end;
}

/// 判断外层区间是否包含内层区间。
inline fn rangeContains(outer: TextRange, inner: TextRange) bool {
    return outer.start <= inner.start and inner.end <= outer.end;
}

/// 判断字节是否为水平空白（空格、制表、换页符）。
const isHorizontalSpace = common.text_util.isHorizontalSpace;

/// 返回包含 `offset` 的行首偏移。
const lineStartOf = common.text_util.lineStartOf;

/// 返回包含 `offset` 的行尾偏移，越过行尾换行符。
const lineEndAfter = common.text_util.lineEndAfter;

/// 判断区间内是否全为水平空白。
const isBlankSpan = common.text_util.isBlankSpan;

/// 判断行尾区间是否只含水平空白与可一并删除的分号。
fn isDeletableTail(content: []const u8, range: TextRange) bool {
    if (range.start > range.end or range.end > content.len) return false;
    for (content[range.start..range.end]) |byte| {
        if (!isHorizontalSpace(byte) and byte != ';') return false;
    }
    return true;
}

/// 判断区间是否在文本范围内且起点不大于终点。
inline fn validRange(content: []const u8, range: TextRange) bool {
    return range.start <= range.end and range.end <= content.len;
}

/// 计算删除区间：整行仅含缩进与目标区间时连同缩进和行尾换行一起删除，否则只删目标区间。
fn lineOrRangeDelete(content: []const u8, range: TextRange) TextRange {
    const line_start = lineStartOf(content, range.start);
    const line_end = lineEndAfter(content, range.end);
    var tail_end = line_end;
    if (tail_end > range.end and content[tail_end - 1] == '\n') tail_end -= 1;
    if (tail_end > range.end and content[tail_end - 1] == '\r') tail_end -= 1;
    if (!isBlankSpan(content, .{ .start = line_start, .end = range.start })) return range;
    if (!isDeletableTail(content, .{ .start = range.end, .end = tail_end })) return range;
    return .{ .start = line_start, .end = line_end };
}

/// 追加一条删除编辑方案；区间无效时不产出方案。
fn appendDeleteScheme(
    alloc: std.mem.Allocator,
    out: *SchemeList,
    content: []const u8,
    range: TextRange,
    applicability: Applicability,
    description: []const u8,
) LintError!void {
    if (!validRange(content, range)) return;
    var scheme: Scheme = .{ .applicability = applicability };
    errdefer deinitScheme(alloc, &scheme);
    try setSchemeDescription(alloc, &scheme, description);
    const new_text = try alloc.alloc(u8, 0);
    scheme.edits.append(alloc, .{ .range = range, .new_text = new_text }) catch |err| {
        alloc.free(new_text);
        return err;
    };
    try out.append(alloc, scheme);
}

/// 追加一条替换编辑方案；替换文本由本函数复制。
fn appendReplaceScheme(
    alloc: std.mem.Allocator,
    out: *SchemeList,
    content: []const u8,
    range: TextRange,
    new_text: []const u8,
    applicability: Applicability,
    description: []const u8,
) LintError!void {
    if (!validRange(content, range)) return;
    var scheme: Scheme = .{ .applicability = applicability };
    errdefer deinitScheme(alloc, &scheme);
    try setSchemeDescription(alloc, &scheme, description);
    const copied = try alloc.dupe(u8, new_text);
    scheme.edits.append(alloc, .{ .range = range, .new_text = copied }) catch |err| {
        alloc.free(copied);
        return err;
    };
    try out.append(alloc, scheme);
}

/// 比较两条编辑的起始与结束位置，用于方案内编辑排序。
fn editLessThan(_: void, a: common.Edit, b: common.Edit) bool {
    if (a.range.start != b.range.start) return a.range.start < b.range.start;
    return a.range.end < b.range.end;
}

/// 比较两个源码区间。
fn rangeLessThan(_: void, a: TextRange, b: TextRange) bool {
    if (a.start != b.start) return a.start < b.start;
    return a.end < b.end;
}

/// 判断方案内编辑是否按区间升序且互不重叠。
fn editsDisjoint(edits: []const common.Edit) bool {
    if (edits.len <= 1) return true;
    for (edits[1..], 1..) |edit, i| {
        const prev = edits[i - 1];
        if (edit.range.start < prev.range.end) return false;
        if (edit.range.start == prev.range.start and edit.range.end == prev.range.end) return false;
    }
    return true;
}

/// 判断给定文本是否为声明修饰符关键字。
fn isModifierToken(text: []const u8) bool {
    const names = [_][]const u8{
        "public",   "private",  "protected", "internal", "static", "open",     "sealed",
        "abstract", "override", "redef",     "unsafe",   "mut",    "operator", "const",
        "common",   "specific", "late",
    };
    for (names) |name| {
        if (std.mem.eql(u8, text, name)) return true;
    }
    return false;
}

/// 删除修饰符 token 及其后一个水平空白，返回删除区间。
fn modifierDeletionRange(content: []const u8, range: TextRange) ?TextRange {
    if (!validRange(content, range) or range.start >= range.end) return null;
    var end = range.end;
    if (end < content.len and isHorizontalSpace(content[end])) end += 1;
    return .{ .start = range.start, .end = end };
}

/// 修复上下文：当前诊断、文本、降级产物与数据库。
const FixContext = struct {
    alloc: std.mem.Allocator,
    db: *analysis.Database,
    file: common.FileId,
    content: []const u8,
    range: TextRange,
    lowered: *const frontend.LoweredFile,
};

/// 获取当前文件词法单元序列；返回切片借用自 `FileQueryState.tokens`，调用方不得释放。
/// 解析失败时按规则错误集合映射返回。
fn fileTokens(ctx: *const FixContext) LintError![]const common.Token {
    return context_mod.tokensOf(ctx.db, ctx.file) catch |err| return mapPlatformError(err);
}

/// 判断词法单元是否为注释或换行。
inline fn isTriviaToken(token: common.Token) bool {
    return token.tag == .comment or token.tag == .nl;
}

/// 处理 `opencj::style_unsecure_unicode`：删除不安全码点，注释内部为机器适用，字符串内部降级。
///
/// 标识符或其它 token 中的码点删除会改变名字并可能破坏引用，不产出方案。
fn fixUnsecureUnicode(alloc: std.mem.Allocator, ctx: *const FixContext, out: *SchemeList) LintError!void {
    if (!validRange(ctx.content, ctx.range) or ctx.range.start >= ctx.range.end) return;
    const span = ctx.content[ctx.range.start..ctx.range.end];
    const decoded = common.utf8.decode(span) orelse return;
    if (decoded.len != span.len) return;
    if (!lex_rules.isUnsecureCodepoint(decoded.value)) return;

    const tokens = try fileTokens(ctx);
    var applicability: ?Applicability = null;
    for (tokens) |tok| {
        if (tok.span.start > ctx.range.start or tok.span.end < ctx.range.end) continue;
        switch (tok.tag) {
            .comment => applicability = .machine_applicable,
            .string_literal, .jstring_literal, .multiline_string, .multiline_raw_string => applicability = .maybe_incorrect,
            else => {},
        }
        break;
    }
    const level = applicability orelse return;
    try appendDeleteScheme(alloc, out, ctx.content, ctx.range, level, "delete unsecure character");
}

/// 处理 `opencj::style_confusing_newline`：用单个空格替换跨行续接的空白间隙。
///
/// 换行与缩进位于前一非换行 token 与续接 token 之间；间隙包含注释或其它非空白文本时不产出方案，
/// 避免把续接代码卷入行注释或把相邻 token 拼接成一个词法单元。
fn fixConfusingNewline(alloc: std.mem.Allocator, ctx: *const FixContext, out: *SchemeList) LintError!void {
    if (!validRange(ctx.content, ctx.range) or ctx.range.start >= ctx.range.end) return;
    const tokens = try fileTokens(ctx);
    var nl_index: ?usize = null;
    for (tokens, 0..) |tok, index| {
        if (tok.span.start == ctx.range.start and tok.span.end == ctx.range.end) {
            nl_index = index;
            break;
        }
    }
    const nl_idx = nl_index orelse return;
    var prev_idx: ?usize = null;
    var i = nl_idx;
    while (i > 0) {
        i -= 1;
        if (isTriviaToken(tokens[i])) continue;
        prev_idx = i;
        break;
    }
    var next_idx: ?usize = null;
    var j = nl_idx + 1;
    while (j < tokens.len) : (j += 1) {
        if (isTriviaToken(tokens[j])) continue;
        next_idx = j;
        break;
    }
    const prev_token = tokens[prev_idx orelse return];
    const next_token = tokens[next_idx orelse return];
    const gap_start = prev_token.span.end;
    const gap_end = next_token.span.start;
    if (gap_start >= gap_end or gap_end > ctx.content.len) return;
    for (ctx.content[gap_start..gap_end]) |byte| {
        if (byte != ' ' and byte != '\t' and byte != '\r' and byte != '\n') return;
    }
    try appendReplaceScheme(
        alloc,
        out,
        ctx.content,
        .{ .start = gap_start, .end = gap_end },
        " ",
        .maybe_incorrect,
        "replace confusing line terminator with a space",
    );
}

/// 处理 `opencj::style_redundant_modifier`：删除冗余修饰符 token 及其后空白。
fn fixRedundantModifier(alloc: std.mem.Allocator, ctx: *const FixContext, out: *SchemeList) LintError!void {
    if (!validRange(ctx.content, ctx.range) or ctx.range.start >= ctx.range.end) return;
    if (!isModifierToken(ctx.content[ctx.range.start..ctx.range.end])) return;
    const edit_range = modifierDeletionRange(ctx.content, ctx.range) orelse return;
    var description_buf: [192]u8 = undefined;
    const modifier = ctx.content[ctx.range.start..ctx.range.end];
    const description = std.fmt.bufPrint(&description_buf, "delete redundant modifier `{s}`", .{modifier}) catch "delete redundant modifier";
    try appendDeleteScheme(alloc, out, ctx.content, edit_range, .machine_applicable, description);
}

/// 判断修饰符列表是否包含指定修饰符。
fn hasModifier(modifiers: []const common.Modifier, target: common.Modifier) bool {
    for (modifiers) |mod| if (mod == target) return true;
    return false;
}

/// 在 tokens 区间内定位唯一的 `open` 关键字区间；不存在时返回 `null`。
fn findOpenToken(tokens: []const common.Token, range: TextRange) ?TextRange {
    for (tokens) |tok| {
        if (tok.tag != .kw_open) continue;
        if (tok.span.start < range.start) continue;
        if (tok.span.end > range.end) break;
        return .{ .start = tok.span.start, .end = tok.span.end };
    }
    return null;
}

/// 在当前降低产物中检查诊断区间是否仍指向不可继承类的 `open` 成员；命中时返回 open token 区间。
fn findValidatedOpenMember(ctx: *const FixContext, tokens: []const common.Token) ?TextRange {
    for (ctx.lowered.hir_file.items) |*item| {
        if (findValidatedOpenInItem(ctx, tokens, item)) |range| return range;
    }
    return null;
}

/// 递归扫描类声明及其成员，返回区间匹配且仍属于不可继承类 `open` 成员的 open token 区间。
fn findValidatedOpenInItem(ctx: *const FixContext, tokens: []const common.Token, item: *const common.HirItem) ?TextRange {
    switch (item.*) {
        .class => |*class_item| {
            const inheritable = hasModifier(class_item.modifiers, .open) or hasModifier(class_item.modifiers, .abstract);
            for (class_item.members) |*member| {
                var actual = member;
                while (actual.* == .macro_expand) {
                    actual = actual.macro_expand.wrapped orelse break;
                }
                if (!inheritable) {
                    const matches = ctx.range.start >= actual.range().start and ctx.range.start < actual.range().end;
                    if (matches) switch (actual.*) {
                        .func => |*func_item| if (hasModifier(func_item.modifiers, .open)) {
                            if (findOpenToken(tokens, actual.range())) |range| return range;
                        },
                        .prop => |*prop_item| if (hasModifier(prop_item.modifiers, .open)) {
                            if (findOpenToken(tokens, actual.range())) |range| return range;
                        },
                        else => {},
                    };
                }
                if (findValidatedOpenInItem(ctx, tokens, actual)) |range| return range;
            }
        },
        .interface => |*value| for (value.members) |*member| if (findValidatedOpenInItem(ctx, tokens, member)) |range| return range,
        .struct_ => |*value| for (value.members) |*member| if (findValidatedOpenInItem(ctx, tokens, member)) |range| return range,
        .enum_ => |*value| for (value.members) |*member| if (findValidatedOpenInItem(ctx, tokens, member)) |range| return range,
        .extend_ => |*value| for (value.members) |*member| if (findValidatedOpenInItem(ctx, tokens, member)) |range| return range,
        .foreign => |*value| for (value.members) |*member| if (findValidatedOpenInItem(ctx, tokens, member)) |range| return range,
        .macro_expand => |me| if (me.wrapped) |inner| if (findValidatedOpenInItem(ctx, tokens, inner)) |range| return range,
        else => {},
    }
    return null;
}

/// 处理 `opencj::suspicious_ignore_open`：重新校验当前成员仍属于不可继承类并删除其 `open` 修饰符。
fn fixIgnoreOpen(alloc: std.mem.Allocator, ctx: *const FixContext, out: *SchemeList) LintError!void {
    if (!validRange(ctx.content, ctx.range) or ctx.range.start >= ctx.range.end) return;
    const tokens = try fileTokens(ctx);
    const open_range = findValidatedOpenMember(ctx, tokens) orelse return;
    const edit_range = modifierDeletionRange(ctx.content, open_range) orelse return;
    try appendDeleteScheme(alloc, out, ctx.content, edit_range, .machine_applicable, "delete redundant `open` modifier");
}

/// 导入删除修复在重新校验阶段使用的规则种类。
const ImportFixKind = enum {
    conflict,
    shadowed,
    unused,
};

/// 判断当前导入删除诊断的业务前提是否仍成立。
///
/// 导入使用、遮蔽与冲突判定复用规则侧共享实现，避免修复侧独立重写分支遗漏宏调用、
/// 宏输入区间与包名引用等使用形式；无法定位绑定或规则查询失败时保守返回 `false`。
fn importFixStillValid(ctx: *const FixContext, kind: ImportFixKind) bool {
    return switch (kind) {
        .shadowed => resolve_rules.importShadowedStillValid(
            ctx.alloc,
            ctx.db,
            ctx.file,
            ctx.lowered,
            ctx.content,
            ctx.range,
        ) catch false,
        .conflict => resolve_rules.importConflictStillValid(
            ctx.alloc,
            ctx.db,
            ctx.file,
            ctx.lowered,
            ctx.content,
            ctx.range,
        ) catch false,
        .unused => package_rules.importUnusedAtRange(
            ctx.alloc,
            ctx.db,
            ctx.file,
            ctx.lowered,
            ctx.range,
        ) catch false,
    };
}

/// 处理冲突、遮蔽与未使用导入：重新校验业务前提后删除对应导入项或分组子项。
fn fixImportDeletion(
    alloc: std.mem.Allocator,
    ctx: *const FixContext,
    out: *SchemeList,
    kind: ImportFixKind,
    applicability: Applicability,
    description: []const u8,
) LintError!void {
    const edit = imports_mod.deleteImportAtRange(ctx.content, ctx.lowered.hir_file.imports, ctx.range) orelse return;
    if (!validRange(ctx.content, edit.range)) return;
    if (!importFixStillValid(ctx, kind)) return;
    try appendDeleteScheme(alloc, out, ctx.content, edit.range, applicability, description);
}

/// 判断诊断区间是否精确落在 `catch` 模式的异常类型或通配符区间上。
fn catchPatternTargetMatches(pattern: *const HirPattern, range: TextRange) bool {
    return switch (pattern.*) {
        .wildcard => rangeEqual(pattern.range(), range),
        .except_type, .command_type => |cp| blk: {
            for (cp.types) |ty| {
                if (rangeEqual(ty.range(), range)) break :blk true;
            }
            break :blk false;
        },
        .typed => |tp| rangeEqual(tp.ty.range(), range),
        else => rangeEqual(pattern.range(), range),
    };
}

/// 在 `try` 表达式子句中定位包含诊断区间的 `catch` 子句。
fn findCatchClauseClause(lowered: *const frontend.LoweredFile, range: TextRange) ?common.CatchClause {
    var best: ?common.CatchClause = null;
    var best_len: u32 = std.math.maxInt(u32);
    for (lowered.lowered_items) |li| {
        for (li.exprs) |expr| {
            if (expr.* != .try_expr) continue;
            for (expr.try_expr.clauses) |clause| {
                const cc = switch (clause) {
                    .catch_ => |value| value,
                    .handle => continue,
                };
                if (!rangeContains(cc.range, range)) continue;
                if (!catchPatternTargetMatches(cc.pattern, range)) continue;
                if (cc.range.len() < best_len) {
                    best = cc;
                    best_len = cc.range.len();
                }
            }
        }
    }
    return best;
}

/// 处理 `opencj::suspicious_useless_exception_type`：删除冗余 `catch` 子句。
fn fixUselessExceptionType(alloc: std.mem.Allocator, ctx: *const FixContext, out: *SchemeList) LintError!void {
    const clause = findCatchClauseClause(ctx.lowered, ctx.range) orelse return;
    const delete_range = lineOrRangeDelete(ctx.content, clause.range);
    try appendDeleteScheme(alloc, out, ctx.content, delete_range, .maybe_incorrect, "delete redundant catch clause");
}

/// 计算模式列表的整体区间。
fn casePatternSpan(patterns: []const HirPattern) ?TextRange {
    if (patterns.len == 0) return null;
    if (patterns.len == 1) return patterns[0].range();
    return .{
        .start = patterns[0].range().start,
        .end = patterns[patterns.len - 1].range().end,
    };
}

/// 计算或模式中删除单个子模式时的文本区间。
fn alternativeDeletionRange(pattern_case: common.PatternCase, index: usize) ?TextRange {
    const patterns = pattern_case.patterns;
    if (patterns.len <= 1 or index >= patterns.len) return null;
    if (index + 1 < patterns.len) {
        const current = patterns[index].range();
        const next = patterns[index + 1].range();
        if (current.start > next.start) return null;
        return .{ .start = current.start, .end = next.start };
    }
    const previous = patterns[index - 1].range();
    const current = patterns[index].range();
    if (previous.end > current.end) return null;
    return .{ .start = previous.end, .end = current.end };
}

/// 处理不可达模式（typeck 与 flow）：删除不可达 `match` 分支或或模式子项。
fn fixUnreachablePattern(alloc: std.mem.Allocator, ctx: *const FixContext, out: *SchemeList) LintError!void {
    var found: ?TextRange = null;
    var best_branch_len: u32 = std.math.maxInt(u32);
    for (ctx.lowered.lowered_items) |li| {
        for (li.exprs) |expr| {
            if (expr.* != .match_expr) continue;
            for (expr.match_expr.cases) |mc| {
                const pc = switch (mc) {
                    .pattern => |value| value,
                    .expr => continue,
                };
                if (!rangeContains(pc.range, ctx.range)) continue;
                const span = casePatternSpan(pc.patterns);
                if (span) |whole_span| {
                    if (rangeEqual(whole_span, ctx.range)) {
                        const delete_range = lineOrRangeDelete(ctx.content, pc.range);
                        if (pc.range.len() < best_branch_len) {
                            best_branch_len = pc.range.len();
                            found = delete_range;
                        }
                        continue;
                    }
                }
                for (pc.patterns, 0..) |*pattern, idx| {
                    if (!rangeEqual(pattern.range(), ctx.range)) continue;
                    if (pc.patterns.len > 1) {
                        if (alternativeDeletionRange(pc, idx)) |alt_range| {
                            if (pc.range.len() < best_branch_len) {
                                best_branch_len = pc.range.len();
                                found = alt_range;
                            }
                        }
                    } else {
                        const delete_range = lineOrRangeDelete(ctx.content, pc.range);
                        if (pc.range.len() < best_branch_len) {
                            best_branch_len = pc.range.len();
                            found = delete_range;
                        }
                    }
                    break;
                }
            }
        }
    }
    const delete_range = found orelse return;
    try appendDeleteScheme(alloc, out, ctx.content, delete_range, .maybe_incorrect, "delete unreachable pattern");
}

/// 处理 `opencj::suspicious_unreachable_block_in_expression`：删除不可达的 `else` 分支。
///
/// 只处理由 `else` 关键字直接引出的不可达块；删除整个 `else` 分支保持 `if` 语法成立。
/// `if` 真分支、`while` 与 `for` 体删除会留下缺体结构，因此不产出方案。
fn fixUnreachableBlock(alloc: std.mem.Allocator, ctx: *const FixContext, out: *SchemeList) LintError!void {
    if (!validRange(ctx.content, ctx.range) or ctx.range.start >= ctx.range.end) return;
    if (ctx.content[ctx.range.start] != '{' or ctx.content[ctx.range.end - 1] != '}') return;
    const tokens = try fileTokens(ctx);
    var else_token: ?common.Token = null;
    for (tokens) |tok| {
        if (tok.span.end > ctx.range.start) break;
        if (isTriviaToken(tok)) continue;
        else_token = tok;
    }
    const keyword = else_token orelse return;
    if (keyword.tag != .kw_else) return;
    if (keyword.span.end > ctx.range.start) return;
    for (ctx.content[keyword.span.end..ctx.range.start]) |byte| {
        if (byte != ' ' and byte != '\t' and byte != '\r' and byte != '\n') return;
    }
    try appendDeleteScheme(
        alloc,
        out,
        ctx.content,
        .{ .start = keyword.span.start, .end = ctx.range.end },
        .maybe_incorrect,
        "delete unreachable `else` branch",
    );
}

/// 取块中语句的报告区间：表达式语句取表达式区间，绑定语句取整条声明区间。
fn statementReportRange(stmt: HirStmt) ?TextRange {
    return switch (stmt) {
        .expr => |es| es.value.range(),
        .binding => |*binding| binding.range,
        .item => |*item| item.range(),
    };
}

/// 在指定块中寻找诊断区间对应的不可达语句序列并计算删除区间。
fn blockDeadTailDeletion(ctx: *const FixContext, block: *const common.BlockExpr) ?TextRange {
    var start_index: ?usize = null;
    for (block.stmts, 0..) |stmt, idx| {
        const report = statementReportRange(stmt) orelse continue;
        if (rangeEqual(report, ctx.range)) {
            start_index = idx;
            break;
        }
    }
    var is_tail = false;
    if (start_index == null) {
        if (block.tail) |tail| {
            if (rangeEqual(tail.range(), ctx.range)) {
                is_tail = true;
                start_index = block.stmts.len;
            }
        }
    }
    const first_index = start_index orelse return null;
    if (is_tail) {
        return lineOrRangeDelete(ctx.content, block.tail.?.range());
    }
    if (first_index >= block.stmts.len) return null;
    var delete_range = block.stmts[first_index].range();
    for (block.stmts[first_index + 1 ..]) |stmt| {
        const stmt_range = stmt.range();
        if (stmt_range.end > delete_range.end) delete_range.end = stmt_range.end;
    }
    if (block.tail) |tail| {
        if (tail.range().end > delete_range.end) delete_range.end = tail.range().end;
    }
    return lineOrRangeDelete(ctx.content, delete_range);
}

/// 处理 `opencj::suspicious_unreachable_expression_hint`：删除发散语句后的不可达语句序列。
fn fixUnreachableExpressionHint(alloc: std.mem.Allocator, ctx: *const FixContext, out: *SchemeList) LintError!void {
    var best: ?TextRange = null;
    var best_len: u32 = std.math.maxInt(u32);
    for (ctx.lowered.lowered_items) |li| {
        for (li.nodes) |node| {
            const block_ptr = switch (node) {
                .block => |ptr| ptr,
                else => continue,
            };
            if (!rangeContains(block_ptr.range, ctx.range)) continue;
            const delete_range = blockDeadTailDeletion(ctx, block_ptr) orelse continue;
            if (block_ptr.range.len() < best_len) {
                best_len = block_ptr.range.len();
                best = delete_range;
            }
        }
    }
    const delete_range = best orelse return;
    try appendDeleteScheme(alloc, out, ctx.content, delete_range, .maybe_incorrect, "delete unreachable statements");
}

const TypeParamBounds = struct {
    lt_index: usize,
    gt_index: usize,
};

/// 在词法单元序列中定位类型别名泛型形参列表的 `<` 与配对 `>` token 下标。
fn findTypeParamBounds(tokens: []const common.Token, start_offset: u32) ?TypeParamBounds {
    var index: usize = 0;
    while (index < tokens.len and tokens[index].span.start < start_offset) : (index += 1) {}
    while (index < tokens.len) : (index += 1) {
        if (tokens[index].tag != .less) continue;
        var depth: u32 = 0;
        var j = index;
        while (j < tokens.len) : (j += 1) {
            switch (tokens[j].tag) {
                .less => depth += 1,
                .greater => {
                    if (depth == 0) break;
                    depth -= 1;
                    if (depth == 0) return .{ .lt_index = index, .gt_index = j };
                },
                else => {},
            }
        }
        return null;
    }
    return null;
}

/// 按顶层逗号切分泛型形参列表文本区间；每个区间保留参数声明与相邻注释。
fn collectTypeParamSegments(
    alloc: std.mem.Allocator,
    tokens: []const common.Token,
    bounds: TypeParamBounds,
) LintError![]TextRange {
    var segments: std.ArrayListUnmanaged(TextRange) = .empty;
    errdefer segments.deinit(alloc);
    var start: u32 = tokens[bounds.lt_index].span.end;
    var depth: u32 = 0;
    for (tokens[bounds.lt_index + 1 .. bounds.gt_index]) |tok| {
        switch (tok.tag) {
            .l_paren, .l_square, .l_curl, .less => depth += 1,
            .r_paren, .r_square, .r_curl, .greater => if (depth > 0) {
                depth -= 1;
            },
            .comma => if (depth == 0) {
                try segments.append(alloc, .{ .start = start, .end = tok.span.start });
                start = tok.span.end;
            },
            else => {},
        }
    }
    try segments.append(alloc, .{ .start = start, .end = tokens[bounds.gt_index].span.start });
    return segments.toOwnedSlice(alloc);
}

/// 查找顶层类型别名声明对应的 `DefId`。
fn findTopTypeAliasDef(
    ctx: *const FixContext,
    ps: *const analysis.PackageState,
    item_id: common.ItemId,
) ?DefId {
    const file_defs = ps.file_defs.get(ctx.file) orelse return null;
    for (file_defs) |def_id| {
        const entry = ctx.db.getDef(def_id) catch continue;
        if (entry.kind != .type_alias) continue;
        const origin = entry.origin orelse continue;
        if (origin != .top_item) continue;
        if (!common.FileId.eql(origin.top_item.file, ctx.file)) continue;
        if (origin.top_item.item != item_id) continue;
        return def_id;
    }
    return null;
}

/// 处理 `opencj::unused_typealias_type_parameters`：按语义目标删除未使用的类型形参并保留已用参数文本。
fn fixTypeAliasTypeParams(alloc: std.mem.Allocator, ctx: *const FixContext, out: *SchemeList) LintError!void {
    var alias_item: ?common.TypeAliasItem = null;
    var item_index: ?u32 = null;
    for (ctx.lowered.hir_file.items, 0..) |*item, index| {
        if (item.* != .type_alias) continue;
        const matches_decl_start = ctx.range.start == item.type_alias.range.start and
            ctx.range.end <= ctx.range.start + 1;
        if (!rangeEqual(item.type_alias.range, ctx.range) and !matches_decl_start) continue;
        alias_item = item.type_alias;
        item_index = @intCast(index);
        break;
    }
    const alias = alias_item orelse return;
    if (alias.type_params.len == 0) return;
    const rd = ctx.db.resolve(ctx.file) catch |err| return mapPlatformError(err);
    const ps = ctx.db.packageState(rd.pkg_id) catch |err| return mapPlatformError(err);
    const def_id = findTopTypeAliasDef(ctx, ps, common.ItemId.fromIndex(item_index orelse return)) orelse return;
    const header = ctx.db.typeAliasHeaderOf(def_id) catch |err| return mapPlatformError(err);
    if (header.type_params.len != alias.type_params.len) return;

    const used = try alloc.alloc(bool, alias.type_params.len);
    defer alloc.free(used);
    @memset(used, false);
    typeck_rules.collectUsedTypeAliasParams(ctx.db, header.target, header.type_params, used);

    var any_unused = false;
    for (used) |flag| {
        if (!flag) any_unused = true;
    }
    if (!any_unused) return;

    const tokens = try fileTokens(ctx);
    const bounds = findTypeParamBounds(tokens, alias.name.range.end) orelse return;
    const segments = try collectTypeParamSegments(alloc, tokens, bounds);
    defer alloc.free(segments);
    if (segments.len != alias.type_params.len) return;

    var list_text: std.ArrayListUnmanaged(u8) = .empty;
    defer list_text.deinit(alloc);
    var first = true;
    for (segments, 0..) |segment, idx| {
        if (!used[idx]) continue;
        if (!first) list_text.appendSlice(alloc, ",") catch return error.OutOfMemory;
        first = false;
        if (segment.start > segment.end or segment.end > ctx.content.len) return;
        const text = std.mem.trim(u8, ctx.content[segment.start..segment.end], " \t\r\n");
        list_text.appendSlice(alloc, text) catch return error.OutOfMemory;
        if (std.mem.lastIndexOf(u8, text, "//")) |comment_idx| {
            if (std.mem.indexOfScalarPos(u8, text, comment_idx + 2, '\n') == null) {
                list_text.append(alloc, '\n') catch return error.OutOfMemory;
            }
        }
    }
    if (first) {
        const delete_range: TextRange = .{
            .start = tokens[bounds.lt_index].span.start,
            .end = tokens[bounds.gt_index].span.end,
        };
        try appendDeleteScheme(alloc, out, ctx.content, delete_range, .maybe_incorrect, "delete unused type parameters");
    } else {
        const replace_range: TextRange = .{
            .start = tokens[bounds.lt_index].span.end,
            .end = tokens[bounds.gt_index].span.start,
        };
        try appendReplaceScheme(
            alloc,
            out,
            ctx.content,
            replace_range,
            list_text.items,
            .maybe_incorrect,
            "delete unused type parameters",
        );
    }
}

/// 判断表达式是否为可安全删除的纯值计算：不含调用、赋值与可能除零或移位的运算。
fn exprIsPureValue(expr: *const HirExpr) bool {
    return switch (expr.*) {
        .unit_lit, .bool_lit, .rune_lit, .string_lit, .int_lit, .float_lit, .wildcard, .path => true,
        .field => |f| exprIsPureValue(f.base),
        .optional => |o| exprIsPureValue(o.operand),
        .unary => |u| exprIsPureValue(u.operand),
        .binary => |b| switch (b.op) {
            .div, .mod, .lshift, .rshift => false,
            else => exprIsPureValue(b.lhs) and exprIsPureValue(b.rhs),
        },
        .tuple_lit => |tuple| blk: {
            for (tuple.elements) |*el| {
                if (!exprIsPureValue(el)) break :blk false;
            }
            break :blk true;
        },
        .array_lit => |array| blk: {
            for (array.elements) |el| {
                if (!exprIsPureValue(el.value)) break :blk false;
            }
            break :blk true;
        },
        .is_expr => |is_expr| exprIsPureValue(is_expr.operand),
        .as_expr => |as_expr| exprIsPureValue(as_expr.operand),
        .type_conv => |conv| exprIsPureValue(conv.value),
        else => false,
    };
}

/// 判断纯值表达式内部是否包含可能因数值溢出抛出的算术运算。
fn exprMayOverflow(expr: *const HirExpr) bool {
    return switch (expr.*) {
        .unary => |u| u.op == .neg or exprMayOverflow(u.operand),
        .binary => |b| switch (b.op) {
            .add, .sub, .mul, .exp => true,
            else => exprMayOverflow(b.lhs) or exprMayOverflow(b.rhs),
        },
        .field => |f| exprMayOverflow(f.base),
        .optional => |o| exprMayOverflow(o.operand),
        .is_expr => |is_expr| exprMayOverflow(is_expr.operand),
        .as_expr => |as_expr| exprMayOverflow(as_expr.operand),
        .type_conv => |conv| exprMayOverflow(conv.value),
        .tuple_lit => |tuple| blk: {
            for (tuple.elements) |*el| {
                if (exprMayOverflow(el)) break :blk true;
            }
            break :blk false;
        },
        .array_lit => |array| blk: {
            for (array.elements) |el| {
                if (exprMayOverflow(el.value)) break :blk true;
            }
            break :blk false;
        },
        else => false,
    };
}

/// 判断表达式是否可视为无副作用的初始化表达式。
///
/// 属性 getter、运算符重载、索引与调用都可能执行用户代码或抛出异常，因此仅字面量、通配符
/// 及其组成的元组与数组字面量视为可直接删除。
fn isSideEffectFreeExpr(expr: *const HirExpr) bool {
    return switch (expr.*) {
        .unit_lit, .bool_lit, .rune_lit, .string_lit, .int_lit, .float_lit, .wildcard => true,
        .tuple_lit => |tuple| blk: {
            for (tuple.elements) |*el| {
                if (!isSideEffectFreeExpr(el)) break :blk false;
            }
            break :blk true;
        },
        .array_lit => |array| blk: {
            for (array.elements) |el| {
                if (!isSideEffectFreeExpr(el.value)) break :blk false;
            }
            break :blk true;
        },
        else => false,
    };
}

/// 返回绑定声明的简单变量名内容区间；非常规单名绑定返回 `null`。
fn bindingSimpleNameRange(content: []const u8, binding: *const common.Binding) ?TextRange {
    return switch (binding.pattern.*) {
        .binding => |bp| common.nameView(bp.name.text, bp.name.range, content, false).range,
        else => null,
    };
}

/// 将原始标识符的内容区间扩展到包含首尾反引号，普通标识符保持原区间。
fn expandRawNameRange(content: []const u8, range: TextRange) TextRange {
    if (range.start > 0 and range.end < content.len and
        content[range.start - 1] == '`' and content[range.end] == '`')
    {
        return .{ .start = range.start - 1, .end = range.end + 1 };
    }
    return range;
}

/// 在局部符号表中查找名称内容区间与诊断区间相等的局部符号。
fn findLocalByNameRange(ctx: *const FixContext, rd: *const analysis.FileResolveData, range: TextRange) ?*const analysis.LocalSymbol {
    for (rd.locals) |*local| {
        const name = ctx.db.strings.get(local.name);
        const name_range = common.nameView(name, local.name_range, ctx.content, false).range;
        if (rangeEqual(name_range, range)) return local;
    }
    return null;
}

/// 查找包含诊断区间的本地绑定声明语句。
fn findLocalBindingStatement(lowered: *const frontend.LoweredFile, content: []const u8, range: TextRange) ?common.Binding {
    var found: ?common.Binding = null;
    var best_len: u32 = std.math.maxInt(u32);
    for (lowered.lowered_items) |li| {
        for (li.nodes) |node| {
            const stmt_ptr = switch (node) {
                .stmt => |ptr| ptr,
                else => continue,
            };
            const binding = switch (stmt_ptr.*) {
                .binding => |value| value,
                else => continue,
            };
            const name_range = bindingSimpleNameRange(content, &binding) orelse continue;
            if (!rangeEqual(name_range, range)) continue;
            if (binding.range.len() < best_len) {
                best_len = binding.range.len();
                found = binding;
            }
        }
    }
    return found;
}

/// 在顶层声明项中查找名称内容区间与诊断区间相等的单名绑定。返回项下标与绑定值。
fn findTopLevelBinding(lowered: *const frontend.LoweredFile, content: []const u8, range: TextRange) ?struct { item_index: usize, binding: common.Binding } {
    for (lowered.hir_file.items, 0..) |*item, idx| {
        if (item.* != .binding) continue;
        const binding = item.binding;
        const name_range = bindingSimpleNameRange(content, &binding) orelse continue;
        if (rangeEqual(name_range, range)) return .{ .item_index = idx, .binding = binding };
    }
    return null;
}

/// 查找顶层绑定对应的 `DefId`。
fn findTopLevelBindingDef(
    ctx: *const FixContext,
    rd: *const analysis.FileResolveData,
    ps: *const analysis.PackageState,
    item_index: usize,
    name_range: TextRange,
) ?DefId {
    var it = rd.def_source_infos.iterator();
    while (it.next()) |kv| {
        const info = kv.value_ptr.*;
        if (!common.FileId.eql(info.file, ctx.file)) continue;
        const entry = ctx.db.getDef(kv.key_ptr.*) catch continue;
        const decl_name = ctx.db.strings.get(entry.name);
        const normalized = common.nameView(decl_name, info.name_range, ctx.content, false).range;
        if (rangeEqual(normalized, name_range)) return kv.key_ptr.*;
    }
    const file_defs = ps.file_defs.get(ctx.file) orelse return null;
    for (file_defs) |def_id| {
        const entry = ctx.db.getDef(def_id) catch continue;
        const origin = entry.origin orelse continue;
        if (origin != .binding_var) continue;
        const bv = origin.binding_var;
        if (!common.FileId.eql(bv.file, ctx.file)) continue;
        if (bv.member_idx != null or bv.item != common.ItemId.fromIndex(@intCast(item_index))) continue;
        return def_id;
    }
    return null;
}

/// 判断引用列表是否只包含同一文件中的写入引用（`_` 占位符重命名允许替换写入目标）。
fn referencesOnlyWritable(
    refs: []const analysis.queries.ReferenceUse,
    file: common.FileId,
    content: []const u8,
) bool {
    for (refs) |ref| {
        if (!common.FileId.eql(ref.file, file)) return false;
        if (ref.kind != .write) return false;
        if (!validRange(content, ref.range)) return false;
    }
    return true;
}

/// 判断引用列表是否为空（删除声明前要求符号在全部文件中没有剩余引用）。
fn referencesEmpty(refs: []const analysis.queries.ReferenceUse) bool {
    return refs.len == 0;
}

/// 追加“把声明名与全部写入引用替换为 `_`”的占位符方案。
fn appendPlaceholderScheme(
    alloc: std.mem.Allocator,
    out: *SchemeList,
    content: []const u8,
    base_range: TextRange,
    refs: []const analysis.queries.ReferenceUse,
    description: []const u8,
) LintError!void {
    var scheme: Scheme = .{ .applicability = .machine_applicable };
    errdefer deinitScheme(alloc, &scheme);
    try setSchemeDescription(alloc, &scheme, description);
    var ranges: std.ArrayListUnmanaged(TextRange) = .empty;
    defer ranges.deinit(alloc);
    try ranges.append(alloc, expandRawNameRange(content, base_range));
    for (refs) |ref| try ranges.append(alloc, expandRawNameRange(content, ref.range));
    std.mem.sort(TextRange, ranges.items, {}, rangeLessThan);
    var previous: ?TextRange = null;
    for (ranges.items) |range| {
        if (previous) |prev| {
            if (rangeEqual(prev, range)) continue;
            if (range.start < prev.end) {
                deinitScheme(alloc, &scheme);
                return;
            }
        }
        previous = range;
        const new_text = try alloc.dupe(u8, "_");
        scheme.edits.append(alloc, .{ .range = range, .new_text = new_text }) catch |err| {
            alloc.free(new_text);
            return err;
        };
    }
    std.mem.sort(common.Edit, scheme.edits.items, {}, editLessThan);
    try out.append(alloc, scheme);
}

/// 处理 `opencj::unused_variable`：提供替换为 `_` 占位符与删除声明两种方案。
fn fixUnusedVariable(alloc: std.mem.Allocator, ctx: *const FixContext, out: *SchemeList) LintError!void {
    if (!validRange(ctx.content, ctx.range) or ctx.range.start >= ctx.range.end) return;
    const rd = ctx.db.resolve(ctx.file) catch |err| return mapPlatformError(err);
    const ps = ctx.db.packageState(rd.pkg_id) catch |err| return mapPlatformError(err);

    if (findLocalByNameRange(ctx, rd, ctx.range)) |local| {
        const placeholderable = switch (local.kind) {
            .param, .variable, .constant => true,
            else => false,
        };
        const refs = ctx.db.referencesWithKind(alloc, .{ .local = local.id }, false) catch |err| return mapPlatformError(err);
        defer alloc.free(refs);
        const old_name = ctx.content[ctx.range.start..ctx.range.end];
        const rename_description = try std.fmt.allocPrint(alloc, "rename `{s}` to `_`", .{old_name});
        defer alloc.free(rename_description);
        var base_range = expandRawNameRange(ctx.content, ctx.range);
        if (local.kind == .param) {
            var cursor = base_range.end;
            while (cursor < ctx.content.len and isHorizontalSpace(ctx.content[cursor])) cursor += 1;
            if (cursor < ctx.content.len and ctx.content[cursor] == '!') base_range.end = cursor + 1;
        }
        if (placeholderable and referencesOnlyWritable(refs, ctx.file, ctx.content)) {
            try appendPlaceholderScheme(alloc, out, ctx.content, base_range, refs, rename_description);
        }
        if (findLocalBindingStatement(ctx.lowered, ctx.content, ctx.range)) |binding| {
            if (!referencesEmpty(refs)) return;
            const init_free = if (binding.init) |init| isSideEffectFreeExpr(init) else true;
            if (init_free) {
                const delete_range = lineOrRangeDelete(ctx.content, binding.range);
                const delete_description = try std.fmt.allocPrint(alloc, "delete unused variable `{s}`", .{old_name});
                defer alloc.free(delete_description);
                try appendDeleteScheme(alloc, out, ctx.content, delete_range, .maybe_incorrect, delete_description);
            }
        }
        return;
    }

    if (findTopLevelBinding(ctx.lowered, ctx.content, ctx.range)) |found| {
        const def_id = findTopLevelBindingDef(ctx, rd, ps, found.item_index, ctx.range) orelse return;
        const refs = ctx.db.referencesWithKind(alloc, .{ .def = def_id }, false) catch |err| return mapPlatformError(err);
        defer alloc.free(refs);
        const old_name = ctx.content[ctx.range.start..ctx.range.end];
        const rename_description = try std.fmt.allocPrint(alloc, "rename `{s}` to `_`", .{old_name});
        defer alloc.free(rename_description);
        if (referencesOnlyWritable(refs, ctx.file, ctx.content)) {
            try appendPlaceholderScheme(alloc, out, ctx.content, ctx.range, refs, rename_description);
        }
        if (!referencesEmpty(refs)) return;
        const init_free = if (found.binding.init) |init| isSideEffectFreeExpr(init) else true;
        if (!init_free) return;
        const delete_range = lineOrRangeDelete(ctx.content, found.binding.range);
        const delete_description = try std.fmt.allocPrint(alloc, "delete unused variable `{s}`", .{old_name});
        defer alloc.free(delete_description);
        try appendDeleteScheme(alloc, out, ctx.content, delete_range, .maybe_incorrect, delete_description);
    }
}

/// 返回函数名区间：普通标识符与运算符名都取其 `Name.range`。
fn funcNameRange(name: common.FuncName) TextRange {
    return switch (name) {
        .ident => |ident| ident.range,
        .operator => |op| op.range,
    };
}

/// 判断函数声明是否匹配诊断范围，匹配时返回整条声明区间。
fn funcItemDeletionRange(
    tokens: []const common.Token,
    func: *const common.FuncItem,
    range: TextRange,
) ?TextRange {
    const name_range = funcNameRange(func.name);
    if (range.end != name_range.end) return null;
    const prefix = ranges_mod.declPrefixRange(tokens, func.range, name_range);
    if (rangeEqual(range, prefix) or rangeEqual(range, .{ .start = func.range.start, .end = name_range.end })) {
        return func.range;
    }
    return null;
}

/// 查找与诊断范围匹配的函数声明、lambda 或属性访问器的完整删除区间。
fn findFunctionDeletionRange(ctx: *const FixContext, tokens: []const common.Token) ?TextRange {
    var best: ?TextRange = null;
    var best_len: u32 = std.math.maxInt(u32);
    for (ctx.lowered.lowered_items) |li| {
        for (li.nodes) |node| {
            switch (node) {
                .item => |item_ptr| {
                    if (item_ptr.* != .func) continue;
                    if (funcItemDeletionRange(tokens, &item_ptr.func, ctx.range)) |full| {
                        if (full.len() < best_len) {
                            best_len = full.len();
                            best = full;
                        }
                    }
                },
                .stmt => |stmt_ptr| {
                    if (stmt_ptr.* != .item) continue;
                    const item_val = stmt_ptr.item;
                    if (item_val != .func) continue;
                    if (funcItemDeletionRange(tokens, &item_val.func, ctx.range)) |full| {
                        if (full.len() < best_len) {
                            best_len = full.len();
                            best = full;
                        }
                    }
                },
                .prop_accessor => |accessor| {
                    const prefix: TextRange = .{ .start = accessor.range.start, .end = accessor.name.range.end };
                    if (rangeEqual(prefix, ctx.range)) {
                        const deletion = enclosingPropDeletionRange(li, accessor.range);
                        if (deletion.len() < best_len) {
                            best_len = deletion.len();
                            best = deletion;
                        }
                    }
                },
                else => {},
            }
        }
    }
    if (best) |value| return value;
    for (ctx.lowered.hir_file.items) |*item| {
        if (item.* != .func) continue;
        if (funcItemDeletionRange(tokens, &item.func, ctx.range)) |full| return full;
    }
    for (ctx.lowered.lowered_items) |li| {
        for (li.exprs) |expr| {
            if (expr.* != .lambda) continue;
            const prefix = ranges_mod.lambdaPrefixRange(tokens, &expr.lambda);
            if (rangeEqual(prefix, ctx.range)) return expr.lambda.range;
        }
    }
    return null;
}

/// 处理 `opencj::unused_function`：删除未使用函数声明、函数体、属性访问器或 lambda 表达式。
fn fixUnusedFunction(alloc: std.mem.Allocator, ctx: *const FixContext, out: *SchemeList) LintError!void {
    const tokens = try fileTokens(ctx);
    const decl_range = findFunctionDeletionRange(ctx, tokens) orelse return;
    if (!functionDeletionStillValid(ctx)) return;
    const delete_range = lineOrRangeDelete(ctx.content, decl_range);
    try appendDeleteScheme(alloc, out, ctx.content, delete_range, .maybe_incorrect, "delete unused function");
}

/// 若属性仅剩一个访问器，删除该访问器时改为删除整个属性声明。
fn enclosingPropDeletionRange(li: frontend.LoweredItem, accessor_range: TextRange) TextRange {
    for (li.nodes) |node| {
        const item_ptr = switch (node) {
            .item => |ptr| ptr,
            else => continue,
        };
        if (item_ptr.* != .prop) continue;
        const prop = item_ptr.prop;
        for (prop.accessors) |acc| {
            if (!rangeContains(acc.range, accessor_range) and !rangeContains(accessor_range, acc.range)) continue;
            return if (prop.accessors.len <= 1) prop.range else accessor_range;
        }
    }
    return accessor_range;
}

/// 查找包含给定字节位置的最内层顶层项下标；未找到返回 `null`。
fn findItemIndexAtOffset(lowered: *const frontend.LoweredFile, offset: u32) ?usize {
    var best: ?usize = null;
    var best_len: u32 = std.math.maxInt(u32);
    for (lowered.lowered_items, 0..) |li, idx| {
        const range = li.item.range();
        if (offset < range.start or offset > range.end) continue;
        const len = range.len();
        if (len < best_len) {
            best_len = len;
            best = idx;
        }
    }
    return best;
}

/// 校验删除目标函数声明、属性访问器或 lambda 当前是否仍被 `unused_function` 规则报告为未使用。
///
/// 复用规则回调与 flow 视图得到与规则一致的“有效引用”判定；目标不再被规则报告、无法定位
/// 所属项或查询失败时保守返回 `false`，避免误删仍被使用或无法确认的声明。
fn functionDeletionStillValid(ctx: *const FixContext) bool {
    const item_idx = findItemIndexAtOffset(ctx.lowered, ctx.range.start) orelse return false;
    var arena = std.heap.ArenaAllocator.init(ctx.db.gpa);
    defer arena.deinit();
    const alloc = arena.allocator();
    const config: config_mod.Config = .{};
    var registry = registry_mod.RuleRegistry.init(registry_mod.builtinRules());
    const directives: directive_mod.DirectiveStore = .{};
    var out: std.ArrayListUnmanaged(common.Diagnostic) = .empty;
    var sink = sink_mod.Sink{
        .alloc = alloc,
        .config = &config,
        .directives = &directives,
        .rules = &registry,
        .out = &out,
        .db = ctx.db,
    };
    defer sink.deinit();
    const lint_ctx: context_mod.LintContext = .{
        .db = ctx.db,
        .alloc = alloc,
        .config = &config,
        .rules = &registry,
        .directives = &directives,
        .sink = &sink,
    };
    const item = common.ItemId.fromIndex(@intCast(item_idx));
    const view_opt = lint_ctx.flowView(ctx.file, item) catch return false;
    const view = view_opt orelse return false;
    var marker: u8 = 0;
    var rc: api.RuleContext = .{
        .alloc = alloc,
        .lint_ctx = &lint_ctx,
        .sink = &sink,
        .config = &config,
        .rules = &registry,
        .rule_id = flow_rules.unused_function_rule_id,
        .phase = .flow,
        .file = ctx.file,
        .version = 0,
        .item = item,
        .source_text = ctx.content,
        .state = @ptrCast(&marker),
    };
    flow_rules.onFlowUnusedFunction(&rc, &marker, view) catch return false;
    for (out.items) |diag| {
        const id = diag.id orelse continue;
        if (std.mem.eql(u8, id, flow_rules.unused_function_rule_id) and rangeEqual(diag.range, ctx.range)) return true;
    }
    return false;
}

/// 查找与诊断区间精确匹配的表达式节点。
const ExprStmtMatch = struct {
    expr: *const HirExpr,
    stmt_range: TextRange,
};

/// 按表达式值区间精确匹配顶层或块内表达式语句。
fn findExprStmtByExactValue(lowered: *const frontend.LoweredFile, range: TextRange) ?ExprStmtMatch {
    for (lowered.lowered_items) |li| {
        for (li.nodes) |node| {
            const stmt_ptr = switch (node) {
                .stmt => |ptr| ptr,
                else => continue,
            };
            const es = switch (stmt_ptr.*) {
                .expr => |value| value,
                else => continue,
            };
            if (!rangeEqual(es.value.range(), range)) continue;
            return .{ .expr = es.value, .stmt_range = stmt_ptr.range() };
        }
        for (li.nodes) |node| {
            const block_ptr = switch (node) {
                .block => |ptr| ptr,
                else => continue,
            };
            const tail = block_ptr.tail orelse continue;
            if (!rangeEqual(tail.range(), range)) continue;
            return .{ .expr = tail, .stmt_range = tail.range() };
        }
        for (li.exprs) |expr| {
            if (expr.* != .block) continue;
            const tail = expr.block.tail orelse continue;
            if (!rangeEqual(tail.range(), range)) continue;
            return .{ .expr = tail, .stmt_range = tail.range() };
        }
    }
    return null;
}

/// 计算一元或二元表达式的运算符 token 区间。
fn exprOperatorRange(expr: *const HirExpr, tokens: []const common.Token) ?TextRange {
    return switch (expr.*) {
        .binary => |b| ranges_mod.operatorTokenRange(
            expr,
            tokens,
            b.lhs.range().end,
            b.rhs.range().start,
        ),
        .unary => |u| ranges_mod.operatorTokenRange(
            expr,
            tokens,
            expr.range().start,
            u.operand.range().start,
        ),
        else => null,
    };
}

/// 按运算符 token 区间查找顶层或块内运算符表达式语句。
fn findOperatorExprStmt(ctx: *const FixContext, tokens: []const common.Token) ?ExprStmtMatch {
    for (ctx.lowered.lowered_items) |li| {
        for (li.nodes) |node| {
            const stmt_ptr = switch (node) {
                .stmt => |ptr| ptr,
                else => continue,
            };
            const es = switch (stmt_ptr.*) {
                .expr => |value| value,
                else => continue,
            };
            if (es.value.* != .binary and es.value.* != .unary) continue;
            const op_range = exprOperatorRange(es.value, tokens) orelse continue;
            if (!rangeEqual(op_range, ctx.range)) continue;
            return .{ .expr = es.value, .stmt_range = stmt_ptr.range() };
        }
        for (li.nodes) |node| {
            const block_ptr = switch (node) {
                .block => |ptr| ptr,
                else => continue,
            };
            const tail = block_ptr.tail orelse continue;
            if (tail.* != .binary and tail.* != .unary) continue;
            const op_range = exprOperatorRange(tail, tokens) orelse continue;
            if (!rangeEqual(op_range, ctx.range)) continue;
            return .{ .expr = tail, .stmt_range = tail.range() };
        }
        for (li.exprs) |expr| {
            if (expr.* != .block) continue;
            const tail = expr.block.tail orelse continue;
            if (tail.* != .binary and tail.* != .unary) continue;
            const op_range = exprOperatorRange(tail, tokens) orelse continue;
            if (!rangeEqual(op_range, ctx.range)) continue;
            return .{ .expr = tail, .stmt_range = tail.range() };
        }
    }
    return null;
}

/// 处理 `opencj::unused_expression`：仅删除精确匹配的表达式语句，按副作用风险判定适用度。
fn fixUnusedExpression(alloc: std.mem.Allocator, ctx: *const FixContext, out: *SchemeList) LintError!void {
    const match = findExprStmtByExactValue(ctx.lowered, ctx.range) orelse return;
    const delete_range = lineOrRangeDelete(ctx.content, match.stmt_range);
    const policy = flow_mod.const_domain.inferOverflowPolicy(ctx.db, ctx.file, ctx.range.start);
    // cjc 未显式注解时按默认抛出策略处理（`.default` 等价 `.throwing`）；仅 wrapping/saturating
    // 可覆盖可能溢出的算术运算，不含溢出运算的纯值表达式不受策略影响。
    const non_throwing = !exprMayOverflow(match.expr) or policy == .wrapping or policy == .saturating;
    const applicability: Applicability = if (exprIsPureValue(match.expr) and non_throwing)
        .machine_applicable
    else
        .maybe_incorrect;
    try appendDeleteScheme(alloc, out, ctx.content, delete_range, applicability, "delete unused expression");
}

/// 处理 `opencj::unused_operator_result`：删除运算符表达式语句整行。
fn fixUnusedOperatorResult(alloc: std.mem.Allocator, ctx: *const FixContext, out: *SchemeList) LintError!void {
    const tokens = try fileTokens(ctx);
    const match = findOperatorExprStmt(ctx, tokens) orelse return;
    const delete_range = lineOrRangeDelete(ctx.content, match.stmt_range);
    try appendDeleteScheme(alloc, out, ctx.content, delete_range, .maybe_incorrect, "delete unused operator result");
}

/// 判断文本是否可作为普通标识符使用，排除关键字与内置类型名称。
fn isPlainIdentifier(text: []const u8) bool {
    var lexer = frontend.lexer.Lexer.new(text) catch return false;
    const first = lexer.gen() catch return false;
    if (first.tag != .identifier or first.span.start != 0 or first.span.end != text.len) return false;
    const next = lexer.gen() catch return false;
    return next.tag == .end;
}

/// 判断文件中是否已有其它符号使用目标新名字。
fn namingNameCollides(
    db: *analysis.Database,
    rd: *const analysis.FileResolveData,
    ps: *const analysis.PackageState,
    file: common.FileId,
    target: analysis.SymbolRef,
    new_name: []const u8,
) bool {
    const new_id = db.strings.lookup(new_name) orelse return false;
    const file_defs = ps.file_defs.get(file) orelse &.{};
    switch (target) {
        .def => |target_def| {
            for (file_defs) |def_id| {
                if (analysis.DefId.eql(def_id, target_def)) continue;
                const entry = db.getDef(def_id) catch continue;
                if (entry.name == new_id) return true;
            }
            for (rd.locals) |local| {
                if (local.name == new_id) return true;
            }
        },
        .local => |target_local| {
            for (rd.locals) |local| {
                if (analysis.LocalSymId.eql(local.id, target_local)) continue;
                if (local.name == new_id) return true;
            }
            for (file_defs) |def_id| {
                const entry = db.getDef(def_id) catch continue;
                if (entry.name == new_id) return true;
            }
        },
        else => return true,
    }
    return false;
}

/// 处理命名规范规则：把声明名与同文件引用统一改为符合风格的新名字。
fn fixNaming(alloc: std.mem.Allocator, ctx: *const FixContext, out: *SchemeList, rule_id: []const u8) LintError!void {
    if (!validRange(ctx.content, ctx.range)) return;
    const style = naming_rules.styleForRuleId(rule_id) orelse return;
    const old_name = ctx.content[ctx.range.start..ctx.range.end];
    const new_name = try naming_rules.convertName(alloc, style, old_name);
    defer alloc.free(new_name);
    if (std.mem.eql(u8, old_name, new_name)) return;
    if (!isPlainIdentifier(new_name)) return;

    const rd = ctx.db.resolve(ctx.file) catch |err| return mapPlatformError(err);
    const ps = ctx.db.packageState(rd.pkg_id) catch |err| return mapPlatformError(err);

    var target: ?analysis.SymbolRef = null;
    const file_defs = ps.file_defs.get(ctx.file) orelse &.{};
    for (file_defs) |def_id| {
        const info = rd.def_source_infos.get(def_id) orelse continue;
        if (!common.FileId.eql(info.file, ctx.file)) continue;
        if (!rangeEqual(info.name_range, ctx.range)) continue;
        target = .{ .def = def_id };
        break;
    }
    if (target == null) {
        for (rd.locals) |local| {
            if (!rangeEqual(local.name_range, ctx.range)) continue;
            target = .{ .local = local.id };
            break;
        }
    }
    const symbol = target orelse return;
    if (namingNameCollides(ctx.db, rd, ps, ctx.file, symbol, new_name)) return;
    var applicability: Applicability = .machine_applicable;
    if (symbol == .def) {
        const entry = ctx.db.getDef(symbol.def) catch return;
        if (entry.effective_vis == .public or entry.effective_vis == .protected) {
            applicability = .maybe_incorrect;
        }
    }

    const refs = ctx.db.referencesWithKind(alloc, symbol, false) catch |err| return mapPlatformError(err);
    defer alloc.free(refs);
    for (refs) |ref| {
        if (!common.FileId.eql(ref.file, ctx.file)) return;
    }

    var ranges: std.ArrayListUnmanaged(TextRange) = .empty;
    defer ranges.deinit(alloc);
    try ranges.append(alloc, ctx.range);
    for (refs) |ref| {
        if (!validRange(ctx.content, ref.range)) return;
        var duplicate = false;
        for (ranges.items) |existing| {
            if (rangeEqual(existing, ref.range)) {
                duplicate = true;
                break;
            }
        }
        if (!duplicate) try ranges.append(alloc, ref.range);
    }
    std.mem.sort(TextRange, ranges.items, {}, rangeLessThan);
    for (ranges.items[1..], 1..) |current, index| {
        if (current.start < ranges.items[index - 1].end) return;
    }

    var scheme: Scheme = .{};
    errdefer deinitScheme(alloc, &scheme);
    const description = try std.fmt.allocPrint(alloc, "rename `{s}` to `{s}`", .{ old_name, new_name });
    defer alloc.free(description);
    try setSchemeDescription(alloc, &scheme, description);
    scheme.applicability = applicability;
    for (ranges.items) |range| {
        const text = try alloc.dupe(u8, new_name);
        scheme.edits.append(alloc, .{ .range = range, .new_text = text }) catch |err| {
            alloc.free(text);
            return err;
        };
    }
    try out.append(alloc, scheme);
}

/// 处理 `opencj::suspicious_redundant_var`：把 `var` 关键字替换为 `let`。
fn fixRedundantVar(alloc: std.mem.Allocator, ctx: *const FixContext, out: *SchemeList) LintError!void {
    if (!validRange(ctx.content, ctx.range)) return;
    if (!std.mem.eql(u8, ctx.content[ctx.range.start..ctx.range.end], "var")) return;
    try appendReplaceScheme(alloc, out, ctx.content, ctx.range, "let", .machine_applicable, "change 'var' to 'let'");
}

/// 单条可修复规则对应的修复动作；非可修复规则不在此枚举中。
const FixAction = enum {
    unsecure_unicode,
    confusing_newline,
    redundant_modifier,
    ignore_open,
    conflict_import,
    shadowed_import,
    unused_import,
    useless_exception_type,
    unreachable_pattern,
    unreachable_block,
    unreachable_expression_hint,
    typealias_type_parameters,
    unused_variable,
    unused_function,
    unused_expression,
    unused_operator_result,
    naming,
    redundant_var,
};

/// 返回规则标识对应的修复动作；非可修复规则返回 `null`。
///
/// 切换表达式对 `api.RuleId` 穷举，新增规则时必须在可修复动作与 `null` 列表间显式归类；
/// 与注册表 `fixable` 元数据的一致性由下方编译期断言检查。
fn fixActionFor(key: api.RuleId) ?FixAction {
    return switch (key) {
        .style_unsecure_unicode => .unsecure_unicode,
        .style_confusing_newline => .confusing_newline,
        .style_redundant_modifier => .redundant_modifier,
        .suspicious_ignore_open => .ignore_open,
        .suspicious_conflict_import => .conflict_import,
        .suspicious_shadowed_import => .shadowed_import,
        .unused_import => .unused_import,
        .suspicious_useless_exception_type => .useless_exception_type,
        .suspicious_unreachable_pattern_sema, .suspicious_unreachable_pattern_chir => .unreachable_pattern,
        .suspicious_unreachable_block_in_expression => .unreachable_block,
        .suspicious_unreachable_expression_hint => .unreachable_expression_hint,
        .unused_typealias_type_parameters => .typealias_type_parameters,
        .unused_variable => .unused_variable,
        .unused_function => .unused_function,
        .unused_expression => .unused_expression,
        .unused_operator_result => .unused_operator_result,
        .style_const_naming, .style_type_naming, .style_lower_camel_naming => .naming,
        .suspicious_redundant_var => .redundant_var,
        .deprecated_macro_usage,
        .suspicious_capture_shadow_variable,
        .deprecated_declaration_usage,
        .suspicious_float_literal_too_small,
        .unused_function_main,
        .suspicious_unreachable_expression,
        .suspicious_unreachable_subexpression,
        .suspicious_unreachable_function,
        => null,
    };
}

comptime {
    @setEvalBranchQuota(50000);
    for (@typeInfo(api.RuleId).@"enum".field_names) |field_name| {
        const key = @field(api.RuleId, field_name);
        const rule = registry_mod.byId(key.text()) orelse @compileError("api.RuleId 规则未在注册表登记");
        if ((fixActionFor(key) != null) != rule.meta.fixable)
            @compileError("修复动作表与规则 fixable 元数据不一致");
    }
}

/// 按规则标识与固定顺序装配候选修复方案。
///
/// `diagnostic` 按当前数据库状态重新推导；规则不提供修复或前置条件不成立时不追加方案。
/// 方案内的编辑文本由 `alloc` 分配，随方案列表由调用方释放。
pub fn appendSchemes(
    alloc: std.mem.Allocator,
    diagnostic: common.Diagnostic,
    db: *analysis.Database,
    source_text: []const u8,
    out: *SchemeList,
) LintError!void {
    const rule_id = diagnostic.id orelse return;
    const rule = registry_mod.byId(rule_id) orelse return;
    if (!rule.meta.fixable) return;
    const key = api.RuleId.fromText(rule.meta.id) orelse return;
    const action = fixActionFor(key) orelse return;

    const lowered = db.lower(diagnostic.file) catch |err| return mapPlatformError(err);
    const ctx: FixContext = .{
        .alloc = alloc,
        .db = db,
        .file = diagnostic.file,
        .content = source_text,
        .range = diagnostic.range,
        .lowered = lowered,
    };

    switch (action) {
        .unsecure_unicode => try fixUnsecureUnicode(alloc, &ctx, out),
        .confusing_newline => try fixConfusingNewline(alloc, &ctx, out),
        .redundant_modifier => try fixRedundantModifier(alloc, &ctx, out),
        .ignore_open => try fixIgnoreOpen(alloc, &ctx, out),
        .conflict_import => try fixImportDeletion(alloc, &ctx, out, .conflict, .maybe_incorrect, "delete conflicting import"),
        .shadowed_import => try fixImportDeletion(alloc, &ctx, out, .shadowed, .machine_applicable, "delete shadowed import"),
        .unused_import => try fixImportDeletion(alloc, &ctx, out, .unused, .machine_applicable, "delete unused import"),
        .useless_exception_type => try fixUselessExceptionType(alloc, &ctx, out),
        .unreachable_pattern => try fixUnreachablePattern(alloc, &ctx, out),
        .unreachable_block => try fixUnreachableBlock(alloc, &ctx, out),
        .unreachable_expression_hint => try fixUnreachableExpressionHint(alloc, &ctx, out),
        .typealias_type_parameters => try fixTypeAliasTypeParams(alloc, &ctx, out),
        .unused_variable => try fixUnusedVariable(alloc, &ctx, out),
        .unused_function => try fixUnusedFunction(alloc, &ctx, out),
        .unused_expression => try fixUnusedExpression(alloc, &ctx, out),
        .unused_operator_result => try fixUnusedOperatorResult(alloc, &ctx, out),
        .naming => try fixNaming(alloc, &ctx, out, rule.meta.id),
        .redundant_var => try fixRedundantVar(alloc, &ctx, out),
    }
}

test "无修复规则不产出方案且未知规则不产出方案" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src = "func f(): Unit {}\n";
    const file = try db.addWorkspaceFile("/fix/none.cj", src, .{});
    var schemes: SchemeList = .empty;
    defer deinitSchemes(gpa, &schemes);
    const base: common.Diagnostic = .{
        .id = "opencj::unused_function_main",
        .file = file,
        .range = .{ .start = 0, .end = 4 },
        .severity = .warning,
        .source = .{ .linter = "opencj::unused_function_main" },
        .message = "",
    };
    try appendSchemes(gpa, base, &db, src, &schemes);
    try std.testing.expectEqual(@as(usize, 0), schemes.items.len);
    var unknown = base;
    unknown.id = "opencj::missing_rule";
    try appendSchemes(gpa, unknown, &db, src, &schemes);
    try std.testing.expectEqual(@as(usize, 0), schemes.items.len);
}

test "修饰符删除方案与适用度" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src = "open interface A {\n    public func f(): Unit\n}\n";
    const file = try db.addWorkspaceFile("/fix/mod.cj", src, .{});
    const open_start: u32 = @intCast(std.mem.indexOf(u8, src, "open").?);
    var schemes: SchemeList = .empty;
    defer deinitSchemes(gpa, &schemes);

    try appendSchemes(gpa, .{
        .id = "opencj::style_redundant_modifier",
        .file = file,
        .range = .{ .start = open_start, .end = open_start + 4 },
        .severity = .warning,
        .source = .{ .linter = "opencj::style_redundant_modifier" },
        .message = "",
    }, &db, src, &schemes);
    try std.testing.expectEqual(@as(usize, 1), schemes.items.len);
    try std.testing.expectEqual(Applicability.machine_applicable, schemes.items[0].applicability);
    const edit = schemes.items[0].edits.items[0];
    try std.testing.expectEqualStrings("open ", src[edit.range.start..edit.range.end]);

    const class_src = "class A {\n    open func f(): Unit\n}\n";
    const class_file = try db.addWorkspaceFile("/fix/open_member.cj", class_src, .{});
    const member_start: u32 = @intCast(std.mem.indexOf(u8, class_src, "open").?);
    var open_only: SchemeList = .empty;
    defer deinitSchemes(gpa, &open_only);
    try appendSchemes(gpa, .{
        .id = "opencj::suspicious_ignore_open",
        .file = class_file,
        .range = .{ .start = member_start, .end = member_start + 1 },
        .severity = .warning,
        .source = .{ .linter = "opencj::suspicious_ignore_open" },
        .message = "",
    }, &db, class_src, &open_only);
    try std.testing.expectEqual(@as(usize, 1), open_only.items.len);
    try std.testing.expectEqual(Applicability.machine_applicable, open_only.items[0].applicability);
    try std.testing.expectEqualStrings("open ", class_src[open_only.items[0].edits.items[0].range.start..open_only.items[0].edits.items[0].range.end]);
}

test "unsecure_unicode 在注释与普通标识符处判定适用度并删除码点" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const comment_src = "// \xef\xbf\xbd\nfunc f(): Unit {}\n";
    const comment_file = try db.addWorkspaceFile("/fix/comment.cj", comment_src, .{});
    var comment_schemes: SchemeList = .empty;
    defer deinitSchemes(gpa, &comment_schemes);
    try appendSchemes(gpa, .{
        .id = "opencj::style_unsecure_unicode",
        .file = comment_file,
        .range = .{ .start = 3, .end = 6 },
        .severity = .warning,
        .source = .{ .linter = "opencj::style_unsecure_unicode" },
        .message = "",
    }, &db, comment_src, &comment_schemes);
    try std.testing.expectEqual(@as(usize, 1), comment_schemes.items.len);
    try std.testing.expectEqual(Applicability.machine_applicable, comment_schemes.items[0].applicability);
    const edit = comment_schemes.items[0].edits.items[0];
    try std.testing.expectEqual(TextRange{ .start = 3, .end = 6 }, edit.range);

    const ident_src = "func \xef\xbf\xbd(): Unit {}\n";
    const ident_file = try db.addWorkspaceFile("/fix/ident.cj", ident_src, .{});
    var ident_schemes: SchemeList = .empty;
    defer deinitSchemes(gpa, &ident_schemes);
    try appendSchemes(gpa, .{
        .id = "opencj::style_unsecure_unicode",
        .file = ident_file,
        .range = .{ .start = 5, .end = 8 },
        .severity = .warning,
        .source = .{ .linter = "opencj::style_unsecure_unicode" },
        .message = "",
    }, &db, ident_src, &ident_schemes);
    try std.testing.expectEqual(@as(usize, 0), ident_schemes.items.len);
}

test "confusing_newline 删除换行与后续缩进" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src = "func f(): Int64 {\n    let a = 1\n    a\n    + 2\n}\n";
    const file = try db.addWorkspaceFile("/fix/nl.cj", src, .{});
    const nl_start: u32 = @intCast(std.mem.indexOf(u8, src, "a\n    +").? + 1);
    var schemes: SchemeList = .empty;
    defer deinitSchemes(gpa, &schemes);
    try appendSchemes(gpa, .{
        .id = "opencj::style_confusing_newline",
        .file = file,
        .range = .{ .start = nl_start, .end = nl_start + 1 },
        .severity = .warning,
        .source = .{ .linter = "opencj::style_confusing_newline" },
        .message = "",
    }, &db, src, &schemes);
    try std.testing.expectEqual(@as(usize, 1), schemes.items.len);
    const edit = schemes.items[0].edits.items[0];
    try std.testing.expectEqualStrings("\n    ", src[edit.range.start..edit.range.end]);
    try std.testing.expectEqualStrings(" ", edit.new_text);
    try std.testing.expectEqual(Applicability.maybe_incorrect, schemes.items[0].applicability);
}

test "导入删除规则按区间定位并判定适用度" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    _ = try db.addWorkspaceFile("/p/a.cj", "package p\npublic func foo(): Unit {}\n", .{});
    const src = "package app\nimport p.foo\nlet foo: Int64 = 1\nfunc b(): Unit {}\n";
    const file = try db.addWorkspaceFile("/fix/import.cj", src, .{});
    const start: u32 = @intCast(std.mem.indexOf(u8, src, "import p.foo").?);
    const range: TextRange = .{ .start = start, .end = start + @as(u32, @intCast("import p.foo".len)) };

    var unused_schemes: SchemeList = .empty;
    defer deinitSchemes(gpa, &unused_schemes);
    try appendSchemes(gpa, .{
        .id = "opencj::unused_import",
        .file = file,
        .range = range,
        .severity = .warning,
        .source = .{ .linter = "opencj::unused_import" },
        .message = "",
    }, &db, src, &unused_schemes);
    try std.testing.expectEqual(@as(usize, 1), unused_schemes.items.len);
    try std.testing.expectEqual(Applicability.machine_applicable, unused_schemes.items[0].applicability);
    const edit = unused_schemes.items[0].edits.items[0];
    try std.testing.expectEqualStrings("import p.foo\n", src[edit.range.start..edit.range.end]);

    const foo_start: u32 = @intCast(std.mem.indexOf(u8, src, "foo").?);
    var shadow_schemes: SchemeList = .empty;
    defer deinitSchemes(gpa, &shadow_schemes);
    try appendSchemes(gpa, .{
        .id = "opencj::suspicious_shadowed_import",
        .file = file,
        .range = .{ .start = foo_start, .end = foo_start + 3 },
        .severity = .warning,
        .source = .{ .linter = "opencj::suspicious_shadowed_import" },
        .message = "",
    }, &db, src, &shadow_schemes);
    try std.testing.expectEqual(@as(usize, 1), shadow_schemes.items.len);
    try std.testing.expectEqual(Applicability.machine_applicable, shadow_schemes.items[0].applicability);
}

test "useless_exception_type 删除 catch 子句" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src = "func f(): Unit {\n    try {\n    } catch (e: Exception) {\n    } catch (_) {}\n}\n";
    const file = try db.addWorkspaceFile("/fix/catch.cj", src, .{});
    const underscore: u32 = @intCast(std.mem.indexOf(u8, src, "_").?);
    var schemes: SchemeList = .empty;
    defer deinitSchemes(gpa, &schemes);
    try appendSchemes(gpa, .{
        .id = "opencj::suspicious_useless_exception_type",
        .file = file,
        .range = .{ .start = underscore, .end = underscore + 1 },
        .severity = .warning,
        .source = .{ .linter = "opencj::suspicious_useless_exception_type" },
        .message = "",
    }, &db, src, &schemes);
    try std.testing.expectEqual(@as(usize, 1), schemes.items.len);
    try std.testing.expectEqual(Applicability.maybe_incorrect, schemes.items[0].applicability);
    const edit = schemes.items[0].edits.items[0];
    try std.testing.expect(std.mem.indexOf(u8, src[edit.range.start..edit.range.end], "catch (_)") != null);
}

test "unreachable_pattern 删除或模式子项与整个分支" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\enum E { A | B | C }
        \\func f(e: E): Unit {
        \\    match (e) {
        \\        case A | B => ()
        \\        case C => ()
        \\    }
        \\}
        \\
    ;
    const file = try db.addWorkspaceFile("/fix/pat.cj", src, .{});
    const b_start: u32 = @intCast(std.mem.indexOf(u8, src, "B =>").?);
    var sub_schemes: SchemeList = .empty;
    defer deinitSchemes(gpa, &sub_schemes);
    try appendSchemes(gpa, .{
        .id = "opencj::suspicious_unreachable_pattern_sema",
        .file = file,
        .range = .{ .start = b_start, .end = b_start + 1 },
        .severity = .warning,
        .source = .{ .linter = "opencj::suspicious_unreachable_pattern_sema" },
        .message = "",
    }, &db, src, &sub_schemes);
    try std.testing.expectEqual(@as(usize, 1), sub_schemes.items.len);
    const sub_edit = sub_schemes.items[0].edits.items[0];
    try std.testing.expectEqualStrings(" | B", src[sub_edit.range.start..sub_edit.range.end]);

    const c_case: u32 = @intCast(std.mem.lastIndexOf(u8, src, "C => ()").?);
    var branch_schemes: SchemeList = .empty;
    defer deinitSchemes(gpa, &branch_schemes);
    try appendSchemes(gpa, .{
        .id = "opencj::suspicious_unreachable_pattern_chir",
        .file = file,
        .range = .{ .start = c_case, .end = c_case + 1 },
        .severity = .warning,
        .source = .{ .linter = "opencj::suspicious_unreachable_pattern_chir" },
        .message = "",
    }, &db, src, &branch_schemes);
    try std.testing.expectEqual(@as(usize, 1), branch_schemes.items.len);
    const branch_edit = branch_schemes.items[0].edits.items[0];
    try std.testing.expectEqualStrings("        case C => ()\n", src[branch_edit.range.start..branch_edit.range.end]);
}

test "unreachable_block 与 unreachable_expression_hint 删除不可达代码" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func f(): Int64 {
        \\    if (true) {
        \\        return 1
        \\    } else {
        \\        return 2
        \\    }
        \\    return 0
        \\    let x = 5
        \\    let y = 3
        \\}
        \\
    ;
    const file = try db.addWorkspaceFile("/fix/unreach.cj", src, .{});
    const else_block_start: u32 = @intCast(std.mem.indexOf(u8, src, "return 2").?);
    const block_start = else_block_start; // 以块内表达式为测试区间时仅验证未命中花括号块
    var block_schemes: SchemeList = .empty;
    defer deinitSchemes(gpa, &block_schemes);
    try appendSchemes(gpa, .{
        .id = "opencj::suspicious_unreachable_block_in_expression",
        .file = file,
        .range = .{ .start = block_start, .end = block_start + 8 },
        .severity = .warning,
        .source = .{ .linter = "opencj::suspicious_unreachable_block_in_expression" },
        .message = "",
    }, &db, src, &block_schemes);
    try std.testing.expectEqual(@as(usize, 0), block_schemes.items.len);

    const brace_pos: u32 = @intCast(std.mem.indexOf(u8, src, "} else {").? + 7);
    const close_pos: u32 = @intCast(std.mem.indexOf(u8, src[brace_pos..], "}").? + brace_pos + 1);
    try appendSchemes(gpa, .{
        .id = "opencj::suspicious_unreachable_block_in_expression",
        .file = file,
        .range = .{ .start = brace_pos, .end = close_pos },
        .severity = .warning,
        .source = .{ .linter = "opencj::suspicious_unreachable_block_in_expression" },
        .message = "",
    }, &db, src, &block_schemes);
    try std.testing.expectEqual(@as(usize, 1), block_schemes.items.len);

    const let_x: u32 = @intCast(std.mem.indexOf(u8, src, "let x = 5").?);
    var hint_schemes: SchemeList = .empty;
    defer deinitSchemes(gpa, &hint_schemes);
    try appendSchemes(gpa, .{
        .id = "opencj::suspicious_unreachable_expression_hint",
        .file = file,
        .range = .{ .start = let_x, .end = let_x + @as(u32, @intCast("let x = 5".len)) },
        .severity = .warning,
        .source = .{ .linter = "opencj::suspicious_unreachable_expression_hint" },
        .message = "",
    }, &db, src, &hint_schemes);
    try std.testing.expectEqual(@as(usize, 1), hint_schemes.items.len);
    const hint_edit = hint_schemes.items[0].edits.items[0];
    const deleted = src[hint_edit.range.start..hint_edit.range.end];
    try std.testing.expect(std.mem.indexOf(u8, deleted, "let y = 3") != null);
}

test "typealias_type_parameters 删除未使用形参并保留已用形参" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src = "type Pair<T, U> = (U, Int64)\n";
    const file = try db.addWorkspaceFile("/fix/alias.cj", src, .{});
    var schemes: SchemeList = .empty;
    defer deinitSchemes(gpa, &schemes);
    try appendSchemes(gpa, .{
        .id = "opencj::unused_typealias_type_parameters",
        .file = file,
        .range = .{ .start = 0, .end = @intCast(src.len - 1) },
        .severity = .warning,
        .source = .{ .linter = "opencj::unused_typealias_type_parameters" },
        .message = "",
    }, &db, src, &schemes);
    try std.testing.expectEqual(@as(usize, 1), schemes.items.len);
    try std.testing.expectEqual(Applicability.maybe_incorrect, schemes.items[0].applicability);
    const edit = schemes.items[0].edits.items[0];
    try std.testing.expectEqualStrings("U", edit.new_text);
    try std.testing.expectEqualStrings("<T, U>", src[edit.range.start - 1 .. edit.range.end + 1]);

    var all_unused: SchemeList = .empty;
    defer deinitSchemes(gpa, &all_unused);
    const src2 = "type One<T> = Int64\n";
    const file2 = try db.addWorkspaceFile("/fix/alias2.cj", src2, .{});
    try appendSchemes(gpa, .{
        .id = "opencj::unused_typealias_type_parameters",
        .file = file2,
        .range = .{ .start = 0, .end = @intCast(src2.len - 1) },
        .severity = .warning,
        .source = .{ .linter = "opencj::unused_typealias_type_parameters" },
        .message = "",
    }, &db, src2, &all_unused);
    try std.testing.expectEqual(@as(usize, 1), all_unused.items.len);
    const del = all_unused.items[0].edits.items[0];
    try std.testing.expectEqualStrings("<T>", src2[del.range.start..del.range.end]);
}

test "unused_variable 产出占位符与删除方案，并检查冲突与顶层跨文件引用" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src = "func f(): Unit {\n    let x = 1\n}\n";
    const file = try db.addWorkspaceFile("/fix/var.cj", src, .{});
    const x_start: u32 = @intCast(std.mem.indexOf(u8, src, "x = 1").?);
    var schemes: SchemeList = .empty;
    defer deinitSchemes(gpa, &schemes);
    try appendSchemes(gpa, .{
        .id = "opencj::unused_variable",
        .file = file,
        .range = .{ .start = x_start, .end = x_start + 1 },
        .severity = .warning,
        .source = .{ .linter = "opencj::unused_variable" },
        .message = "",
    }, &db, src, &schemes);
    try std.testing.expectEqual(@as(usize, 2), schemes.items.len);
    try std.testing.expectEqualStrings("rename `x` to `_`", schemes.items[0].description);
    try std.testing.expectEqualStrings("delete unused variable `x`", schemes.items[1].description);
    try std.testing.expectEqual(Applicability.machine_applicable, schemes.items[0].applicability);
    try std.testing.expectEqualStrings("_", schemes.items[0].edits.items[0].new_text);
    try std.testing.expectEqual(TextRange{ .start = x_start, .end = x_start + 1 }, schemes.items[0].edits.items[0].range);
    try std.testing.expectEqual(Applicability.maybe_incorrect, schemes.items[1].applicability);
    const del = schemes.items[1].edits.items[0];
    try std.testing.expectEqualStrings("    let x = 1\n", src[del.range.start..del.range.end]);

    // 已有 `_y` 时仍可产出 `_` 占位符与删除方案。
    const conflict_src = "func f(): Unit {\n    let y = 1\n    let _y = 2\n}\n";
    const conflict_file = try db.addWorkspaceFile("/fix/var_conflict.cj", conflict_src, .{});
    const y_start: u32 = @intCast(std.mem.indexOf(u8, conflict_src, "y = 1").?);
    var conflict_schemes: SchemeList = .empty;
    defer deinitSchemes(gpa, &conflict_schemes);
    try appendSchemes(gpa, .{
        .id = "opencj::unused_variable",
        .file = conflict_file,
        .range = .{ .start = y_start, .end = y_start + 1 },
        .severity = .warning,
        .source = .{ .linter = "opencj::unused_variable" },
        .message = "",
    }, &db, conflict_src, &conflict_schemes);
    try std.testing.expectEqual(@as(usize, 2), conflict_schemes.items.len);
    try std.testing.expectEqual(Applicability.machine_applicable, conflict_schemes.items[0].applicability);
    try std.testing.expectEqual(Applicability.maybe_incorrect, conflict_schemes.items[1].applicability);

    // 初始化含函数调用时不产出删除方案。
    const call_src = "func side(): Int64 { 1 }\nfunc f(): Unit {\n    let z = side()\n}\n";
    const call_file = try db.addWorkspaceFile("/fix/var_call.cj", call_src, .{});
    const z_start: u32 = @intCast(std.mem.indexOf(u8, call_src, "z = side").?);
    var call_schemes: SchemeList = .empty;
    defer deinitSchemes(gpa, &call_schemes);
    try appendSchemes(gpa, .{
        .id = "opencj::unused_variable",
        .file = call_file,
        .range = .{ .start = z_start, .end = z_start + 1 },
        .severity = .warning,
        .source = .{ .linter = "opencj::unused_variable" },
        .message = "",
    }, &db, call_src, &call_schemes);
    try std.testing.expectEqual(@as(usize, 1), call_schemes.items.len);
    try std.testing.expectEqual(Applicability.machine_applicable, call_schemes.items[0].applicability);

    // 顶层变量被其它文件引用时不产出删除方案。
    const lib_src = "package lib\npublic var top = 1\n";
    const lib_file = try db.addWorkspaceFile("/fix/lib.cj", lib_src, .{});
    _ = try db.addWorkspaceFile("/fix/user.cj", "package lib\nfunc use(): Int64 { top }\n", .{});
    const top_start: u32 = @intCast(std.mem.indexOf(u8, lib_src, "top = 1").?);
    var top_schemes: SchemeList = .empty;
    defer deinitSchemes(gpa, &top_schemes);
    try appendSchemes(gpa, .{
        .id = "opencj::unused_variable",
        .file = lib_file,
        .range = .{ .start = top_start, .end = top_start + 3 },
        .severity = .warning,
        .source = .{ .linter = "opencj::unused_variable" },
        .message = "",
    }, &db, lib_src, &top_schemes);
    try std.testing.expectEqual(@as(usize, 0), top_schemes.items.len);
}

test "unused_function 删除函数声明与 lambda" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func unused_func(): Unit {
        \\    let x = 1
        \\}
        \\func caller(): Unit {
        \\    let f = { x: Int64 => x }
        \\}
        \\
    ;
    const file = try db.addWorkspaceFile("/fix/func.cj", src, .{});
    const func_start: u32 = @intCast(std.mem.indexOf(u8, src, "func unused_func").?);
    const name_end = func_start + @as(u32, @intCast("func unused_func".len));
    var schemes: SchemeList = .empty;
    defer deinitSchemes(gpa, &schemes);
    try appendSchemes(gpa, .{
        .id = "opencj::unused_function",
        .file = file,
        .range = .{ .start = func_start, .end = name_end },
        .severity = .warning,
        .source = .{ .linter = "opencj::unused_function" },
        .message = "",
    }, &db, src, &schemes);
    try std.testing.expectEqual(@as(usize, 1), schemes.items.len);
    const edit = schemes.items[0].edits.items[0];
    try std.testing.expectEqualStrings("func unused_func(): Unit {\n    let x = 1\n}\n", src[edit.range.start..edit.range.end]);

    const lambda_start: u32 = @intCast(std.mem.indexOf(u8, src, "{ x: Int64").?);
    const lambda_prefix_end = lambda_start + @as(u32, @intCast("{ x: Int64".len));
    var lambda_schemes: SchemeList = .empty;
    defer deinitSchemes(gpa, &lambda_schemes);
    try appendSchemes(gpa, .{
        .id = "opencj::unused_function",
        .file = file,
        .range = .{ .start = lambda_start, .end = lambda_prefix_end },
        .severity = .warning,
        .source = .{ .linter = "opencj::unused_function" },
        .message = "",
    }, &db, src, &lambda_schemes);
    // 被消费的 lambda 不被规则报告为未使用，修复校验无法匹配目标时保守不产出方案。
    try std.testing.expectEqual(@as(usize, 0), lambda_schemes.items.len);

    // 零参数语句 lambda 的声明前缀止于左花括号，规则报告未使用时可删除。
    const zero_src = "func caller(): Unit {\n    { => 1 }\n    let x = 1\n}\n";
    const zero_file = try db.addWorkspaceFile("/fix/lambda0.cj", zero_src, .{});
    const zero_start: u32 = @intCast(std.mem.indexOf(u8, zero_src, "{ => 1 }").?);
    var zero_schemes: SchemeList = .empty;
    defer deinitSchemes(gpa, &zero_schemes);
    try appendSchemes(gpa, .{
        .id = "opencj::unused_function",
        .file = zero_file,
        .range = .{ .start = zero_start, .end = zero_start + 1 },
        .severity = .warning,
        .source = .{ .linter = "opencj::unused_function" },
        .message = "",
    }, &db, zero_src, &zero_schemes);
    try std.testing.expectEqual(@as(usize, 1), zero_schemes.items.len);
}

test "unused_expression 与 unused_operator_result 删除表达式语句并判定适用度" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func f(): Unit {
        \\    let x = 1
        \\    let y = 2
        \\    (x, y)
        \\    x + y
        \\    x / y
        \\}
        \\
    ;
    const file = try db.addWorkspaceFile("/fix/expr.cj", src, .{});
    const tuple_start: u32 = @intCast(std.mem.indexOf(u8, src, "(x, y)").?);
    var expr_schemes: SchemeList = .empty;
    defer deinitSchemes(gpa, &expr_schemes);
    try appendSchemes(gpa, .{
        .id = "opencj::unused_expression",
        .file = file,
        .range = .{ .start = tuple_start, .end = tuple_start + @as(u32, @intCast("(x, y)".len)) },
        .severity = .warning,
        .source = .{ .linter = "opencj::unused_expression" },
        .message = "",
    }, &db, src, &expr_schemes);
    try std.testing.expectEqual(@as(usize, 1), expr_schemes.items.len);
    try std.testing.expectEqual(Applicability.machine_applicable, expr_schemes.items[0].applicability);
    const edit = expr_schemes.items[0].edits.items[0];
    try std.testing.expectEqualStrings("    (x, y)\n", src[edit.range.start..edit.range.end]);

    const plus_pos: u32 = @intCast(std.mem.indexOf(u8, src, "x + y").? + 2);
    var op_schemes: SchemeList = .empty;
    defer deinitSchemes(gpa, &op_schemes);
    try appendSchemes(gpa, .{
        .id = "opencj::unused_operator_result",
        .file = file,
        .range = .{ .start = plus_pos, .end = plus_pos + 1 },
        .severity = .warning,
        .source = .{ .linter = "opencj::unused_operator_result" },
        .message = "",
    }, &db, src, &op_schemes);
    try std.testing.expectEqual(@as(usize, 1), op_schemes.items.len);
    try std.testing.expectEqual(Applicability.maybe_incorrect, op_schemes.items[0].applicability);
    const op_edit = op_schemes.items[0].edits.items[0];
    try std.testing.expectEqualStrings("    x + y\n", src[op_edit.range.start..op_edit.range.end]);
}

test "fixable 元数据与方案装配规则集合一致" {
    var fixable_count: usize = 0;
    for (registry_mod.builtinRules()) |rule| {
        if (rule.meta.fixable) fixable_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 21), fixable_count);
}

test "修复动作表覆盖全部 fixable 规则且拒绝未知拼写" {
    var mapped_count: usize = 0;
    inline for (@typeInfo(api.RuleId).@"enum".field_names) |field_name| {
        const key = @field(api.RuleId, field_name);
        const rule = registry_mod.byId(key.text()).?;
        const action = fixActionFor(key);
        try std.testing.expectEqual(rule.meta.fixable, action != null);
        if (action != null) mapped_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 21), mapped_count);
    const typo = "opencj::unused_variabel";
    try std.testing.expect(api.RuleId.fromText(typo) == null);
    try std.testing.expect(registry_mod.byId(typo) == null);
}

test "冲突导入方案适用度为 maybe_incorrect" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    _ = try db.addWorkspaceFile("/p1/a.cj", "package p1\npublic func foo(): Unit {}\n", .{});
    _ = try db.addWorkspaceFile("/p2/a.cj", "package p2\npublic func foo(): Unit {}\n", .{});
    const src = "package app\nimport p1.foo\nimport p2.foo\n";
    const file = try db.addWorkspaceFile("/fix/conflict.cj", src, .{});
    const foo_start: u32 = @intCast(std.mem.lastIndexOf(u8, src, "foo").?);
    var schemes: SchemeList = .empty;
    defer deinitSchemes(gpa, &schemes);
    try appendSchemes(gpa, .{
        .id = "opencj::suspicious_conflict_import",
        .file = file,
        .range = .{ .start = foo_start, .end = foo_start + 3 },
        .severity = .warning,
        .source = .{ .linter = "opencj::suspicious_conflict_import" },
        .message = "",
    }, &db, src, &schemes);
    try std.testing.expectEqual(@as(usize, 1), schemes.items.len);
    try std.testing.expectEqual(Applicability.maybe_incorrect, schemes.items[0].applicability);
}

test "unused_expression 对除零移位与 throwing 策略降级适用度" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src = "func f(x: Int64, y: Int64): Unit {\n    (x / y, 1)\n}\n";
    const file = try db.addWorkspaceFile("/fix/expr_div.cj", src, .{});
    const tuple_start: u32 = @intCast(std.mem.indexOf(u8, src, "(x / y, 1)").?);
    var schemes: SchemeList = .empty;
    defer deinitSchemes(gpa, &schemes);
    try appendSchemes(gpa, .{
        .id = "opencj::unused_expression",
        .file = file,
        .range = .{ .start = tuple_start, .end = tuple_start + @as(u32, @intCast("(x / y, 1)".len)) },
        .severity = .warning,
        .source = .{ .linter = "opencj::unused_expression" },
        .message = "",
    }, &db, src, &schemes);
    try std.testing.expectEqual(@as(usize, 1), schemes.items.len);
    try std.testing.expectEqual(Applicability.maybe_incorrect, schemes.items[0].applicability);

    const throwing_src = "@OverflowThrowing\nfunc f(x: Int64): Unit {\n    (x + 1, 2)\n}\n";
    const throwing_file = try db.addWorkspaceFile("/fix/expr_throwing.cj", throwing_src, .{});
    const throwing_start: u32 = @intCast(std.mem.indexOf(u8, throwing_src, "(x + 1, 2)").?);
    var throwing_schemes: SchemeList = .empty;
    defer deinitSchemes(gpa, &throwing_schemes);
    try appendSchemes(gpa, .{
        .id = "opencj::unused_expression",
        .file = throwing_file,
        .range = .{ .start = throwing_start, .end = throwing_start + @as(u32, @intCast("(x + 1, 2)".len)) },
        .severity = .warning,
        .source = .{ .linter = "opencj::unused_expression" },
        .message = "",
    }, &db, throwing_src, &throwing_schemes);
    try std.testing.expectEqual(@as(usize, 1), throwing_schemes.items.len);
    try std.testing.expectEqual(Applicability.maybe_incorrect, throwing_schemes.items[0].applicability);
}

test "无结构与无引用条件下各规则不产出方案" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src = "type Pair<T> = (T, Int64)\nfunc f(): Unit {}\n";
    const file = try db.addWorkspaceFile("/fix/none2.cj", src, .{});

    var typealias_schemes: SchemeList = .empty;
    defer deinitSchemes(gpa, &typealias_schemes);
    try appendSchemes(gpa, .{
        .id = "opencj::unused_typealias_type_parameters",
        .file = file,
        .range = .{ .start = 0, .end = @intCast("type Pair<T> = (T, Int64)".len) },
        .severity = .warning,
        .source = .{ .linter = "opencj::unused_typealias_type_parameters" },
        .message = "",
    }, &db, src, &typealias_schemes);
    try std.testing.expectEqual(@as(usize, 0), typealias_schemes.items.len);

    var catch_schemes: SchemeList = .empty;
    defer deinitSchemes(gpa, &catch_schemes);
    try appendSchemes(gpa, .{
        .id = "opencj::suspicious_useless_exception_type",
        .file = file,
        .range = .{ .start = 0, .end = 4 },
        .severity = .warning,
        .source = .{ .linter = "opencj::suspicious_useless_exception_type" },
        .message = "",
    }, &db, src, &catch_schemes);
    try std.testing.expectEqual(@as(usize, 0), catch_schemes.items.len);

    var hint_schemes: SchemeList = .empty;
    defer deinitSchemes(gpa, &hint_schemes);
    try appendSchemes(gpa, .{
        .id = "opencj::suspicious_unreachable_expression_hint",
        .file = file,
        .range = .{ .start = 0, .end = 4 },
        .severity = .warning,
        .source = .{ .linter = "opencj::suspicious_unreachable_expression_hint" },
        .message = "",
    }, &db, src, &hint_schemes);
    try std.testing.expectEqual(@as(usize, 0), hint_schemes.items.len);

    var func_schemes: SchemeList = .empty;
    defer deinitSchemes(gpa, &func_schemes);
    try appendSchemes(gpa, .{
        .id = "opencj::unused_function",
        .file = file,
        .range = .{ .start = 0, .end = 4 },
        .severity = .warning,
        .source = .{ .linter = "opencj::unused_function" },
        .message = "",
    }, &db, src, &func_schemes);
    try std.testing.expectEqual(@as(usize, 0), func_schemes.items.len);
}

test "未使用形参只产出前缀方案" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src = "func f(unused: Int64): Unit {}\n";
    const file = try db.addWorkspaceFile("/fix/param.cj", src, .{});
    const param_start: u32 = @intCast(std.mem.indexOf(u8, src, "unused").?);
    var schemes: SchemeList = .empty;
    defer deinitSchemes(gpa, &schemes);
    try appendSchemes(gpa, .{
        .id = "opencj::unused_variable",
        .file = file,
        .range = .{ .start = param_start, .end = param_start + 6 },
        .severity = .warning,
        .source = .{ .linter = "opencj::unused_variable" },
        .message = "",
    }, &db, src, &schemes);
    try std.testing.expectEqual(@as(usize, 1), schemes.items.len);
    try std.testing.expectEqual(Applicability.machine_applicable, schemes.items[0].applicability);
    try std.testing.expectEqualStrings("_", schemes.items[0].edits.items[0].new_text);
}

test "顶层未使用变量无跨文件引用时产出占位符与删除方案" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src = "package lib\nlet top = 1\n";
    const file = try db.addWorkspaceFile("/fix/top_var.cj", src, .{});
    const top_start: u32 = @intCast(std.mem.indexOf(u8, src, "top = 1").?);
    var schemes: SchemeList = .empty;
    defer deinitSchemes(gpa, &schemes);
    try appendSchemes(gpa, .{
        .id = "opencj::unused_variable",
        .file = file,
        .range = .{ .start = top_start, .end = top_start + 3 },
        .severity = .warning,
        .source = .{ .linter = "opencj::unused_variable" },
        .message = "",
    }, &db, src, &schemes);
    try std.testing.expectEqual(@as(usize, 2), schemes.items.len);
    try std.testing.expectEqualStrings("rename `top` to `_`", schemes.items[0].description);
    try std.testing.expectEqualStrings("delete unused variable `top`", schemes.items[1].description);
    try std.testing.expectEqual(Applicability.machine_applicable, schemes.items[0].applicability);
    try std.testing.expectEqualStrings("_", schemes.items[0].edits.items[0].new_text);
    try std.testing.expectEqual(Applicability.maybe_incorrect, schemes.items[1].applicability);
    const edit = schemes.items[1].edits.items[0];
    try std.testing.expectEqualStrings("let top = 1\n", src[edit.range.start..edit.range.end]);
}

test "unused_variable 写入引用使用占位符且删除方案跳过" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src = "func f(): Unit {\n    var x = 0\n    x = 1\n}\n";
    const file = try db.addWorkspaceFile("/fix/var_write.cj", src, .{});
    const x_start: u32 = @intCast(std.mem.indexOf(u8, src, "x = 0").?);
    var schemes: SchemeList = .empty;
    defer deinitSchemes(gpa, &schemes);
    try appendSchemes(gpa, .{
        .id = "opencj::unused_variable",
        .file = file,
        .range = .{ .start = x_start, .end = x_start + 1 },
        .severity = .warning,
        .source = .{ .linter = "opencj::unused_variable" },
        .message = "",
    }, &db, src, &schemes);
    try std.testing.expectEqual(@as(usize, 1), schemes.items.len);
    try std.testing.expectEqual(Applicability.machine_applicable, schemes.items[0].applicability);
    const edits = schemes.items[0].edits.items;
    try std.testing.expectEqual(@as(usize, 2), edits.len);
    for (edits) |edit| {
        try std.testing.expectEqualStrings("_", edit.new_text);
        try std.testing.expectEqualStrings("x", src[edit.range.start..edit.range.end]);
    }
}

test "unused_expression 只删除分支尾表达式并降级副作用语句" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func side(): Unit {}
        \\func f(c: Bool): Unit {
        \\    if (c) {
        \\        side()
        \\    } else {
        \\        1
        \\    }
        \\}
        \\func g(): Unit {
        \\    side() && side()
        \\}
        \\func h(): Unit {
        \\    let x = if (let a <- 1) { a } else { 0 }
        \\    x
        \\}
    ;
    const file = try db.addWorkspaceFile("/fix/expr_branch.cj", src, .{});
    const tail_start: u32 = @intCast(std.mem.indexOf(u8, src, "        1").?);
    var tail_schemes: SchemeList = .empty;
    defer deinitSchemes(gpa, &tail_schemes);
    try appendSchemes(gpa, .{
        .id = "opencj::unused_expression",
        .file = file,
        .range = .{ .start = tail_start + 8, .end = tail_start + 9 },
        .severity = .warning,
        .source = .{ .linter = "opencj::unused_expression" },
        .message = "",
    }, &db, src, &tail_schemes);
    try std.testing.expectEqual(@as(usize, 1), tail_schemes.items.len);
    const tail_edit = tail_schemes.items[0].edits.items[0];
    try std.testing.expect(tail_edit.range.start > std.mem.indexOf(u8, src, "side()").?);
    try std.testing.expect(std.mem.indexOf(u8, src[tail_edit.range.start..tail_edit.range.end], "side()") == null);
    try std.testing.expectEqual(Applicability.machine_applicable, tail_schemes.items[0].applicability);

    const cond_one: u32 = @intCast(std.mem.indexOf(u8, src, "let a <- 1").? + "let a <- ".len);
    var cond_schemes: SchemeList = .empty;
    defer deinitSchemes(gpa, &cond_schemes);
    try appendSchemes(gpa, .{
        .id = "opencj::unused_expression",
        .file = file,
        .range = .{ .start = cond_one, .end = cond_one + 1 },
        .severity = .warning,
        .source = .{ .linter = "opencj::unused_expression" },
        .message = "",
    }, &db, src, &cond_schemes);
    try std.testing.expectEqual(@as(usize, 0), cond_schemes.items.len);

    const logical_start: u32 = @intCast(std.mem.indexOf(u8, src, "side() && side()").?);
    var logical_schemes: SchemeList = .empty;
    defer deinitSchemes(gpa, &logical_schemes);
    try appendSchemes(gpa, .{
        .id = "opencj::unused_expression",
        .file = file,
        .range = .{ .start = logical_start, .end = logical_start + @as(u32, @intCast("side() && side()".len)) },
        .severity = .warning,
        .source = .{ .linter = "opencj::unused_expression" },
        .message = "",
    }, &db, src, &logical_schemes);
    try std.testing.expectEqual(@as(usize, 1), logical_schemes.items.len);
    try std.testing.expectEqual(Applicability.maybe_incorrect, logical_schemes.items[0].applicability);
}

test "confusing_newline 用空格连接词法单元且跳过注释间隙" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src = "func f(): Int64 {\n    return\n    1\n}\n";
    const file = try db.addWorkspaceFile("/fix/nl_join.cj", src, .{});
    const nl_start: u32 = @intCast(std.mem.indexOf(u8, src, "return\n").? + "return".len);
    var schemes: SchemeList = .empty;
    defer deinitSchemes(gpa, &schemes);
    try appendSchemes(gpa, .{
        .id = "opencj::style_confusing_newline",
        .file = file,
        .range = .{ .start = nl_start, .end = nl_start + 1 },
        .severity = .warning,
        .source = .{ .linter = "opencj::style_confusing_newline" },
        .message = "",
    }, &db, src, &schemes);
    try std.testing.expectEqual(@as(usize, 1), schemes.items.len);
    const edit = schemes.items[0].edits.items[0];
    try std.testing.expectEqualStrings(" ", edit.new_text);
    try std.testing.expect(edit.range.start > std.mem.indexOf(u8, src, "return").?);

    const comment_src = "func f(): Int64 {\n    let a = 1 // comment\n    + 2\n    a\n}\n";
    const comment_file = try db.addWorkspaceFile("/fix/nl_comment.cj", comment_src, .{});
    const comment_nl: u32 = @intCast(std.mem.indexOf(u8, comment_src, "\n    + 2").?);
    var comment_schemes: SchemeList = .empty;
    defer deinitSchemes(gpa, &comment_schemes);
    try appendSchemes(gpa, .{
        .id = "opencj::style_confusing_newline",
        .file = comment_file,
        .range = .{ .start = comment_nl, .end = comment_nl + 1 },
        .severity = .warning,
        .source = .{ .linter = "opencj::style_confusing_newline" },
        .message = "",
    }, &db, comment_src, &comment_schemes);
    try std.testing.expectEqual(@as(usize, 0), comment_schemes.items.len);
}

test "unreachable_block 只删除 else 分支而不破坏 if 语法" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src = "func f(): Unit {\n    if (true) {\n        println(1)\n    } else {\n        2\n    }\n}\n";
    const file = try db.addWorkspaceFile("/fix/unreach_else.cj", src, .{});
    const brace_start: u32 = @intCast(std.mem.indexOf(u8, src, "else {").? + "else ".len);
    const brace_end: u32 = @intCast(std.mem.indexOfPos(u8, src, brace_start, "}").? + 1);
    var schemes: SchemeList = .empty;
    defer deinitSchemes(gpa, &schemes);
    try appendSchemes(gpa, .{
        .id = "opencj::suspicious_unreachable_block_in_expression",
        .file = file,
        .range = .{ .start = brace_start, .end = brace_end },
        .severity = .warning,
        .source = .{ .linter = "opencj::suspicious_unreachable_block_in_expression" },
        .message = "",
    }, &db, src, &schemes);
    try std.testing.expectEqual(@as(usize, 1), schemes.items.len);
    const edit = schemes.items[0].edits.items[0];
    try std.testing.expect(std.mem.startsWith(u8, src[edit.range.start..edit.range.end], "else"));

    const while_src = "func g(): Unit {\n    while (false) {\n        1\n    }\n}\n";
    const while_file = try db.addWorkspaceFile("/fix/unreach_while.cj", while_src, .{});
    const wl: u32 = @intCast(std.mem.indexOf(u8, while_src, "false) {").? + "false) ".len);
    const wr: u32 = @intCast(std.mem.indexOfPos(u8, while_src, wl, "}").? + 1);
    var while_schemes: SchemeList = .empty;
    defer deinitSchemes(gpa, &while_schemes);
    try appendSchemes(gpa, .{
        .id = "opencj::suspicious_unreachable_block_in_expression",
        .file = while_file,
        .range = .{ .start = wl, .end = wr },
        .severity = .warning,
        .source = .{ .linter = "opencj::suspicious_unreachable_block_in_expression" },
        .message = "",
    }, &db, while_src, &while_schemes);
    try std.testing.expectEqual(@as(usize, 0), while_schemes.items.len);
}

test "unused_function 删除未使用的属性访问器" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src = "class A {\n    private prop p: Int64 {\n        get() { 1 }\n    }\n}\n";
    const file = try db.addWorkspaceFile("/fix/prop_accessor.cj", src, .{});
    const get_start: u32 = @intCast(std.mem.indexOf(u8, src, "get()").?);
    var schemes: SchemeList = .empty;
    defer deinitSchemes(gpa, &schemes);
    try appendSchemes(gpa, .{
        .id = "opencj::unused_function",
        .file = file,
        .range = .{ .start = get_start, .end = get_start + 3 },
        .severity = .warning,
        .source = .{ .linter = "opencj::unused_function" },
        .message = "",
    }, &db, src, &schemes);
    try std.testing.expectEqual(@as(usize, 1), schemes.items.len);
    const edit = schemes.items[0].edits.items[0];
    try std.testing.expect(std.mem.indexOf(u8, src[edit.range.start..edit.range.end], "get() { 1 }") != null);
}

test "typealias_type_parameters 修复保留已用形参之间的注释" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src = "type Pair<T, // keep\n U> = (U, Int64)\n";
    const file = try db.addWorkspaceFile("/fix/alias_comment.cj", src, .{});
    var schemes: SchemeList = .empty;
    defer deinitSchemes(gpa, &schemes);
    try appendSchemes(gpa, .{
        .id = "opencj::unused_typealias_type_parameters",
        .file = file,
        .range = .{ .start = 0, .end = @intCast(src.len - 1) },
        .severity = .warning,
        .source = .{ .linter = "opencj::unused_typealias_type_parameters" },
        .message = "",
    }, &db, src, &schemes);
    try std.testing.expectEqual(@as(usize, 1), schemes.items.len);
    const edit = schemes.items[0].edits.items[0];
    try std.testing.expect(std.mem.indexOf(u8, edit.new_text, "// keep") != null);
    try std.testing.expect(std.mem.indexOf(u8, edit.new_text, "U") != null);
    try std.testing.expect(std.mem.indexOf(u8, edit.new_text, "T") == null);
}

test "unused_import 修复判定识别包前缀与包名引用" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    _ = try db.addWorkspaceFile("/other/a.cj", "package other\npublic func h(): Unit {}\n", .{});

    const used_src = "package app\nimport other\nfunc b(): Unit { other.h() }\n";
    const used_file = try db.addWorkspaceFile("/fix/pkg_used.cj", used_src, .{});
    const used_start: u32 = @intCast(std.mem.indexOf(u8, used_src, "import other").?);
    var used_schemes: SchemeList = .empty;
    defer deinitSchemes(gpa, &used_schemes);
    try appendSchemes(gpa, .{
        .id = "opencj::unused_import",
        .file = used_file,
        .range = .{ .start = used_start, .end = used_start + @as(u32, @intCast("import other".len)) },
        .severity = .warning,
        .source = .{ .linter = "opencj::unused_import" },
        .message = "",
    }, &db, used_src, &used_schemes);
    try std.testing.expectEqual(@as(usize, 0), used_schemes.items.len);

    const unused_src = "package app\nimport other\nfunc b(): Unit {}\n";
    const unused_file = try db.addWorkspaceFile("/fix/pkg_unused.cj", unused_src, .{});
    const unused_start: u32 = @intCast(std.mem.indexOf(u8, unused_src, "import other").?);
    var unused_schemes: SchemeList = .empty;
    defer deinitSchemes(gpa, &unused_schemes);
    try appendSchemes(gpa, .{
        .id = "opencj::unused_import",
        .file = unused_file,
        .range = .{ .start = unused_start, .end = unused_start + @as(u32, @intCast("import other".len)) },
        .severity = .warning,
        .source = .{ .linter = "opencj::unused_import" },
        .message = "",
    }, &db, unused_src, &unused_schemes);
    try std.testing.expectEqual(@as(usize, 1), unused_schemes.items.len);
}

test "unused_function 修复判定按有效引用并与规则一致" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();

    const dead_src =
        "func dead(): Unit {}\n" ++
        "func guard(): Unit {\n" ++
        "    if (false) {\n" ++
        "        dead()\n" ++
        "    }\n" ++
        "}\n";
    const dead_file = try db.addWorkspaceFile("/fix/func_dead_ref.cj", dead_src, .{});
    const dead_start: u32 = @intCast(std.mem.indexOf(u8, dead_src, "func dead").?);
    var dead_schemes: SchemeList = .empty;
    defer deinitSchemes(gpa, &dead_schemes);
    try appendSchemes(gpa, .{
        .id = "opencj::unused_function",
        .file = dead_file,
        .range = .{ .start = dead_start, .end = dead_start + @as(u32, @intCast("func dead".len)) },
        .severity = .warning,
        .source = .{ .linter = "opencj::unused_function" },
        .message = "",
    }, &db, dead_src, &dead_schemes);
    try std.testing.expectEqual(@as(usize, 1), dead_schemes.items.len);

    const used_src =
        "func used(): Unit {}\n" ++
        "func caller(): Unit {\n" ++
        "    used()\n" ++
        "}\n";
    const used_file = try db.addWorkspaceFile("/fix/func_used_ref.cj", used_src, .{});
    const used_start: u32 = @intCast(std.mem.indexOf(u8, used_src, "func used").?);
    var used_schemes: SchemeList = .empty;
    defer deinitSchemes(gpa, &used_schemes);
    try appendSchemes(gpa, .{
        .id = "opencj::unused_function",
        .file = used_file,
        .range = .{ .start = used_start, .end = used_start + @as(u32, @intCast("func used".len)) },
        .severity = .warning,
        .source = .{ .linter = "opencj::unused_function" },
        .message = "",
    }, &db, used_src, &used_schemes);
    try std.testing.expectEqual(@as(usize, 0), used_schemes.items.len);
}

test "unused_expression 仅 wrapping/saturating 覆盖可能溢出运算" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        "func default_policy(x: Int64): Unit {\n" ++
        "    (x + 1, 2)\n" ++
        "}\n" ++
        "@OverflowWrapping\n" ++
        "func wrapping_policy(x: Int64): Unit {\n" ++
        "    (x + 1, 2)\n" ++
        "}\n" ++
        "@OverflowSaturating\n" ++
        "func saturating_policy(x: Int64): Unit {\n" ++
        "    (x + 1, 2)\n" ++
        "}\n";
    const file = try db.addWorkspaceFile("/fix/expr_overflow.cj", src, .{});
    const expr_text = "(x + 1, 2)";
    const first_start: u32 = @intCast(std.mem.indexOf(u8, src, expr_text).?);
    var search_offset: u32 = first_start;
    const expected = [_]Applicability{ .maybe_incorrect, .machine_applicable, .machine_applicable };
    for (expected) |want| {
        const found = std.mem.indexOfPos(u8, src, search_offset, expr_text).?;
        const start: u32 = @intCast(found);
        var schemes: SchemeList = .empty;
        defer deinitSchemes(gpa, &schemes);
        try appendSchemes(gpa, .{
            .id = "opencj::unused_expression",
            .file = file,
            .range = .{ .start = start, .end = start + @as(u32, @intCast(expr_text.len)) },
            .severity = .warning,
            .source = .{ .linter = "opencj::unused_expression" },
            .message = "",
        }, &db, src, &schemes);
        try std.testing.expectEqual(@as(usize, 1), schemes.items.len);
        try std.testing.expectEqual(want, schemes.items[0].applicability);
        search_offset = start + @as(u32, @intCast(expr_text.len));
    }
}
