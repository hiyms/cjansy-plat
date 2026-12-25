// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 命名规范阶段规则：常量、类型与小驼峰标识符命名检查。

const std = @import("std");
const common = @import("common");
const frontend = @import("frontend");
const analysis = @import("analysis");
const api = @import("../api.zig");
const context_mod = @import("../context.zig");
const session_mod = @import("../session.zig");
const support = @import("support.zig");

const LintError = api.LintError;
const RuleContext = api.RuleContext;
const RULE_ID_SEPARATOR = "::";

/// 常量变量命名规则的规则标识。
pub const const_rule_id = api.RuleId.style_const_naming.text();

/// 类型名称命名规则的规则标识。
pub const type_rule_id = api.RuleId.style_type_naming.text();

/// 函数、方法、属性与 let/var 变量命名规则的规则标识。
pub const lower_camel_rule_id = api.RuleId.style_lower_camel_naming.text();

/// 命名风格分类，决定合法字符与快速修复转换方式。
pub const NamingStyle = enum {
    upper_snake,
    upper_camel,
    lower_camel,
};

/// 根据规则标识返回对应命名风格；非命名规则或未知标识返回 `null`。
pub fn styleForRuleId(rule_id: []const u8) ?NamingStyle {
    return switch (api.RuleId.fromText(rule_id) orelse return null) {
        .style_const_naming => .upper_snake,
        .style_type_naming => .upper_camel,
        .style_lower_camel_naming => .lower_camel,
        else => null,
    };
}

/// 共享平台错误映射入口；实现位于 `support.zig`。
const mapPlatformError = support.mapPlatformError;

/// 判断字节是否为 ASCII 大写字母。
inline fn isUpper(byte: u8) bool {
    return byte >= 'A' and byte <= 'Z';
}

/// 判断字节是否为 ASCII 小写字母。
inline fn isLower(byte: u8) bool {
    return byte >= 'a' and byte <= 'z';
}

/// 判断字节是否为 ASCII 数字。
inline fn isDigit(byte: u8) bool {
    return byte >= '0' and byte <= '9';
}

/// 判断字节是否为 ASCII 字母。
inline fn isAlpha(byte: u8) bool {
    return isUpper(byte) or isLower(byte);
}

/// 返回名字开头连续下划线的个数。
fn leadingUnderscoreCount(name: []const u8) usize {
    var count: usize = 0;
    while (count < name.len and name[count] == '_') : (count += 1) {}
    return count;
}

/// 判断名字是否只由 ASCII 字母、数字与下划线组成；含非 ASCII 字节时跳过检查。
fn isAsciiName(name: []const u8) bool {
    for (name) |byte| {
        if (!isAlpha(byte) and !isDigit(byte) and byte != '_') return false;
    }
    return true;
}

/// 判断名字去掉前导下划线后是否为合法的 UPPER_SNAKE_CASE。
fn isUpperSnake(name: []const u8) bool {
    const prefix = leadingUnderscoreCount(name);
    const body = name[prefix..];
    if (body.len == 0) return true;
    if (!isUpper(body[0])) return false;
    for (body[1..]) |byte| {
        if (!isUpper(byte) and !isDigit(byte) and byte != '_') return false;
    }
    return true;
}

/// 判断名字去掉前导下划线后是否为合法的 UpperCamelCase。
fn isUpperCamel(name: []const u8) bool {
    const prefix = leadingUnderscoreCount(name);
    const body = name[prefix..];
    if (body.len == 0) return true;
    if (!isUpper(body[0])) return false;
    for (body[1..]) |byte| {
        if (!isAlpha(byte) and !isDigit(byte)) return false;
    }
    return true;
}

/// 判断名字去掉前导下划线后是否为合法的 lowerCamelCase。
fn isLowerCamel(name: []const u8) bool {
    const prefix = leadingUnderscoreCount(name);
    const body = name[prefix..];
    if (body.len == 0) return true;
    if (!isLower(body[0])) return false;
    for (body[1..]) |byte| {
        if (!isAlpha(byte) and !isDigit(byte)) return false;
    }
    return true;
}

