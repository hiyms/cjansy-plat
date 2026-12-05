// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 内置注解描述表：为 `common.annotation.BuiltinAnnotation` 的每个成员登记名称、可修饰位置、
//! 实参规则、重复策略、模块范围与生效阶段，供解析、名称解析与检查器共用同一份事实。
//!
//! 本模块只做描述与纯函数查询，不读取 HIR、不产生诊断，也不决定 feature 过滤；调用方先用
//! `common.annotation.isBuiltinAnnotationNameWithFeatures` 过滤名称，再用 `allows`、
//! `acceptsArgCount`、`firstDuplicate` 做位置与参数检查。

const std = @import("std");
const common = @import("common");

/// 内置注解种类；重新导出 `common.annotation.BuiltinAnnotation`，避免 `common` 依赖 `analysis`。
pub const BuiltinAnnotation = common.annotation.BuiltinAnnotation;

/// 内置注解可修饰的位置。
///
/// `type_decl` 是未细分的类型声明位置，具体类型声明另有 `struct_decl`、`class_decl`、
/// `enum_decl`、`interface_decl` 与 `type_alias`；`main_func` 单独登记，因为 `main`
/// 只允许 `@When`、`@Overflow*` 与 `@C`。
pub const Target = enum {
    /// `import` 声明。
    import_decl,
    /// `features` 指令。
    features_directive,
    /// 顶层函数。
    global_func,
    /// 类型成员函数。
    member_func,
    /// 局部函数。
    local_func,
    /// Lambda 表达式。
    lambda,
    /// 顶层变量。
    global_var,
    /// 局部变量。
    local_var,
    /// 类型成员变量。
    member_var,
    /// 类型成员属性。
    member_prop,
    /// 未细分的类型声明。
    type_decl,
    /// `struct` 声明。
    struct_decl,
    /// `class` 声明。
    class_decl,
    /// `enum` 声明。
    enum_decl,
    /// `interface` 声明。
    interface_decl,
    /// 枚举构造器。
    enum_constructor,
    /// 类型别名声明。
    type_alias,
    /// `extend` 声明。
    extend_decl,
    /// 宏定义。
    macro_def,
    /// 函数或构造器形参。
    param,
    /// 构造器。
    ctor,
    /// `foreign` 块。
    foreign_block,
    /// `foreign` 函数。
    foreign_func,
    /// `main` 函数。
    main_func,
};

/// 位置位集合；复用 `std.EnumSet` 提供的 `contains`、`insert` 与 `empty`。
pub const TargetMask = std.EnumSet(Target);

/// 由位置切片构造位集合。
///
/// 返回值为纯值类型，不含指针，调用者无需释放。
pub fn targets(list: []const Target) TargetMask {
    return TargetMask.initMany(list);
}

/// 内置注解的实参规则。
pub const ArgRule = union(enum) {
    /// 不接收实参。
    none,
    /// `@When` 的条件表达式。
    when_condition,
    /// `@Attribute` 的属性列表，元素为标识符或字符串字面量。
    attribute_list,
    /// `@Overflow*` 的可选策略标识符，省略时取注解对应的默认策略。
    overflow_strategy,
    /// `@Deprecated` 的 `message`、`since`、`strict` 参数。
    deprecated_args,
    /// `@Annotation` 的可选命名参数 `target`。
    annotation_target,
    /// `@CallingConv` 的调用约定标识符。
    calling_conv,
    /// `@C` 的 C 布局实参（`align` 与 `packed`，仅 `cjcj/cffi:1.0` 启用时生效）。
    ///
    /// 仅建模个数上限；命名参数形态与取值由调用方按 HIR 实参校验。
    c_layout,
    /// `@EnsurePreparedToMock` 修饰 Lambda 时的特殊检查规则。
    lambda,
    /// 未建模的实参形态，只做个数与重复检查。
    any,
};

/// 同一位置上同名内置注解重复出现时的处理策略。
pub const DuplicatePolicy = enum {
    /// 重复出现按错误报告。
    reject,
    /// 重复出现允许。
    allow,
};

/// 内置注解允许出现的模块范围。
pub const ModuleScope = enum {
    /// 任意模块。
    any,
    /// 仅 `std` 模块。
    std_only,
};

