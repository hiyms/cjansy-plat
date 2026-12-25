// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 声明修饰符规则表与判定逻辑。
//!
//! 规则按仓颉编译器 `src/Parse/ParserModifierRules.cpp` 与 `src/Parse/ParseModifiers.cpp`
//! 组织为四张独立表（`allowed`、`conflicts`、`redundant`、`duplicates`）以及两条 `const`
//! 耦合规则；`declCheck` 产出 `allowed`、`conflicts`、`duplicates` 与 `const` 耦合规则诊断，
//! `redundant` 表与 `modifierName` 保留供 lint 规则 `opencj::style_redundant_modifier` 复用。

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

/// 有序修饰符优先级集合。
///
/// 与 `ModifierMask` 不同，迭代顺序由 `items` 显式给出，不依赖 `Modifier` 枚举声明顺序。
/// 对应编译器 `ReportModifierWarning` 在 `conflicts` 数组中按书写顺序选取首个命中的更高修饰符
/// （例如 `open class` 同时带 `sealed` 与 `abstract` 时 cjc 固定先报 `sealed`）。
pub const ModifierPriority = struct {
    /// 按优先级从高到低排列的修饰符列表，借用自编译期常量表。
    items: []const Modifier = &.{},

    /// 判定集合是否包含指定修饰符。
    pub fn contains(self: ModifierPriority, mod: Modifier) bool {
        for (self.items) |item| {
            if (item == mod) return true;
        }
        return false;
    }

    /// 返回按 `items` 顺序迭代的只读迭代器。
    pub fn iterator(self: ModifierPriority) Iterator {
        return .{ .items = self.items };
    }

    /// `ModifierPriority` 的只读迭代器，`next` 按优先级顺序产出修饰符。
    pub const Iterator = struct {
        items: []const Modifier,
        index: usize = 0,

        /// 返回下一个优先修饰符，耗尽时返回 `null`。
        pub fn next(self: *Iterator) ?Modifier {
            if (self.index >= self.items.len) return null;
            const item = self.items[self.index];
            self.index += 1;
            return item;
        }
    };
};

/// 冗余修饰符规则。
pub const RedundantRule = struct {
    /// 始终冗余（由作用域或声明种类隐含，如 `interface` 成员上的 `public`/`open`
    /// 与顶层 `open interface`）。
    always: bool = false,
    /// 当声明上同时存在其中任一修饰符时，本修饰符冗余；按显式优先级顺序选取关联项，
    /// 优先级高于 `always`。
    implied_by: ModifierPriority = .{},
    /// `always` 命中且未命中 `implied_by` 时的完整关联说明；为 `null` 时使用默认接口成员文案
    /// `interface member implies '<mod>'`。
    always_hint: ?[]const u8 = null,
};

