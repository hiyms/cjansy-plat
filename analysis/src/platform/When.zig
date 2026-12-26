// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! `@When` 条件编译注解求值：按逐文件条件配置判定声明、导入、语句与形参是否参与当前目标平台。
//!
//! 求值语义与 `cangjie_compiler` 的 `EvalConditionExpr` 对齐：条件键未知、表达式形式不受支持、
//! 内置取值非法或 `cjc_version` 格式非法时产生 error 诊断，并按非活跃处理（被修饰内容被过滤）。

const std = @import("std");
const common = @import("common");
const frontend = @import("frontend");
const db_mod = @import("../db/Database.zig");
const expansion_mod = @import("../macro/Expansion.zig");
const file_state_mod = @import("../db/FileState.zig");
const type_interner_mod = @import("../interner/TypeInterner.zig");
pub const when_config = @import("WhenConfig.zig");

const Database = db_mod.Database;
const PlatformError = file_state_mod.PlatformError;
const TextRange = common.TextRange;

pub const Config = when_config.Config;
pub const CustomKey = when_config.CustomKey;
pub const FileValues = when_config.FileValues;
pub const Values = when_config.Values;

/// `@When` 求值上下文：目标文件、诊断内存与可选的诊断收集器。
pub const Context = struct {
    /// 所属分析数据库。
    db: *Database,
    /// 当前求值文件。
    file: common.FileId,
    /// 诊断消息分配使用的作用域内存；无诊断收集器时不会被使用。
    arena: std.mem.Allocator,
    /// 诊断收集器；为 `null` 时静默求值（用于包级与类型检查阶段的重复求值）。
    diags: ?*std.ArrayListUnmanaged(common.Diagnostic) = null,
    /// 为 `true` 时表示当前位于宏调用输入子树：`@When` 不求值也不诊断。
    ///
    /// 编译器条件编译阶段对 `MACRO_EXPAND_DECL/EXPR/PARAM` 一律 `SKIP_CHILDREN`
    /// （`src/ConditionalCompilation/ConditionalCompilation.cpp:626-630`），输入里的 `@When`
    /// 不参与条件过滤；登记与解析路径进入 `me.wrapped` 子树时置位。
    skip_when: bool = false,
};

/// `@When` 条件表达式的求值结果。
const ConditionValue = union(enum) {
    /// 布尔条件结果。
    boolean: bool,
    /// 字符串条件值（仅作为比较表达式的右操作数出现）。
    text: []const u8,
    /// 无法求值；已发射对应诊断，调用方按非活跃处理。
    invalid: void,
};

/// 判定该注解是否为生效的内置 `@When`。
///
/// 只认 lowering 已按 feature 总表填好的 `builtin`：单段路径与非 raw 标识符已在
/// `lowerAnnotation` 过滤，`@pkg.When` 这类点分写法不会带 `builtin`。
inline fn isWhenAnnotation(annotation: common.Annotation) bool {
    const kind = annotation.builtin orelse return false;
    return kind == .when;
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

/// 提取字符串字面量的值文本；HIR 保存含引号的源码文本，此处按书写形式去掉包围引号。
///
/// 指针内存约定：返回切片借用自 `lit`，调用者不得释放。
inline fn stringLiteralText(lit: common.StringLit) []const u8 {
    const text = lit.text;
    return switch (lit.kind) {
        .single => if (text.len >= 2 and text[0] == '"' and text[text.len - 1] == '"') text[1 .. text.len - 1] else text,
        .multiline, .raw_multiline => if (text.len >= 6 and std.mem.startsWith(u8, text, "\"\"\"") and std.mem.endsWith(u8, text, "\"\"\"")) text[3 .. text.len - 3] else text,
    };
}

/// 对条件右值的字符串字面量文本做转义解码（`\"`、`\\`、`\n`、`\t`）。
///
/// 指针内存约定：无转义时返回原切片；需要解码时由 `ctx.arena` 分配。
fn unescapeText(ctx: Context, text: []const u8) PlatformError![]const u8 {
    if (std.mem.indexOfScalar(u8, text, '\\') == null) return text;
    var out: std.ArrayListUnmanaged(u8) = .empty;
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        if (text[i] == '\\' and i + 1 < text.len) {
            i += 1;
            try out.append(ctx.arena, switch (text[i]) {
                'n' => '\n',
                't' => '\t',
                'r' => '\r',
                else => text[i],
            });
        } else {
            try out.append(ctx.arena, text[i]);
        }
    }
    return try out.toOwnedSlice(ctx.arena);
}

/// 返回该文件显式配置的逐文件取值；未配置时返回 `null`。
///
/// 合成源没有路径，沿 `expansionOrigin` 逐级上溯到带磁盘路径的调用点文件。
///
/// 指针内存约定：返回指针借用自 `Database.config.when.files`，调用者不得释放。
fn fileValues(ctx: Context) ?*const Values {
    const path = callerPath(ctx) orelse return null;
    for (ctx.db.config.when.files) |*entry| {
        if (std.mem.eql(u8, entry.path, path)) return &entry.values;
    }
    return null;
}

