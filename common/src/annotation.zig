// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 仓颉内置注解名称表、内置注解种类与启用条件。

const std = @import("std");
const features = @import("features.zig");

/// 仓颉内置注解名称表，由 `name_specs` 在编译期展开，顺序与绑定表一致。
///
/// 名称存在不代表该注解在当前 feature 总表下生效；判定是否为生效的内置注解必须使用
/// `isBuiltinAnnotationNameWithFeatures`。
pub const names: [name_specs.len][]const u8 = blk: {
    @setEvalBranchQuota(10000);
    var out: [name_specs.len][]const u8 = undefined;
    for (&name_specs, 0..) |*spec, index| out[index] = spec.name;
    break :blk out;
};

/// 内置注解的种类标识，枚举名是名称的蛇形小写形式。
pub const BuiltinAnnotation = enum {
    annotation,
    deprecated,
    when,
    frozen,
    intrinsic,
    attribute,
    const_safe,
    overflow_throwing,
    overflow_wrapping,
    overflow_saturating,
    c,
    calling_conv,
    fast_native,
    java,
    java_mirror,
    java_impl,
    java_has_default,
    objc,
    objc_mirror,
    objc_impl,
    objc_init,
    objc_optional,
    foreign_name,
    foreign_getter_name,
    foreign_setter_name,
    ensure_prepared_to_mock,
    non_product,
    no_heap_alloc,
    no_write_barrier,
    no_write_barrier_rec,
    no_stack_grow,
    system_stack,
};

/// 内置注解名称对应的种类与启用条件。
pub const NameSpec = struct {
    /// 注解名原文，与 `names` 中的写法逐字节一致。
    name: []const u8,
    /// 该名称对应的内置注解种类。
    kind: BuiltinAnnotation,
    /// 该注解生效必须启用的 feature；为 `null` 时无条件生效。
    required_feature: ?features.Feature = null,
};

/// 注解名到种类与启用条件的绑定表，顺序与 `names` 一致。
pub const name_specs = [_]NameSpec{
    .{ .name = "Annotation", .kind = .annotation },
    .{ .name = "Deprecated", .kind = .deprecated },
    .{ .name = "When", .kind = .when },
    .{ .name = "Frozen", .kind = .frozen },
    .{ .name = "Intrinsic", .kind = .intrinsic },
    .{ .name = "Attribute", .kind = .attribute },
    .{ .name = "ConstSafe", .kind = .const_safe },
    .{ .name = "OverflowThrowing", .kind = .overflow_throwing },
    .{ .name = "OverflowWrapping", .kind = .overflow_wrapping },
    .{ .name = "OverflowSaturating", .kind = .overflow_saturating },
    .{ .name = "C", .kind = .c },
    .{ .name = "CallingConv", .kind = .calling_conv },
    .{ .name = "FastNative", .kind = .fast_native },
    .{ .name = "Java", .kind = .java, .required_feature = .cjmp_java_1_0 },
    .{ .name = "JavaMirror", .kind = .java_mirror, .required_feature = .cjmp_java_1_0 },
    .{ .name = "JavaImpl", .kind = .java_impl, .required_feature = .cjmp_java_1_0 },
    .{ .name = "JavaHasDefault", .kind = .java_has_default, .required_feature = .cjmp_java_1_0 },
    .{ .name = "ObjC", .kind = .objc, .required_feature = .cjmp_objc_1_0 },
    .{ .name = "ObjCMirror", .kind = .objc_mirror, .required_feature = .cjmp_objc_1_0 },
    .{ .name = "ObjCImpl", .kind = .objc_impl, .required_feature = .cjmp_objc_1_0 },
    .{ .name = "ObjCInit", .kind = .objc_init, .required_feature = .cjmp_objc_1_0 },
    .{ .name = "ObjCOptional", .kind = .objc_optional, .required_feature = .cjmp_objc_1_0 },
    .{ .name = "ForeignName", .kind = .foreign_name },
    .{ .name = "ForeignGetterName", .kind = .foreign_getter_name },
    .{ .name = "ForeignSetterName", .kind = .foreign_setter_name },
    .{ .name = "EnsurePreparedToMock", .kind = .ensure_prepared_to_mock },
    .{ .name = "NonProduct", .kind = .non_product },
    .{ .name = "NoHeapAlloc", .kind = .no_heap_alloc, .required_feature = .cjcj_cffi_1_0 },
    .{ .name = "NoWriteBarrier", .kind = .no_write_barrier, .required_feature = .cjcj_cffi_1_0 },
    .{ .name = "NoWriteBarrierRec", .kind = .no_write_barrier_rec, .required_feature = .cjcj_cffi_1_0 },
    .{ .name = "NoStackGrow", .kind = .no_stack_grow, .required_feature = .cjcj_cffi_1_0 },
    .{ .name = "SystemStack", .kind = .system_stack, .required_feature = .cjcj_cffi_1_0 },
};

