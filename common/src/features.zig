// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! feature 注册表、外部字符串形式、解析与校验算法。
//!
//! 所有文本只被借用，启用表是纯位的常量值，解析过程不分配内存。
//! 外部启用表完全替代默认启用表；启用表在所属实例的生命周期内固定。

const std = @import("std");

/// feature 影响的流水线部分。
pub const Part = enum {
    /// 词法分析。
    lexer,
    /// 语法分析。
    parser,
    /// 语义分析（含内置注解、内置类型与宏识别）。
    sema,
};

/// 一个 feature 影响的部分集合。
pub const PartMask = struct {
    /// 是否影响词法分析。
    lexer: bool = false,
    /// 是否影响语法分析。
    parser: bool = false,
    /// 是否影响语义分析。
    sema: bool = false,

    /// 判定该集合是否包含 `part`。
    pub inline fn contains(self: PartMask, part: Part) bool {
        return switch (part) {
            .lexer => self.lexer,
            .parser => self.parser,
            .sema => self.sema,
        };
    }
};

/// 内置注册表中的 feature 标识；版本是身份的组成部分，因此写进枚举名。
pub const Feature = enum {
    /// `hw/rune_literal`：`r'...'` 与 `r"..."` 扫描为 Rune 字面量。
    rune_literal,
    /// `hw/effect:1.0`：`perform`、`handle`、`resume`、`throwing` 进入关键字表。
    effect_1_0,
    /// `hw/release:1.2`：以 Meta feature 形式启用 `hw/rune_literal`。
    release_1_2,
    /// `opencj/global_embed_api`：`RawArray` 等嵌入 API 在全局包可用，而非仅在 `std.core` 内可用。
    opencj_global_embed_api,
    /// `cjmp/java:1.0`：提供 Java 互操作内置注解与宏。
    cjmp_java_1_0,
    /// `cjmp/objc:1.0`：提供 Objective-C 互操作内置注解与宏。
    cjmp_objc_1_0,
    /// `cjcj/cffi:1.0`：提供 cjcj 方言的 C FFI 注解与 `@C` 布局实参。
    cjcj_cffi_1_0,
};

/// feature 的类别。
pub const Kind = union(enum) {
    /// 普通 feature，自身作用于注册项声明的影响部分。
    normal,
    /// Meta feature，只启用成员，自身不作用于任何部分。
    meta: []const Feature,
};

/// 单个 feature 的注册项。
pub const Spec = struct {
    /// 注册项对应的枚举值。
    feature: Feature,
    /// 外部字符串形式的 scope 段。
    scope: []const u8,
    /// 外部字符串形式的 name 段。
    name: []const u8,
    /// 外部字符串形式中必须写出的版本段；为 `null` 时外部不得写出版本。
    version: ?[]const u8 = null,
    /// 该 feature 影响的流水线部分。
    parts: PartMask = .{},
    /// 类别与 Meta 成员。
    kind: Kind = .normal,
};

/// 注册表查找失败的具体原因。
///
/// `Registry.lookup` 与 `Outcome.failure` 共用同一载荷形状，避免两套等价枚举。
pub const SpecError = union(enum) {
    /// 引用语法合法，但注册表中没有同名项。
    unknown: FeatureRef,
    /// 同名项的版本文本不一致。
    version_mismatch: struct {
        /// 外部给出的引用。
        ref: FeatureRef,
        /// 注册项要求的版本；为 `null` 表示注册项不带版本。
        expected: ?[]const u8,
    },
};

/// `Registry.lookup` 的结果。
pub const Lookup = union(enum) {
    /// 找到同名且版本文本一致的注册项。
    found: Feature,
    /// 查找失败。
    err: SpecError,
};

/// 启用表解析结果；失败时不产生部分结果。
pub const Outcome = union(enum) {
    /// 解析成功，`ok` 为总表。
    ok: FeatureSet,
    /// 外部列表中存在非法项，载荷为该项去掉两端空白后的原文。
    invalid_ref: []const u8,
    /// 注册表查找失败。
    failure: SpecError,
};