/// 内置注解生效并被校验的流水线阶段；`lint` 对应 `common.diagnostic.Source.linter`。
pub const Phase = enum {
    /// 解析阶段。
    parse,
    /// 名称解析阶段。
    resolve,
    /// 类型检查阶段。
    typeck,
    /// Linter 阶段。
    lint,
};

/// 单个内置注解的描述项。
pub const Spec = struct {
    /// 注解种类。
    kind: BuiltinAnnotation,
    /// 注解名原文，与 `common.annotation.names` 逐字节一致。
    name: []const u8,
    /// 允许修饰的位置集合。
    targets: TargetMask,
    /// 实参规则。
    args: ArgRule,
    /// 同一位置同名重复出现时的策略。
    duplicate: DuplicatePolicy,
    /// 允许出现的模块范围。
    module_scope: ModuleScope = .any,
    /// 生效并被校验的阶段；当前仅登记，尚无调度器读取。
    phase: Phase,
};

/// 类型声明位置集合，含未细分的 `type_decl`。
const type_decl_targets = targets(&.{
    .type_decl,
    .struct_decl,
    .class_decl,
    .enum_decl,
    .interface_decl,
    .type_alias,
});

/// 普通声明位置集合；不含 `main`、`import`、`features` 指令、`foreign` 块与形参。
const declaration_targets = targets(&.{
    .global_func,
    .member_func,
    .local_func,
    .global_var,
    .local_var,
    .member_var,
    .member_prop,
    .enum_constructor,
    .extend_decl,
    .macro_def,
    .ctor,
    .foreign_func,
}).unionWith(type_decl_targets);

/// `@When` 的位置集合：`import`、除 `package` 外的全部声明、局部声明与函数或构造器形参。
const when_targets = declaration_targets.unionWith(targets(&.{
    .import_decl,
    .param,
    .foreign_block,
    .main_func,
}));

/// `@Overflow*` 的位置集合：函数与 Lambda，`main` 亦允许。
const overflow_targets = targets(&.{
    .global_func,
    .member_func,
    .local_func,
    .ctor,
    .lambda,
    .main_func,
});

/// `@Frozen` 的位置集合：除局部函数外的函数与成员属性。
const frozen_targets = targets(&.{
    .global_func,
    .member_func,
    .ctor,
    .foreign_func,
    .member_prop,
});

/// CJMP 互操作组的位置集合：类型声明、成员声明与互操作相关声明。
///
/// 互操作语义尚未进入分析模型，因此本集合只按声明位置粗分，不区分具体标记。
const interop_targets = type_decl_targets.unionWith(targets(&.{
    .global_func,
    .member_func,
    .ctor,
    .member_var,
    .member_prop,
    .enum_constructor,
    .foreign_func,
    .param,
}));

