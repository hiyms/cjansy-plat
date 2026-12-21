// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 声明形态规则检查。
//!
//! 仅依赖单个文件的 HIR 与编译配置，覆盖形参顺序、主构造器唯一性、静态初始化器无形参、
//! 函数体必需、`main` 签名、属性访问器完整性与重复、枚举构造器唯一性、`const` 与顶层变量
//! 初始化、`where` 子句位置、通配符成员名、`This` 类型位置、构造器默认值限制与模块包头一致性。

const std = @import("std");
const common = @import("common");
const emitter = @import("../diag/Emitter.zig");
const rules = @import("Rules.zig");

const Modifier = common.Modifier;
const DeclScope = rules.DeclScope;

/// 判断修饰符列表中是否包含指定修饰符。
pub inline fn hasModifier(mods: []const Modifier, target: Modifier) bool {
    for (mods) |m| {
        if (m == target) return true;
    }
    return false;
}

/// 判断注解列表中是否包含指定单段内置注解名。
pub inline fn hasAnnotation(annos: []const common.Annotation, name: []const u8) bool {
    for (annos) |a| {
        if (a.path.len == 1 and std.mem.eql(u8, a.path[0].text, name)) return true;
    }
    return false;
}

/// 检查形参列表顺序、变长参数、命名/默认参数位置与抽象函数默认形参规则。
///
/// 指针内存约定：`out` 与 `alloc` 由调用方传入，诊断文本分配在 `alloc` 中。
pub fn checkParamList(
    alloc: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(common.Diagnostic),
    file: common.FileId,
    owner_range: common.TextRange,
    params: []const common.Param,
    is_variadic: bool,
    is_primary_ctor: bool,
    is_foreign: bool,
    forbid_default: bool,
) std.mem.Allocator.Error!void {
    if (is_variadic and !is_foreign) {
        try emitter.emit(out, alloc, file, owner_range, .typeck, .sema_variadic_outside_foreign);
    }

    var seen_named = false;
    var seen_member_param = false;
    var seen_unnamed_default = false;

    for (params) |param_node| {
        const p = switch (param_node) {
            .param => |hp| hp,
            .macro_call => continue,
        };

        const is_member = p.binding != null;
        if (hasAnnotation(p.annotations, "Deprecated") and !p.is_named) {
            try emitter.emit(out, alloc, file, p.range, .parser, .parse_deprecated_invalid_target);
        }
        if (p.is_named and p.name == null) {
            try emitter.emit(out, alloc, file, p.range, .parser, .parse_expected_character);
        }
        if (p.ty) |pt| try checkNoThisType(alloc, out, file, pt);
        if (is_primary_ctor) {
            if (is_member) {
                seen_member_param = true;
            } else if (seen_member_param) {
                // 主构造器中普通形参不能出现在成员形参之后
                try emitter.emit(out, alloc, file, p.range, .typeck, .sema_regular_param_before_member_param);
            }
        }

        if (p.is_named) {
            seen_named = true;
        } else if (seen_named) {
            try emitter.emit(out, alloc, file, p.range, .typeck, .sema_unnamed_before_named);
        }

        if (p.default_value != null) {
            if (!p.is_named) {
                try emitter.emit(out, alloc, file, p.range, .parser, .parse_expected_dot_lparen);
            }
            if (forbid_default) {
                try emitter.emit(out, alloc, file, p.range, .typeck, .sema_optional_param_in_abstract);
            }
            if (!p.is_named) {
                seen_unnamed_default = true;
            }
        } else if (!p.is_named and seen_unnamed_default) {
            try emitter.emit(out, alloc, file, p.range, .typeck, .sema_param_default_position);
        }
    }
}

