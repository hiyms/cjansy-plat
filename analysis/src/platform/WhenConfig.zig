// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! `@When` 条件编译配置：内置条件键的取值集合与校验、自定义条件键（可选可能取值与实际取值）、
//! 逐文件覆盖以及 `cjc_version` 版本号解析比较。

const std = @import("std");
const common = @import("common");
const frontend = @import("frontend");

/// 未配置时使用的编译器版本，与平台对齐的 `cjc` 版本保持一致。
pub const default_cjc_version = "0.0.1";

/// 内置条件键 `os` 支持的取值。
pub const os_values = [_][]const u8{ "Windows", "Linux", "macOS", "iOS" };

/// 内置条件键 `arch` 支持的取值。
pub const arch_values = [_][]const u8{ "x86_64", "aarch64", "arm" };

/// 内置条件键 `backend` 支持的取值。
pub const backend_values = [_][]const u8{"cjnative"};

/// 内置条件键 `env` 支持的取值；空字符串对应无环境信息的三元组。
pub const env_values = [_][]const u8{ "", "gnu", "ohos", "simulator", "android" };

/// 全部内置条件键名称。
pub const builtin_keys = [_][]const u8{ "os", "arch", "backend", "env", "cjc_version", "debug", "test" };

/// 自定义条件键：键名、可选的可能取值集合与实际取值。
pub const CustomKey = struct {
    /// 条件键名；必须是合法普通标识符且不得与内置条件键同名。
    name: []const u8,
    /// 该键允许的取值集合；空切片表示不限定取值。
    possible_values: []const []const u8 = &.{},
    /// 该键在当前配置下的实际取值。
    value: []const u8,
};

/// 单个文件生效的条件取值；未设置的内置键沿用 `TargetConfig` 或 `default_cjc_version`。
pub const Values = struct {
    /// 目标操作系统取值，覆盖 `TargetConfig.os`。
    os: ?[]const u8 = null,
    /// 目标处理器架构取值，覆盖 `TargetConfig.arch`。
    arch: ?[]const u8 = null,
    /// 目标后端取值，覆盖 `TargetConfig.backend`。
    backend: ?[]const u8 = null,
    /// 目标环境取值，覆盖 `TargetConfig.env`。
    env: ?[]const u8 = null,
    /// 编译器版本，格式 `x.y.z`；未设置时使用 `default_cjc_version`。
    cjc_version: ?[]const u8 = null,
    /// 是否启用调试模式，对应 `@When[debug]`。
    debug: ?bool = null,
    /// 是否启用单元测试选项，对应 `@When[test]`。
    @"test": ?bool = null,
    /// 自定义条件键。
    custom: []const CustomKey = &.{},
};

/// 单个文件的完整条件配置。
pub const FileValues = struct {
    /// 与注册文件时传入的规范化绝对路径一致。
    path: []const u8,
    /// 该文件的条件取值。
    values: Values,
};

/// `@When` 求值配置：默认取值与逐文件覆盖。
pub const Config = struct {
    /// 未逐文件配置时使用的默认取值。
    default: Values = .{},
    /// 逐文件覆盖；同一路径以本切片中首个匹配项为准。
    files: []const FileValues = &.{},
};

/// 规范化版本号 `major.minor.patch`，每段取值范围 `0..=99`。
pub const Version = struct {
    major: u8,
    minor: u8,
    patch: u8,
};

/// 判定 `key` 是否为内置条件键。
///
/// 指针内存约定：`key` 仅作只读借用，不转移所有权。
pub fn isBuiltinKey(key: []const u8) bool {
    for (builtin_keys) |builtin| {
        if (std.mem.eql(u8, key, builtin)) return true;
    }
    return false;
}

/// 返回内置条件键允许的取值集合；`cjc_version`、`debug` 与 `test` 不按字符串取值集合校验，返回 `null`。
///
/// 指针内存约定：返回切片为静态数组，调用者不得释放。
pub fn valueSetOf(key: []const u8) ?[]const []const u8 {
    if (std.mem.eql(u8, key, "os")) return &os_values;
    if (std.mem.eql(u8, key, "arch")) return &arch_values;
    if (std.mem.eql(u8, key, "backend")) return &backend_values;
    if (std.mem.eql(u8, key, "env")) return &env_values;
    return null;
}

/// 判定取值是否在给定集合内。
///
/// 指针内存约定：`value` 与 `set` 仅作只读借用，不转移所有权。
pub fn inValueSet(set: []const []const u8, value: []const u8) bool {
    for (set) |item| {
        if (std.mem.eql(u8, item, value)) return true;
    }
    return false;
}