/// 全部内置注解的描述表，顺序与 `common.annotation.names`、`common.annotation.name_specs` 一致。
pub const specs = [_]Spec{
    .{
        .kind = .annotation,
        .name = "Annotation",
        .targets = targets(&.{ .class_decl, .type_decl }),
        .args = .annotation_target,
        .duplicate = .reject,
        .phase = .resolve,
    },
    .{
        .kind = .deprecated,
        .name = "Deprecated",
        .targets = declaration_targets.unionWith(targets(&.{.param})),
        .args = .deprecated_args,
        .duplicate = .reject,
        .phase = .resolve,
    },
    .{
        .kind = .when,
        .name = "When",
        .targets = when_targets,
        .args = .when_condition,
        .duplicate = .reject,
        .phase = .parse,
    },
    .{
        .kind = .frozen,
        .name = "Frozen",
        .targets = frozen_targets,
        .args = .none,
        .duplicate = .reject,
        .phase = .lint,
    },
    .{
        .kind = .intrinsic,
        .name = "Intrinsic",
        .targets = targets(&.{.global_func}),
        .args = .none,
        .duplicate = .reject,
        .phase = .typeck,
    },
    .{
        .kind = .attribute,
        .name = "Attribute",
        .targets = declaration_targets,
        .args = .attribute_list,
        .duplicate = .reject,
        .phase = .parse,
    },
    .{
        .kind = .const_safe,
        .name = "ConstSafe",
        .targets = declaration_targets,
        .args = .none,
        .duplicate = .reject,
        .module_scope = .std_only,
        .phase = .typeck,
    },
    .{
        .kind = .overflow_throwing,
        .name = "OverflowThrowing",
        .targets = overflow_targets,
        .args = .overflow_strategy,
        .duplicate = .reject,
        .phase = .typeck,
    },
    .{
        .kind = .overflow_wrapping,
        .name = "OverflowWrapping",
        .targets = overflow_targets,
        .args = .overflow_strategy,
        .duplicate = .reject,
        .phase = .typeck,
    },
    .{
        .kind = .overflow_saturating,
        .name = "OverflowSaturating",
        .targets = overflow_targets,
        .args = .overflow_strategy,
        .duplicate = .reject,
        .phase = .typeck,
    },
    .{
        .kind = .c,
        .name = "C",
        .targets = targets(&.{ .global_func, .foreign_block, .foreign_func, .struct_decl, .main_func }),
        .args = .c_layout,
        .duplicate = .reject,
        .phase = .typeck,
    },
    .{
        .kind = .calling_conv,
        .name = "CallingConv",
        .targets = targets(&.{ .foreign_block, .foreign_func, .global_func }),
        .args = .calling_conv,
        .duplicate = .reject,
        .phase = .typeck,
    },
    .{
        .kind = .fast_native,
        .name = "FastNative",
        .targets = targets(&.{.foreign_func}),
        .args = .none,
        .duplicate = .reject,
        .phase = .typeck,
    },
    .{
        .kind = .java,
        .name = "Java",
        .targets = interop_targets,
        .args = .any,
        .duplicate = .reject,
        .phase = .typeck,
    },
    .{
        .kind = .java_mirror,
        .name = "JavaMirror",
        .targets = interop_targets,
        .args = .any,
        .duplicate = .reject,
        .phase = .typeck,
    },
    .{
        .kind = .java_impl,
        .name = "JavaImpl",
        .targets = interop_targets,
        .args = .any,
        .duplicate = .reject,
        .phase = .typeck,
    },
    .{
        .kind = .java_has_default,
        .name = "JavaHasDefault",
        .targets = interop_targets,
        .args = .any,
        .duplicate = .reject,
        .phase = .typeck,
    },
    .{
        .kind = .objc,
        .name = "ObjC",
        .targets = interop_targets,
        .args = .any,
        .duplicate = .reject,
        .phase = .typeck,
    },
    .{
        .kind = .objc_mirror,
        .name = "ObjCMirror",
        .targets = interop_targets,
        .args = .any,
        .duplicate = .reject,
        .phase = .typeck,
    },
    .{
        .kind = .objc_impl,
        .name = "ObjCImpl",
        .targets = interop_targets,
        .args = .any,
        .duplicate = .reject,
        .phase = .typeck,
    },
    .{
        .kind = .objc_init,
        .name = "ObjCInit",
        .targets = interop_targets,
        .args = .any,
        .duplicate = .reject,
        .phase = .typeck,
    },
    .{
        .kind = .objc_optional,
        .name = "ObjCOptional",
        .targets = interop_targets,
        .args = .any,
        .duplicate = .reject,
        .phase = .typeck,
    },
    .{
        .kind = .foreign_name,
        .name = "ForeignName",
        .targets = interop_targets,
        .args = .any,
        .duplicate = .reject,
        .phase = .typeck,
    },
    .{
        .kind = .foreign_getter_name,
        .name = "ForeignGetterName",
        .targets = interop_targets,
        .args = .any,
        .duplicate = .reject,
        .phase = .typeck,
    },
    .{
        .kind = .foreign_setter_name,
        .name = "ForeignSetterName",
        .targets = interop_targets,
        .args = .any,
        .duplicate = .reject,
        .phase = .typeck,
    },
    .{
        .kind = .ensure_prepared_to_mock,
        .name = "EnsurePreparedToMock",
        .targets = targets(&.{.lambda}),
        .args = .lambda,
        .duplicate = .reject,
        .phase = .typeck,
    },
    .{
        .kind = .non_product,
        .name = "NonProduct",
        .targets = targets(&.{.features_directive}),
        .args = .none,
        .duplicate = .reject,
        .phase = .parse,
    },
    // cjcj 方言注解（`cjcj/cffi:1.0`）：按用户要求暂不校验修饰对象，目标集合取全部位置。
    .{
        .kind = .no_heap_alloc,
        .name = "NoHeapAlloc",
        .targets = TargetMask.full,
        .args = .none,
        .duplicate = .reject,
        .phase = .typeck,
    },
    .{
        .kind = .no_write_barrier,
        .name = "NoWriteBarrier",
        .targets = TargetMask.full,
        .args = .none,
        .duplicate = .reject,
        .phase = .typeck,
    },
    .{
        .kind = .no_write_barrier_rec,
        .name = "NoWriteBarrierRec",
        .targets = TargetMask.full,
        .args = .none,
        .duplicate = .reject,
        .phase = .typeck,
    },
    .{
        .kind = .no_stack_grow,
        .name = "NoStackGrow",
        .targets = TargetMask.full,
        .args = .none,
        .duplicate = .reject,
        .phase = .typeck,
    },
    .{
        .kind = .system_stack,
        .name = "SystemStack",
        .targets = TargetMask.full,
        .args = .none,
        .duplicate = .reject,
        .phase = .typeck,
    },
};