/// 沿 `expansionOrigin` 逐级上溯，返回第一个带磁盘路径的文件路径。
///
/// 指针内存约定：返回值借用自 `Database.source` 的文件记录，调用者不得释放。
fn callerPath(ctx: Context) ?[]const u8 {
    var current = ctx.file;
    var depth: usize = 0;
    while (depth <= max_origin_depth) : (depth += 1) {
        const file = ctx.db.source.get(current) orelse return null;
        if (file.path) |path| return path;
        const origin = file.origin orelse return null;
        current = origin.file;
    }
    return null;
}

/// 合成源链上溯的深度上限，与展开位置映射的深度上限同义。
const max_origin_depth: usize = 8;

/// 判定当前求值文件是否为宏展开产物。
///
/// 产物属于宏展开之后的代码，其中的 `@When` 对应编译器的
/// `conditional_compilation_unexpected_after_macro`。
inline fn inExpansion(ctx: Context) bool {
    return ctx.db.source.expansionOrigin(ctx.file) != null;
}

/// 当前合成源的替换表；非合成源、记录缺失或替换表为空时返回 `null`。
///
/// 替换表为空时无法区分产物与调用点原文，此时保持“整份合成源按产物处理”的既有判定。
/// 指针内存约定：返回值借用自 `Database.expansion_index` 的记录，调用者不得释放。
fn productSubstitutions(ctx: Context) ?[]const expansion_mod.Substitution {
    if (!inExpansion(ctx)) return null;
    const record = ctx.db.expansion_index.get(ctx.file) orelse return null;
    if (record.substitutions.len == 0) return null;
    return record.substitutions;
}

/// 返回全局默认取值。
///
/// 指针内存约定：返回指针借用自 `Database.config.when.default`，调用者不得释放。
inline fn defaultValues(ctx: Context) *const Values {
    return &ctx.db.config.when.default;
}

/// 返回当前文件生效的 `os` 取值：逐文件配置优先，其次默认配置，最后回退到 `TargetConfig`。
///
/// 指针内存约定：返回切片借用自配置或静态字符串，调用者不得释放。
fn osText(ctx: Context) []const u8 {
    if (fileValues(ctx)) |values| if (values.os) |v| return v;
    if (defaultValues(ctx).os) |v| return v;
    return ctx.db.config.target.os.text();
}

/// 返回当前文件生效的 `arch` 取值。
///
/// 指针内存约定：返回切片借用自配置或静态字符串，调用者不得释放。
fn archText(ctx: Context) []const u8 {
    if (fileValues(ctx)) |values| if (values.arch) |v| return v;
    if (defaultValues(ctx).arch) |v| return v;
    return ctx.db.config.target.arch.text();
}

/// 返回当前文件生效的 `backend` 取值。
///
/// 指针内存约定：返回切片借用自配置或静态字符串，调用者不得释放。
fn backendText(ctx: Context) []const u8 {
    if (fileValues(ctx)) |values| if (values.backend) |v| return v;
    if (defaultValues(ctx).backend) |v| return v;
    return ctx.db.config.target.backend.text();
}

/// 返回当前文件生效的 `env` 取值。
///
/// 指针内存约定：返回切片借用自配置或静态字符串，调用者不得释放。
fn envText(ctx: Context) []const u8 {
    if (fileValues(ctx)) |values| if (values.env) |v| return v;
    if (defaultValues(ctx).env) |v| return v;
    return ctx.db.config.target.env.text();
}

/// 返回当前文件生效的 `cjc_version` 取值。
///
/// 指针内存约定：返回切片借用自配置或静态字符串，调用者不得释放。
fn cjcVersionText(ctx: Context) []const u8 {
    if (fileValues(ctx)) |values| if (values.cjc_version) |v| return v;
    if (defaultValues(ctx).cjc_version) |v| return v;
    return when_config.default_cjc_version;
}

/// 返回当前文件生效的 `debug` 取值。
fn debugValue(ctx: Context) bool {
    if (fileValues(ctx)) |values| if (values.debug) |v| return v;
    if (defaultValues(ctx).debug) |v| return v;
    return false;
}

/// 返回当前文件生效的 `test` 取值。
fn testValue(ctx: Context) bool {
    if (fileValues(ctx)) |values| if (values.@"test") |v| return v;
    if (defaultValues(ctx).@"test") |v| return v;
    return false;
}

/// 按名称查找自定义条件键：逐文件配置优先，其次默认配置。
///
/// 指针内存约定：返回指针借用自配置，调用者不得释放。
fn customKey(ctx: Context, name: []const u8) ?*const CustomKey {
    if (fileValues(ctx)) |values| {
        for (values.custom) |*entry| {
            if (std.mem.eql(u8, entry.name, name)) return entry;
        }
    }
    for (defaultValues(ctx).custom) |*entry| {
        if (std.mem.eql(u8, entry.name, name)) return entry;
    }
    return null;
}