/// 检查函数声明的形态规则（函数体必需、`where` 位置、形参、通配符成员名与 `This` 类型）。
///
/// 指针内存约定：`out` 与 `alloc` 由调用方传入，诊断文本分配在 `alloc` 中。
pub fn checkFuncShape(
    alloc: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(common.Diagnostic),
    file: common.FileId,
    f: *const common.FuncItem,
    scope: DeclScope,
) std.mem.Allocator.Error!void {
    const is_abstract = hasModifier(f.modifiers, .abstract);
    const is_foreign = scope == .foreign_body;
    const is_interface = scope == .interface_body;
    const is_abstract_type_member = scope == .abstract_class_body;
    const is_common = hasModifier(f.modifiers, .common);
    const is_intrinsic = hasAnnotation(f.annotations, "Intrinsic");

    // 1. 非抽象、非接口、非 foreign、非 common、非 @Intrinsic 函数必须提供函数体
    if (f.body == null and !is_abstract and !is_abstract_type_member and !is_interface and !is_foreign and !is_common and !is_intrinsic) {
        try emitter.emit(out, alloc, file, f.range, .typeck, .sema_missing_func_body);
    }
    // 类成员不能声明为 abstract 当其为 static 且非 foreign（与 cjc CheckAttributesForPropAndFuncDeclInClass 一致）；
    // 接口静态无体成员合法，不在此报错。
    if (f.body == null and scope == .abstract_class_body and hasModifier(f.modifiers, .static) and
        !is_foreign and !is_common and !is_intrinsic)
    {
        try emitter.emit(out, alloc, file, f.range, .typeck, .sema_missing_func_body);
    }
    if (f.body != null and is_foreign) {
        try emitter.emit(out, alloc, file, f.range, .parser, .parse_foreign_function_with_body);
    }
    if (hasModifier(f.modifiers, .const_) and hasModifier(f.modifiers, .mut)) {
        try emitter.emit(out, alloc, file, f.range, .typeck, .parse_modifier_conflict);
    }

    // 2. 非泛型函数不允许 `where` 子句（类/接口/结构体/扩展成员可约束外层类型参数，仅顶层与局部函数要求自身带泛型参数）
    if (f.where_clause != null and f.type_params.len == 0 and (scope == .top_level or scope == .local_block)) {
        try emitter.emit(out, alloc, file, f.where_clause.?.range, .typeck, .sema_where_in_non_generic);
    }

    // 3. 成员函数名不允许为 `_`
    if (scope != .top_level and scope != .local_block) {
        const fname = switch (f.name) {
            .ident => |n| n,
            .operator => |n| n,
        };
        if (std.mem.eql(u8, fname.text, "_")) {
            try emitter.emit(out, alloc, file, fname.range, .typeck, .sema_wildcard_member_name);
        }
    }

    // 4. 形参列表检查
    if (is_foreign and f.ret_type == null) {
        try emitter.emit(out, alloc, file, f.range, .parser, .parse_foreign_func_must_declare_return_type);
    }
    // 默认参数在参考编译器中禁止出现在 abstract 函数、interface 函数、open 函数与运算符函数上；
    // 抽象类中无函数体的隐式抽象成员同样视为 abstract。
    const is_operator = f.name == .operator;
    const is_open = hasModifier(f.modifiers, .open);
    const forbid_default = is_abstract or is_interface or is_open or is_operator or
        (is_abstract_type_member and f.body == null);
    if (is_open) {
        for (f.params) |param_node| switch (param_node) {
            .param => |hp| if (hp.default_value != null) {
                try emitter.emit(out, alloc, file, hp.range, .typeck, .sema_optional_param_in_abstract);
            },
            .macro_call => {},
        };
    }
    try checkParamList(alloc, out, file, f.range, f.params, f.is_variadic, false, is_foreign, forbid_default);
    if (is_foreign or hasAnnotation(f.annotations, "C")) {
        for (f.params) |param_node| {
            const p = switch (param_node) {
                .param => |hp| hp,
                .macro_call => continue,
            };
            if (p.is_named or p.default_value != null or p.binding != null) {
                try emitter.emitFmt(out, alloc, file, p.range, .typeck, .sema_cfunc_named_arg, "CFunc 不支持命名参数、默认值或成员参数", .{});
            }
        }
    }

    // 5. `This` 类型仅允许作为类实例方法的返回类型
    const allow_ret_this = (scope == .class_body or scope == .abstract_class_body) and !hasModifier(f.modifiers, .static);
    if (!allow_ret_this) {
        if (f.ret_type) |rt| {
            try checkNoThisType(alloc, out, file, rt);
        }
    }

    // 6. 形参名遮蔽同名类型：后续形参类型与返回类型中的单段类型名若命中形参名，则不再是类型。
    for (f.params, 0..) |param_node, i| {
        const hp = switch (param_node) {
            .param => |p| p,
            .macro_call => continue,
        };
        const pt = hp.ty orelse continue;
        const tn = typeSingleName(pt) orelse continue;
        for (f.params[0..i]) |prev_node| {
            const prev = switch (prev_node) {
                .param => |p| p,
                .macro_call => continue,
            };
            const pn = prev.name orelse continue;
            if (std.mem.eql(u8, pn.text, tn)) {
                try emitter.emit(out, alloc, file, pt.range(), .typeck, .sema_not_a_type);
                break;
            }
        }
    }
    if (f.ret_type) |rt| {
        if (typeSingleName(rt)) |tn| {
            for (f.params) |param_node| {
                const hp = switch (param_node) {
                    .param => |p| p,
                    .macro_call => continue,
                };
                const pn = hp.name orelse continue;
                if (std.mem.eql(u8, pn.text, tn)) {
                    try emitter.emit(out, alloc, file, rt.range(), .typeck, .sema_not_a_type);
                    break;
                }
            }
        }
    }
}