/// `BuiltinAnnotation` 到 `specs` 下标的编译期索引，下标为枚举值。
const spec_index: [std.enums.values(BuiltinAnnotation).len]usize = blk: {
    // 枚举成员与描述表项数的乘积超过默认分支配额。
    @setEvalBranchQuota(10000);
    var index: [std.enums.values(BuiltinAnnotation).len]usize = undefined;
    for (std.enums.values(BuiltinAnnotation)) |kind| {
        var found: ?usize = null;
        for (specs, 0..) |spec, spec_offset| {
            if (spec.kind != kind) continue;
            if (found != null) @compileError("内置注解描述表必须为每个种类提供唯一的描述项");
            found = spec_offset;
        }
        index[@backingInt(kind)] = found orelse @compileError("内置注解描述表缺少某个种类的描述项");
    }
    break :blk index;
};

/// 注解名到 `specs` 下标的静态串表，供 O(1) 名称查找。
const name_index = blk: {
    var entries: [specs.len]struct { []const u8, usize } = undefined;
    for (specs, 0..) |spec, spec_offset| entries[spec_offset] = .{ spec.name, spec_offset };
    break :blk std.StaticStringMap(usize).initComptime(entries);
};

comptime {
    // 描述表与 common 侧两张表逐项比对，表项数量的乘积超过默认分支配额。
    @setEvalBranchQuota(10000);
    if (specs.len != common.annotation.names.len) {
        @compileError("内置注解描述表长度必须与 common.annotation.names 一致");
    }
    // 描述表与 common 侧两张表逐项同名同序同种类，两边不会出现漂移。
    for (specs, 0..) |spec, spec_offset| {
        const binding = common.annotation.name_specs[spec_offset];
        if (!std.mem.eql(u8, spec.name, binding.name)) {
            @compileError("内置注解描述表名称必须与 common.annotation.name_specs 逐项同名同序");
        }
        if (!std.mem.eql(u8, spec.name, common.annotation.names[spec_offset])) {
            @compileError("内置注解描述表名称必须与 common.annotation.names 逐项同名同序");
        }
        if (spec.kind != binding.kind) {
            @compileError("内置注解描述表种类必须与 common.annotation.name_specs 一致");
        }
        if (spec.targets.count() == 0) {
            @compileError("内置注解描述项必须至少允许一个位置");
        }
    }
}

/// 返回内置注解 `kind` 的描述项。
///
/// 指针内存约定：返回的指针借用自模块级常量 `specs`，始终有效且调用者不得释放。
pub inline fn specOf(kind: BuiltinAnnotation) *const Spec {
    return &specs[spec_index[@backingInt(kind)]];
}

