// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! `const` 函数、`const` 构造器与 `const` 成员规则检查。
//!
//! 覆盖以下规则：
//! - `const func` 体内不允许定义 `var`（`sema_cannot_define_var_in_const_funciton`）；
//! - 包含 `const` 成员函数的类/结构体必须至少拥有一个 `const` 构造器（`sema_no_const_init`）；
//! - 拥有 `const` 构造器的类/结构体不允许包含 `var` 实例成员变量（`sema_class_const_init_with_var`）；
//! - 子类型非 `const` 成员覆写或实现父类型同签名 `const` 成员时报告 `sema_inherit_member_kind_inconsistent`。

const std = @import("std");
const common = @import("common");
const ids = @import("../ids.zig");
const diag_ids = @import("../diag/Ids.zig");
const file_state_mod = @import("../db/FileState.zig");
const db_mod = @import("../db/Database.zig");
const nominal_model = @import("../nominal/Model.zig");

const Database = db_mod.Database;
const DefId = ids.DefId;
const PlatformError = file_state_mod.PlatformError;

/// 检查 `const func` / `const init` / `const primary_ctor` 体中是否定义了 `var` 局部变量。
pub fn checkConstBodyNoVar(checker: anytype, body: *const common.BlockExpr) PlatformError!void {
    try scanBlockForVar(checker, body);
}

/// 递归扫描语句块并在发现 `var` 声明时报告 `sema_cannot_define_var_in_const_funciton`。
fn scanBlockForVar(checker: anytype, blk: *const common.BlockExpr) PlatformError!void {
    for (blk.stmts) |*stmt| {
        switch (stmt.*) {
            .binding => |b| {
                if (b.kind == .var_) {
                    try checker.emitDiagWithId(
                        .sema_cannot_define_var_in_const_funciton,
                        b.range,
                        "const 函数内不允许定义 var 可变变量",
                    );
                }
                if (b.init) |ie| try scanExprForVar(checker, ie);
            },
            .expr => |es| try scanExprForVar(checker, es.value),
            .item => {},
        }
    }
    if (blk.tail) |tail| try scanExprForVar(checker, tail);
}

/// 递归扫描子表达式中的嵌套块以检查 `var` 声明（不穿透嵌套非 `const` 函数/lambda）。
fn scanExprForVar(checker: anytype, expr: *const common.HirExpr) PlatformError!void {
    switch (expr.*) {
        .block => |*b| try scanBlockForVar(checker, b),
        .if_expr => |ie| {
            try scanBlockForVar(checker, ie.then_branch);
            if (ie.else_branch) |eb| try scanExprForVar(checker, eb);
        },
        .while_expr => |we| try scanBlockForVar(checker, we.body),
        .do_while_expr => |dw| try scanBlockForVar(checker, dw.body),
        .for_in_expr => |fi| try scanBlockForVar(checker, fi.body),
        .match_expr => |me| {
            for (me.cases) |mc| switch (mc) {
                .pattern => |pc| try scanBlockForVar(checker, pc.body),
                .expr => |ec| try scanBlockForVar(checker, ec.body),
            };
        },
        .try_expr => |te| {
            try scanBlockForVar(checker, te.body);
            for (te.clauses) |cl| switch (cl) {
                .catch_ => |cc| try scanBlockForVar(checker, cc.body),
                .handle => |hc| try scanBlockForVar(checker, hc.body),
            };
            if (te.finally) |fin| try scanBlockForVar(checker, fin);
        },
        .unsafe => |us| try scanBlockForVar(checker, us.body),
        .synchronized => |sy| try scanBlockForVar(checker, sy.body),
        else => {},
    }
}