/// 外部字符串形式的 feature 引用，形如 `<scope>/<name>[:<version>]`。
///
/// 只借用文本，不持有内存；`parse` 只校验语法，是否存在由 `Registry.lookup` 判定。
pub const FeatureRef = struct {
    /// `/` 之前的 ASCII 标识符。
    scope: []const u8,
    /// `/` 之后、`:` 之前的 ASCII 标识符。
    name: []const u8,
    /// 可选的版本段，文法为 `digit+ ('.' digit+)*`。
    version: ?[]const u8 = null,

    /// 解析 `text` 为引用，只校验语法。
    ///
    /// `/` 必须恰好出现一次；scope 与 name 非空且为 ASCII 标识符；版本出现时不得为空且只含数字段。
    pub fn parse(text: []const u8) error{InvalidFeatureRef}!FeatureRef {
        const slash = std.mem.findScalar(u8, text, '/') orelse return error.InvalidFeatureRef;
        if (std.mem.findScalarPos(u8, text, slash + 1, '/') != null) return error.InvalidFeatureRef;

        const scope = text[0..slash];
        if (!isIdentifier(scope)) return error.InvalidFeatureRef;

        const rest = text[slash + 1 ..];
        const colon = std.mem.findScalar(u8, rest, ':');
        const name = if (colon) |index| rest[0..index] else rest;
        if (!isIdentifier(name)) return error.InvalidFeatureRef;

        const version = if (colon) |index| rest[index + 1 ..] else null;
        if (version) |text_version| {
            if (!isVersion(text_version)) return error.InvalidFeatureRef;
        }
        return .{ .scope = scope, .name = name, .version = version };
    }

    /// 把引用写回 `<scope>/<name>[:<version>]`，用于生成规范化文本。
    pub fn write(self: FeatureRef, writer: *std.Io.Writer) !void {
        try writer.print("{s}/{s}", .{ self.scope, self.name });
        if (self.version) |version| try writer.print(":{s}", .{version});
    }
};

/// feature 注册表；`specs` 必须为解析流程可能遇到的每个 `Feature` 提供注册项。
pub const Registry = struct {
    /// 注册项集合；同一 scope 与 name 只允许出现一次，版本不参与唯一性判定。
    specs: []const Spec,

    /// 取得 `feature` 的注册项；缺少注册项属于注册表构造错误，直接终止。
    pub fn specOf(self: Registry, feature: Feature) *const Spec {
        for (self.specs) |*spec| {
            if (spec.feature == feature) return spec;
        }
        unreachable;
    }

    /// 按 scope 与 name 查找 `ref`，并核对版本文本。
    ///
    /// 同名项的版本逐字节比较；外部未写版本与注册项不带版本视为一致。
    pub fn lookup(self: Registry, ref: FeatureRef) Lookup {
        for (self.specs) |*spec| {
            if (!std.mem.eql(u8, spec.scope, ref.scope)) continue;
            if (!std.mem.eql(u8, spec.name, ref.name)) continue;
            if (!std.mem.eql(u8, spec.version orelse "", ref.version orelse "")) {
                return .{ .err = .{ .version_mismatch = .{ .ref = ref, .expected = spec.version } } };
            }
            return .{ .found = spec.feature };
        }
        return .{ .err = .{ .unknown = ref } };
    }
};

/// 内置注册表的注册项，按 `Feature` 枚举顺序排列。
const specs = [_]Spec{
    .{
        .feature = .rune_literal,
        .scope = "hw",
        .name = "rune_literal",
        .parts = .{ .lexer = true },
    },
    .{
        .feature = .effect_1_0,
        .scope = "hw",
        .name = "effect",
        .version = "1.0",
        .parts = .{ .lexer = true, .parser = true },
    },
    .{
        .feature = .release_1_2,
        .scope = "hw",
        .name = "release",
        .version = "1.2",
        .kind = .{ .meta = &.{.rune_literal} },
    },
    .{
        .feature = .opencj_global_embed_api,
        .scope = "opencj",
        .name = "global_embed_api",
        .parts = .{ .sema = true },
    },
    .{
        .feature = .cjmp_java_1_0,
        .scope = "cjmp",
        .name = "java",
        .version = "1.0",
        .parts = .{ .parser = true, .sema = true },
    },
    .{
        .feature = .cjmp_objc_1_0,
        .scope = "cjmp",
        .name = "objc",
        .version = "1.0",
        .parts = .{ .parser = true, .sema = true },
    },
    .{
        .feature = .cjcj_cffi_1_0,
        .scope = "cjcj",
        .name = "cffi",
        .version = "1.0",
        .parts = .{ .sema = true },
    },
};

/// 内置注册表。
pub const registry: Registry = .{ .specs = &specs };