/// 发射单条 `@When` 诊断；无诊断收集器时直接返回。
fn emit(
    ctx: Context,
    range: TextRange,
    severity: common.Severity,
    comptime fmt: []const u8,
    args: anytype,
) PlatformError!void {
    const diags = ctx.diags orelse return;
    const message = try std.fmt.allocPrint(ctx.arena, fmt, args);
    try diags.append(ctx.arena, .{
        .file = ctx.file,
        .range = range,
        .severity = severity,
        .source = .name_res,
        .message = message,
    });
}

/// 用空格拼接取值集合，供诊断消息使用；返回切片由 `ctx.arena` 分配。
fn joinedValues(ctx: Context, values: []const []const u8) PlatformError![]const u8 {
    // 无诊断收集器时 `emit` 会直接返回，这里提前返回避免把临时文本分配到调用方长期使用的 allocator。
    if (ctx.diags == null) return "";
    var total: usize = 0;
    for (values, 0..) |value, i| {
        total += value.len;
        if (i + 1 < values.len) total += 1;
    }
    const buf = try ctx.arena.alloc(u8, total);
    var pos: usize = 0;
    for (values, 0..) |value, i| {
        @memcpy(buf[pos .. pos + value.len], value);
        pos += value.len;
        if (i + 1 < values.len) {
            buf[pos] = ' ';
            pos += 1;
        }
    }
    return buf;
}

/// 判定内置条件键的取值是否合法：字符串取值集合按键校验，`cjc_version` 按版本格式校验。
fn builtinValueValid(key: []const u8, value: []const u8) bool {
    if (when_config.valueSetOf(key)) |set| return when_config.inValueSet(set, value);
    if (std.mem.eql(u8, key, "cjc_version")) return when_config.parseVersion(value) != null;
    return true;
}

/// 校验逐文件条件配置并发射 error/warn 诊断：内置键取值、`cjc_version` 格式、自定义键名称与可能取值。
///
/// 指针内存约定：`ctx` 仅作只读借用，不转移所有权。
pub fn validateFileConfig(ctx: Context) PlatformError!void {
    if (!builtinValueValid("os", osText(ctx))) {
        try emit(ctx, TextRange.zero, .err, "条件键 'os' 的配置取值 '{s}' 不受支持，支持：{s}", .{ osText(ctx), try joinedValues(ctx, &when_config.os_values) });
    }
    if (!builtinValueValid("arch", archText(ctx))) {
        try emit(ctx, TextRange.zero, .err, "条件键 'arch' 的配置取值 '{s}' 不受支持，支持：{s}", .{ archText(ctx), try joinedValues(ctx, &when_config.arch_values) });
    }
    if (!builtinValueValid("backend", backendText(ctx))) {
        try emit(ctx, TextRange.zero, .err, "条件键 'backend' 的配置取值 '{s}' 不受支持，支持：{s}", .{ backendText(ctx), try joinedValues(ctx, &when_config.backend_values) });
    }
    if (!builtinValueValid("env", envText(ctx))) {
        try emit(ctx, TextRange.zero, .err, "条件键 'env' 的配置取值 '{s}' 不受支持，支持：{s}", .{ envText(ctx), try joinedValues(ctx, &when_config.env_values) });
    }
    if (when_config.parseVersion(cjcVersionText(ctx)) == null) {
        try emit(ctx, TextRange.zero, .err, "条件键 'cjc_version' 的配置取值 '{s}' 格式应为 'x.y.z'（每段 0-99）", .{cjcVersionText(ctx)});
    }

    if (fileValues(ctx)) |values| try validateCustomKeys(ctx, values.custom);
    try validateCustomKeys(ctx, defaultValues(ctx).custom);
}

/// 校验一组自定义条件键：名称合法且不与内置键同名、同组内不重复、实际取值落在可能取值内。
fn validateCustomKeys(ctx: Context, custom: []const CustomKey) PlatformError!void {
    for (custom, 0..) |entry, i| {
        if (!when_config.isPlainIdentifierWithTable(entry.name, ctx.db.lexer_features)) {
            try emit(ctx, TextRange.zero, .err, "自定义条件键 '{s}' 不是合法标识符", .{entry.name});
        } else if (when_config.isBuiltinKey(entry.name)) {
            try emit(ctx, TextRange.zero, .err, "自定义条件键 '{s}' 与内置条件键同名", .{entry.name});
        }
        for (custom[0..i]) |previous| {
            if (std.mem.eql(u8, previous.name, entry.name)) {
                try emit(ctx, TextRange.zero, .err, "自定义条件键 '{s}' 重复定义", .{entry.name});
                break;
            }
        }
        if (entry.possible_values.len > 0 and !when_config.inValueSet(entry.possible_values, entry.value)) {
            try emit(ctx, TextRange.zero, .warning, "自定义条件键 '{s}' 的配置取值 '{s}' 不在可能取值内：{s}", .{ entry.name, entry.value, try joinedValues(ctx, entry.possible_values) });
        }
    }
}