/// 提取单段且无类型实参的 `HirType` 名称；否则返回 `null`。
fn typeSingleName(ty: *const common.HirType) ?[]const u8 {
    const pt = switch (ty.*) {
        .path => |p| p,
        else => return null,
    };
    if (pt.segments.len != 1 or pt.segments[0].type_args.len != 0) return null;
    return pt.segments[0].name.text;
}

/// 检查 `main` 声明的形参与返回类型形态。
///
/// 指针内存约定：`out` 与 `alloc` 由调用方传入，诊断文本分配在 `alloc` 中。
pub fn checkMainShape(
    alloc: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(common.Diagnostic),
    file: common.FileId,
    m: *const common.MainItem,
    aliases: ?*const std.StringHashMapUnmanaged(*const common.HirType),
) std.mem.Allocator.Error!void {
    try checkParamList(alloc, out, file, m.range, m.params, m.is_variadic, false, false, false);

    // `main` 形参仅允许 0 个，或 1 个类型为 `Array<String>` 的形参
    var concrete_count: usize = 0;
    var first_param: ?common.HirParam = null;
    for (m.params) |param_node| {
        switch (param_node) {
            .param => |hp| {
                concrete_count += 1;
                if (first_param == null) first_param = hp;
            },
            .macro_call => return,
        }
    }
    if (concrete_count > 1) {
        try emitter.emit(out, alloc, file, m.range, .typeck, .sema_main_param_type);
    } else if (concrete_count == 1) {
        const hp = first_param.?;
        if (hp.is_named or hp.default_value != null) {
            try emitter.emit(out, alloc, file, hp.range, .typeck, .sema_main_param_type);
        } else if (hp.ty) |pt| {
            if (!isArrayOfStringType(pt)) {
                try emitter.emit(out, alloc, file, pt.range(), .typeck, .sema_main_param_type);
            }
        }
    }

    // `main` 返回类型仅允许省略、`Unit` 或整数类型；未解析到确定目标的类型名交由 typeck 判定。
    if (m.ret_type) |rt| {
        if (isValidMainReturnType(rt, aliases, 0) == .invalid) {
            try emitter.emit(out, alloc, file, rt.range(), .typeck, .sema_main_return_type);
        }
    }
}

/// 检查属性声明的访问器完整性、重复与可变性一致性。
///
/// 指针内存约定：`out` 与 `alloc` 由调用方传入，诊断文本分配在 `alloc` 中。
pub fn checkPropShape(
    alloc: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(common.Diagnostic),
    file: common.FileId,
    p: *const common.PropItem,
    scope: DeclScope,
) std.mem.Allocator.Error!void {
    if (std.mem.eql(u8, p.name.text, "_")) {
        try emitter.emit(out, alloc, file, p.name.range, .typeck, .sema_wildcard_member_name);
    }

    // 抽象类中带访问器的属性仍是具象成员，只有显式 abstract、无访问器或接口无访问器声明才豁免完整性检查。
    const in_class_like = scope == .class_body or scope == .abstract_class_body or scope == .interface_body;
    const prop_has_body = p.accessors.len > 0 or p.range.end > p.ty.range().end;
    const is_abstract = hasModifier(p.modifiers, .abstract) or (in_class_like and !prop_has_body);
    const is_mut = hasModifier(p.modifiers, .mut);
    const is_override = hasModifier(p.modifiers, .override);
    const is_static = hasModifier(p.modifiers, .static);
    const is_redef = hasModifier(p.modifiers, .redef);
    try checkNoThisType(alloc, out, file, p.ty);

    // 类成员不能声明为 abstract 当其为 static 且非 foreign（与 cjc CheckAttributesForPropAndFuncDeclInClass 一致）。
    if (!prop_has_body and ((scope == .class_body) or (scope == .abstract_class_body and is_static))) {
        try emitter.emit(out, alloc, file, p.range, .typeck, .sema_missing_func_body);
    }

    var get_count: usize = 0;
    var set_count: usize = 0;
    for (p.accessors) |acc| {
        if (std.mem.eql(u8, acc.name.text, "get")) {
            get_count += 1;
            if (get_count > 1) {
                try emitter.emit(out, alloc, file, acc.range, .typeck, .sema_duplicated_accessor);
            }
        } else if (std.mem.eql(u8, acc.name.text, "set")) {
            set_count += 1;
            if (set_count > 1) {
                try emitter.emit(out, alloc, file, acc.range, .typeck, .sema_duplicated_accessor);
            }
            if (!is_mut) {
                try emitter.emit(out, alloc, file, acc.range, .typeck, .sema_immutable_property_setter);
            }
            if (acc.params.len == 1) {
                const sp = switch (acc.params[0]) {
                    .param => |hp| hp,
                    .macro_call => null,
                };
                if (sp) |hp| {
                    if (hp.ty) |st| {
                        if (!sameTypeSyntax(p.ty, st)) {
                            try emitter.emit(out, alloc, file, acc.range, .typeck, .sema_prop_method_target_type_mismatch);
                        }
                    }
                }
            }
        }
    }

    if (!is_abstract) {
        if (is_mut) {
            const require_both = (!is_static and !is_override) or (is_static and !is_redef);
            if ((require_both and (get_count == 0 or set_count == 0)) or (get_count == 0 and set_count == 0)) {
                try emitter.emit(out, alloc, file, p.range, .typeck, .sema_property_must_have_accessors);
            }
        } else if (get_count == 0) {
            try emitter.emit(out, alloc, file, p.range, .typeck, .sema_property_must_have_accessors);
        }
    }
}