/// 返回注解名 `name` 对应的描述项；不是内置注解名称时返回 `null`。
///
/// 本函数只做名称映射，不检查 feature 启用状态；调用方须先用
/// `common.annotation.isBuiltinAnnotationNameWithFeatures` 过滤。
///
/// 指针内存约定：返回的指针借用自模块级常量 `specs`，始终有效且调用者不得释放。
pub fn findByName(name: []const u8) ?*const Spec {
    const spec_offset = name_index.get(name) orelse return null;
    return &specs[spec_offset];
}

/// 判定 `spec` 允许修饰位置 `target`。
pub inline fn allows(spec: *const Spec, target: Target) bool {
    return spec.targets.contains(target);
}

/// 返回同一位置上首个重复出现且重复策略为 `reject` 的内置注解种类；无冲突时返回 `null`。
///
/// 不同名称的 `@Overflow*` 属于不同种类，同时出现不算重复；只有同名重复才返回种类。
pub fn firstDuplicate(kinds: []const BuiltinAnnotation) ?BuiltinAnnotation {
    var seen: std.EnumSet(BuiltinAnnotation) = .empty;
    for (kinds) |kind| {
        if (specOf(kind).duplicate == .allow) continue;
        if (seen.contains(kind)) return kind;
        seen.insert(kind);
    }
    return null;
}

/// 实参个数要求；`max` 为 `null` 表示不限制上限。
const ArgArity = struct {
    /// 允许的最少实参个数。
    min: usize = 0,
    /// 允许的最多实参个数；`null` 表示不限制。
    max: ?usize = null,
};

/// 返回实参规则 `rule` 对实参个数的要求。
///
/// 只按个数建模；标识符、字符串、布尔字面量等形态检查需要 HIR 实参，由调用方完成。
fn argArity(rule: ArgRule) ArgArity {
    return switch (rule) {
        .none, .lambda => .{ .max = 0 },
        .when_condition, .calling_conv => .{ .min = 1, .max = 1 },
        .annotation_target, .overflow_strategy => .{ .max = 1 },
        .c_layout => .{ .max = 2 },
        .deprecated_args => .{ .max = 3 },
        .attribute_list => .{ .min = 1 },
        .any => .{},
    };
}

/// 判定实参规则 `rule` 是否接受 `arg_count` 个实参。
pub fn acceptsArgCount(rule: ArgRule, arg_count: usize) bool {
    const arity = argArity(rule);
    if (arg_count < arity.min) return false;
    const max = arity.max orelse return true;
    return arg_count <= max;
}

test "描述表覆盖全部内置注解且与 common 侧名称表一致" {
    try std.testing.expectEqual(common.annotation.name_specs.len, specs.len);
    for (std.enums.values(BuiltinAnnotation)) |kind| {
        const spec = specOf(kind);
        try std.testing.expectEqual(kind, spec.kind);
        try std.testing.expectEqual(@as(?BuiltinAnnotation, kind), common.annotation.kindOf(spec.name));
        try std.testing.expect(spec.targets.count() > 0);
        try std.testing.expectEqual(@as(?*const Spec, spec), findByName(spec.name));
    }
    for (common.annotation.names, 0..) |name, name_offset| {
        try std.testing.expectEqualStrings(name, specs[name_offset].name);
        try std.testing.expectEqual(common.annotation.kindOf(name).?, specs[name_offset].kind);
    }
    try std.testing.expectEqual(@as(?*const Spec, null), findByName("Unknown"));
    try std.testing.expectEqual(@as(?*const Spec, null), findByName("when"));
    try std.testing.expectEqual(@as(?*const Spec, null), findByName(""));
}

test "内置注解的启用条件由 common.annotation.name_specs 唯一决定" {
    for (common.annotation.name_specs) |binding| {
        const spec = findByName(binding.name).?;
        try std.testing.expectEqual(binding.required_feature, common.annotation.requiredFeature(spec.name));
    }
    try std.testing.expectEqual(common.features.Feature.cjmp_java_1_0, common.annotation.requiredFeature("Java").?);
    try std.testing.expectEqual(common.features.Feature.cjmp_java_1_0, common.annotation.requiredFeature("JavaHasDefault").?);
    try std.testing.expectEqual(common.features.Feature.cjmp_objc_1_0, common.annotation.requiredFeature("ObjCOptional").?);
    try std.testing.expectEqual(@as(?common.features.Feature, null), common.annotation.requiredFeature("ForeignName"));
    try std.testing.expectEqual(@as(?common.features.Feature, null), common.annotation.requiredFeature("When"));
}