/// 判定全部注解是否活跃：多个 `@When` 之间按逻辑与组合，重复出现时发射 error 诊断。
///
/// 宏展开产物里的 `@When` 已在宏展开之后：编译器只对宏体产出的新节点报
/// `conditional_compilation_unexpected_after_macro`（`src/Macro/MacroExpansion.cpp:116-128`）。
/// 合成源里从调用点原文复制来的区间仍按普通条件求值，判定结果与调用点一致。
///
/// 指针内存约定：`ctx` 与 `annotations` 仅作只读借用，不转移所有权。
pub fn isAnnotationsActive(ctx: Context, annotations: []const common.Annotation) PlatformError!bool {
    // 宏调用输入子树的 `@When` 与编译器一样不求值，也不产生诊断。
    if (ctx.skip_when) return true;
    if (inExpansion(ctx)) {
        const substitutions = productSubstitutions(ctx);
        var active = true;
        for (annotations) |annotation| {
            if (!isWhenAnnotation(annotation)) continue;
            if (substitutions) |subs| {
                if (!expansion_mod.insideExpandedProduct(subs, annotation.range)) {
                    // 复制自调用点的区间：按普通条件求值。诊断由调用点一侧发射，这里保持静默，
                    // 避免同一条件在同一区间上重复报错并被标记为“产物”。
                    var quiet = ctx;
                    quiet.diags = null;
                    if (!try isWhenAnnotationActive(quiet, annotation)) active = false;
                    continue;
                }
            }
            try emit(ctx, annotation.range, .err, "宏展开产物中的 @When 不会被求值", .{});
        }
        return active;
    }

    var active = true;
    var when_count: usize = 0;
    for (annotations) |annotation| {
        if (!isWhenAnnotation(annotation)) continue;
        when_count += 1;
        if (when_count == 2) {
            try emit(ctx, annotation.range, .err, "重复的注解 '@When'", .{});
        }
        if (!try isWhenAnnotationActive(ctx, annotation)) active = false;
    }
    return active;
}

/// 求值单个 `@When` 注解；条件缺失、无法求值或结果为非布尔值时按非活跃返回 `false`。
fn isWhenAnnotationActive(ctx: Context, annotation: common.Annotation) PlatformError!bool {
    const cond = firstPositionalArg(annotation) orelse {
        try emit(ctx, annotation.range, .err, "条件编译注解缺少条件表达式", .{});
        return false;
    };
    return switch (try evalCondition(ctx, cond)) {
        .boolean => |value| value,
        .text => blk: {
            try emit(ctx, cond.range(), .err, "条件编译不支持该条件表达式", .{});
            break :blk false;
        },
        .invalid => false,
    };
}

/// 判定 HIR 节点是否为宏展开节点（项、语句项、表达式、形参或枚举构造器位置）。
fn isMacroNode(node: common.HirNode) bool {
    return switch (node) {
        .item => |it| it.* == .macro_expand,
        .stmt => |st| st.* == .item and st.item == .macro_expand,
        .expr => |e| e.* == .macro_call,
        .param => |p| p.* == .macro_call,
        .variant => |v| v.* == .macro_call,
        else => false,
    };
}

/// 收集项内全部宏展开节点的区间，作为编译器 `SKIP_CHILDREN` 语义下的宏输入子树范围。
///
/// 编译器条件编译阶段对 `MACRO_EXPAND_DECL/EXPR/PARAM` 一律 `SKIP_CHILDREN`：宏节点自身的
/// 注解仍需正常求值，被它包裹的输入子树不求值。调用方用 `rangeInsideOuter` 区分宏节点自身
/// （相同区间不算外层包裹）与嵌套在另一个宏输入内的节点。
///
/// 指针内存约定：`out` 由调用方提供并负责释放，新增区间由 `alloc` 分配。
pub fn collectMacroInputRanges(
    alloc: std.mem.Allocator,
    nodes: []const common.HirNode,
    out: *std.ArrayListUnmanaged(TextRange),
) std.mem.Allocator.Error!void {
    for (nodes) |node| {
        if (!isMacroNode(node)) continue;
        try appendUniqueRange(alloc, out, node.range());
    }
}