/// 检查变量绑定的初始化要求（`const` 必须初始化、顶层变量必须初始化、成员通配符名）。
///
/// 指针内存约定：`out` 与 `alloc` 由调用方传入，诊断文本分配在 `alloc` 中。
pub fn checkBindingShape(
    alloc: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(common.Diagnostic),
    file: common.FileId,
    b: *const common.Binding,
    scope: DeclScope,
) std.mem.Allocator.Error!void {
    if (b.ty) |bt| try checkNoThisType(alloc, out, file, bt);
    if (b.init == null) {
        if (b.kind == .const_) {
            try emitter.emit(out, alloc, file, b.range, .typeck, .sema_const_var_uninitialized);
        } else if (scope == .top_level) {
            try emitter.emit(out, alloc, file, b.range, .typeck, .sema_toplevel_var_uninitialized);
        }
        // 局部变量声明必须至少提供类型标注或初始化表达式
        // （编译器 `parse_expected_one_of_type_or_initializer`）。
        if (scope == .local_block and b.ty == null) {
            try emitter.emit(out, alloc, file, b.range, .typeck, .sema_binding_needs_type_or_init);
        }
    }

    if (scope == .class_body or scope == .abstract_class_body or scope == .struct_body) {
        if (b.pattern.* == .wildcard) {
            try emitter.emit(out, alloc, file, b.pattern.range(), .typeck, .sema_wildcard_member_name);
        } else if (b.pattern.* != .binding) {
            try emitter.emit(out, alloc, file, b.pattern.range(), .parser, .parse_illegal_declaration_pattern);
        }
    }
}

/// 检查类型体内的主构造器唯一性、静态 `init` 无形参及构造器形参默认值对成员的非法引用。
///
/// 指针内存约定：`out` 与 `alloc` 由调用方传入，诊断文本分配在 `alloc` 中。
pub fn checkTypeMembersShape(
    alloc: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(common.Diagnostic),
    file: common.FileId,
    owner_name: []const u8,
    members: []const common.HirItem,
) std.mem.Allocator.Error!void {
    var primary_ctor_count: usize = 0;
    var static_init_count: usize = 0;
    var seen_members: std.StringHashMapUnmanaged(bool) = .empty;
    defer seen_members.deinit(alloc);

    // 检查同一容器内成员名称重定义（方法允许重载，非方法成员不得重名，成员与主构造器成员形参也不得重名）。
    for (members) |*m| {
        switch (m.*) {
            .binding => |b| {
                if (b.pattern.* == .binding) {
                    const nm = b.pattern.binding.name;
                    if (seen_members.get(nm.text) != null) {
                        try emitter.emit(out, alloc, file, b.pattern.binding.range, .typeck, .sema_redefinition);
                    } else {
                        try seen_members.put(alloc, nm.text, false);
                    }
                }
            },
            .prop => |p| {
                if (seen_members.contains(p.name.text)) {
                    try emitter.emit(out, alloc, file, p.name.range, .typeck, .sema_redefinition);
                } else {
                    try seen_members.put(alloc, p.name.text, false);
                }
            },
            .func => |f| {
                if (f.name == .ident) {
                    const nm = f.name.ident;
                    if (seen_members.get(nm.text)) |prev_is_func| {
                        if (!prev_is_func) try emitter.emit(out, alloc, file, nm.range, .typeck, .sema_redefinition);
                    } else {
                        try seen_members.put(alloc, nm.text, true);
                    }
                }
            },
            .primary_ctor => |pc| {
                for (pc.params) |param_node| {
                    const p = switch (param_node) {
                        .param => |hp| hp,
                        .macro_call => continue,
                    };
                    if (p.binding == null) continue;
                    const nm = p.name orelse {
                        try emitter.emit(out, alloc, file, p.range, .typeck, .sema_wildcard_member_name);
                        continue;
                    };
                    if (std.mem.eql(u8, nm.text, "_")) {
                        try emitter.emit(out, alloc, file, nm.range, .typeck, .sema_wildcard_member_name);
                        continue;
                    }
                    if (seen_members.contains(nm.text)) {
                        try emitter.emit(out, alloc, file, nm.range, .typeck, .sema_redefinition);
                    } else {
                        try seen_members.put(alloc, nm.text, false);
                    }
                }
            },
            else => {},
        }
    }

    // 收集本类型内声明的实例字段/属性/方法名，供构造器形参默认值检查使用
    var instance_names: std.StringHashMapUnmanaged(void) = .empty;
    defer instance_names.deinit(alloc);

    for (members) |*m| {
        switch (m.*) {
            .binding => |b| {
                if (!hasModifier(b.modifiers, .static)) {
                    if (b.pattern.* == .binding) {
                        try instance_names.put(alloc, b.pattern.binding.name.text, {});
                    }
                }
            },
            .prop => |p| {
                if (!hasModifier(p.modifiers, .static)) {
                    try instance_names.put(alloc, p.name.text, {});
                }
            },
            .func => |f| {
                if (!hasModifier(f.modifiers, .static)) {
                    if (f.name == .ident) {
                        try instance_names.put(alloc, f.name.ident.text, {});
                    }
                }
            },
            else => {},
        }
    }

    for (members) |*m| {
        switch (m.*) {
            .primary_ctor => |pc| {
                primary_ctor_count += 1;
                if (!std.mem.eql(u8, pc.name.text, owner_name)) {
                    try emitter.emit(out, alloc, file, pc.name.range, .parser, .parse_expected_decl);
                }
                if (primary_ctor_count > 1) {
                    try emitter.emit(out, alloc, file, pc.range, .typeck, .sema_multiple_primary_ctor);
                }
                try checkParamList(alloc, out, file, pc.range, pc.params, pc.is_variadic, true, false, false);
                try checkCtorDefaultValues(alloc, out, file, pc.params, &instance_names);
            },
            .init => |ini| {
                if (hasModifier(ini.modifiers, .static)) {
                    static_init_count += 1;
                    if (static_init_count > 1) {
                        try emitter.emit(out, alloc, file, ini.range, .typeck, .sema_overload_conflict);
                    }
                }
                if (hasModifier(ini.modifiers, .static) and ini.params.len > 0) {
                    try emitter.emit(out, alloc, file, ini.range, .typeck, .sema_static_init_param);
                }
                try checkParamList(alloc, out, file, ini.range, ini.params, ini.is_variadic, false, false, false);
                if (!hasModifier(ini.modifiers, .static)) {
                    try checkCtorDefaultValues(alloc, out, file, ini.params, &instance_names);
                }
            },
            .finalizer => |fin| {
                if (fin.params.len > 0) {
                    try emitter.emit(out, alloc, file, fin.range, .typeck, .sema_static_init_param);
                }
            },
            else => {},
        }
    }
}

