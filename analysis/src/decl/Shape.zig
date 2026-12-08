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
        if (is_primary_ctor) {
            if (is_member) {
                seen_member_param = true;
            } else if (seen_member_param and !p.is_named) {
                // 主构造器中普通无名形参不能出现在成员形参之后
                try emitter.emit(out, alloc, file, p.range, .typeck, .sema_regular_param_before_member_param);
            }
        }

        if (p.is_named) {
            seen_named = true;
        } else if (seen_named) {
            try emitter.emit(out, alloc, file, p.range, .typeck, .sema_unnamed_before_named);
        }

        if (p.default_value != null) {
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
    const is_common = hasModifier(f.modifiers, .common);
    const is_intrinsic = hasAnnotation(f.annotations, "Intrinsic");

    // 1. 非抽象、非接口、非 foreign、非 common、非 @Intrinsic 函数必须提供函数体
    if (f.body == null and !is_abstract and !is_interface and !is_foreign and !is_common and !is_intrinsic) {
        try emitter.emit(out, alloc, file, f.range, .typeck, .sema_missing_func_body);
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
    const forbid_default = is_abstract or (is_interface and f.body == null);
    try checkParamList(alloc, out, file, f.range, f.params, f.is_variadic, false, is_foreign, forbid_default);

    // 5. `This` 类型仅允许作为类实例方法的返回类型
    const allow_ret_this = (scope == .class_body or scope == .abstract_class_body) and !hasModifier(f.modifiers, .static);
    if (!allow_ret_this) {
        if (f.ret_type) |rt| {
            try checkNoThisType(alloc, out, file, rt);
        }
    }
    for (f.params) |param_node| {
        const p = switch (param_node) {
            .param => |hp| hp,
            .macro_call => continue,
        };
        if (p.ty) |pt| {
            try checkNoThisType(alloc, out, file, pt);
        }
    }
}

/// 检查 `main` 声明的形参与返回类型形态。
///
/// 指针内存约定：`out` 与 `alloc` 由调用方传入，诊断文本分配在 `alloc` 中。
pub fn checkMainShape(
    alloc: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(common.Diagnostic),
    file: common.FileId,
    m: *const common.MainItem,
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

    // `main` 返回类型仅允许省略、`Unit` 或整数类型
    if (m.ret_type) |rt| {
        if (!isValidMainReturnType(rt)) {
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

    const is_abstract = hasModifier(p.modifiers, .abstract);
    const is_interface = scope == .interface_body;
    const is_mut = hasModifier(p.modifiers, .mut);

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
        }
    }

    if (!is_abstract and !is_interface) {
        if (get_count == 0 or (is_mut and set_count == 0)) {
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
    if (b.init == null) {
        if (b.kind == .const_) {
            try emitter.emit(out, alloc, file, b.range, .typeck, .sema_const_var_uninitialized);
        } else if (scope == .top_level) {
            try emitter.emit(out, alloc, file, b.range, .typeck, .sema_toplevel_var_uninitialized);
        }
    }

    if (scope == .class_body or scope == .abstract_class_body or scope == .struct_body) {
        if (b.pattern.* == .wildcard) {
            try emitter.emit(out, alloc, file, b.pattern.range(), .typeck, .sema_wildcard_member_name);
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
    members: []const common.HirItem,
) std.mem.Allocator.Error!void {
    var primary_ctor_count: usize = 0;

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
                if (primary_ctor_count > 1) {
                    try emitter.emit(out, alloc, file, pc.range, .typeck, .sema_multiple_primary_ctor);
                }
                try checkParamList(alloc, out, file, pc.range, pc.params, pc.is_variadic, true, false, false);
                try checkCtorDefaultValues(alloc, out, file, pc.params, &instance_names);
            },
            .init => |ini| {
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
    const mod_name = expected_module orelse return;
    if (mod_name.len == 0) return;
    const hdr = pkg_header orelse return;
    if (hdr.name.len == 0) return;
    if (!std.mem.eql(u8, hdr.name[0].text, mod_name)) {
        try emitter.emitFmt(
            out,
            alloc,
            file,
            hdr.name[0].range,
            .name_res,
            .sema_package_header_module_mismatch,
            "包声明根模块名 '{s}' 与配置的模块名 '{s}' 不一致",
            .{ hdr.name[0].text, mod_name },
        );
    }
}

/// 检查构造器形参默认值表达式中是否引用了 `this` 或未就绪的实例成员。
fn checkCtorDefaultValues(
    alloc: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(common.Diagnostic),
    file: common.FileId,
    params: []const common.Param,
    instance_names: *const std.StringHashMapUnmanaged(void),
) std.mem.Allocator.Error!void {
    // 收集此前已声明的形参名（形参可遮蔽同名实例成员）
    var param_names: std.StringHashMapUnmanaged(void) = .empty;
    defer param_names.deinit(alloc);

    for (params) |param_node| {
        const p = switch (param_node) {
            .param => |hp| hp,
            .macro_call => continue,
        };
        if (p.default_value) |dv| {
            try checkExprNoInstanceRef(alloc, out, file, dv, instance_names, &param_names);
        }
        if (p.name) |n| {
            try param_names.put(alloc, n.text, {});
        }
    }
}

/// 递归扫描表达式，检查构造器形参默认值是否引用 `this`/`super` 或实例成员。
fn checkExprNoInstanceRef(
    alloc: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(common.Diagnostic),
    file: common.FileId,
    expr: *const common.HirExpr,
    instance_names: *const std.StringHashMapUnmanaged(void),
    param_names: *const std.StringHashMapUnmanaged(void),
) std.mem.Allocator.Error!void {
    switch (expr.*) {
        .path => |p| {
            if (p.segments.len == 0) return;
            const head = p.segments[0].name.text;
            if (std.mem.eql(u8, head, "this") or std.mem.eql(u8, head, "super")) {
                try emitter.emit(out, alloc, file, p.range, .typeck, .sema_ctor_default_value_ref);
            } else if (!param_names.contains(head) and instance_names.contains(head)) {
                try emitter.emit(out, alloc, file, p.range, .typeck, .sema_ctor_default_value_ref);
            }
        },
        .binary => |b| {
            try checkExprNoInstanceRef(alloc, out, file, b.lhs, instance_names, param_names);
            try checkExprNoInstanceRef(alloc, out, file, b.rhs, instance_names, param_names);
        },
        .unary => |u| {
            try checkExprNoInstanceRef(alloc, out, file, u.operand, instance_names, param_names);
        },
        .call => |c| {
            try checkExprNoInstanceRef(alloc, out, file, c.callee, instance_names, param_names);
            for (c.args) |a| {
                try checkExprNoInstanceRef(alloc, out, file, a.value, instance_names, param_names);
            }
        },
        .field => |f| {
            try checkExprNoInstanceRef(alloc, out, file, f.base, instance_names, param_names);
        },
        .tuple_lit => |t| {
            for (t.elements) |*el| {
                try checkExprNoInstanceRef(alloc, out, file, el, instance_names, param_names);
            }
        },
        .array_lit => |a| {
            for (a.elements) |el| {
                try checkExprNoInstanceRef(alloc, out, file, el.value, instance_names, param_names);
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

/// 判定类型语法节点是否为 `main` 允许的返回类型（`Unit` 或整数类型）。
fn isValidMainReturnType(ty: *const common.HirType) bool {
    const pt = switch (ty.*) {
        .path => |p| p,
        else => return false,
    };
    if (pt.segments.len != 1 or pt.segments[0].type_args.len != 0) return false;
    const name = pt.segments[0].name.text;
    const valid_names = [_][]const u8{
        "Unit",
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
        if (std.mem.eql(u8, name, v)) return true;
    }
    return false;
}
