// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 声明修饰符规则表与判定逻辑。
//!
//! 规则按仓颉编译器 `src/Parse/ParserModifierRules.cpp` 与 `src/Parse/ParseModifiers.cpp`
//! 组织为四张独立表（`allowed`、`conflicts`、`redundant`、`duplicates`）以及两条 `const`
//! 耦合规则，在 `declCheck` 阶段统一产出带稳定 `Id` 的诊断。

const std = @import("std");
const common = @import("common");
const diag_ids = @import("../diag/Ids.zig");
const emitter = @import("../diag/Emitter.zig");

const Modifier = common.Modifier;
const ModifierMask = std.EnumSet(Modifier);

/// 修饰符检查涉及的声明类别。
pub const DefKind = enum(u8) {
    func,
    main_func,
    macro_decl,
    class,
    interface,
    struct_,
    enum_,
    extend_,
    type_alias,
    prop,
    variable,
    ctor,
    primary_ctor,
    finalizer,
    foreign,
    param,
};

/// 声明所处的语法作用域。
pub const DeclScope = enum(u8) {
    top_level,
    class_body,
    abstract_class_body,
    interface_body,
    struct_body,
    enum_body,
    extend_body,
    foreign_body,
    local_block,
    primary_ctor_param,
    func_param,
};

/// `allowed` 表的三态判定结果。
pub const Verdict = enum(u8) {
    /// 当前 `(DefKind, DeclScope)` 允许该修饰符。
    allowed,
    /// 当前 `(DefKind, DeclScope)` 禁止该修饰符。
    illegal,
    /// 当前 `(DefKind, DeclScope)` 未配置规则条目，静默跳过。
    ignored,
};

/// 规则表条目的允许集合表示。
const AllowedEntry = union(enum) {
    /// 未登记规则，静默跳过。
    none,
    /// 已登记但允许集合为空：只对首个修饰符报一条非法修饰符错误。
    empty,
    /// 允许的修饰符位集合。
    set: ModifierMask,
};

/// 冗余修饰符规则。
pub const RedundantRule = struct {
    /// 始终冗余（由作用域隐含，如 `interface` 成员上的 `public`/`open`/`abstract`）。
    always: bool = false,
    /// 当声明上同时存在集合中任一修饰符时，本修饰符冗余。
    implied_by: ModifierMask = .empty,
};

/// 由修饰符切片构造位集合。
inline fn maskOf(list: []const Modifier) ModifierMask {
    return ModifierMask.initMany(list);
}

/// 顶层可见性修饰符集合。
const top_visibility = maskOf(&.{ .public, .private, .protected, .internal });

/// 成员可见性修饰符集合。
const member_visibility = maskOf(&.{ .public, .private, .protected, .internal });