/// 按下划线与非连续大小写边界把名字切成单词，返回切片借用自 `name`；`words` 由调用者释放。
fn splitWords(
    alloc: std.mem.Allocator,
    name: []const u8,
    words: *std.ArrayListUnmanaged([]const u8),
) std.mem.Allocator.Error!void {
    const prefix = leadingUnderscoreCount(name);
    const body = name[prefix..];
    var segment_start: usize = 0;
    while (segment_start <= body.len) {
        var segment_end = segment_start;
        while (segment_end < body.len and body[segment_end] != '_') : (segment_end += 1) {}
        const segment = body[segment_start..segment_end];
        if (segment.len > 0) {
            var word_start: usize = 0;
            var i: usize = 1;
            while (i < segment.len) : (i += 1) {
                const cur = segment[i];
                const prev = segment[i - 1];
                const next_lower = i + 1 < segment.len and isLower(segment[i + 1]);
                const boundary = isUpper(cur) and
                    (isLower(prev) or isDigit(prev) or (isUpper(prev) and next_lower));
                if (boundary) {
                    try words.append(alloc, segment[word_start..i]);
                    word_start = i;
                }
            }
            try words.append(alloc, segment[word_start..]);
        }
        if (segment_end == body.len) break;
        segment_start = segment_end + 1;
    }
}

/// 按目标风格把 `name` 转换为规范形式；返回切片由 `alloc` 分配，调用者负责释放。
pub fn convertName(
    alloc: std.mem.Allocator,
    style: NamingStyle,
    name: []const u8,
) LintError![]const u8 {
    var words: std.ArrayListUnmanaged([]const u8) = .empty;
    defer words.deinit(alloc);
    splitWords(alloc, name, &words) catch return error.OutOfMemory;

    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);

    const prefix = leadingUnderscoreCount(name);
    if (prefix > 0) {
        out.appendSlice(alloc, name[0..prefix]) catch return error.OutOfMemory;
    }

    for (words.items, 0..) |word, index| {
        switch (style) {
            .upper_snake => {
                if (index > 0) out.append(alloc, '_') catch return error.OutOfMemory;
                for (word) |byte| {
                    const upper = if (isLower(byte)) byte - ('a' - 'A') else byte;
                    out.append(alloc, upper) catch return error.OutOfMemory;
                }
            },
            .upper_camel => {
                for (word, 0..) |byte, pos| {
                    const out_byte = if (pos == 0)
                        (if (isLower(byte)) byte - ('a' - 'A') else byte)
                    else
                        (if (isUpper(byte)) byte + ('a' - 'A') else byte);
                    out.append(alloc, out_byte) catch return error.OutOfMemory;
                }
            },
            .lower_camel => {
                for (word, 0..) |byte, pos| {
                    const need_upper = index > 0 and pos == 0;
                    const out_byte = if (need_upper)
                        (if (isLower(byte)) byte - ('a' - 'A') else byte)
                    else
                        (if (isUpper(byte)) byte + ('a' - 'A') else byte);
                    out.append(alloc, out_byte) catch return error.OutOfMemory;
                }
            },
        }
    }

    return out.toOwnedSlice(alloc) catch error.OutOfMemory;
}

/// 判断名字是否符合指定风格。
pub fn isValidName(name: []const u8, style: NamingStyle) bool {
    if (!isAsciiName(name)) return true;
    return switch (style) {
        .upper_snake => isUpperSnake(name),
        .upper_camel => isUpperCamel(name),
        .lower_camel => isLowerCamel(name),
    };
}

/// 返回指定风格对应的规则标识。
fn ruleIdForStyle(style: NamingStyle) []const u8 {
    return switch (style) {
        .upper_snake => const_rule_id,
        .upper_camel => type_rule_id,
        .lower_camel => lower_camel_rule_id,
    };
}