comptime {
    // 每个枚举成员都必须有且只有一个注册项，否则 specOf 无法给出完整描述。
    for (std.enums.values(Feature)) |feature| {
        var found: usize = 0;
        for (&specs) |*spec| {
            if (spec.feature == feature) found += 1;
        }
        if (found != 1) @compileError("内置注册表必须为每个 feature 提供唯一的注册项");
    }
    // scope 与 name 的唯一性保证 lookup 不需要在多个同名项之间取舍。
    for (&specs, 0..) |*spec, i| {
        for (specs[i + 1 ..]) |*other| {
            if (!std.mem.eql(u8, spec.scope, other.scope)) continue;
            if (std.mem.eql(u8, spec.name, other.name)) {
                @compileError("内置注册表的 scope 与 name 必须唯一");
            }
        }
    }
}

/// 已启用 feature 的总表，包含已启用的 Meta feature。
pub const FeatureSet = struct {
    /// 位集合按 `Feature` 枚举值索引。
    enabled: std.EnumSet(Feature) = .empty,

    /// 判定 `feature` 是否在总表中。
    pub inline fn contains(self: FeatureSet, feature: Feature) bool {
        return self.enabled.contains(feature);
    }

    /// 把 `feature` 加入总表；重复加入无副作用。
    pub inline fn insert(self: *FeatureSet, feature: Feature) void {
        self.enabled.insert(feature);
    }

    /// 总表中已启用的 feature 个数，含 Meta feature。
    pub inline fn count(self: FeatureSet) usize {
        return self.enabled.count();
    }

    /// 由总表派生 `target` 的部分表。
    ///
    /// 只保留内置注册项声明影响该部分的 feature，因此 Meta feature 不进入任何部分表。
    pub fn part(self: FeatureSet, target: Part) PartTable {
        var table: FeatureSet = .{};
        for (&specs) |*spec| {
            if (!spec.parts.contains(target)) continue;
            if (self.contains(spec.feature)) table.insert(spec.feature);
        }
        return .{ .part = target, .enabled = table };
    }
};

/// 单个流水线部分的启用表。
pub const PartTable = struct {
    /// 该表对应的部分。
    part: Part,
    /// 该部分的已启用 feature。
    enabled: FeatureSet,

    /// 判定 `feature` 是否在该部分中启用。
    ///
    /// 内置注册项未声明影响该部分的 feature 一律返回 `false`，即使它被写进了 `enabled`。
    pub fn contains(self: PartTable, feature: Feature) bool {
        if (!registry.specOf(feature).parts.contains(self.part)) return false;
        return self.enabled.contains(feature);
    }
};

/// 未给出外部启用表时使用的默认启用项。
pub const default_enables = [_]Feature{.rune_literal};

/// 由 `default_enables` 在编译期按同一套解析算法得到的默认总表。
pub const default_set: FeatureSet = switch (resolveEnables(&default_enables)) {
    .ok => |set| set,
    .invalid_ref, .failure => @compileError("默认启用表未通过 features 校验"),
};

/// 默认总表派生出的 lexer 部分表。
pub const default_lexer_table: PartTable = default_set.part(.lexer);

/// 用内置注册表解析逗号分隔的外部启用表文本。
pub fn resolveList(text: []const u8) Outcome {
    return resolveListWith(registry, text);
}

/// 测试辅助：解析逗号分隔的外部启用表文本，失败时返回 `error.InvalidFeatureList`。
///
/// 仅供单元测试把固定 feature 文本转成总表；生产代码须直接处理 `Outcome` 以便输出带原因的消息。
pub fn resolveListOrError(text: []const u8) error{InvalidFeatureList}!FeatureSet {
    return switch (resolveList(text)) {
        .ok => |set| set,
        .invalid_ref, .failure => error.InvalidFeatureList,
    };
}

/// 用 `reg` 解析逗号分隔的外部启用表文本。
///
/// 整体去掉两端空格与制表符后为空表示空总表；任一项为空或语法非法返回 `invalid_ref`。
fn resolveListWith(reg: Registry, text: []const u8) Outcome {
    const trimmed = std.mem.trim(u8, text, " \t");
    if (trimmed.len == 0) return .{ .ok = .{} };

    // 先逐项校验语法，保证列表中的语法错误优先于注册表查找失败报告。
    var syntax_check = std.mem.splitScalar(u8, trimmed, ',');
    while (syntax_check.next()) |raw| {
        const item = std.mem.trim(u8, raw, " \t");
        _ = FeatureRef.parse(item) catch return .{ .invalid_ref = item };
    }

    var seed: FeatureSet = .{};
    var items = std.mem.splitScalar(u8, trimmed, ',');
    while (items.next()) |raw| {
        const item = std.mem.trim(u8, raw, " \t");
        const ref = FeatureRef.parse(item) catch unreachable;
        switch (reg.lookup(ref)) {
            .found => |feature| seed.insert(feature),
            .err => |failure| return .{ .failure = failure },
        }
    }
    return resolveWith(reg, seed);
}