/// 返回给定 `(kind, scope)` 对应的允许集合条目。
fn allowedEntry(kind: DefKind, scope: DeclScope) AllowedEntry {
    return switch (kind) {
        .class => switch (scope) {
            .top_level => .{ .set = maskOf(&.{ .public, .private, .protected, .internal, .abstract, .open, .sealed, .common, .specific }) },
            else => .none,
        },
        .interface => switch (scope) {
            .top_level => .{ .set = maskOf(&.{ .public, .private, .protected, .internal, .open, .sealed, .common, .specific }) },
            else => .none,
        },
        .struct_ => switch (scope) {
            .top_level => .{ .set = maskOf(&.{ .public, .private, .protected, .internal, .common, .specific }) },
            else => .none,
        },
        .enum_ => switch (scope) {
            .top_level => .{ .set = maskOf(&.{ .public, .private, .protected, .internal, .common, .specific }) },
            else => .none,
        },
        .extend_ => switch (scope) {
            .top_level => .{ .set = maskOf(&.{ .common, .specific }) },
            else => .none,
        },
        .type_alias => switch (scope) {
            .top_level => .{ .set = maskOf(&.{ .public, .private, .protected, .internal }) },
            else => .none,
        },
        .main_func => switch (scope) {
            .top_level => .{ .set = maskOf(&.{.unsafe}) },
            else => .empty,
        },
        .macro_decl => switch (scope) {
            .top_level => .{ .set = maskOf(&.{ .public, .late }) },
            else => .empty,
        },
        .foreign => switch (scope) {
            .top_level => .empty,
            else => .empty,
        },
        .func => switch (scope) {
            .top_level => .{ .set = maskOf(&.{ .public, .private, .protected, .internal, .unsafe, .const_, .common, .specific }) },
            .class_body => .{ .set = maskOf(&.{ .public, .private, .protected, .internal, .static, .open, .override, .redef, .unsafe, .operator, .const_, .common, .specific }) },
            .abstract_class_body => .{ .set = maskOf(&.{ .public, .private, .protected, .internal, .static, .open, .abstract, .override, .redef, .unsafe, .operator, .const_, .common, .specific }) },
            .interface_body => .{ .set = maskOf(&.{ .public, .static, .open, .abstract, .override, .redef, .mut, .unsafe, .operator, .const_, .common, .specific }) },
            .struct_body => .{ .set = maskOf(&.{ .public, .private, .protected, .internal, .static, .override, .redef, .mut, .unsafe, .operator, .const_, .common, .specific }) },
            .enum_body => .{ .set = maskOf(&.{ .public, .private, .protected, .internal, .static, .override, .redef, .unsafe, .operator, .const_, .common, .specific }) },
            .extend_body => .{ .set = maskOf(&.{ .public, .private, .protected, .internal, .static, .mut, .unsafe, .operator, .const_, .common, .specific }) },
            .foreign_body => .{ .set = maskOf(&.{.unsafe}) },
            .local_block => .{ .set = maskOf(&.{ .unsafe, .const_ }) },
            else => .empty,
        },
        .variable => switch (scope) {
            .top_level => .{ .set = maskOf(&.{ .public, .private, .protected, .internal, .common, .specific }) },
            .class_body, .abstract_class_body, .struct_body => .{ .set = maskOf(&.{ .public, .private, .protected, .internal, .static, .common, .specific }) },
            .local_block => .empty,
            else => .empty,
        },
        .prop => switch (scope) {
            .class_body => .{ .set = maskOf(&.{ .public, .private, .protected, .internal, .static, .open, .override, .redef, .mut, .common, .specific }) },
            .abstract_class_body => .{ .set = maskOf(&.{ .public, .private, .protected, .internal, .static, .open, .abstract, .override, .redef, .mut, .common, .specific }) },
            .interface_body => .{ .set = maskOf(&.{ .public, .static, .open, .abstract, .override, .redef, .mut, .common, .specific }) },
            .struct_body => .{ .set = maskOf(&.{ .public, .private, .protected, .internal, .static, .override, .redef, .mut, .common, .specific }) },
            .enum_body => .{ .set = maskOf(&.{ .public, .private, .protected, .internal, .static, .common, .specific }) },
            .extend_body => .{ .set = maskOf(&.{ .public, .private, .protected, .internal, .static, .mut, .common, .specific }) },
            else => .empty,
        },
        .ctor => switch (scope) {
            .class_body, .abstract_class_body, .struct_body => .{ .set = maskOf(&.{ .public, .private, .protected, .internal, .static, .const_, .common, .specific }) },
            else => .empty,
        },
        .primary_ctor => switch (scope) {
            .class_body, .abstract_class_body, .struct_body => .{ .set = maskOf(&.{ .public, .private, .protected, .internal, .const_, .common, .specific }) },
            else => .empty,
        },
        .finalizer => .empty,
        .param => switch (scope) {
            .primary_ctor_param => .{ .set = maskOf(&.{ .public, .private, .protected, .internal }) },
            .func_param => .empty,
            else => .none,
        },
    };
}

/// 查询指定修饰符在 `(kind, scope)` 下的允许判定结果。
pub fn allowed(kind: DefKind, scope: DeclScope, mod: Modifier) Verdict {
    return switch (allowedEntry(kind, scope)) {
        .none => .ignored,
        .empty => .illegal,
        .set => |set| if (set.contains(mod)) .allowed else .illegal,
    };
}