test "@ConstSafe 只在 std 模块生效且不接收实参" {
    const spec = specOf(.const_safe);
    try std.testing.expectEqual(ModuleScope.std_only, spec.module_scope);
    try std.testing.expect(std.meta.activeTag(spec.args) == .none);
    try std.testing.expect(allows(spec, .global_func));
    try std.testing.expect(allows(spec, .struct_decl));
    try std.testing.expect(allows(spec, .local_var));
    try std.testing.expect(!allows(spec, .main_func));
    try std.testing.expect(!allows(spec, .param));
    try std.testing.expect(!acceptsArgCount(spec.args, 1));

    // 其余内置注解对所有模块生效。
    for (std.enums.values(BuiltinAnnotation)) |kind| {
        if (kind == .const_safe) continue;
        try std.testing.expectEqual(ModuleScope.any, specOf(kind).module_scope);
    }
}

test "@When 覆盖 import、声明与形参，不含 features 指令与 Lambda" {
    const spec = specOf(.when);
    try std.testing.expect(std.meta.activeTag(spec.args) == .when_condition);
    const accepted = [_]Target{
        .import_decl,
        .global_func,
        .member_func,
        .local_func,
        .global_var,
        .local_var,
        .member_var,
        .member_prop,
        .type_decl,
        .struct_decl,
        .class_decl,
        .enum_decl,
        .interface_decl,
        .enum_constructor,
        .type_alias,
        .extend_decl,
        .macro_def,
        .param,
        .ctor,
        .foreign_block,
        .foreign_func,
        .main_func,
    };
    for (accepted) |target| {
        try std.testing.expect(allows(spec, target));
    }
    const rejected = [_]Target{ .features_directive, .lambda };
    for (rejected) |target| {
        try std.testing.expect(!allows(spec, target));
    }
    try std.testing.expect(!acceptsArgCount(spec.args, 0));
    try std.testing.expect(acceptsArgCount(spec.args, 1));
    try std.testing.expect(!acceptsArgCount(spec.args, 2));
}

test "@C 修饰顶层函数、foreign 函数、foreign 块与 struct，不含类与变量" {
    const spec = specOf(.c);
    try std.testing.expect(std.meta.activeTag(spec.args) == .c_layout);
    try std.testing.expect(allows(spec, .global_func));
    try std.testing.expect(allows(spec, .struct_decl));
    try std.testing.expect(allows(spec, .foreign_block));
    try std.testing.expect(allows(spec, .foreign_func));
    try std.testing.expect(!allows(spec, .class_decl));
    try std.testing.expect(!allows(spec, .global_var));
    // 启用 `cjcj/cffi:1.0` 时最多两个布局实参；未启用时调用方把规则降为 `.none`。
    try std.testing.expect(acceptsArgCount(spec.args, 0));
    try std.testing.expect(acceptsArgCount(spec.args, 2));
    try std.testing.expect(!acceptsArgCount(spec.args, 3));
}

test "cjcj 方言注解不接收实参且不校验修饰对象" {
    const dialect = [_]BuiltinAnnotation{
        .no_heap_alloc,
        .no_write_barrier,
        .no_write_barrier_rec,
        .no_stack_grow,
        .system_stack,
    };
    for (dialect) |kind| {
        const spec = specOf(kind);
        try std.testing.expect(std.meta.activeTag(spec.args) == .none);
        try std.testing.expect(acceptsArgCount(spec.args, 0));
        try std.testing.expect(!acceptsArgCount(spec.args, 1));
        try std.testing.expectEqual(common.features.Feature.cjcj_cffi_1_0, common.annotation.requiredFeature(spec.name).?);
        // 暂不校验修饰对象：全部位置放行。
        try std.testing.expectEqual(TargetMask.full.count(), spec.targets.count());
        for (std.enums.values(Target)) |target| {
            try std.testing.expect(allows(spec, target));
        }
    }
}