/// 返回诊断消息中使用的风格名称。
fn styleDescription(style: NamingStyle) []const u8 {
    return switch (style) {
        .upper_snake => "UPPER_SNAKE_CASE",
        .upper_camel => "UpperCamelCase",
        .lower_camel => "lowerCamelCase",
    };
}

/// 判断区间是否位于源码文本内且以反引号原始标识符书写。
fn isRawIdentifierRange(source_text: []const u8, range: common.TextRange) bool {
    if (range.start > range.end or range.end > source_text.len) return false;
    if (range.start == range.end) return false;
    return source_text[range.start] == '`';
}

/// 判断区间内名称是否需要按指定风格检查；原始标识符与非 ASCII 名字直接跳过。
fn shouldCheckRange(source_text: []const u8, range: common.TextRange, name: []const u8) bool {
    if (isRawIdentifierRange(source_text, range)) return false;
    if (!isAsciiName(name)) return false;
    if (leadingUnderscoreCount(name) == name.len) return false;
    return true;
}

/// 为单个名字发射命名诊断；符合规则时直接返回。
fn checkOneName(
    ctx: *RuleContext,
    style: NamingStyle,
    name: []const u8,
    range: common.TextRange,
) LintError!void {
    if (!shouldCheckRange(ctx.source_text, range, name)) return;
    if (isValidName(name, style)) return;
    const message = std.fmt.allocPrint(
        ctx.alloc,
        "{s} name:'{s}' should use {s}",
        .{ @tagName(style), name, styleDescription(style) },
    ) catch return error.OutOfMemory;
    defer ctx.alloc.free(message);
    try ctx.emit(.{
        .rule_id = ruleIdForStyle(style),
        .file = ctx.file,
        .range = range,
        .message = message,
    });
}

/// 检查 `def_id` 的名称是否匹配指定风格；借用 `info` 与数据库内部切片。
fn checkDefName(
    ctx: *RuleContext,
    lint_ctx: *const context_mod.LintContext,
    rd: *const analysis.FileResolveData,
    def_id: analysis.DefId,
    style: NamingStyle,
    allow_operator: bool,
) LintError!void {
    const entry = lint_ctx.getDef(def_id) catch return;
    if (!allow_operator and entry.flags.is_operator) return;
    const info = rd.def_source_infos.get(def_id) orelse return;
    if (!common.FileId.eql(info.file, ctx.file)) return;
    const name = ctx.lint_ctx.?.db.strings.get(entry.name);
    try checkOneName(ctx, style, name, info.name_range);
}

/// 判断局部符号是否为主构造器成员参数字段对应的局部形参符号。
fn isMemberParamLocal(lowered: *const frontend.LoweredFile, local: analysis.LocalSymbol) bool {
    const item_index = local.decl_key.item.index();
    if (item_index >= lowered.lowered_items.len) return false;
    const node = lowered.lowered_items[item_index].node(local.decl_key.hir) orelse return false;
    if (node != .param) return false;
    return switch (node.param.*) {
        .param => |hp| hp.binding != null,
        .macro_call => false,
    };
}

/// 判断声明条目是否为顶层或成员绑定变量。
fn isBindingDef(entry: *const analysis.DefEntry) bool {
    if (entry.kind != .variable and entry.kind != .constant and entry.kind != .field) return false;
    const origin = entry.origin orelse return true;
    return origin == .binding_var or origin == .top_item or origin == .member or origin == .primary_ctor_field;
}