/// 收集单个顶层声明项内全部非活跃 `@When` 节点区间（声明、绑定语句、形参与枚举构造器）。
///
/// 顶层项自身只求值一次；非活跃时整项区间直接登记并返回。其余节点按 `SKIP_CHILDREN` 规则处理：
/// 宏展开节点自身的注解照常求值（只有嵌套在更外层宏输入子树内时跳过），宏节点包裹的整个输入
/// 子树不求值内部 `@When`。项、语句项、表达式、形参与枚举构造器位置统一由同一套节点判定，
/// 与 `ExpansionStore.filterInactiveGroups` 共享。
///
/// 返回区间按 HIR 节点顺序追加，父节点区间先于其子节点，调用方可用区间包含判定过滤整棵子树。
///
/// 指针内存约定：`out` 的列表与切片由调用方提供，新增区间由 `alloc` 分配。
pub fn collectInactiveRanges(
    ctx: Context,
    alloc: std.mem.Allocator,
    li: frontend.LoweredItem,
    out: *std.ArrayListUnmanaged(TextRange),
) PlatformError!void {
    if (!try isItemActive(ctx, li.item)) {
        try appendUniqueRange(alloc, out, li.item.range());
        return;
    }
    var skip: std.ArrayListUnmanaged(TextRange) = .empty;
    defer skip.deinit(alloc);
    try collectMacroInputRanges(alloc, li.nodes, &skip);

    const root_id = li.item.id();
    for (li.nodes) |node| {
        // 顶层项已在上方求值，跳过重复求值（也避免重复 @When 诊断）。
        if (node.id() == root_id) continue;
        if (rangeInsideAny(node.range(), out.items)) continue;
        if (isMacroNode(node)) {
            if (rangeInsideOuter(node.range(), skip.items)) continue;
            switch (node) {
                .item => |it| if (!try isItemActive(ctx, it)) try appendUniqueRange(alloc, out, it.range()),
                .stmt => |st| switch (st.*) {
                    .item => |it| if (!try isItemActive(ctx, &it)) try appendUniqueRange(alloc, out, it.range()),
                    else => {},
                },
                // 表达式宏调用没有自身注解，只作为输入子树容器。
                .expr => {},
                // 宏节点自身的注解照常求值，包裹的形参/构造器属于 `SKIP_CHILDREN` 输入子树，
                // 其内部 `@When` 已在下方按 skip 区间跳过，不能再由递归判定带入这里。
                .param => |p| if (!try isAnnotationsActive(ctx, p.macro_call.annotations)) try appendUniqueRange(alloc, out, p.range()),
                .variant => |v| if (!try isAnnotationsActive(ctx, v.macro_call.annotations)) try appendUniqueRange(alloc, out, v.range()),
                else => {},
            }
            continue;
        }
        if (rangeInsideAny(node.range(), skip.items)) continue;
        switch (node) {
            .item => |it| if (!try isItemActive(ctx, it)) try appendUniqueRange(alloc, out, it.range()),
            .stmt => |st| switch (st.*) {
                .binding => |*b| if (!try isBindingActive(ctx, b)) try appendUniqueRange(alloc, out, b.range),
                .item => |it| if (!try isItemActive(ctx, &it)) try appendUniqueRange(alloc, out, it.range()),
                else => {},
            },
            .param => |p| if (!try isParamActive(ctx, p)) try appendUniqueRange(alloc, out, p.range()),
            .variant => |v| if (!try isVariantActive(ctx, v)) try appendUniqueRange(alloc, out, v.range()),
            else => {},
        }
    }
}

/// 判定 `range` 是否完整落在 `ranges` 中任一区间内（半开区间，闭包含判定）。
///
/// 供 `When.collectInactiveRanges` 与 `ExpansionStore.filterInactiveGroups` 共用，
/// 避免两处维护重复的区间包含逻辑。入参均为值结构，不涉及所有权。
pub fn rangeInsideAny(range: TextRange, ranges: []const TextRange) bool {
    for (ranges) |outer| {
        if (outer.start <= range.start and range.end <= outer.end) return true;
    }
    return false;
}

/// 判定 `range` 是否落在严格更大的外层区间内；相同区间视为自身。
fn rangeInsideOuter(range: TextRange, ranges: []const TextRange) bool {
    for (ranges) |outer| {
        if (outer.start > range.start or range.end > outer.end) continue;
        if (outer.start == range.start and outer.end == range.end) continue;
        return true;
    }
    return false;
}

/// 追加区间并在已存在时跳过。
fn appendUniqueRange(
    alloc: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(TextRange),
    range: TextRange,
) std.mem.Allocator.Error!void {
    for (out.items) |existing| {
        if (existing.start == range.start and existing.end == range.end) return;
    }
    try out.append(alloc, range);
}

/// 判定声明项是否对当前目标平台活跃。
///
/// 宏调用项只求值宏调用自身的注解（`me.annotations`），不进入 `me.wrapped` 的子树：
/// 编译器条件编译阶段对 `MACRO_EXPAND_DECL/EXPR/PARAM` 一律 `SKIP_CHILDREN`
/// （`src/ConditionalCompilation/ConditionalCompilation.cpp:626-630`），输入里的 `@When`
/// 不求值、不产生诊断，也不删除被包裹的声明。
///
/// 指针内存约定：`ctx` 与 `item` 仅作只读借用，不转移所有权。
pub fn isItemActive(ctx: Context, item: *const common.HirItem) PlatformError!bool {
    switch (item.*) {
        .macro_expand => |me| return isAnnotationsActive(ctx, me.annotations),
        inline else => |payload| return isAnnotationsActive(ctx, payload.annotations),
    }
}

