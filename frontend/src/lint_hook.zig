// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 前端 lint 钩子接口：由上游 lint 适配器注入回调，词法与语法阶段在不依赖 lint 子包的前提下触发检查。
//!
//! 回调上下文 `ctx` 与回调函数指针由调用方以借用方式提供，其生命周期必须覆盖持有该钩子的
//! `Lexer` 或 `Parser` 的全部使用期间（包括全部 `gen` / `parse` 调用）；`frontend` 库自身不实现
//! 任何规则，也不持有或释放 `ctx` 与诊断输出内存，所有诊断发射与内存托管由回调实现负责。

const std = @import("std");
const common = @import("common");

/// lint 钩子错误集合，与上游 lint 规则错误集合保持同名对应。
pub const Error = error{
    /// 发射 lint 诊断时内存分配失败。
    OutOfMemory,
    /// 钩子装配或规则状态非法。
    InvalidRuleState,
    /// 传入区间非法。
    InvalidRange,
    /// lint 配置非法。
    InvalidConfig,
};

/// 将 lint 钩子错误收敛到前端分配错误集合的统一入口。
///
/// `OutOfMemory` 原样返回；`InvalidRuleState`、`InvalidRange`、`InvalidConfig` 表示回调实现
/// 装配或规则状态错误，按 fail-fast 就地 panic；`site` 为 panic 消息中的前端阶段名（编译期常量）。
pub fn toAllocatorError(err: Error, comptime site: []const u8) std.mem.Allocator.Error {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidRuleState, error.InvalidRange, error.InvalidConfig => @panic(site ++ " lint hook failed"),
    };
}

/// 声明修饰符所在语法作用域的粗分类，由前端解析器映射后传入。
pub const ModifierScope = enum {
    /// 顶层声明。
    top_level,
    /// 类体成员作用域。
    ///
    /// 包含真实类体成员，以及解析器对 `struct` 体中的 `init`、主构造器、终结器和未知片段中
    /// 成员性质声明固定采用的类体解析作用域（与 cjc 允许 struct 使用这些修饰符的规则一致，
    /// 也用于片段解析的 `unknown` 作用域回退）；不用于局部块、扩展体、枚举体或 `struct`
    /// 体普通成员（它们归为 `other`）。
    class_body,
    /// 接口体成员。
    interface_body,
    /// 其它作用域（局部块、扩展体、枚举体、`struct` 体普通成员等）。
    other,
};