/// 包级回调公共实现：按风格扫描当前文件的局部符号与包级声明。
fn checkFileNames(
    ctx: *RuleContext,
    ps: *const analysis.PackageState,
    style: NamingStyle,
) LintError!void {
    const lint_ctx = ctx.lint_ctx orelse return;
    const rd = lint_ctx.resolve(ctx.file) catch |err| return mapPlatformError(err);
    const lowered = lint_ctx.lower(ctx.file) catch |err| return mapPlatformError(err);

    for (rd.locals) |local| {
        const name = lint_ctx.db.strings.get(local.name);
        switch (style) {
            .upper_snake => if (!local.is_const_binding) continue,
            .upper_camel => continue,
            .lower_camel => {
                if (local.is_const_binding) continue;
                if (isMemberParamLocal(lowered, local)) continue;
            },
        }
        try checkOneName(ctx, style, name, local.name_range);
    }

    const file_defs = ps.file_defs.get(ctx.file) orelse &.{};
    for (file_defs) |def_id| {
        const entry = lint_ctx.getDef(def_id) catch continue;
        if (!isBindingDef(entry)) {
            const matches = switch (style) {
                .upper_snake => entry.kind == .constant,
                .upper_camel => entry.kind == .class_ or entry.kind == .struct_ or
                    entry.kind == .enum_ or entry.kind == .interface_ or entry.kind == .type_alias,
                .lower_camel => entry.kind == .func_ or entry.kind == .method or entry.kind == .prop,
            };
            if (!matches) continue;
            try checkDefName(ctx, lint_ctx, rd, def_id, style, false);
            continue;
        }
        const is_const = entry.kind == .constant or entry.flags.is_const;
        switch (style) {
            .upper_snake => {
                if (!is_const) continue;
            },
            .upper_camel => continue,
            .lower_camel => if (is_const) continue,
        }
        try checkDefName(ctx, lint_ctx, rd, def_id, style, true);
    }
}

/// 常量命名规则回调：检查当前文件中全部 const 变量名。
pub fn onPackageConstNaming(
    ctx: *RuleContext,
    _: *anyopaque,
    ps: *const analysis.PackageState,
) LintError!void {
    try checkFileNames(ctx, ps, .upper_snake);
}

/// 类型命名规则回调：检查当前文件中 class/struct/enum/interface/type 的声明名。
pub fn onPackageTypeNaming(
    ctx: *RuleContext,
    _: *anyopaque,
    ps: *const analysis.PackageState,
) LintError!void {
    try checkFileNames(ctx, ps, .upper_camel);
}

/// 小驼峰命名规则回调：检查当前文件中函数、方法、prop 与 let/var 变量名。
pub fn onPackageLowerCamelNaming(
    ctx: *RuleContext,
    _: *anyopaque,
    ps: *const analysis.PackageState,
) LintError!void {
    try checkFileNames(ctx, ps, .lower_camel);
}

// 编译期保证规则标识使用统一单 `::` 命名格式。
comptime {
    const prefix = "opencj::";
    if (!std.mem.startsWith(u8, const_rule_id, prefix) or
        !std.mem.startsWith(u8, type_rule_id, prefix) or
        !std.mem.startsWith(u8, lower_camel_rule_id, prefix))
    {
        @compileError("命名规则标识必须以 opencj:: 起头");
    }
    if (std.mem.indexOf(u8, const_rule_id[prefix.len..], RULE_ID_SEPARATOR) != null or
        std.mem.indexOf(u8, type_rule_id[prefix.len..], RULE_ID_SEPARATOR) != null or
        std.mem.indexOf(u8, lower_camel_rule_id[prefix.len..], RULE_ID_SEPARATOR) != null)
    {
        @compileError("命名规则标识必须只包含一个 ::");
    }
}