test "@Annotation 只修饰类与类型声明且 target 参数可省略" {
    const spec = specOf(.annotation);
    try std.testing.expect(std.meta.activeTag(spec.args) == .annotation_target);
    try std.testing.expect(allows(spec, .class_decl));
    try std.testing.expect(allows(spec, .type_decl));
    try std.testing.expect(!allows(spec, .struct_decl));
    try std.testing.expect(!allows(spec, .interface_decl));
    try std.testing.expect(!allows(spec, .global_func));
    try std.testing.expect(!allows(spec, .member_func));
    try std.testing.expect(!allows(spec, .param));
    try std.testing.expect(acceptsArgCount(spec.args, 0));
    try std.testing.expect(acceptsArgCount(spec.args, 1));
    try std.testing.expect(!acceptsArgCount(spec.args, 2));
}

test "@Overflow 组同名重复报告错误且不同名称可共存" {
    const overflow_group = [_]BuiltinAnnotation{ .overflow_throwing, .overflow_wrapping, .overflow_saturating };
    for (overflow_group) |kind| {
        const spec = specOf(kind);
        try std.testing.expectEqual(DuplicatePolicy.reject, spec.duplicate);
        try std.testing.expect(std.meta.activeTag(spec.args) == .overflow_strategy);
        try std.testing.expect(acceptsArgCount(spec.args, 0));
        try std.testing.expect(acceptsArgCount(spec.args, 1));
        try std.testing.expect(!acceptsArgCount(spec.args, 2));
        try std.testing.expect(allows(spec, .global_func));
        try std.testing.expect(allows(spec, .member_func));
        try std.testing.expect(allows(spec, .local_func));
        try std.testing.expect(allows(spec, .lambda));
        try std.testing.expect(allows(spec, .ctor));
        try std.testing.expect(allows(spec, .main_func));
        try std.testing.expect(!allows(spec, .struct_decl));
        try std.testing.expect(!allows(spec, .member_prop));
    }
    try std.testing.expectEqual(
        @as(?BuiltinAnnotation, null),
        firstDuplicate(&.{ .overflow_throwing, .overflow_wrapping, .overflow_saturating }),
    );
    try std.testing.expectEqual(
        BuiltinAnnotation.overflow_wrapping,
        firstDuplicate(&.{ .overflow_throwing, .overflow_wrapping, .overflow_wrapping }).?,
    );
}

test "同一位置重复出现按种类报告" {
    try std.testing.expectEqual(@as(?BuiltinAnnotation, null), firstDuplicate(&.{}));
    try std.testing.expectEqual(@as(?BuiltinAnnotation, null), firstDuplicate(&.{.frozen}));
    try std.testing.expectEqual(
        BuiltinAnnotation.deprecated,
        firstDuplicate(&.{ .frozen, .deprecated, .when, .deprecated }).?,
    );
}

test "main 只接受 @When、@Overflow*、@C 与 cjcj 方言注解" {
    for (std.enums.values(BuiltinAnnotation)) |kind| {
        const expected = switch (kind) {
            .when, .overflow_throwing, .overflow_wrapping, .overflow_saturating, .c => true,
            // cjcj 方言注解暂不校验修饰对象，因此 `main` 也在目标集合内。
            .no_heap_alloc, .no_write_barrier, .no_write_barrier_rec, .no_stack_grow, .system_stack => true,
            else => false,
        };
        try std.testing.expectEqual(expected, allows(specOf(kind), .main_func));
    }
}

test "未建模实参形态的注解不做个数上限检查" {
    try std.testing.expect(acceptsArgCount(.any, 0));
    try std.testing.expect(acceptsArgCount(.any, 7));
    try std.testing.expect(!acceptsArgCount(.lambda, 1));
    try std.testing.expect(acceptsArgCount(.attribute_list, 2));
    try std.testing.expect(!acceptsArgCount(.attribute_list, 0));
    try std.testing.expect(acceptsArgCount(.deprecated_args, 3));
    try std.testing.expect(!acceptsArgCount(.deprecated_args, 4));
}