/// 用内置注册表校验并展开一组直接给出的 feature。
pub fn resolveEnables(enables: []const Feature) Outcome {
    var seed: FeatureSet = .{};
    for (enables) |feature| seed.insert(feature);
    return resolveWith(registry, seed);
}

/// 校验并展开种子总表。
///
/// 先展开 Meta feature 的成员直到不再增长（环路因集合单调增长而终止）。
pub fn resolveWith(reg: Registry, seed: FeatureSet) Outcome {
    var set = seed;
    while (true) {
        var changed = false;
        for (std.enums.values(Feature)) |feature| {
            if (!set.contains(feature)) continue;
            switch (reg.specOf(feature).kind) {
                .normal => {},
                .meta => |members| for (members) |member| {
                    if (set.contains(member)) continue;
                    set.insert(member);
                    changed = true;
                },
            }
        }
        if (!changed) break;
    }
    return .{ .ok = set };
}

/// 把 `feature` 的内置注册项写成 `<scope>/<name>[:<version>]`。
pub fn writeFeature(feature: Feature, writer: *std.Io.Writer) !void {
    const spec = registry.specOf(feature);
    try writer.print("{s}/{s}", .{ spec.scope, spec.name });
    if (spec.version) |version| try writer.print(":{s}", .{version});
}

/// 把失败原因写成统一文本，供各命令行的输出层加前缀或 JSON 包装。
pub fn writeFailure(failure: SpecError, writer: *std.Io.Writer) !void {
    switch (failure) {
        .unknown => |ref| {
            try writer.writeAll("unknown feature '");
            try ref.write(writer);
            try writer.writeByte('\'');
        },
        .version_mismatch => |mismatch| {
            try writer.print("feature '{s}/{s}'", .{ mismatch.ref.scope, mismatch.ref.name });
            if (mismatch.expected) |expected| {
                try writer.print(" requires version '{s}'", .{expected});
            } else {
                try writer.writeAll(" does not take a version");
            }
        },
    }
}

/// 把解析结果写成面向用户的单行消息；成功时不写任何内容。
pub fn writeOutcomeMessage(outcome: Outcome, writer: *std.Io.Writer) !void {
    switch (outcome) {
        .ok => {},
        .invalid_ref => |text| try writer.print("invalid feature reference '{s}'", .{text}),
        .failure => |failure| try writeFailure(failure, writer),
    }
}

/// 判定 `text` 是否为 ASCII 标识符：首字符为字母或下划线，其后为字母、数字或下划线。
fn isIdentifier(text: []const u8) bool {
    if (text.len == 0) return false;
    if (!isIdentifierStart(text[0])) return false;
    for (text[1..]) |byte| {
        if (!isIdentifierContinue(byte)) return false;
    }
    return true;
}

/// 判定 `byte` 能否作为标识符首字符。
fn isIdentifierStart(byte: u8) bool {
    return byte == '_' or std.ascii.isAlphabetic(byte);
}

/// 判定 `byte` 能否作为标识符后续字符。
fn isIdentifierContinue(byte: u8) bool {
    return isIdentifierStart(byte) or std.ascii.isDigit(byte);
}

/// 判定 `text` 是否匹配 `digit+ ('.' digit+)*`。
fn isVersion(text: []const u8) bool {
    if (text.len == 0) return false;
    var digits: usize = 0;
    for (text) |byte| {
        if (byte == '.') {
            if (digits == 0) return false;
            digits = 0;
            continue;
        }
        if (!std.ascii.isDigit(byte)) return false;
        digits += 1;
    }
    return digits != 0;
}

/// 多层 Meta 的测试注册表注册项，启用 `release` 应当传递得到 `rune`。
const closure_specs = [_]Spec{
    .{ .feature = .rune_literal, .scope = "test", .name = "rune" },
    .{
        .feature = .effect_1_0,
        .scope = "test",
        .name = "effect",
        .version = "1.0",
        .kind = .{ .meta = &.{.rune_literal} },
    },
    .{
        .feature = .release_1_2,
        .scope = "test",
        .name = "release",
        .version = "1.2",
        .kind = .{ .meta = &.{.effect_1_0} },
    },
};

/// 多层 Meta 的测试注册表。
const closure_registry: Registry = .{ .specs = &closure_specs };