test "命名风格判定与规范化转换" {
    const gpa = std.testing.allocator;
    try std.testing.expect(isValidName("MAX_VALUE", .upper_snake));
    try std.testing.expect(!isValidName("maxValue", .upper_snake));
    try std.testing.expect(isValidName("Point", .upper_camel));
    try std.testing.expect(!isValidName("point", .upper_camel));
    try std.testing.expect(isValidName("pointValue", .lower_camel));
    try std.testing.expect(!isValidName("point_value", .lower_camel));
    try std.testing.expect(isValidName("_unused", .lower_camel));
    try std.testing.expect(isValidName("_MAX", .upper_snake));

    const to_snake = try convertName(gpa, .upper_snake, "maxValue");
    defer gpa.free(to_snake);
    try std.testing.expectEqualStrings("MAX_VALUE", to_snake);

    const to_type = try convertName(gpa, .upper_camel, "my_type_name");
    defer gpa.free(to_type);
    try std.testing.expectEqualStrings("MyTypeName", to_type);

    const to_camel = try convertName(gpa, .lower_camel, "MyTypeName");
    defer gpa.free(to_camel);
    try std.testing.expectEqualStrings("myTypeName", to_camel);

    const acronym = try convertName(gpa, .lower_camel, "HTTP_SERVER");
    defer gpa.free(acronym);
    try std.testing.expectEqualStrings("httpServer", acronym);

    const prefixed = try convertName(gpa, .lower_camel, "_My_Var");
    defer gpa.free(prefixed);
    try std.testing.expectEqualStrings("_myVar", prefixed);
}

test "命名规则标识与风格映射" {
    try std.testing.expectEqual(NamingStyle.upper_snake, styleForRuleId(const_rule_id).?);
    try std.testing.expectEqual(NamingStyle.upper_camel, styleForRuleId(type_rule_id).?);
    try std.testing.expectEqual(NamingStyle.lower_camel, styleForRuleId(lower_camel_rule_id).?);
    try std.testing.expect(styleForRuleId("opencj::unused_variable") == null);
}

test "命名规则按分类报告违规并跳过合规名称" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    var session = session_mod.Session.init(gpa, &db, .{});
    defer session.deinit();
    session.attach();
    const src =
        \\const BAD_CONST: Int64 = 1
        \\const badConst: Int64 = 2
        \\class bad_type {}
        \\struct GoodType {}
        \\func BadFunc(): Unit {}
        \\func goodFunc(): Unit {}
        \\let BadVar: Int64 = 1
        \\var good_var: Int64 = 2
        \\class Holder {
        \\    let BadField: Int64 = 1
        \\    prop BadProp: Int64 {
        \\        get() { 1 }
        \\    }
        \\}
        \\main(): Int64 { BAD_CONST + badConst + BadVar + good_var + GoodType() == GoodType() }
    ;
    const file = try db.addWorkspaceFile("/naming/cases.cj", src, .{});
    const diags = try db.allDiagnostics(gpa, file);
    defer gpa.free(diags);

    var const_count: usize = 0;
    var type_count: usize = 0;
    var camel_count: usize = 0;
    for (diags) |diag| {
        const id = diag.id orelse continue;
        if (std.mem.eql(u8, id, const_rule_id)) {
            const_count += 1;
            try std.testing.expect(std.mem.indexOf(u8, diag.message, "badConst") != null);
        } else if (std.mem.eql(u8, id, type_rule_id)) {
            type_count += 1;
            try std.testing.expect(std.mem.indexOf(u8, diag.message, "bad_type") != null);
        } else if (std.mem.eql(u8, id, lower_camel_rule_id)) {
            camel_count += 1;
            const text = src[diag.range.start..diag.range.end];
            try std.testing.expect(
                std.mem.eql(u8, text, "BadFunc") or std.mem.eql(u8, text, "BadVar") or
                    std.mem.eql(u8, text, "good_var") or std.mem.eql(u8, text, "BadField") or
                    std.mem.eql(u8, text, "BadProp"),
            );
        }
    }
    try std.testing.expectEqual(@as(usize, 1), const_count);
    try std.testing.expectEqual(@as(usize, 1), type_count);
    try std.testing.expectEqual(@as(usize, 5), camel_count);
}