/// 判定枚举构造器位置元素是否对当前目标平台活跃；外层变体宏与其包裹构造器均需活跃。
///
/// 指针内存约定：`ctx` 与 `variant` 仅作只读借用，不转移所有权。
pub fn isVariantActive(ctx: Context, variant: *const common.EnumVariant) PlatformError!bool {
    switch (variant.*) {
        .constructor => |ctor| return isAnnotationsActive(ctx, ctor.annotations),
        .macro_call => |vm| {
            if (!try isAnnotationsActive(ctx, vm.annotations)) return false;
            return if (vm.constructor) |constructor| isVariantActive(ctx, constructor) else true;
        },
    }
}

/// 判定局部绑定语句是否对当前目标平台活跃。
///
/// 指针内存约定：`ctx` 与 `binding` 仅作只读借用，不转移所有权。
pub fn isBindingActive(ctx: Context, binding: *const common.Binding) PlatformError!bool {
    return isAnnotationsActive(ctx, binding.annotations);
}

/// 判定形参是否对当前目标平台活跃；形参位置宏调用与其包裹形参均需活跃。
///
/// 指针内存约定：`ctx` 与 `param` 仅作只读借用，不转移所有权。
pub fn isParamActive(ctx: Context, param: *const common.Param) PlatformError!bool {
    switch (param.*) {
        .param => |hp| return isAnnotationsActive(ctx, hp.annotations),
        .macro_call => |pm| {
            if (!try isAnnotationsActive(ctx, pm.annotations)) return false;
            return if (pm.param) |inner| isParamActive(ctx, inner) else true;
        },
    }
}

/// 求值单个条件表达式；括号已在 HIR 降级时折叠，故无需单独处理括号。
fn evalCondition(ctx: Context, expr: *const common.HirExpr) PlatformError!ConditionValue {
    return switch (expr.*) {
        .string_lit => |lit| .{ .text = stringLiteralText(lit) },
        .path => |p| evalRef(ctx, &p),
        .unary => |u| evalUnary(ctx, &u),
        .binary => |b| evalBinary(ctx, &b),
        else => invalidExpr(ctx, expr.range()),
    };
}

/// 发射「不支持该条件表达式」诊断并返回 `invalid`。
fn invalidExpr(ctx: Context, range: TextRange) PlatformError!ConditionValue {
    try emit(ctx, range, .err, "条件编译不支持该条件表达式", .{});
    return .invalid;
}

/// 求值裸条件键：仅 `debug` 与 `test` 可以作为布尔条件出现。
fn evalRef(ctx: Context, p: *const common.PathExpr) PlatformError!ConditionValue {
    if (p.segments.len != 1) return invalidExpr(ctx, p.range);
    const key = p.segments[0].name.text;
    if (std.mem.eql(u8, key, "debug")) return .{ .boolean = debugValue(ctx) };
    if (std.mem.eql(u8, key, "test")) return .{ .boolean = testValue(ctx) };
    // 与编译器 `EvalRefExpr` 一致：裸条件键只允许 `debug` 与 `test`，其余表达式非法。
    return invalidExpr(ctx, p.range);
}

/// 求值一元条件表达式：仅支持 `!debug` 与 `!test`。
fn evalUnary(ctx: Context, u: *const common.UnaryExpr) PlatformError!ConditionValue {
    if (u.op != .not) return invalidExpr(ctx, u.range);
    if (u.operand.* != .path or u.operand.path.segments.len != 1) return invalidExpr(ctx, u.range);
    const key = u.operand.path.segments[0].name.text;
    if (std.mem.eql(u8, key, "debug")) return .{ .boolean = !debugValue(ctx) };
    if (std.mem.eql(u8, key, "test")) return .{ .boolean = !testValue(ctx) };
    // 与编译器 `EvalUnaryExpr` 一致：一元逻辑条件只允许 `!debug` 与 `!test`。
    return invalidExpr(ctx, u.range);
}

/// 求值二元条件表达式：`&&`/`||` 两侧均求值，比较运算符交由 `evalJudge` 处理。
fn evalBinary(ctx: Context, b: *const common.BinaryExpr) PlatformError!ConditionValue {
    switch (b.op) {
        .logical_and => {
            const lhs = try evalLogicOperand(ctx, b.lhs);
            const rhs = try evalLogicOperand(ctx, b.rhs);
            return .{ .boolean = lhs and rhs };
        },
        .logical_or => {
            const lhs = try evalLogicOperand(ctx, b.lhs);
            const rhs = try evalLogicOperand(ctx, b.rhs);
            return .{ .boolean = lhs or rhs };
        },
        .eq, .ne, .lt, .le, .gt, .ge => return evalJudge(ctx, b),
        else => return invalidExpr(ctx, b.range),
    }
}

