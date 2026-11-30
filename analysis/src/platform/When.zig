// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! `@When` 条件编译注解求值：按逐文件条件配置判定声明、导入、语句与形参是否参与当前目标平台。
//!
//! 求值语义与 `cangjie_compiler` 的 `EvalConditionExpr` 对齐：条件键未知、表达式形式不受支持、
//! 内置取值非法或 `cjc_version` 格式非法时产生 error 诊断，并按非活跃处理（被修饰内容被过滤）。

const std = @import("std");
const common = @import("common");
const db_mod = @import("../db/Database.zig");
const file_state_mod = @import("../db/FileState.zig");
const type_interner_mod = @import("../interner/TypeInterner.zig");
const when_config = @import("WhenConfig.zig");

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

/// 判定该注解是否为 `@When`：`Annotation.path` 最后一段文本为 `When`。
///
/// 指针内存约定：`annotation` 仅作只读借用，不转移所有权。
inline fn isWhenAnnotation(annotation: common.Annotation) bool {
    if (annotation.path.len == 0) return false;
    return std.mem.eql(u8, annotation.path[annotation.path.len - 1].text, "When");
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

/// 返回该文件显式配置的逐文件取值；未配置时返回 `null`。
///
/// 指针内存约定：返回指针借用自 `Database.config.when.files`，调用者不得释放。
fn fileValues(ctx: Context) ?*const Values {
    const source_file = ctx.db.source.get(ctx.file) orelse return null;
    const path = source_file.path orelse return null;
    for (ctx.db.config.when.files) |*entry| {
        if (std.mem.eql(u8, entry.path, path)) return &entry.values;
    }
    return null;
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
        if (!when_config.isPlainIdentifier(entry.name)) {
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
/// 指针内存约定：`ctx` 与 `annotations` 仅作只读借用，不转移所有权。
pub fn isAnnotationsActive(ctx: Context, annotations: []const common.Annotation) PlatformError!bool {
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

/// 判定声明项是否对当前目标平台活跃；外层宏展开项与其包裹声明均需活跃。
///
/// 宏调用输入中的 `@When` 在编译器里属于宏展开后的代码，会报告
/// `conditional_compilation_unexpected_after_macro`；此处同样发射 error 并过滤整棵子树。
///
/// 指针内存约定：`ctx` 与 `item` 仅作只读借用，不转移所有权。
pub fn isItemActive(ctx: Context, item: *const common.HirItem) PlatformError!bool {
    switch (item.*) {
        .macro_expand => |me| {
            if (!try isAnnotationsActive(ctx, me.annotations)) return false;
            const wrapped = me.wrapped orelse return true;
            if (try emitWhenInsideMacro(ctx, wrapped)) return false;
            return isItemActive(ctx, wrapped);
        },
        inline else => |payload| return isAnnotationsActive(ctx, payload.annotations),
    }
}

/// 取声明项上的注解切片。
fn itemAnnotations(item: *const common.HirItem) []const common.Annotation {
    return switch (item.*) {
        inline else => |payload| payload.annotations,
    };
}

/// 为注解切片中的每个 `@When` 发射「宏展开内不支持」诊断；返回是否发现 `@When`。
fn emitWhenInAnnotations(ctx: Context, annotations: []const common.Annotation) PlatformError!bool {
    var found = false;
    for (annotations) |annotation| {
        if (!isWhenAnnotation(annotation)) continue;
        try emit(ctx, annotation.range, .err, "宏展开内不支持 @When 条件编译指令", .{});
        found = true;
    }
    return found;
}

/// 扫描宏调用输入包裹的声明子树，为其中每个 `@When` 注解发射 error 诊断；返回是否发现 `@When`。
fn emitWhenInsideMacro(ctx: Context, item: *const common.HirItem) PlatformError!bool {
    var found = try emitWhenInAnnotations(ctx, itemAnnotations(item));
    switch (item.*) {
        .macro_expand => |me| {
            if (me.wrapped) |wrapped| {
                if (try emitWhenInsideMacro(ctx, wrapped)) found = true;
            }
        },
        .class => |c| {
            if (try emitWhenInMembers(ctx, c.members)) found = true;
        },
        .struct_ => |s| {
            if (try emitWhenInMembers(ctx, s.members)) found = true;
        },
        .interface => |i| {
            if (try emitWhenInMembers(ctx, i.members)) found = true;
        },
        .extend_ => |ex| {
            if (try emitWhenInMembers(ctx, ex.members)) found = true;
        },
        .enum_ => |e| {
            if (try emitWhenInVariants(ctx, e.variants)) found = true;
            if (try emitWhenInMembers(ctx, e.members)) found = true;
        },
        .foreign => |fg| {
            if (try emitWhenInMembers(ctx, fg.members)) found = true;
        },
        .prop => |p| {
            for (p.accessors) |acc| {
                if (try emitWhenInParams(ctx, acc.params)) found = true;
                if (try emitWhenInBlock(ctx, acc.body)) found = true;
            }
        },
        .func => |f| {
            if (try emitWhenInParams(ctx, f.params)) found = true;
            if (f.body) |body| if (try emitWhenInBlock(ctx, body)) {
                found = true;
            };
        },
        .main => |m| {
            if (try emitWhenInParams(ctx, m.params)) found = true;
            if (try emitWhenInBlock(ctx, m.body)) found = true;
        },
        .init => |in| {
            if (try emitWhenInParams(ctx, in.params)) found = true;
            if (try emitWhenInBlock(ctx, in.body)) found = true;
        },
        .finalizer => |fin| {
            if (try emitWhenInParams(ctx, fin.params)) found = true;
            if (try emitWhenInBlock(ctx, fin.body)) found = true;
        },
        .primary_ctor => |pc| {
            if (try emitWhenInParams(ctx, pc.params)) found = true;
            if (try emitWhenInBlock(ctx, pc.body)) found = true;
        },
        .macro_ => |mc| {
            if (try emitWhenInParams(ctx, mc.params)) found = true;
            if (try emitWhenInExpr(ctx, mc.body)) found = true;
        },
        else => {},
    }
    return found;
}

/// 扫描声明项成员列表中的 `@When` 注解；返回是否发现 `@When`。
fn emitWhenInMembers(ctx: Context, members: []const common.HirItem) PlatformError!bool {
    var found = false;
    for (members) |*mem| {
        if (try emitWhenInsideMacro(ctx, mem)) found = true;
    }
    return found;
}

/// 扫描枚举构造器位置列表中的 `@When` 注解；返回是否发现 `@When`。
fn emitWhenInVariants(ctx: Context, variants: []const common.EnumVariant) PlatformError!bool {
    var found = false;
    for (variants) |*variant| {
        if (try emitWhenInVariant(ctx, variant)) found = true;
    }
    return found;
}

/// 扫描单个枚举构造器位置元素中的 `@When` 注解；返回是否发现 `@When`。
fn emitWhenInVariant(ctx: Context, variant: *const common.EnumVariant) PlatformError!bool {
    var found = false;
    switch (variant.*) {
        .constructor => |ctor| {
            if (try emitWhenInAnnotations(ctx, ctor.annotations)) found = true;
        },
        .macro_call => |vm| {
            if (try emitWhenInAnnotations(ctx, vm.annotations)) found = true;
            if (vm.constructor) |inner| {
                if (try emitWhenInVariant(ctx, inner)) found = true;
            }
        },
    }
    return found;
}

/// 扫描形参列表中的 `@When` 注解；返回是否发现 `@When`。
fn emitWhenInParams(ctx: Context, params: []const common.Param) PlatformError!bool {
    var found = false;
    for (params) |*param| {
        switch (param.*) {
            .param => |hp| {
                if (try emitWhenInAnnotations(ctx, hp.annotations)) found = true;
            },
            .macro_call => |pm| {
                if (try emitWhenInAnnotations(ctx, pm.annotations)) found = true;
                if (pm.param) |inner| {
                    if (try emitWhenInParams(ctx, &.{inner.*})) found = true;
                }
            },
        }
    }
    return found;
}

/// 扫描语句块中的 `@When` 注解；返回是否发现 `@When`。
fn emitWhenInBlock(ctx: Context, blk: *const common.BlockExpr) PlatformError!bool {
    var found = false;
    for (blk.stmts) |*stmt| {
        switch (stmt.*) {
            .binding => |b| {
                if (try emitWhenInAnnotations(ctx, b.annotations)) found = true;
            },
            .item => |*local_item| {
                if (try emitWhenInsideMacro(ctx, local_item)) found = true;
            },
            .expr => {},
        }
    }
    if (blk.tail) |tail| {
        if (try emitWhenInExpr(ctx, tail)) found = true;
    }
    return found;
}

/// 扫描表达式内部可能携带 `@When` 的语句块与 Lambda 形参；返回是否发现 `@When`。
fn emitWhenInExpr(ctx: Context, expr: *const common.HirExpr) PlatformError!bool {
    var found = false;
    switch (expr.*) {
        .block => |*blk| {
            if (try emitWhenInBlock(ctx, blk)) found = true;
        },
        .if_expr => |ie| {
            if (try emitWhenInBlock(ctx, ie.then_branch)) found = true;
            if (ie.else_branch) |eb| {
                if (try emitWhenInExpr(ctx, eb)) found = true;
            }
        },
        .match_expr => |me| {
            for (me.cases) |mc| {
                switch (mc) {
                    .pattern => |pc| {
                        if (try emitWhenInBlock(ctx, pc.body)) found = true;
                    },
                    .expr => |ec| {
                        if (try emitWhenInBlock(ctx, ec.body)) found = true;
                    },
                }
            }
        },
        .while_expr => |we| {
            if (try emitWhenInBlock(ctx, we.body)) found = true;
        },
        .do_while_expr => |dw| {
            if (try emitWhenInBlock(ctx, dw.body)) found = true;
        },
        .for_in_expr => |fi| {
            if (try emitWhenInBlock(ctx, fi.body)) found = true;
        },
        .try_expr => |te| {
            if (try emitWhenInBlock(ctx, te.body)) found = true;
            for (te.clauses) |cl| {
                switch (cl) {
                    .catch_ => |cc| {
                        if (try emitWhenInBlock(ctx, cc.body)) found = true;
                    },
                    .handle => |hc| {
                        if (try emitWhenInBlock(ctx, hc.body)) found = true;
                    },
                }
            }
            if (te.finally) |fin| {
                if (try emitWhenInBlock(ctx, fin)) found = true;
            }
        },
        .lambda => |lam| {
            if (try emitWhenInParams(ctx, lam.params)) found = true;
            if (try emitWhenInBlock(ctx, lam.body)) found = true;
        },
        .synchronized => |sy| {
            if (try emitWhenInBlock(ctx, sy.body)) found = true;
        },
        .unsafe => |us| {
            if (try emitWhenInBlock(ctx, us.body)) found = true;
        },
        .call => |c| {
            if (try emitWhenInExpr(ctx, c.callee)) found = true;
            for (c.args) |arg| {
                if (try emitWhenInExpr(ctx, arg.value)) found = true;
            }
            if (c.trailing_lambda) |tl| {
                if (try emitWhenInExpr(ctx, tl)) found = true;
            }
        },
        .field => |f| {
            if (try emitWhenInExpr(ctx, f.base)) found = true;
        },
        .optional => |o| {
            if (try emitWhenInExpr(ctx, o.operand)) found = true;
        },
        .index => |idx| {
            if (try emitWhenInExpr(ctx, idx.base)) found = true;
            for (idx.indices) |*i| {
                if (try emitWhenInExpr(ctx, i)) found = true;
            }
        },
        .inc_dec => |id_expr| {
            if (try emitWhenInExpr(ctx, id_expr.operand)) found = true;
        },
        .unary => |u| {
            if (try emitWhenInExpr(ctx, u.operand)) found = true;
        },
        .binary => |b| {
            if (try emitWhenInExpr(ctx, b.lhs)) found = true;
            if (try emitWhenInExpr(ctx, b.rhs)) found = true;
        },
        .assign => |asg| {
            if (try emitWhenInExpr(ctx, asg.lhs)) found = true;
            if (try emitWhenInExpr(ctx, asg.rhs)) found = true;
        },
        .let_destructor => |ld| {
            if (try emitWhenInExpr(ctx, ld.value)) found = true;
        },
        .range_expr => |r| {
            if (r.start) |s| if (try emitWhenInExpr(ctx, s)) {
                found = true;
            };
            if (r.end) |e| if (try emitWhenInExpr(ctx, e)) {
                found = true;
            };
            if (r.step) |st| if (try emitWhenInExpr(ctx, st)) {
                found = true;
            };
        },
        .is_expr => |is_e| {
            if (try emitWhenInExpr(ctx, is_e.operand)) found = true;
        },
        .as_expr => |as_e| {
            if (try emitWhenInExpr(ctx, as_e.operand)) found = true;
        },
        .type_conv => |tc| {
            if (try emitWhenInExpr(ctx, tc.value)) found = true;
        },
        .varray => |va| {
            for (va.args) |arg| {
                if (try emitWhenInExpr(ctx, arg.value)) found = true;
            }
            if (va.trailing_lambda) |tl| {
                if (try emitWhenInExpr(ctx, tl)) found = true;
            }
        },
        .tuple_lit => |t| {
            for (t.elements) |*el| {
                if (try emitWhenInExpr(ctx, el)) found = true;
            }
        },
        .array_lit => |al| {
            for (al.elements) |el| {
                if (try emitWhenInExpr(ctx, el.value)) found = true;
            }
        },
        .str_interp => |si| {
            for (si.parts) |part| {
                if (part == .interpolation) {
                    if (try emitWhenInBlock(ctx, part.interpolation.body)) found = true;
                }
            }
        },
        .spawn => |sp| {
            if (sp.context) |context_expr| {
                if (try emitWhenInExpr(ctx, context_expr)) found = true;
            }
            if (try emitWhenInExpr(ctx, sp.task)) found = true;
        },
        .throw_expr => |th| {
            if (try emitWhenInExpr(ctx, th.value)) found = true;
        },
        .return_expr => |ret| {
            if (ret.value) |v| {
                if (try emitWhenInExpr(ctx, v)) found = true;
            }
        },
        .perform => |pf| {
            if (try emitWhenInExpr(ctx, pf.value)) found = true;
        },
        .resume_expr => |re| {
            if (re.value) |v| {
                if (try emitWhenInExpr(ctx, v)) found = true;
            }
            if (re.modifier_value) |mv| {
                if (try emitWhenInExpr(ctx, mv)) found = true;
            }
        },
        .if_available => |ia| {
            for (ia.args) |arg| {
                if (try emitWhenInExpr(ctx, arg.value)) found = true;
            }
        },
        .quote => |q| {
            for (q.parts) |part| {
                if (part == .interpolation) {
                    if (try emitWhenInExpr(ctx, part.interpolation)) found = true;
                }
            }
        },
        else => {},
    }
    return found;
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
    return invalidExpr(ctx, p.range);
}

/// 求值一元条件表达式：仅支持 `!debug` 与 `!test`。
fn evalUnary(ctx: Context, u: *const common.UnaryExpr) PlatformError!ConditionValue {
    if (u.op != .not) return invalidExpr(ctx, u.range);
    if (u.operand.* != .path or u.operand.path.segments.len != 1) return invalidExpr(ctx, u.range);
    const key = u.operand.path.segments[0].name.text;
    if (std.mem.eql(u8, key, "debug")) return .{ .boolean = !debugValue(ctx) };
    if (std.mem.eql(u8, key, "test")) return .{ .boolean = !testValue(ctx) };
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
    const right = stringLiteralText(lit);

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
        try emit(ctx, b.range, .err, "条件编译不支持条件键 '{s}'", .{key});
        return .invalid;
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