/// 前端 lint 钩子；`ctx` 由回调实现解释，`ctx` 与回调函数指针在绑定它们的 `Lexer` / `Parser`
/// 全部使用期间须保持有效（外部保存裸指针时由调用方保证所指状态不被提前释放或移动）。
pub const LintHook = struct {
    /// 回调实现上下文，作为各回调函数的首个参数原样回传。
    ctx: *anyopaque,
    /// 检查单个已解码码点是否为不安全 Unicode 字符；`byte_range` 为该码点 UTF-8 编码的字节区间。
    check_unsecure_unicode: *const fn (
        ctx: *anyopaque,
        file: common.FileId,
        cp: u21,
        byte_range: common.TextRange,
    ) Error!void,
    /// 检查跨行续接表达式；`first_nl_range` 为首个被跳过的 `nl` 区间，`hint_range` 为提示区间。
    ///
    /// `prev_text` 为换行前最近一个非换行、非注释词法单元的源码文本（不存在时为空串）；
    /// `next_text` 为续接位置起覆盖续接词法单元（组合运算符含其全部组成词法单元）的源码切片，
    /// 外部传入的畸形容词法单元下可能为空串。两者均只读借用，仅在本次回调期间有效。
    check_confusing_newline: *const fn (
        ctx: *anyopaque,
        file: common.FileId,
        first_nl_range: common.TextRange,
        hint_range: common.TextRange,
        prev_text: []const u8,
        next_text: []const u8,
    ) Error!void,
    /// 检查声明修饰符序列中的冗余修饰符；`modifiers` 与 `mod_ranges` 一一对应并按源码顺序排列。
    ///
    /// `decl_range` 为诊断关联区间：接口体成员固定为外层 `interface` 关键字 token 区间；
    /// 其余声明为修饰符序列之后当前词法单元的区间（声明关键字，主构造器等以名称起始时为名称，
    /// 无有效词法单元时退化为当前发射位置的零宽区间）。切片均只读借用。
    check_redundant_modifier: *const fn (
        ctx: *anyopaque,
        file: common.FileId,
        decl_kind: common.SyntaxKind,
        modifier_scope: ModifierScope,
        owner_abstract: bool,
        modifiers: []const common.Modifier,
        mod_ranges: []const common.TextRange,
        decl_range: common.TextRange,
    ) Error!void,

    /// 触发不安全 Unicode 码点检查回调。
    pub inline fn unsecureCodepoint(
        self: LintHook,
        file: common.FileId,
        cp: u21,
        byte_range: common.TextRange,
    ) Error!void {
        return self.check_unsecure_unicode(self.ctx, file, cp, byte_range);
    }

    /// 触发跨行续接检查回调。
    pub inline fn confusingNewline(
        self: LintHook,
        file: common.FileId,
        first_nl_range: common.TextRange,
        hint_range: common.TextRange,
        prev_text: []const u8,
        next_text: []const u8,
    ) Error!void {
        return self.check_confusing_newline(self.ctx, file, first_nl_range, hint_range, prev_text, next_text);
    }

    /// 触发冗余修饰符检查回调。
    pub inline fn redundantModifier(
        self: LintHook,
        file: common.FileId,
        decl_kind: common.SyntaxKind,
        modifier_scope: ModifierScope,
        owner_abstract: bool,
        modifiers: []const common.Modifier,
        mod_ranges: []const common.TextRange,
        decl_range: common.TextRange,
    ) Error!void {
        return self.check_redundant_modifier(
            self.ctx,
            file,
            decl_kind,
            modifier_scope,
            owner_abstract,
            modifiers,
            mod_ranges,
            decl_range,
        );
    }
};

test "LintHook 方法按参数顺序转发到回调函数指针" {
    const Record = struct {
        calls: usize = 0,
        file: common.FileId = .invalid,
        cp: u21 = 0,
        range: common.TextRange = .zero,
        scope: ModifierScope = .other,

        fn onCodepoint(ctx: *anyopaque, file: common.FileId, cp: u21, byte_range: common.TextRange) Error!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            self.file = file;
            self.cp = cp;
            self.range = byte_range;
        }

        fn onNewline(ctx: *anyopaque, file: common.FileId, _: common.TextRange, _: common.TextRange, _: []const u8, _: []const u8) Error!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            self.file = file;
        }

        fn onModifier(ctx: *anyopaque, file: common.FileId, _: common.SyntaxKind, scope: ModifierScope, _: bool, _: []const common.Modifier, _: []const common.TextRange, _: common.TextRange) Error!void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            self.file = file;
            self.scope = scope;
        }
    };

    var record: Record = .{};
    const hook: LintHook = .{
        .ctx = @ptrCast(&record),
        .check_unsecure_unicode = Record.onCodepoint,
        .check_confusing_newline = Record.onNewline,
        .check_redundant_modifier = Record.onModifier,
    };
    const file = common.FileId{ .index = 2, .generation = 1 };
    try hook.unsecureCodepoint(file, 0xFFFD, .{ .start = 1, .end = 4 });
    try std.testing.expectEqual(@as(usize, 1), record.calls);
    try std.testing.expectEqual(file, record.file);
    try std.testing.expectEqual(@as(u21, 0xFFFD), record.cp);
    try std.testing.expectEqual(common.TextRange{ .start = 1, .end = 4 }, record.range);

    try hook.confusingNewline(file, .{ .start = 0, .end = 1 }, .{ .start = 0, .end = 3 }, "a", "+");
    try std.testing.expectEqual(@as(usize, 2), record.calls);

    try hook.redundantModifier(file, .interface_decl, .interface_body, false, &.{}, &.{}, .{ .start = 0, .end = 4 });
    try std.testing.expectEqual(@as(usize, 3), record.calls);
    try std.testing.expectEqual(ModifierScope.interface_body, record.scope);
}

test "toAllocatorError 原样传播 OutOfMemory" {
    const mapped = toAllocatorError(error.OutOfMemory, "test");
    try std.testing.expectEqual(error.OutOfMemory, mapped);
}