/// 求值逻辑运算的操作数：非布尔结果按 `false` 参与组合并发射诊断。
fn evalLogicOperand(ctx: Context, expr: *const common.HirExpr) PlatformError!bool {
    return switch (try evalCondition(ctx, expr)) {
        .boolean => |value| value,
        .text => blk: {
            try emit(ctx, expr.range(), .err, "条件编译不支持该条件表达式", .{});
            break :blk false;
        },
        .invalid => false,
    };
}

/// 求值比较条件表达式：左侧必须是单段条件键，右侧必须是字符串字面量。
fn evalJudge(ctx: Context, b: *const common.BinaryExpr) PlatformError!ConditionValue {
    if (b.lhs.* != .path or b.lhs.path.segments.len != 1) return invalidExpr(ctx, b.lhs.range());
    const key = b.lhs.path.segments[0].name.text;
    const lit = switch (b.rhs.*) {
        .string_lit => |lit| lit,
        else => {
            try emit(ctx, b.rhs.range(), .err, "条件编译条件的比较右侧必须是字符串字面量", .{});
            return .invalid;
        },
    };
    const right = try unescapeText(ctx, stringLiteralText(lit));

    if (std.mem.eql(u8, key, "debug") or std.mem.eql(u8, key, "test")) {
        try emit(ctx, b.range, .err, "条件编译条件键 '{s}' 不支持该操作符", .{key});
        return .invalid;
    }

    if (when_config.valueSetOf(key)) |set| {
        if (!when_config.inValueSet(set, right)) {
            try emit(ctx, b.range, .err, "内置条件键 '{s}' 不支持取值 '{s}'，支持：{s}", .{ key, right, try joinedValues(ctx, set) });
            return .invalid;
        }
        if (b.op != .eq and b.op != .ne) {
            try emit(ctx, b.range, .err, "条件编译条件键 '{s}' 不支持该操作符", .{key});
            return .invalid;
        }
        const left = builtinKeyText(ctx, key);
        if (!builtinValueValid(key, left)) return .invalid;
        const equal = std.mem.eql(u8, left, right);
        return .{ .boolean = if (b.op == .eq) equal else !equal };
    }

    if (std.mem.eql(u8, key, "cjc_version")) {
        const right_version = when_config.parseVersion(right) orelse {
            try emit(ctx, b.range, .err, "cjc_version 取值 '{s}' 格式应为 'x.y.z'（每段 0-99）", .{right});
            return .invalid;
        };
        const left_version = when_config.parseVersion(cjcVersionText(ctx)) orelse return .invalid;
        const order = when_config.compareVersion(left_version, right_version);
        return .{ .boolean = compareOrder(b.op, order) };
    }

    const custom = customKey(ctx, key) orelse {
        // 未配置的自定义条件键条件求值为 false，不报未知条件键错误。
        return .{ .boolean = false };
    };
    if (custom.possible_values.len > 0 and !when_config.inValueSet(custom.possible_values, right)) {
        try emit(ctx, b.rhs.range(), .warning, "自定义条件键 '{s}' 的取值 '{s}' 不在可能取值内：{s}", .{ key, right, try joinedValues(ctx, custom.possible_values) });
    }
    return .{ .boolean = compareOrder(b.op, std.mem.order(u8, custom.value, right)) };
}

/// 返回内置条件键的生效取值；`debug` 与 `test` 不参与字符串比较，返回空字符串。
fn builtinKeyText(ctx: Context, key: []const u8) []const u8 {
    if (std.mem.eql(u8, key, "os")) return osText(ctx);
    if (std.mem.eql(u8, key, "arch")) return archText(ctx);
    if (std.mem.eql(u8, key, "backend")) return backendText(ctx);
    if (std.mem.eql(u8, key, "env")) return envText(ctx);
    if (std.mem.eql(u8, key, "cjc_version")) return cjcVersionText(ctx);
    return "";
}

/// 按比较运算符与版本（或字符串）比较结果计算布尔值。
fn compareOrder(op: common.BinaryOp, order: std.math.Order) bool {
    return switch (op) {
        .eq => order == .eq,
        .ne => order != .eq,
        .lt => order == .lt,
        .le => order != .gt,
        .gt => order == .gt,
        .ge => order != .lt,
        else => false,
    };
}

test "默认目标配置映射为规范字符串" {
    const target: type_interner_mod.TargetConfig = .{};
    try std.testing.expectEqualStrings("Linux", target.os.text());
    try std.testing.expectEqualStrings("cjnative", target.backend.text());
    try std.testing.expectEqualStrings("", target.env.text());
    try std.testing.expectEqualStrings("x86_64", target.arch.text());
}

