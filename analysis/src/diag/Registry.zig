// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 诊断规则相位与前置依赖注册表（`Registry`）。

const Ids = @import("Ids.zig");

pub const Id = Ids.Id;

/// 诊断规则所属的分析相位。
pub const Phase = enum(u8) {
    decl,
    expand,
    package,
    nominal,
    body,
};

/// 规则执行的前置条件；用于级联抑制。
pub const Requires = struct {
    /// 输入类型与声明头已解析；出现 `TypeInterner.err_ty` 时跳过本规则。
    resolved: bool = true,
    /// 宏展开已完成；存在未展开的宏调用时跳过本规则。
    expanded: bool = true,
    /// 所属包与依赖包已解析；包未解析时跳过本规则。
    package_known: bool = true,
};

/// 单条规则的相位与前置条件描述。
pub const RuleMeta = struct {
    id: Id,
    phase: Phase,
    requires: Requires = .{},
};

/// 判定在当前上下文毒药标志下是否允许执行该规则。
pub inline fn shouldRun(
    req: Requires,
    has_err_ty: bool,
    has_unexpanded_macro: bool,
    has_unresolved_pkg: bool,
) bool {
    if (req.resolved and has_err_ty) return false;
    if (req.expanded and has_unexpanded_macro) return false;
    if (req.package_known and has_unresolved_pkg) return false;
    return true;
}