/// 两个 Meta feature 互为成员的测试注册表注册项。
const cycle_specs = [_]Spec{
    .{ .feature = .rune_literal, .scope = "test", .name = "rune" },
    .{
        .feature = .effect_1_0,
        .scope = "test",
        .name = "effect",
        .version = "1.0",
        .kind = .{ .meta = &.{.release_1_2} },
    },
    .{
        .feature = .release_1_2,
        .scope = "test",
        .name = "release",
        .version = "1.2",
        .kind = .{ .meta = &.{.effect_1_0} },
    },
};

/// 两个 Meta feature 互为成员的测试注册表。
const cycle_registry: Registry = .{ .specs = &cycle_specs };

/// 测试辅助：由给定 feature 构造种子总表。
fn setOf(features: []const Feature) FeatureSet {
    var set: FeatureSet = .{};
    for (features) |feature| set.insert(feature);
    return set;
}

/// 测试辅助：取出成功结果的总表，结果非成功时判定测试失败。
fn expectOk(outcome: Outcome) !FeatureSet {
    return switch (outcome) {
        .ok => |set| set,
        else => error.TestExpectedOk,
    };
}

/// 测试辅助：判定总表恰好为 `expected` 中的 feature。
fn expectOkSet(outcome: Outcome, expected: []const Feature) !void {
    const set = try expectOk(outcome);
    try std.testing.expectEqual(expected.len, set.count());
    for (expected) |feature| try std.testing.expect(set.contains(feature));
}

/// 测试辅助：取出失败载荷，结果非失败时判定测试失败。
fn expectFailure(outcome: Outcome) !SpecError {
    return switch (outcome) {
        .failure => |failure| failure,
        else => error.TestExpectedFailure,
    };
}

/// 测试辅助：判定可选文本与期望值一致。
fn expectOptionalText(actual: ?[]const u8, expected: ?[]const u8) !void {
    if (expected) |text| {
        try std.testing.expectEqualStrings(text, actual orelse return error.TestExpectedText);
    } else {
        try std.testing.expectEqual(@as(?[]const u8, null), actual);
    }
}

/// 测试辅助：判定引用的 scope、name 与版本与期望一致。
fn expectRef(actual: FeatureRef, scope: []const u8, name: []const u8, version: ?[]const u8) !void {
    try std.testing.expectEqualStrings(scope, actual.scope);
    try std.testing.expectEqualStrings(name, actual.name);
    try expectOptionalText(actual.version, version);
}

/// 测试辅助：判定失败载荷为 unknown 且引用与期望一致。
fn expectUnknown(failure: SpecError, scope: []const u8, name: []const u8, version: ?[]const u8) !void {
    switch (failure) {
        .unknown => |ref| try expectRef(ref, scope, name, version),
        else => try std.testing.expect(false),
    }
}

/// 测试辅助：判定失败载荷为 version_mismatch 且引用与期望版本一致。
fn expectVersionMismatch(
    failure: SpecError,
    scope: []const u8,
    name: []const u8,
    expected: ?[]const u8,
) !void {
    switch (failure) {
        .version_mismatch => |mismatch| {
            try std.testing.expectEqualStrings(scope, mismatch.ref.scope);
            try std.testing.expectEqualStrings(name, mismatch.ref.name);
            try expectOptionalText(mismatch.expected, expected);
        },
        else => try std.testing.expect(false),
    }
}

/// 测试辅助：写出 `feature` 的规范文本并与期望文本比较。
fn expectFeatureText(feature: Feature, expected: []const u8) !void {
    var buf: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try writeFeature(feature, &writer);
    try std.testing.expectEqualStrings(expected, writer.buffered());
}

/// 测试辅助：写出失败原因并与期望文本比较。
fn expectFailureText(failure: SpecError, expected: []const u8) !void {
    var buf: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try writeFailure(failure, &writer);
    try std.testing.expectEqualStrings(expected, writer.buffered());
}

/// 测试辅助：写出解析结果消息并与期望文本比较。
fn expectOutcomeText(outcome: Outcome, expected: []const u8) !void {
    var buf: [128]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    try writeOutcomeMessage(outcome, &writer);
    try std.testing.expectEqualStrings(expected, writer.buffered());
}

test "FeatureRef 解析无版本引用" {
    const ref = try FeatureRef.parse("hw/rune_literal");
    try expectRef(ref, "hw", "rune_literal", null);

    const underscored = try FeatureRef.parse("_scope_1/name_2");
    try expectRef(underscored, "_scope_1", "name_2", null);
}