test "字符串字面量去掉包围引号" {
    try std.testing.expectEqualStrings("Linux", stringLiteralText(.{ .text = "\"Linux\"", .kind = .single, .range = .{ .start = 0, .end = 7 } }));
    try std.testing.expectEqualStrings("", stringLiteralText(.{ .text = "\"\"", .kind = .single, .range = .{ .start = 0, .end = 2 } }));
    try std.testing.expectEqualStrings("raw", stringLiteralText(.{ .text = "\"\"\"raw\"\"\"", .kind = .multiline, .range = .{ .start = 0, .end = 9 } }));
}

/// 求值单文件首个顶层项的非活跃 `@When` 区间数量（仅用于测试）。
fn countInactiveForSource(gpa: std.mem.Allocator, src: []const u8) !usize {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var db = try Database.init(gpa, .{});
    defer db.deinit();
    const file = try db.addWorkspaceFile("/when/unit.cj", src, .{});
    const lowered = try db.lower(file);
    const ctx: Context = .{ .db = &db, .file = file, .arena = a };
    var out: std.ArrayListUnmanaged(TextRange) = .empty;
    try collectInactiveRanges(ctx, a, lowered.lowered_items[0], &out);
    return out.items.len;
}

test "语句位置宏展开项自身的 @When 生效并登记非活跃区间" {
    const gpa = std.testing.allocator;
    const inactive_src =
        \\func f(): Unit {
        \\    @When[os == "Windows"]
        \\    @M()
        \\}
    ;
    const active_src =
        \\func f(): Unit {
        \\    @When[os == "Linux"]
        \\    @M()
        \\}
    ;

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var db = try Database.init(gpa, .{});
    defer db.deinit();
    const file = try db.addWorkspaceFile("/when/stmt_inactive.cj", inactive_src, .{});
    const lowered = try db.lower(file);
    const ctx: Context = .{ .db = &db, .file = file, .arena = a };
    var out: std.ArrayListUnmanaged(TextRange) = .empty;
    try collectInactiveRanges(ctx, a, lowered.lowered_items[0], &out);
    try std.testing.expectEqual(@as(usize, 1), out.items.len);
    const macro_start: u32 = @intCast(std.mem.indexOf(u8, inactive_src, "@M()").?);
    try std.testing.expectEqual(macro_start, out.items[0].start);
    try std.testing.expectEqual(macro_start + "@M()".len, out.items[0].end);

    // 条件为真时语句位置宏展开项活跃，不登记非活跃区间。
    try std.testing.expectEqual(@as(usize, 0), try countInactiveForSource(gpa, active_src));
}

test "宏输入子树内的 @When 不求值（项、形参、枚举变体）" {
    const gpa = std.testing.allocator;
    const item_src =
        \\@M
        \\@When[os == "Windows"]
        \\public class Wrapped {}
    ;
    const param_src = "func f(@M @When[os == \"Windows\"] x: Int64): Unit {}\n";
    const variant_src =
        \\enum E {
        \\    | @M @When[os == "Windows"] Red
        \\}
    ;
    try std.testing.expectEqual(@as(usize, 0), try countInactiveForSource(gpa, item_src));
    try std.testing.expectEqual(@as(usize, 0), try countInactiveForSource(gpa, param_src));
    try std.testing.expectEqual(@as(usize, 0), try countInactiveForSource(gpa, variant_src));
}

test "表达式宏输入子树内的 @When 不求值" {
    const gpa = std.testing.allocator;
    const src =
        \\func outer(): Unit {
        \\    @When[os == "Windows"]
        \\    class Inner {}
        \\}
    ;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var db = try Database.init(gpa, .{});
    defer db.deinit();
    const file = try db.addWorkspaceFile("/when/expr_input.cj", src, .{});
    const lowered = try db.lower(file);
    const li = lowered.lowered_items[0];

    // 表达式位置的宏输入在 lowering 后只保留原始文本区间，不保留内部声明节点。
    // 手工构造一个区间覆盖本地声明的 `.expr` 宏调用节点，验证共享判定按该区间跳过内部 @When。
    var class_range: ?TextRange = null;
    for (li.nodes) |node| {
        switch (node) {
            .stmt => |st| switch (st.*) {
                .item => |it| if (it == .class) {
                    class_range = it.range();
                },
                else => {},
            },
            else => {},
        }
    }
    const covered = class_range orelse return error.TestExpectedClassItem;
    var expr_node: common.HirExpr = .{ .macro_call = .{
        .id = common.HirId.fromIndex(999),
        .call = .{ .path = &.{} },
        .range = covered,
    } };
    var nodes: std.ArrayListUnmanaged(common.HirNode) = .empty;
    try nodes.appendSlice(a, li.nodes);
    try nodes.append(a, .{ .expr = &expr_node });
    var extended = li;
    extended.nodes = nodes.items;

    const ctx: Context = .{ .db = &db, .file = file, .arena = a };
    var out: std.ArrayListUnmanaged(TextRange) = .empty;
    try collectInactiveRanges(ctx, a, extended, &out);
    try std.testing.expectEqual(@as(usize, 0), out.items.len);
}