/// 查询在 `(kind, scope)` 下与 `mod` 互斥的修饰符集合。
///
/// 对应编译器 `src/Parse/ParserModifierRules.cpp:596` 的 `GetConflictingModifiers`。
pub fn conflicts(kind: DefKind, scope: DeclScope, mod: Modifier) ModifierMask {
    var mask: ModifierMask = .empty;

    // 1. 可见性修饰符彼此互斥
    if (member_visibility.contains(mod)) {
        mask = mask.unionWith(member_visibility);
        mask.remove(mod);
    }

    // 2. `common` 与 `specific` 互斥
    if (mod == .common) mask.insert(.specific);
    if (mod == .specific) mask.insert(.common);

    // 3. 类型声明特有的互斥关系
    if (kind == .class or kind == .interface) {
        switch (mod) {
            .sealed => {
                mask.insert(.private);
                mask.insert(.protected);
                mask.insert(.internal);
            },
            .private, .protected, .internal => {
                mask.insert(.sealed);
            },
            else => {},
        }
    }

    // 4. 成员函数、属性与构造器特有的互斥关系
    switch (kind) {
        .func => {
            switch (mod) {
                .static => {
                    mask.insert(.open);
                    mask.insert(.override);
                    mask.insert(.mut);
                    if (scope != .abstract_class_body and scope != .interface_body) {
                        mask.insert(.abstract);
                    }
                },
                .open => {
                    mask.insert(.static);
                    mask.insert(.private);
                    mask.insert(.redef);
                },
                .override => {
                    mask.insert(.static);
                    mask.insert(.private);
                    mask.insert(.redef);
                },
                .redef => {
                    mask.insert(.open);
                    mask.insert(.override);
                    mask.insert(.private);
                    mask.insert(.abstract);
                    mask.insert(.mut);
                },
                .abstract => {
                    mask.insert(.private);
                    mask.insert(.redef);
                    mask.insert(.const_);
                    if (scope != .abstract_class_body and scope != .interface_body) {
                        mask.insert(.static);
                    }
                },
                .private => {
                    mask.insert(.open);
                    mask.insert(.override);
                    mask.insert(.redef);
                    mask.insert(.abstract);
                },
                .mut => {
                    mask.insert(.static);
                    mask.insert(.redef);
                },
                .operator => {
                    mask.insert(.static);
                },
                .const_ => {
                    mask.insert(.abstract);
                },
                else => {},
            }
        },
        .prop => {
            switch (mod) {
                .static => {
                    mask.insert(.open);
                    mask.insert(.override);
                    mask.insert(.abstract);
                },
                .open => {
                    mask.insert(.static);
                    mask.insert(.private);
                    mask.insert(.redef);
                },
                .override => {
                    mask.insert(.static);
                    mask.insert(.private);
                    mask.insert(.redef);
                },
                .redef => {
                    mask.insert(.open);
                    mask.insert(.override);
                    mask.insert(.private);
                    mask.insert(.abstract);
                },
                .abstract => {
                    mask.insert(.static);
                    mask.insert(.private);
                    mask.insert(.redef);
                },
                .private => {
                    mask.insert(.open);
                    mask.insert(.override);
                    mask.insert(.redef);
                    mask.insert(.abstract);
                },
                else => {},
            }
        },
        .ctor => {
            switch (mod) {
                .static => {
                    mask = mask.unionWith(top_visibility);
                },
                .public, .private, .protected, .internal => {
                    mask.insert(.static);
                },
                // cjc AGGREGATE_BODY_INIT_MODIFIERS 允许 `const static init`，`const` 与 `static` 不互斥。
                .const_ => {},
                else => {},
            }
        },
        else => {},
    }

    return mask;
}

/// 查询在 `(kind, scope)` 下 `mod` 是否属于冗余修饰符。
///
/// 对应编译器 `SCOPE_MODIFIER_WARNING_MODIFIERS` 与 `ReportModifierWarning`。
pub fn redundant(kind: DefKind, scope: DeclScope, mod: Modifier) ?RedundantRule {
    return switch (kind) {
        .class => switch (mod) {
            .open => .{ .implied_by = maskOf(&.{ .abstract, .sealed }) },
            .public => .{ .implied_by = maskOf(&.{.sealed}) },
            else => null,
        },
        .interface => switch (mod) {
            .public => .{ .implied_by = maskOf(&.{.sealed}) },
            else => null,
        },
        .func => switch (scope) {
            .interface_body => switch (mod) {
                .public, .open => .{ .always = true },
                .abstract => .{ .always = true },
                else => null,
            },
            .class_body, .abstract_class_body => switch (mod) {
                .open => .{ .implied_by = maskOf(&.{.abstract}) },
                else => null,
            },
            else => null,
        },
        .prop => switch (scope) {
            .interface_body => switch (mod) {
                .public, .open, .abstract => .{ .always = true },
                else => null,
            },
            .class_body, .abstract_class_body => switch (mod) {
                .open => .{ .implied_by = maskOf(&.{.abstract}) },
                else => null,
            },
            else => null,
        },
        else => null,
    };
}

/// 返回修饰符的源码关键字文本。
pub fn modifierName(mod: Modifier) []const u8 {
    return switch (mod) {
        .public => "public",
        .private => "private",
        .protected => "protected",
        .internal => "internal",
        .static => "static",
        .open => "open",
        .sealed => "sealed",
        .abstract => "abstract",
        .override => "override",
        .redef => "redef",
        .unsafe => "unsafe",
        .mut => "mut",
        .operator => "operator",
        .const_ => "const",
        .common => "common",
        .specific => "specific",
        .late => "late",
    };
}