test "命名规则 quickfix 同步重命名声明与同文件引用" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    var session = session_mod.Session.init(gpa, &db, .{});
    defer session.deinit();
    session.attach();
    const src =
        \\let bad_name: Int64 = 1
        \\func BadFunc(): Int64 { bad_name }
        \\main(): Int64 { BadFunc() }
    ;
    const file = try db.addWorkspaceFile("/naming/fix.cj", src, .{});
    const diags = try db.allDiagnostics(gpa, file);
    defer gpa.free(diags);
    var target: ?common.Diagnostic = null;
    for (diags) |diag| {
        const id = diag.id orelse continue;
        if (std.mem.eql(u8, id, lower_camel_rule_id) and std.mem.eql(u8, src[diag.range.start..diag.range.end], "bad_name")) {
            target = diag;
            break;
        }
    }
    try std.testing.expect(target != null);
    const fixes = try db.quickFix(gpa, target.?);
    defer {
        for (fixes) |fix| {
            gpa.free(fix.description);
            for (fix.edits) |edit| gpa.free(edit.new_text);
            gpa.free(fix.edits);
        }
        gpa.free(fixes);
    }
    try std.testing.expectEqual(@as(usize, 1), fixes.len);
    try std.testing.expectEqualStrings("rename `bad_name` to `badName`", fixes[0].description);
    try std.testing.expectEqual(@as(usize, 2), fixes[0].edits.len);
    for (fixes[0].edits) |edit| {
        try std.testing.expectEqualStrings("badName", edit.new_text);
    }
    try std.testing.expectEqualStrings("bad_name", src[fixes[0].edits[0].range.start..fixes[0].edits[0].range.end]);
    try std.testing.expectEqualStrings("bad_name", src[fixes[0].edits[1].range.start..fixes[0].edits[1].range.end]);
}

test "命名规则检查局部变量、形参与局部函数" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    var session = session_mod.Session.init(gpa, &db, .{});
    defer session.deinit();
    session.attach();
    const src =
        \\func goodFunc(BadParam: Int64): Int64 {
        \\    const bad_local_const = 1
        \\    let BadLocal = 2
        \\    var bad_local = 3
        \\    let GoodVar = 4
        \\    func BadLocalFunc(): Int64 { 0 }
        \\    BadLocal + bad_local + GoodVar + BadLocalFunc() + bad_local_const
        \\}
        \\main(): Int64 { goodFunc(1) }
    ;
    const file = try db.addWorkspaceFile("/naming/locals.cj", src, .{});
    const diags = try db.allDiagnostics(gpa, file);
    defer gpa.free(diags);
    var const_count: usize = 0;
    var camel_count: usize = 0;
    for (diags) |diag| {
        const id = diag.id orelse continue;
        if (std.mem.eql(u8, id, const_rule_id)) const_count += 1;
        if (std.mem.eql(u8, id, lower_camel_rule_id)) camel_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), const_count);
    try std.testing.expectEqual(@as(usize, 5), camel_count);
}