test "FeatureRef 解析带版本引用" {
    const single = try FeatureRef.parse("hw/effect:1");
    try expectRef(single, "hw", "effect", "1");

    const dotted = try FeatureRef.parse("hw/effect:1.0");
    try expectRef(dotted, "hw", "effect", "1.0");

    const multi = try FeatureRef.parse("hw/release:1.2.3");
    try expectRef(multi, "hw", "release", "1.2.3");
}

test "FeatureRef 拒绝非法形式" {
    const invalid = [_][]const u8{
        "",
        "hw",
        "hw/",
        "/rune_literal",
        "/",
        "hw//rune_literal",
        "hw/rune_literal/x",
        "hw/ru ne",
        "hw /rune_literal",
        "1hw/rune_literal",
        "hw/rune_literal!",
        "hw/rune-literal",
        "hw/rune_literal:",
        "hw/rune_literal:1.",
        "hw/rune_literal:1..0",
        "hw/rune_literal:.1",
        "hw/rune_literal:1a",
        "hw/rune_literal:1.2:3",
        "hw/rune_literal:-1",
        "hw/rune_literal:1 ",
        "hw/rune_literal:1.2/.3",
    };
    for (invalid) |text| {
        try std.testing.expectError(error.InvalidFeatureRef, FeatureRef.parse(text));
    }
}

test "FeatureRef 写出规范化文本" {
    var buf: [64]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buf);
    const ref = try FeatureRef.parse("hw/release:1.2");
    try ref.write(&writer);
    try std.testing.expectEqualStrings("hw/release:1.2", writer.buffered());
}

test "注册表 feature 的规范文本" {
    try expectFeatureText(.rune_literal, "hw/rune_literal");
    try expectFeatureText(.effect_1_0, "hw/effect:1.0");
    try expectFeatureText(.release_1_2, "hw/release:1.2");
    try expectFeatureText(.opencj_global_embed_api, "opencj/global_embed_api");
    try expectFeatureText(.cjmp_java_1_0, "cjmp/java:1.0");
    try expectFeatureText(.cjmp_objc_1_0, "cjmp/objc:1.0");
    try expectFeatureText(.cjcj_cffi_1_0, "cjcj/cffi:1.0");
}

test "默认总表与默认部分表" {
    try std.testing.expectEqual(@as(usize, 1), default_set.count());
    try std.testing.expect(default_set.contains(.rune_literal));
    try std.testing.expect(!default_set.contains(.effect_1_0));
    try std.testing.expect(!default_set.contains(.release_1_2));
    try std.testing.expect(!default_set.contains(.opencj_global_embed_api));
    try std.testing.expect(!default_set.contains(.cjmp_java_1_0));
    try std.testing.expect(!default_set.contains(.cjmp_objc_1_0));
    try std.testing.expect(!default_set.contains(.cjcj_cffi_1_0));

    try std.testing.expectEqual(Part.lexer, default_lexer_table.part);
    try std.testing.expectEqual(@as(usize, 1), default_lexer_table.enabled.count());
    try std.testing.expect(default_lexer_table.contains(.rune_literal));
    try std.testing.expect(!default_lexer_table.contains(.effect_1_0));

    const default_parser = default_set.part(.parser);
    try std.testing.expectEqual(Part.parser, default_parser.part);
    try std.testing.expectEqual(@as(usize, 0), default_parser.enabled.count());
    try std.testing.expect(!default_parser.contains(.rune_literal));

    const default_sema = default_set.part(.sema);
    try std.testing.expectEqual(Part.sema, default_sema.part);
    try std.testing.expectEqual(@as(usize, 0), default_sema.enabled.count());
    try std.testing.expect(!default_sema.contains(.rune_literal));
}

test "新增 feature 默认禁用且可单独解析" {
    try expectOkSet(resolveList("opencj/global_embed_api"), &.{.opencj_global_embed_api});
    try expectOkSet(resolveList("cjmp/java:1.0"), &.{.cjmp_java_1_0});
    try expectOkSet(resolveList("cjmp/objc:1.0"), &.{.cjmp_objc_1_0});
    try expectOkSet(resolveList("cjcj/cffi:1.0"), &.{.cjcj_cffi_1_0});
    try expectOkSet(
        resolveList("cjmp/java:1.0,cjmp/objc:1.0,opencj/global_embed_api,cjcj/cffi:1.0"),
        &.{ .cjmp_java_1_0, .cjmp_objc_1_0, .opencj_global_embed_api, .cjcj_cffi_1_0 },
    );

    try expectVersionMismatch(try expectFailure(resolveList("cjmp/java")), "cjmp", "java", "1.0");
    try expectVersionMismatch(try expectFailure(resolveList("cjmp/objc:2.0")), "cjmp", "objc", "1.0");
    try expectVersionMismatch(try expectFailure(resolveList("cjcj/cffi:2.0")), "cjcj", "cffi", "1.0");
    try expectVersionMismatch(
        try expectFailure(resolveList("opencj/global_embed_api:1.0")),
        "opencj",
        "global_embed_api",
        null,
    );
}