/// 检查枚举声明中的构造器名称唯一性（同名构造器若参数个数相同则冲突）。
///
/// 指针内存约定：`out` 与 `alloc` 由调用方传入，诊断文本分配在 `alloc` 中。
pub fn checkEnumVariantsShape(
    alloc: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(common.Diagnostic),
    file: common.FileId,
    variants: []const common.EnumVariant,
) std.mem.Allocator.Error!void {
    const SeenCtor = struct {
        name: []const u8,
        arity: usize,
    };
    var seen: std.ArrayListUnmanaged(SeenCtor) = .empty;
    defer seen.deinit(alloc);

    for (variants) |v| {
        const ctor = switch (v) {
            .constructor => |c| c,
            .macro_call => continue,
        };
        var dup = false;
        for (seen.items) |prev| {
            if (std.mem.eql(u8, prev.name, ctor.name.text) and prev.arity == ctor.payload.len) {
                dup = true;
                break;
            }
        }
        if (dup) {
            try emitter.emitFmt(
                out,
                alloc,
                file,
                ctor.name.range,
                .typeck,
                .sema_duplicated_enum_ctor,
                "重复的枚举构造器 '{s}'",
                .{ctor.name.text},
            );
        } else {
            try seen.append(alloc, .{ .name = ctor.name.text, .arity = ctor.payload.len });
        }
    }
}