/// 检查单条声明的修饰符序列，并按需附加两条 `const` 耦合规则。
///
/// 指针内存约定：`out` 与 `alloc` 由调用方传入，诊断文本分配在 `alloc` 中。
pub fn checkModifiers(
    alloc: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(common.Diagnostic),
    file: common.FileId,
    range: common.TextRange,
    kind: DefKind,
    scope: DeclScope,
    modifiers: []const Modifier,
    binding_kind: ?common.BindingKind,
    is_macro_expansion: bool,
) std.mem.Allocator.Error!void {
    // 独立规则 1：`const` 修饰 `let`/`var` 变量
    if (kind == .variable) {
        if (binding_kind) |bk| {
            if (bk == .let_ or bk == .var_) {
                for (modifiers) |m| {
                    if (m == .const_) {
                        try emitter.emit(out, alloc, file, range, .parser, .parse_unexpected_const_modifier_on_variable);
                        break;
                    }
                }
            }
            // 独立规则 2：`const` 成员变量必须带 `static`
            if (bk == .const_ and (scope == .class_body or scope == .abstract_class_body or scope == .struct_body)) {
                var has_static = false;
                for (modifiers) |m| {
                    if (m == .static) {
                        has_static = true;
                        break;
                    }
                }
                if (!has_static) {
                    try emitter.emit(out, alloc, file, range, .parser, .parse_expected_static_for_const_member_var);
                }
            }
        }
    }

    if (modifiers.len == 0) return;

    const entry = allowedEntry(kind, scope);
    switch (entry) {
        .none => return,
        .empty => {
            if (!is_macro_expansion) {
                try emitter.emitFmt(
                    out,
                    alloc,
                    file,
                    range,
                    .parser,
                    .parse_unexpected_modifier,
                    "当前声明位置不允许修饰符 '{s}'",
                    .{modifierName(modifiers[0])},
                );
            }
            return;
        },
        .set => {},
    }

    var seen: ModifierMask = .empty;
    var traversed: ModifierMask = .empty;
    var valid: ModifierMask = .empty;

    for (modifiers) |mod| {
        // 1. 重复修饰符逐次报告
        if (seen.contains(mod)) {
            try emitter.emitFmt(
                out,
                alloc,
                file,
                range,
                .parser,
                .parse_duplicate_modifier,
                "重复的修饰符 '{s}'",
                .{modifierName(mod)},
            );
            continue;
        }
        seen.insert(mod);

        // `const` 出现在 `let`/`var` 上已由独立规则报告，不再叠加 `unexpected modifier`
        if (kind == .variable and mod == .const_) continue;

        // 2. 允许表检查
        if (allowed(kind, scope, mod) == .illegal) {
            if (!is_macro_expansion) {
                try emitter.emitFmt(
                    out,
                    alloc,
                    file,
                    range,
                    .parser,
                    .parse_unexpected_modifier,
                    "当前声明位置不允许修饰符 '{s}'",
                    .{modifierName(mod)},
                );
            }
            continue;
        }

        // 3. 冲突表检查
        const conflict_mask = conflicts(kind, scope, mod);
        var has_collision = false;
        var it = conflict_mask.iterator();
        while (it.next()) |cm| {
            if (!traversed.contains(cm)) continue;
            try emitter.emitFmt(
                out,
                alloc,
                file,
                range,
                .parser,
                .parse_modifier_conflict,
                "修饰符 '{s}' 与 '{s}' 冲突",
                .{ modifierName(cm), modifierName(mod) },
            );
            has_collision = true;
            valid.remove(cm);
        }

        traversed.insert(mod);
        if (!has_collision) {
            valid.insert(mod);
        }
    }

    // 4. 冗余告警表检查
    var vit = valid.iterator();
    while (vit.next()) |mod| {
        const rule = redundant(kind, scope, mod) orelse continue;
        if (rule.always) {
            if (!is_macro_expansion) {
                try emitter.emitFmt(
                    out,
                    alloc,
                    file,
                    range,
                    .parser,
                    .parse_redundant_modifier,
                    "冗余修饰符 '{s}'",
                    .{modifierName(mod)},
                );
            }
            continue;
        }
        var rit = rule.implied_by.iterator();
        while (rit.next()) |higher| {
            if (valid.contains(higher)) {
                try emitter.emitFmt(
                    out,
                    alloc,
                    file,
                    range,
                    .parser,
                    .parse_redundant_modifier,
                    "修饰符 '{s}' 已被 '{s}' 隐含",
                    .{ modifierName(mod), modifierName(higher) },
                );
                break;
            }
        }
    }
}