/// 检查容器声明（`class`/`struct`）的 `const` 成员一致性规则。
pub fn checkContainerConstRules(
    checker: anytype,
    container_def: DefId,
    container_kind: enum { class_, struct_ },
    members: []const common.HirItem,
) PlatformError!void {
    const db: *Database = checker.db;

    var has_const_init = false;
    var first_const_init_range: ?common.TextRange = null;
    var has_any_explicit_init = false;
    var first_const_instance_func_range: ?common.TextRange = null;
    var first_instance_var_range: ?common.TextRange = null;

    for (members) |*mem| {
        switch (mem.*) {
            .init => |in| {
                has_any_explicit_init = true;
                if (hasConstMod(in.modifiers)) {
                    has_const_init = true;
                    if (first_const_init_range == null) first_const_init_range = in.range;
                }
            },
            .primary_ctor => |pc| {
                has_any_explicit_init = true;
                if (hasConstMod(pc.modifiers)) {
                    has_const_init = true;
                    if (first_const_init_range == null) first_const_init_range = pc.range;
                }
                for (pc.params) |p| {
                    if (p == .param and p.param.binding == .var_) {
                        if (first_instance_var_range == null) first_instance_var_range = p.param.range;
                    }
                }
            },
            .func => |f| {
                if (hasConstMod(f.modifiers) and !hasStaticMod(f.modifiers)) {
                    if (first_const_instance_func_range == null) first_const_instance_func_range = f.range;
                }
            },
            .binding => |b| {
                if (b.kind == .var_ and !hasStaticMod(b.modifiers)) {
                    if (first_instance_var_range == null) first_instance_var_range = b.range;
                }
            },
            else => {},
        }
    }

    // 规则 1：包含 `const` 构造器的类不允许存在 `var` 实例成员变量（`struct` 允许在 `const init` 类型中声明 `var`）。
    if (container_kind == .class_ and has_const_init) {
        if (first_instance_var_range) |vr| {
            try checker.emitDiagWithId(
                .sema_class_const_init_with_var,
                vr,
                "包含 const 构造器的类不允许定义 var 实例成员变量",
            );
        }
    }

    // 规则 2：包含 `const` 实例成员函数的类/结构体必须拥有 `const` 构造器（无显式构造器且含 var 时无默认 const 构造器）。
    if (first_const_instance_func_range) |fr| {
        const has_implicit_const_init = !has_any_explicit_init and first_instance_var_range == null;
        if (!has_const_init and !has_implicit_const_init) {
            try checker.emitDiagWithId(
                .sema_no_const_init,
                fr,
                "包含 const 实例成员函数的类型必须提供 const 构造器",
            );
        }
    }

    // 规则 3：子类型非 `const` 成员覆写/实现父类型同签名 `const` 成员。
    const model = (db.nominalModel(container_def) catch return) orelse return;
    for (model.pairs) |pair| {
        if (pair.relation != .overrides and pair.relation != .implements and pair.relation != .redefines) continue;
        const sub_entry = db.getDef(pair.derived) catch continue;
        if (sub_entry.flags.is_const) continue;
        if (sub_entry.kind != .func_ and sub_entry.kind != .prop) continue;
        const sup_entry = db.getDef(pair.base) catch continue;
        if (!sup_entry.flags.is_const) continue;
        const diag_range = if (sub_entry.origin) |o| switch (o) {
            .member => |m| if (m.member_idx < members.len) members[m.member_idx].range() else common.TextRange.zero,
            else => common.TextRange.zero,
        } else common.TextRange.zero;
        try checker.emitDiagWithId(
            .sema_inherit_member_kind_inconsistent,
            diag_range,
            "子类型覆写或实现父类型 const 成员时必须同时使用 const 修饰",
        );
    }
}

/// 判定修饰符切片中是否包含 `const`。
fn hasConstMod(mods: []const common.Modifier) bool {
    for (mods) |m| if (m == .const_) return true;
    return false;
}

/// 判定修饰符切片中是否包含 `static`。
fn hasStaticMod(mods: []const common.Modifier) bool {
    for (mods) |m| if (m == .static) return true;
    return false;
}