test "默认启用表校验通过" {
    try expectOkSet(resolveEnables(&default_enables), &.{.rune_literal});
}

test "resolveList 空文本与纯空白得到空总表" {
    try expectOkSet(resolveList(""), &.{});
    try expectOkSet(resolveList("  \t "), &.{});
}

test "resolveList 拒绝含空项的列表" {
    const invalid = [_][]const u8{
        ",",
        "hw/rune_literal,",
        "hw/rune_literal,,",
        " ,hw/rune_literal",
        "hw/rune_literal, ,hw/effect:1.0",
    };
    for (invalid) |text| {
        switch (resolveList(text)) {
            .invalid_ref => {},
            else => try std.testing.expect(false),
        }
    }

    switch (resolveList("hw/rune_literal,")) {
        .invalid_ref => |text| try std.testing.expectEqualStrings("", text),
        else => try std.testing.expect(false),
    }
    switch (resolveList(",hw/rune_literal")) {
        .invalid_ref => |text| try std.testing.expectEqualStrings("", text),
        else => try std.testing.expect(false),
    }
    switch (resolveList("hw/ru ne")) {
        .invalid_ref => |text| try std.testing.expectEqualStrings("hw/ru ne", text),
        else => try std.testing.expect(false),
    }
}

test "resolveList 重复项合并" {
    try expectOkSet(resolveList("hw/rune_literal,hw/rune_literal"), &.{.rune_literal});
    try expectOkSet(
        resolveList("hw/effect:1.0, hw/effect:1.0 ,hw/effect:1.0"),
        &.{.effect_1_0},
    );
}

test "resolveList 三个 feature 与组合列表" {
    try expectOkSet(resolveList("hw/rune_literal"), &.{.rune_literal});
    try expectOkSet(resolveList("hw/effect:1.0"), &.{.effect_1_0});
    try expectOkSet(resolveList("hw/release:1.2"), &.{ .release_1_2, .rune_literal });
    try expectOkSet(
        resolveList("hw/effect:1.0,hw/release:1.2"),
        &.{ .effect_1_0, .release_1_2, .rune_literal },
    );
    try expectOkSet(
        resolveList("  hw/rune_literal \t, hw/effect:1.0  "),
        &.{ .rune_literal, .effect_1_0 },
    );
}

test "resolveList 未知 scope 与未知 name" {
    try expectUnknown(try expectFailure(resolveList("other/rune_literal")), "other", "rune_literal", null);
    try expectUnknown(try expectFailure(resolveList("hw/unknown")), "hw", "unknown", null);
    try expectUnknown(try expectFailure(resolveList("hw/unknown:1.0")), "hw", "unknown", "1.0");
}

test "resolveList 版本缺失与版本不匹配" {
    try expectVersionMismatch(try expectFailure(resolveList("hw/effect")), "hw", "effect", "1.0");
    try expectVersionMismatch(try expectFailure(resolveList("hw/release")), "hw", "release", "1.2");
    try expectVersionMismatch(try expectFailure(resolveList("hw/effect:2.0")), "hw", "effect", "1.0");
    try expectVersionMismatch(
        try expectFailure(resolveList("hw/rune_literal:1.0")),
        "hw",
        "rune_literal",
        null,
    );
}

test "Meta 传递闭包" {
    try expectOkSet(resolveList("hw/release:1.2"), &.{ .release_1_2, .rune_literal });
    try expectOkSet(
        resolveWith(closure_registry, setOf(&.{.release_1_2})),
        &.{ .release_1_2, .effect_1_0, .rune_literal },
    );
    try expectOkSet(
        resolveWith(closure_registry, setOf(&.{.effect_1_0})),
        &.{ .effect_1_0, .rune_literal },
    );
}

test "Meta 环终止" {
    try expectOkSet(
        resolveWith(cycle_registry, setOf(&.{.release_1_2})),
        &.{ .release_1_2, .effect_1_0 },
    );
    try expectOkSet(
        resolveWith(cycle_registry, setOf(&.{.effect_1_0})),
        &.{ .release_1_2, .effect_1_0 },
    );
}