/// 检查枚举构造器名称与枚举成员名称之间是否存在重定义冲突。
///
/// 指针内存约定：`out` 与 `alloc` 由调用方传入，诊断文本分配在 `alloc` 中。
pub fn checkEnumMemberNames(
    alloc: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(common.Diagnostic),
    file: common.FileId,
    variants: []const common.EnumVariant,
    members: []const common.HirItem,
) std.mem.Allocator.Error!void {
    var seen: std.StringHashMapUnmanaged(bool) = .empty;
    defer seen.deinit(alloc);
    for (variants) |v| {
        const ctor = switch (v) {
            .constructor => |c| c,
            .macro_call => continue,
        };
        try seen.put(alloc, ctor.name.text, false);
    }
    for (members) |*m| {
        switch (m.*) {
            .binding => |b| {
                if (b.pattern.* == .binding) {
                    const nm = b.pattern.binding.name;
                    if (seen.get(nm.text) != null) {
                        try emitter.emit(out, alloc, file, b.pattern.binding.range, .typeck, .sema_redefinition);
                    } else {
                        try seen.put(alloc, nm.text, false);
                    }
                }
            },
            .prop => |p| {
                if (seen.get(p.name.text) != null) {
                    try emitter.emit(out, alloc, file, p.name.range, .typeck, .sema_redefinition);
                } else {
                    try seen.put(alloc, p.name.text, false);
                }
            },
            .func => |f| {
                if (f.name == .ident) {
                    const nm = f.name.ident;
                    if (seen.get(nm.text)) |prev_is_func| {
                        if (!prev_is_func) try emitter.emit(out, alloc, file, nm.range, .typeck, .sema_redefinition);
                    } else {
                        try seen.put(alloc, nm.text, true);
                    }
                }
            },
            else => {},
        }
    }
}

/// 检查类型声明上的 `where` 子句是否出现在非泛型声明上。
///
/// 指针内存约定：`out` 与 `alloc` 由调用方传入，诊断文本分配在 `alloc` 中。
pub fn checkGenericWhere(
    alloc: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(common.Diagnostic),
    file: common.FileId,
    type_params: []const common.Name,
    where_clause: ?*const common.WhereClause,
) std.mem.Allocator.Error!void {
    if (where_clause != null and type_params.len == 0) {
        try emitter.emit(out, alloc, file, where_clause.?.range, .typeck, .sema_where_in_non_generic);
    }
}

/// 检查包声明头与配置模块名的一致性。
///
/// 指针内存约定：`out` 与 `alloc` 由调用方传入，诊断文本分配在 `alloc` 中。
pub fn checkPackageHeaderModule(
    alloc: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(common.Diagnostic),
    file: common.FileId,
    pkg_header: ?common.PackageHeader,
    expected_module: ?[]const u8,
) std.mem.Allocator.Error!void {
    // `--module-name` 已废弃且在当前版本没有功能性作用，cjc 不再据此校验 package 头根模块名。
    _ = alloc;
    _ = out;
    _ = file;
    _ = pkg_header;
    _ = expected_module;
}

/// 检查构造器形参默认值表达式中是否引用了 `this`、`super`、实例成员或尚未声明的后续形参。
fn checkCtorDefaultValues(
    alloc: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(common.Diagnostic),
    file: common.FileId,
    params: []const common.Param,
    instance_names: *const std.StringHashMapUnmanaged(void),
) std.mem.Allocator.Error!void {
    // 预收集全部形参名，区分此前已声明形参与后续尚未声明形参。
    var all_param_names: std.StringHashMapUnmanaged(void) = .empty;
    defer all_param_names.deinit(alloc);
    for (params) |param_node| {
        const p = switch (param_node) {
            .param => |hp| hp,
            .macro_call => continue,
        };
        if (p.name) |n| try all_param_names.put(alloc, n.text, {});
    }
    var param_names: std.StringHashMapUnmanaged(void) = .empty;
    defer param_names.deinit(alloc);

    for (params) |param_node| {
        const p = switch (param_node) {
            .param => |hp| hp,
            .macro_call => continue,
        };
        if (p.default_value) |dv| {
            try checkExprNoInstanceRef(alloc, out, file, dv, instance_names, &param_names, &all_param_names);
        }
        if (p.name) |n| {
            try param_names.put(alloc, n.text, {});
        }
    }
}

/// 递归扫描语句块中的默认值表达式引用。
fn checkBlockNoInstanceRef(
    alloc: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(common.Diagnostic),
    file: common.FileId,
    block: *const common.BlockExpr,
    instance_names: *const std.StringHashMapUnmanaged(void),
    param_names: *const std.StringHashMapUnmanaged(void),
    all_param_names: *const std.StringHashMapUnmanaged(void),
) std.mem.Allocator.Error!void {
    for (block.stmts) |*stmt| {
        switch (stmt.*) {
            .binding => |b| {
                if (b.init) |ie| try checkExprNoInstanceRef(alloc, out, file, ie, instance_names, param_names, all_param_names);
            },
            .expr => |es| try checkExprNoInstanceRef(alloc, out, file, es.value, instance_names, param_names, all_param_names),
            .item => {},
        }
    }
    if (block.tail) |tail| try checkExprNoInstanceRef(alloc, out, file, tail, instance_names, param_names, all_param_names);
}