/// `sealed` 隐含 `public` 与 `open`（cjc `PUBLIC_SEALED` 只包含 `sealed`）。
const sealed_implied_by = [_]Modifier{.sealed};
/// `open class`：cjc `TOPLEVEL_CLASS_WARNING_MODIFIERS` 固定先检查 `sealed` 再检查 `abstract`，
/// 显式顺序不随 `Modifier` 枚举顺序变化。
const class_open_implied_by = [_]Modifier{ .sealed, .abstract };
/// `abstract` 单独隐含 `open`。
const abstract_implied_by = [_]Modifier{.abstract};
/// `sealed` 对 `public`/`open` 的隐含优先级集合。
const sealed_only = ModifierPriority{ .items = &sealed_implied_by };
/// `abstract` 对类/抽象类成员 `open` 的隐含优先级集合。
const abstract_only = ModifierPriority{ .items = &abstract_implied_by };
/// `open class` 的隐含优先级集合（sealed 优先于 abstract）。
const class_open_priority = ModifierPriority{ .items = &class_open_implied_by };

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
            // cjc `INTERFACE_BODY_FUNCDECL_MODIFIERS` 不包含 `abstract`：interface 成员默认抽象，
            // 显式写 `abstract` 按不允许的修饰符报告，而不是冗余告警。
            .interface_body => .{ .set = maskOf(&.{ .public, .static, .open, .override, .redef, .mut, .unsafe, .operator, .const_, .common, .specific }) },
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
            // cjc `INTERFACE_BODY_PROP_MODIFIERS` 同样不包含 `abstract`。
            .interface_body => .{ .set = maskOf(&.{ .public, .static, .open, .override, .redef, .mut, .common, .specific }) },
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
            .open => .{ .implied_by = class_open_priority },
            .public => .{ .implied_by = sealed_only },
            else => null,
        },
        .interface => switch (mod) {
            .public => .{ .implied_by = sealed_only },
            .open => .{
                .always = true,
                .implied_by = sealed_only,
                // cjc `DiagRedundantModifiers(*mod)` 统一使用接口成员主提示参数，顶层 open interface
                // 的关联文案同样是 `interface member implies 'open'`（ParserDiag.cpp:1547-1566）。
                .always_hint = "interface member implies 'open'",
            },
            else => null,
        },
        .func => switch (scope) {
            .interface_body => switch (mod) {
                // cjc `INTERFACE_MEMBER_WARNING_MODIFIERS` 仅对 `public` 与 `open` 告警；
                // `abstract` 不在允许表内，由 `allowed` 报非法修饰符。
                .public, .open => .{ .always = true },
                else => null,
            },
            .class_body, .abstract_class_body => switch (mod) {
                .open => .{ .implied_by = abstract_only },
                else => null,
            },
            else => null,
        },
        .prop => switch (scope) {
            .interface_body => switch (mod) {
                .public, .open => .{ .always = true },
                else => null,
            },
            .class_body, .abstract_class_body => switch (mod) {
                .open => .{ .implied_by = abstract_only },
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

/// 检查单条声明的修饰符序列，覆盖允许表、冲突表与重复修饰符，并按需附加两条 `const` 耦合规则。
///
/// 冗余修饰符告警由 lint 规则 `opencj::style_redundant_modifier` 承担，本函数保留 `allowed`、
/// `conflicts`、`redundant` 与 `modifierName` 供 lint 复用。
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
        }

        traversed.insert(mod);
    }
}

test "redundant 表覆盖顶层 open interface 并给出 cjc 关联文案" {
    const open_rule = redundant(.interface, .top_level, .open).?;
    try std.testing.expect(open_rule.always);
    try std.testing.expect(open_rule.implied_by.contains(.sealed));
    try std.testing.expectEqualStrings("interface member implies 'open'", open_rule.always_hint.?);
    try std.testing.expect(redundant(.interface, .top_level, .public).?.implied_by.contains(.sealed));
}

test "redundant 隐含来源按显式优先级迭代而非枚举顺序" {
    const open_rule = redundant(.class, .top_level, .open).?;
    var it = open_rule.implied_by.iterator();
    try std.testing.expectEqual(@as(?Modifier, .sealed), it.next());
    try std.testing.expectEqual(@as(?Modifier, .abstract), it.next());
    try std.testing.expectEqual(@as(?Modifier, null), it.next());
    try std.testing.expect(open_rule.implied_by.contains(.sealed));
    try std.testing.expect(open_rule.implied_by.contains(.abstract));
}

test "interface 成员不允许 abstract，仅 public/open 按成员隐含告警" {
    try std.testing.expectEqual(Verdict.illegal, allowed(.func, .interface_body, .abstract));
    try std.testing.expectEqual(Verdict.illegal, allowed(.prop, .interface_body, .abstract));
    try std.testing.expect(redundant(.func, .interface_body, .abstract) == null);
    try std.testing.expect(redundant(.prop, .interface_body, .abstract) == null);
    try std.testing.expect(redundant(.func, .interface_body, .public).?.always);
    try std.testing.expect(redundant(.func, .interface_body, .open).?.always);
    try std.testing.expect(redundant(.prop, .interface_body, .public).?.always);
    try std.testing.expect(redundant(.prop, .interface_body, .open).?.always);
}