test "命名规则检查主构造器成员字段并跳过关键字或冲突修复" {
    const gpa = std.testing.allocator;
    var primary_db = try analysis.Database.init(gpa, .{});
    defer primary_db.deinit();
    var primary_session = session_mod.Session.init(gpa, &primary_db, .{});
    defer primary_session.deinit();
    primary_session.attach();
    const primary_src =
        \\class Point {
        \\    Point(let BadName: Int64, var bad_value: Int64) {}
        \\}
        \\main(): Unit {}
    ;
    const primary_file = try primary_db.addWorkspaceFile("/naming/primary.cj", primary_src, .{});
    const primary_diags = try primary_db.allDiagnostics(gpa, primary_file);
    defer gpa.free(primary_diags);
    var primary_count: usize = 0;
    for (primary_diags) |diag| {
        const id = diag.id orelse continue;
        if (std.mem.eql(u8, id, lower_camel_rule_id)) primary_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), primary_count);

    var keyword_db = try analysis.Database.init(gpa, .{});
    defer keyword_db.deinit();
    var keyword_session = session_mod.Session.init(gpa, &keyword_db, .{});
    defer keyword_session.deinit();
    keyword_session.attach();
    const keyword_src =
        \\class Holder {
        \\    prop Type: Int64 {
        \\        get() { 1 }
        \\    }
        \\}
        \\main(): Unit {}
    ;
    const keyword_file = try keyword_db.addWorkspaceFile("/naming/keyword.cj", keyword_src, .{});
    const keyword_diags = try keyword_db.allDiagnostics(gpa, keyword_file);
    defer gpa.free(keyword_diags);
    var keyword_diag: ?common.Diagnostic = null;
    for (keyword_diags) |diag| {
        const id = diag.id orelse continue;
        if (std.mem.eql(u8, id, lower_camel_rule_id)) keyword_diag = diag;
    }
    try std.testing.expect(keyword_diag != null);
    const keyword_fixes = try keyword_db.quickFix(gpa, keyword_diag.?);
    defer gpa.free(keyword_fixes);
    try std.testing.expectEqual(@as(usize, 0), keyword_fixes.len);

    var collision_db = try analysis.Database.init(gpa, .{});
    defer collision_db.deinit();
    var collision_session = session_mod.Session.init(gpa, &collision_db, .{});
    defer collision_session.deinit();
    collision_session.attach();
    const collision_src =
        \\func f(): Int64 {
        \\    let goodName = 1
        \\    let good_name = 2
        \\    goodName + good_name
        \\}
        \\main(): Int64 { f() }
    ;
    const collision_file = try collision_db.addWorkspaceFile("/naming/collision.cj", collision_src, .{});
    const collision_diags = try collision_db.allDiagnostics(gpa, collision_file);
    defer gpa.free(collision_diags);
    var collision_diag: ?common.Diagnostic = null;
    for (collision_diags) |diag| {
        const id = diag.id orelse continue;
        if (std.mem.eql(u8, id, lower_camel_rule_id)) collision_diag = diag;
    }
    try std.testing.expect(collision_diag != null);
    const collision_fixes = try collision_db.quickFix(gpa, collision_diag.?);
    defer gpa.free(collision_fixes);
    try std.testing.expectEqual(@as(usize, 0), collision_fixes.len);
}

test "const 与类型命名规则 quickfix 转换风格" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    var session = session_mod.Session.init(gpa, &db, .{});
    defer session.deinit();
    session.attach();
    const src =
        \\const bad_const: Int64 = 1
        \\class bad_type {}
        \\main(): Int64 { bad_const }
    ;
    const file = try db.addWorkspaceFile("/naming/fix_style.cj", src, .{});
    const diags = try db.allDiagnostics(gpa, file);
    defer gpa.free(diags);
    var const_diag: ?common.Diagnostic = null;
    var type_diag: ?common.Diagnostic = null;
    for (diags) |diag| {
        const id = diag.id orelse continue;
        if (std.mem.eql(u8, id, const_rule_id)) const_diag = diag;
        if (std.mem.eql(u8, id, type_rule_id)) type_diag = diag;
    }
    try std.testing.expect(const_diag != null);
    try std.testing.expect(type_diag != null);

    const const_fixes = try db.quickFix(gpa, const_diag.?);
    defer {
        for (const_fixes) |fix| {
            gpa.free(fix.description);
            for (fix.edits) |edit| gpa.free(edit.new_text);
            gpa.free(fix.edits);
        }
        gpa.free(const_fixes);
    }
    try std.testing.expectEqual(@as(usize, 1), const_fixes.len);
    try std.testing.expectEqual(@as(usize, 2), const_fixes[0].edits.len);
    try std.testing.expectEqualStrings("BAD_CONST", const_fixes[0].edits[0].new_text);

    const type_fixes = try db.quickFix(gpa, type_diag.?);
    defer {
        for (type_fixes) |fix| {
            gpa.free(fix.description);
            for (fix.edits) |edit| gpa.free(edit.new_text);
            gpa.free(fix.edits);
        }
        gpa.free(type_fixes);
    }
    try std.testing.expectEqual(@as(usize, 1), type_fixes.len);
    try std.testing.expectEqualStrings("BadType", type_fixes[0].edits[0].new_text);
}