/// 递归扫描表达式，检查构造器形参默认值是否引用 `this`/`super`、实例成员或后续形参。
fn checkExprNoInstanceRef(
    alloc: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(common.Diagnostic),
    file: common.FileId,
    expr: *const common.HirExpr,
    instance_names: *const std.StringHashMapUnmanaged(void),
    param_names: *const std.StringHashMapUnmanaged(void),
    all_param_names: *const std.StringHashMapUnmanaged(void),
) std.mem.Allocator.Error!void {
    switch (expr.*) {
        .path => |p| {
            if (p.segments.len == 0) return;
            const head = p.segments[0].name.text;
            if (std.mem.eql(u8, head, "this") or std.mem.eql(u8, head, "super")) {
                try emitter.emit(out, alloc, file, p.range, .typeck, .sema_ctor_default_value_ref);
            } else if (!param_names.contains(head) and (instance_names.contains(head) or all_param_names.contains(head))) {
                try emitter.emit(out, alloc, file, p.range, .typeck, .sema_ctor_default_value_ref);
            }
        },
        .binary => |b| {
            try checkExprNoInstanceRef(alloc, out, file, b.lhs, instance_names, param_names, all_param_names);
            try checkExprNoInstanceRef(alloc, out, file, b.rhs, instance_names, param_names, all_param_names);
        },
        .unary => |u| {
            try checkExprNoInstanceRef(alloc, out, file, u.operand, instance_names, param_names, all_param_names);
        },
        .call => |c| {
            try checkExprNoInstanceRef(alloc, out, file, c.callee, instance_names, param_names, all_param_names);
            for (c.args) |a| {
                try checkExprNoInstanceRef(alloc, out, file, a.value, instance_names, param_names, all_param_names);
            }
            if (c.trailing_lambda) |tl| try checkExprNoInstanceRef(alloc, out, file, tl, instance_names, param_names, all_param_names);
        },
        .field => |f| {
            try checkExprNoInstanceRef(alloc, out, file, f.base, instance_names, param_names, all_param_names);
        },
        .index => |ix| {
            try checkExprNoInstanceRef(alloc, out, file, ix.base, instance_names, param_names, all_param_names);
            for (ix.indices) |*idx_e| try checkExprNoInstanceRef(alloc, out, file, idx_e, instance_names, param_names, all_param_names);
        },
        .assign => |a| {
            try checkExprNoInstanceRef(alloc, out, file, a.lhs, instance_names, param_names, all_param_names);
            try checkExprNoInstanceRef(alloc, out, file, a.rhs, instance_names, param_names, all_param_names);
        },
        .range_expr => |r| {
            if (r.start) |s| try checkExprNoInstanceRef(alloc, out, file, s, instance_names, param_names, all_param_names);
            if (r.end) |e| try checkExprNoInstanceRef(alloc, out, file, e, instance_names, param_names, all_param_names);
            if (r.step) |st| try checkExprNoInstanceRef(alloc, out, file, st, instance_names, param_names, all_param_names);
        },
        .block => |*b| {
            try checkBlockNoInstanceRef(alloc, out, file, b, instance_names, param_names, all_param_names);
        },
        .if_expr => |ie| {
            try checkExprNoInstanceRef(alloc, out, file, ie.condition, instance_names, param_names, all_param_names);
            try checkBlockNoInstanceRef(alloc, out, file, ie.then_branch, instance_names, param_names, all_param_names);
            if (ie.else_branch) |eb| try checkExprNoInstanceRef(alloc, out, file, eb, instance_names, param_names, all_param_names);
        },
        .match_expr => |me| {
            if (me.selector) |sel| try checkExprNoInstanceRef(alloc, out, file, sel, instance_names, param_names, all_param_names);
            for (me.cases) |mc| switch (mc) {
                .pattern => |pc| {
                    if (pc.guard) |g| try checkExprNoInstanceRef(alloc, out, file, g, instance_names, param_names, all_param_names);
                    try checkBlockNoInstanceRef(alloc, out, file, pc.body, instance_names, param_names, all_param_names);
                },
                .expr => |ec| {
                    try checkBlockNoInstanceRef(alloc, out, file, ec.body, instance_names, param_names, all_param_names);
                },
            };
        },
        .lambda => |lam| {
            try checkBlockNoInstanceRef(alloc, out, file, lam.body, instance_names, param_names, all_param_names);
        },
        .tuple_lit => |t| {
            for (t.elements) |*el| {
                try checkExprNoInstanceRef(alloc, out, file, el, instance_names, param_names, all_param_names);
            }
        },
        .array_lit => |a| {
            for (a.elements) |el| {
                try checkExprNoInstanceRef(alloc, out, file, el.value, instance_names, param_names, all_param_names);
            }
        },
        else => {},
    }
}