/// 由 `name_specs` 展开得到的键值对表，供 `StaticStringMap` 在编译期构建索引。
const name_entries: [name_specs.len]struct { []const u8, NameSpec } = blk: {
    var entries: [name_specs.len]struct { []const u8, NameSpec } = undefined;
    for (&name_specs, 0..) |*spec, i| entries[i] = .{ spec.name, spec.* };
    break :blk entries;
};

/// 内置注解名称的静态串表，提供 O(1) 判定。
const builtin_names = std.StaticStringMap(NameSpec).initComptime(name_entries);

comptime {
    // 枚举成员与绑定表项数的乘积超过默认分支配额。
    @setEvalBranchQuota(10000);
    // 每个枚举成员都必须有且只有一个绑定项，否则种类判定会与名称表脱节。
    for (std.enums.values(BuiltinAnnotation)) |kind| {
        var found: usize = 0;
        for (&name_specs) |*spec| {
            if (spec.kind == kind) found += 1;
        }
        if (found != 1) @compileError("内置注解绑定表必须为每个种类提供唯一的绑定项");
    }
}

/// 判定给定标识符文本是否为仓颉内置注解名称，不考虑 feature 启用状态。
///
/// 解析与降低阶段必须改用 `isBuiltinAnnotationNameWithFeatures`，否则会误把未启用 feature 的
/// 注解识别为内置注解。
pub inline fn isBuiltinAnnotationName(name: []const u8) bool {
    return builtin_names.has(name);
}

/// 判定给定标识符文本在 feature 总表 `set` 下是否为生效的内置注解名称。
///
/// 需要 feature 的注解（Java/ObjC 互操作组）在对应 feature 未启用时不算内置注解，
/// 因而按自定义注解或宏处理。
pub inline fn isBuiltinAnnotationNameWithFeatures(name: []const u8, set: features.FeatureSet) bool {
    const spec = builtin_names.get(name) orelse return false;
    const required = spec.required_feature orelse return true;
    return set.contains(required);
}

/// 返回内置注解名称 `name` 对应的种类；不是内置注解名称时返回 `null`。
///
/// 只做名称映射，不检查 feature 启用状态；调用方须先用 `isBuiltinAnnotationNameWithFeatures` 过滤。
pub inline fn kindOf(name: []const u8) ?BuiltinAnnotation {
    const spec = builtin_names.get(name) orelse return null;
    return spec.kind;
}

/// 返回内置注解名称 `name` 生效必须启用的 feature；非内置注解名称与无条件注解均返回 `null`。
pub inline fn requiredFeature(name: []const u8) ?features.Feature {
    const spec = builtin_names.get(name) orelse return null;
    return spec.required_feature;
}

/// 测试辅助：用内置注册表解析外部启用表文本，列表非法或校验失败时终止测试。
fn expectFeatureSet(text: []const u8) !features.FeatureSet {
    return features.resolveListOrError(text) catch error.UnexpectedFeatureOutcome;
}

test "内置注解名称判定" {
    try std.testing.expect(isBuiltinAnnotationName("When"));
    try std.testing.expect(isBuiltinAnnotationName("ObjC"));
    try std.testing.expect(!isBuiltinAnnotationName("when"));
    try std.testing.expect(!isBuiltinAnnotationName("When2"));
    try std.testing.expect(!isBuiltinAnnotationName(""));
    try std.testing.expect(!isBuiltinAnnotationName("自定义注解"));
}

test "默认总表下 Java 与 ObjC 组不算内置注解" {
    const set = features.default_set;
    const gated = [_][]const u8{
        "Java",         "JavaMirror", "JavaImpl", "JavaHasDefault",
        "ObjC",         "ObjCMirror", "ObjCImpl", "ObjCInit",
        "ObjCOptional",
    };
    for (gated) |name| {
        try std.testing.expect(hasName(name));
        try std.testing.expect(!isBuiltinAnnotationNameWithFeatures(name, set));
    }

    // 无条件注解与 ForeignName 组不受 feature 影响。
    const ungated = [_][]const u8{
        "When",                 "Deprecated",        "C",
        "ForeignName",          "ForeignGetterName", "ForeignSetterName",
        "EnsurePreparedToMock", "NonProduct",
    };
    for (ungated) |name| {
        try std.testing.expect(isBuiltinAnnotationNameWithFeatures(name, set));
    }
}