/// 解析 `x.y.z` 形式的版本号；每段必须为 1 到 2 位十进制数字且不超过 99，格式非法返回 `null`。
///
/// 指针内存约定：`text` 仅作只读借用，不转移所有权。
pub fn parseVersion(text: []const u8) ?Version {
    var parts: [3][]const u8 = undefined;
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, text, '.');
    while (it.next()) |part| {
        if (count >= parts.len) return null;
        parts[count] = part;
        count += 1;
    }
    if (count != parts.len) return null;

    var nums: [3]u8 = undefined;
    for (parts, 0..) |part, i| {
        if (part.len == 0 or part.len > 2) return null;
        var value: u16 = 0;
        for (part) |ch| {
            if (ch < '0' or ch > '9') return null;
            value = value * 10 + (ch - '0');
        }
        if (value > 99) return null;
        nums[i] = @intCast(value);
    }
    return .{ .major = nums[0], .minor = nums[1], .patch = nums[2] };
}

/// 按主次修订号比较两个版本号。
pub fn compareVersion(left: Version, right: Version) std.math.Order {
    if (left.major != right.major) return std.math.order(left.major, right.major);
    if (left.minor != right.minor) return std.math.order(left.minor, right.minor);
    return std.math.order(left.patch, right.patch);
}

/// 判定文本在 `table` 下是否为单个普通标识符。
///
/// `table.part` 必须是 `.lexer`，调试构建下断言。启用代数效应后 `perform` 等词进入关键字表，
/// 不能再作为自定义条件键。
///
/// 指针内存约定：`text` 仅作只读借用，不转移所有权。
pub fn isPlainIdentifierWithTable(text: []const u8, table: common.features.PartTable) bool {
    std.debug.assert(table.part == .lexer);
    var lexer = frontend.lexer.Lexer.newWithTable(text, table) catch return false;
    const first = lexer.gen() catch return false;
    if (first.tag != .identifier) return false;
    const second = lexer.gen() catch return false;
    return second.tag == .end;
}

test "内置条件键与取值集合" {
    try std.testing.expect(isBuiltinKey("os"));
    try std.testing.expect(isBuiltinKey("cjc_version"));
    try std.testing.expect(!isBuiltinKey("feature"));
    try std.testing.expect(inValueSet(&os_values, "Linux"));
    try std.testing.expect(!inValueSet(&os_values, "Plan9"));
    try std.testing.expect(inValueSet(&env_values, ""));
    try std.testing.expect(valueSetOf("cjc_version") == null);
}

test "版本号解析与比较" {
    const a = parseVersion("0.18.8").?;
    const b = parseVersion("0.18.11").?;
    try std.testing.expectEqual(std.math.Order.lt, compareVersion(a, b));
    try std.testing.expectEqual(std.math.Order.eq, compareVersion(parseVersion("0.18.08").?, a));
    try std.testing.expect(parseVersion("0.18") == null);
    try std.testing.expect(parseVersion("0.18.100") == null);
    try std.testing.expect(parseVersion("0.18.8.1") == null);
    try std.testing.expect(parseVersion("v0.18.8") == null);
}

test "标识符判定拒绝关键字与多段文本" {
    const default_table = common.features.default_lexer_table;
    try std.testing.expect(isPlainIdentifierWithTable("feature", default_table));
    try std.testing.expect(isPlainIdentifierWithTable("_api", default_table));
    try std.testing.expect(!isPlainIdentifierWithTable("class", default_table));
    try std.testing.expect(!isPlainIdentifierWithTable("a b", default_table));
    try std.testing.expect(!isPlainIdentifierWithTable("", default_table));
    try std.testing.expect(!isPlainIdentifierWithTable("a-b", default_table));
}

test "标识符判定按传入的 lexer 部分表区分关键字" {
    try std.testing.expect(isPlainIdentifierWithTable("perform", common.features.default_lexer_table));

    const effect_set = switch (common.features.resolveList("hw/effect:1.0")) {
        .ok => |set| set,
        .invalid_ref, .failure => return error.UnexpectedFeatureOutcome,
    };
    const effect_lexer = effect_set.part(.lexer);

    try std.testing.expect(!isPlainIdentifierWithTable("perform", effect_lexer));
    try std.testing.expect(isPlainIdentifierWithTable("feature", effect_lexer));
}