test "部分表只保留影响该部分的 feature" {
    const default_lexer = default_set.part(.lexer);
    try std.testing.expectEqual(Part.lexer, default_lexer.part);
    try std.testing.expectEqual(@as(usize, 1), default_lexer.enabled.count());
    try std.testing.expect(default_lexer.contains(.rune_literal));

    const default_parser = default_set.part(.parser);
    try std.testing.expectEqual(Part.parser, default_parser.part);
    try std.testing.expectEqual(@as(usize, 0), default_parser.enabled.count());
    try std.testing.expect(!default_parser.contains(.rune_literal));

    const effect_set = try expectOk(resolveList("hw/effect:1.0"));
    const effect_lexer = effect_set.part(.lexer);
    try std.testing.expect(effect_lexer.contains(.effect_1_0));
    try std.testing.expect(!effect_lexer.contains(.rune_literal));
    const effect_parser = effect_set.part(.parser);
    try std.testing.expect(effect_parser.contains(.effect_1_0));

    const release_set = try expectOk(resolveList("hw/release:1.2"));
    try std.testing.expect(release_set.contains(.release_1_2));
    const release_lexer = release_set.part(.lexer);
    try std.testing.expectEqual(@as(usize, 1), release_lexer.enabled.count());
    try std.testing.expect(release_lexer.contains(.rune_literal));
    try std.testing.expect(!release_lexer.contains(.release_1_2));

    // 新增 feature：cjmp 同时影响 parser 与 sema，opencj 只影响 sema。
    const java_set = try expectOk(resolveList("cjmp/java:1.0"));
    try std.testing.expectEqual(@as(usize, 0), java_set.part(.lexer).enabled.count());
    try std.testing.expect(java_set.part(.parser).contains(.cjmp_java_1_0));
    try std.testing.expect(java_set.part(.sema).contains(.cjmp_java_1_0));
    try std.testing.expect(!java_set.part(.sema).contains(.cjmp_objc_1_0));

    const embed_set = try expectOk(resolveList("opencj/global_embed_api"));
    try std.testing.expectEqual(@as(usize, 0), embed_set.part(.lexer).enabled.count());
    try std.testing.expectEqual(@as(usize, 0), embed_set.part(.parser).enabled.count());
    try std.testing.expect(embed_set.part(.sema).contains(.opencj_global_embed_api));

    // 手工构造的部分表即使写入了不影响该部分的 feature，contains 也返回 false。
    const unfiltered: PartTable = .{ .part = .parser, .enabled = default_set };
    try std.testing.expect(!unfiltered.contains(.rune_literal));
}

test "writeOutcomeMessage 成功时不写内容" {
    try expectOutcomeText(resolveList("hw/rune_literal"), "");
}

test "writeOutcomeMessage 非法引用文本" {
    try expectOutcomeText(resolveList(","), "invalid feature reference ''");
    try expectOutcomeText(resolveList("hw/ru ne"), "invalid feature reference 'hw/ru ne'");
}

test "writeFailure 未知 feature 文本" {
    try expectOutcomeText(
        resolveList("other/rune_literal"),
        "unknown feature 'other/rune_literal'",
    );
    try expectOutcomeText(resolveList("hw/unknown:1.0"), "unknown feature 'hw/unknown:1.0'");
    try expectFailureText(
        .{ .unknown = try FeatureRef.parse("hw/missing") },
        "unknown feature 'hw/missing'",
    );
}

test "writeFailure 版本不匹配文本" {
    try expectOutcomeText(resolveList("hw/effect"), "feature 'hw/effect' requires version '1.0'");
    try expectOutcomeText(
        resolveList("hw/rune_literal:1.0"),
        "feature 'hw/rune_literal' does not take a version",
    );
    try expectFailureText(
        .{
            .version_mismatch = .{
                .ref = try FeatureRef.parse("hw/rune_literal:2"),
                .expected = null,
            },
        },
        "feature 'hw/rune_literal' does not take a version",
    );
}

test "writeFailure 不匹配与未知文本" {
    try expectFailureText(
        .{ .version_mismatch = .{ .ref = try FeatureRef.parse("hw/effect"), .expected = "1.0" } },
        "feature 'hw/effect' requires version '1.0'",
    );
    try expectFailureText(
        .{ .unknown = try FeatureRef.parse("hw/missing") },
        "unknown feature 'hw/missing'",
    );
}