test "启用 cjmp/java:1.0 只让 Java 组生效" {
    const set = try expectFeatureSet("cjmp/java:1.0");
    const java_group = [_][]const u8{ "Java", "JavaMirror", "JavaImpl", "JavaHasDefault" };
    for (java_group) |name| {
        try std.testing.expect(isBuiltinAnnotationNameWithFeatures(name, set));
    }
    const objc_group = [_][]const u8{ "ObjC", "ObjCMirror", "ObjCImpl", "ObjCInit", "ObjCOptional" };
    for (objc_group) |name| {
        try std.testing.expect(!isBuiltinAnnotationNameWithFeatures(name, set));
    }
}

test "启用 cjmp/objc:1.0 只让 ObjC 组生效" {
    const set = try expectFeatureSet("cjmp/objc:1.0");
    const objc_group = [_][]const u8{ "ObjC", "ObjCMirror", "ObjCImpl", "ObjCInit", "ObjCOptional" };
    for (objc_group) |name| {
        try std.testing.expect(isBuiltinAnnotationNameWithFeatures(name, set));
    }
    const java_group = [_][]const u8{ "Java", "JavaMirror", "JavaImpl", "JavaHasDefault" };
    for (java_group) |name| {
        try std.testing.expect(!isBuiltinAnnotationNameWithFeatures(name, set));
    }
}

test "opencj/global_embed_api 不影响内置注解判定" {
    const set = try expectFeatureSet("opencj/global_embed_api");
    try std.testing.expect(!isBuiltinAnnotationNameWithFeatures("Java", set));
    try std.testing.expect(!isBuiltinAnnotationNameWithFeatures("ObjC", set));
    try std.testing.expect(isBuiltinAnnotationNameWithFeatures("When", set));
}

test "cjcj 方言注解只由 cjcj/cffi:1.0 门控" {
    const dialect = [_][]const u8{
        "NoHeapAlloc",
        "NoWriteBarrier",
        "NoWriteBarrierRec",
        "NoStackGrow",
        "SystemStack",
    };
    for (dialect) |name| {
        try std.testing.expect(hasName(name));
        try std.testing.expect(!isBuiltinAnnotationNameWithFeatures(name, features.default_set));
    }

    const set = try expectFeatureSet("cjcj/cffi:1.0");
    for (dialect) |name| {
        try std.testing.expect(isBuiltinAnnotationNameWithFeatures(name, set));
        try std.testing.expectEqual(features.Feature.cjcj_cffi_1_0, requiredFeature(name).?);
    }

    // 只启用方言组：其他注解组与无条件注解的判定不受影响。
    try std.testing.expect(!isBuiltinAnnotationNameWithFeatures("Java", set));
    try std.testing.expect(!isBuiltinAnnotationNameWithFeatures("ObjC", set));
    try std.testing.expect(isBuiltinAnnotationNameWithFeatures("When", set));
    try std.testing.expectEqual(BuiltinAnnotation.no_heap_alloc, kindOf("NoHeapAlloc").?);
    try std.testing.expectEqual(BuiltinAnnotation.no_write_barrier_rec, kindOf("NoWriteBarrierRec").?);
    try std.testing.expectEqual(BuiltinAnnotation.system_stack, kindOf("SystemStack").?);
}

test "kindOf 与 requiredFeature 覆盖名称、feature 与未知名称" {
    try std.testing.expectEqual(BuiltinAnnotation.java, kindOf("Java").?);
    try std.testing.expectEqual(BuiltinAnnotation.java_mirror, kindOf("JavaMirror").?);
    try std.testing.expectEqual(BuiltinAnnotation.objc_optional, kindOf("ObjCOptional").?);
    try std.testing.expectEqual(BuiltinAnnotation.foreign_name, kindOf("ForeignName").?);
    try std.testing.expectEqual(BuiltinAnnotation.overflow_saturating, kindOf("OverflowSaturating").?);
    try std.testing.expectEqual(@as(?BuiltinAnnotation, null), kindOf("Unknown"));
    try std.testing.expectEqual(@as(?BuiltinAnnotation, null), kindOf(""));

    try std.testing.expectEqual(features.Feature.cjmp_java_1_0, requiredFeature("Java").?);
    try std.testing.expectEqual(features.Feature.cjmp_java_1_0, requiredFeature("JavaHasDefault").?);
    try std.testing.expectEqual(features.Feature.cjmp_objc_1_0, requiredFeature("ObjC").?);
    try std.testing.expectEqual(features.Feature.cjmp_objc_1_0, requiredFeature("ObjCInit").?);
    try std.testing.expectEqual(@as(?features.Feature, null), requiredFeature("ForeignName"));
    try std.testing.expectEqual(@as(?features.Feature, null), requiredFeature("Unknown"));
}

/// 测试辅助：判定文本是否出现在 `names` 表中。
fn hasName(name: []const u8) bool {
    for (names) |entry| {
        if (std.mem.eql(u8, entry, name)) return true;
    }
    return false;
}