/// 递归检查类型节点中是否出现非法的 `This` 类型。
fn checkNoThisType(
    alloc: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(common.Diagnostic),
    file: common.FileId,
    ty: *const common.HirType,
) std.mem.Allocator.Error!void {
    switch (ty.*) {
        .this => |t| {
            try emitter.emit(out, alloc, file, t.range, .parser, .parse_this_type_not_allow);
        },
        .option => |opt| try checkNoThisType(alloc, out, file, opt.inner),
        .tuple => |tup| {
            for (tup.elements) |el| try checkNoThisType(alloc, out, file, el.ty);
        },
        .func => |ft| {
            for (ft.params) |p| try checkNoThisType(alloc, out, file, p.ty);
            try checkNoThisType(alloc, out, file, ft.ret);
        },
        .path => |pt| {
            for (pt.segments) |seg| {
                for (seg.type_args) |*arg| try checkNoThisType(alloc, out, file, arg);
            }
        },
        .varray => |va| try checkNoThisType(alloc, out, file, va.elem),
    }
}

/// 提取单段无类型实参的类型名。
fn sameTypeSyntax(a: *const common.HirType, b: *const common.HirType) bool {
    if (std.meta.activeTag(a.*) != std.meta.activeTag(b.*)) return false;
    return switch (a.*) {
        .path => |pa| blk: {
            const pb = b.path;
            if (pa.segments.len != pb.segments.len) break :blk false;
            for (pa.segments, pb.segments) |sa, sb| {
                if (!std.mem.eql(u8, sa.name.text, sb.name.text)) break :blk false;
                if (sa.type_args.len != sb.type_args.len) break :blk false;
                for (sa.type_args, sb.type_args) |ta, tb| {
                    if (!sameTypeSyntax(&ta, &tb)) break :blk false;
                }
            }
            break :blk true;
        },
        .option => |oa| sameTypeSyntax(oa.inner, b.option.inner),
        .tuple => |ta| blk: {
            const tb = b.tuple;
            if (ta.elements.len != tb.elements.len) break :blk false;
            for (ta.elements, tb.elements) |ea, eb| {
                if (!sameTypeSyntax(ea.ty, eb.ty)) break :blk false;
            }
            break :blk true;
        },
        .func => |fa| blk: {
            const fb = b.func;
            if (fa.params.len != fb.params.len) break :blk false;
            for (fa.params, fb.params) |ea, eb| {
                if (!sameTypeSyntax(ea.ty, eb.ty)) break :blk false;
            }
            break :blk sameTypeSyntax(fa.ret, fb.ret);
        },
        .varray => |va| sameTypeSyntax(va.elem, b.varray.elem) and std.mem.eql(u8, va.size, b.varray.size),
        .this => true,
    };
}

/// 判定类型语法节点是否为 `Array<String>`（允许带 `std.core.` 前缀）。
fn isArrayOfStringType(ty: *const common.HirType) bool {
    const pt = switch (ty.*) {
        .path => |p| p,
        else => return false,
    };
    if (pt.segments.len == 0) return false;
    const last = pt.segments[pt.segments.len - 1];
    if (!std.mem.eql(u8, last.name.text, "Array") or last.type_args.len != 1) return false;
    const elem = switch (last.type_args[0]) {
        .path => |p| p,
        else => return false,
    };
    if (elem.segments.len == 0) return false;
    const elem_last = elem.segments[elem.segments.len - 1];
    return elem_last.type_args.len == 0 and std.mem.eql(u8, elem_last.name.text, "String");
}

const MainRetVerdict = enum { valid, invalid, deferred };

/// 判定类型语法节点是否已确定不符合 `main` 返回类型（`Unit` 或整数）；未知/跨文件别名返回 `defer`。
fn isValidMainReturnType(ty: *const common.HirType, aliases: ?*const std.StringHashMapUnmanaged(*const common.HirType), depth: u8) MainRetVerdict {
    if (depth > 8) return .deferred;
    const pt = switch (ty.*) {
        .path => |p| p,
        else => return .invalid,
    };
    if (pt.segments.len == 0) return .invalid;
    const seg = pt.segments[pt.segments.len - 1];
    if (pt.segments.len > 1) {
        // 多段路径可能是导入的其他包类型/别名，交由 typeck 基于解析结果判定。
        return .deferred;
    }
    if (seg.type_args.len != 0) return .invalid;
    const name = seg.name.text;
    const valid_names = [_][]const u8{
        "Unit",
        "Int",
        "UInt",
        "Int8",
        "Int16",
        "Int32",
        "Int64",
        "IntNative",
        "UInt8",
        "UInt16",
        "UInt32",
        "UInt64",
        "UIntNative",
    };
    for (valid_names) |v| {
        if (std.mem.eql(u8, name, v)) return .valid;
    }
    if (aliases) |map| {
        if (map.get(name)) |target| {
            return isValidMainReturnType(target, aliases, depth + 1);
        }
    }
    const known_invalid = [_][]const u8{
        "Bool",
        "Rune",
        "String",
        "Float16",
        "Float32",
        "Float64",
        "Array",
        "Object",
        "Any",
        "Nothing",
    };
    for (known_invalid) |v| {
        if (std.mem.eql(u8, name, v)) return .invalid;
    }
    return .deferred;
}
