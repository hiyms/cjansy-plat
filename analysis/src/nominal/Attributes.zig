// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 名义类型属性派生与继承/扩展策略检查。
//!
//! 统一回答抽象性（`Abstractness`）、可继承性（`Inheritability`）与内置接口策略
//! （`BuiltinInterfacePolicy`），避免在多个阶段分散拼凑 `is_open`/`is_abstract`/`is_sealed`。

const std = @import("std");
const common = @import("common");
const ids = @import("../ids.zig");
const emitter = @import("../diag/Emitter.zig");
const pkg_state_mod = @import("../db/PackageState.zig");

const DefEntry = pkg_state_mod.DefEntry;
const DefFlags = pkg_state_mod.DefFlags;
const DefId = ids.DefId;
const PackageId = ids.PackageId;
const SymbolKind = ids.SymbolKind;

/// 名义类型的抽象性。
pub const Abstractness = enum(u8) {
    concrete,
    abstract,
};

/// 名义类型的可继承性。
pub const Inheritability = enum(u8) {
    /// 不可继承（无 `open`/`abstract`/`sealed` 的类，以及 `struct`/`enum`）。
    closed,
    /// 可跨包继承（`open`/`abstract` 类或普通 `interface`）。
    open,
    /// 仅同包可继承（`sealed` 类或 `sealed interface`）。
    sealed,
};

/// 内置接口的继承/实现/扩展限制策略。
pub const BuiltinInterfacePolicy = enum(u8) {
    none,
    /// `CType`：不可继承、不可显式实现、不可被 `extend` 实现。
    c_type,
    /// `Any`：不可被 `extend` 显式实现。
    any_iface,
    /// `Copy`：仅 `struct` 可实现。
    copy_iface,
    /// `ThreadContext`：继承与实现受白名单限制。
    thread_context,
};

/// 名义类型派生属性汇总。
pub const NominalAttributes = struct {
    abstractness: Abstractness = .concrete,
    inheritability: Inheritability = .closed,
    builtin_policy: BuiltinInterfacePolicy = .none,
};

/// 从声明种类、修饰符标志与内置接口策略派生 `NominalAttributes`。
///
/// 派生规则集中在本函数一处：
/// - `class`：带 `abstract` 时为 `.abstract`；带 `sealed` 时可继承性为 `.sealed`，带 `open`/`abstract` 为 `.open`，否则 `.closed`。
/// - `interface`：始终 `.abstract`；带 `sealed` 时为 `.sealed`，否则 `.open`。
/// - `struct`/`enum`：始终 `.concrete` 与 `.closed`。
pub fn derive(kind: SymbolKind, flags: DefFlags, builtin_policy: BuiltinInterfacePolicy) NominalAttributes {
    return switch (kind) {
        .class_ => .{
            .abstractness = if (flags.is_abstract) .abstract else .concrete,
            .inheritability = if (flags.is_sealed)
                .sealed
            else if (flags.is_open or flags.is_abstract)
                .open
            else
                .closed,
            .builtin_policy = builtin_policy,
        },
        .interface_ => .{
            .abstractness = .abstract,
            .inheritability = if (flags.is_sealed) .sealed else .open,
            .builtin_policy = builtin_policy,
        },
        .struct_, .enum_ => .{
            .abstractness = .concrete,
            .inheritability = .closed,
            .builtin_policy = builtin_policy,
        },
        else => .{},
    };
}

/// 根据类型名称与是否属于标准库核心包判定内置接口策略。
pub fn detectBuiltinPolicy(name: []const u8, is_std_core: bool) BuiltinInterfacePolicy {
    if (!is_std_core) return .none;
    if (std.mem.eql(u8, name, "CType")) return .c_type;
    if (std.mem.eql(u8, name, "Any")) return .any_iface;
    if (std.mem.eql(u8, name, "Copy")) return .copy_iface;
    if (std.mem.eql(u8, name, "ThreadContext")) return .thread_context;
    return .none;
}

/// 获取 `DefEntry` 的 `NominalAttributes`（预编译条目若尚未填充则按 `flags` 现场派生）。
pub inline fn ofEntry(entry: *const DefEntry) NominalAttributes {
    if (entry.nominal) |n| return n;
    return derive(entry.kind, entry.flags, .none);
}

/// 检查 `sealed` 非抽象类规则与 `abstract`/`open` 成员可见性规则。
///
/// 指针内存约定：`diags` 与 `alloc` 由调用方传入，诊断文本分配在 `alloc` 中。
pub fn checkNominalSelfRules(
    alloc: std.mem.Allocator,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
    file: common.FileId,
    decl_range: common.TextRange,
    entry: *const DefEntry,
) std.mem.Allocator.Error!void {
    const attrs = ofEntry(entry);
    // 1. 非抽象类不能声明为 `sealed`
    if (entry.kind == .class_ and attrs.abstractness == .concrete and attrs.inheritability == .sealed) {
        try emitter.emit(diags, alloc, file, decl_range, .typeck, .sema_non_abstract_class_cannot_be_sealed);
    }
}

/// 检查类成员的 `abstract`/`open` 可见性要求（仅允许 `public` 或 `protected`）。
///
/// 指针内存约定：`diags` 与 `alloc` 由调用方传入，诊断文本分配在 `alloc` 中。
pub fn checkMemberVisibility(
    alloc: std.mem.Allocator,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
    file: common.FileId,
    member_range: common.TextRange,
    owner_kind: SymbolKind,
    member: *const DefEntry,
) std.mem.Allocator.Error!void {
    if (owner_kind != .class_) return;
    if (member.kind != .method and member.kind != .prop) return;
    if (member.flags.is_open or member.flags.is_abstract) {
        if (member.declared_vis != .public and member.declared_vis != .protected) {
            try emitter.emit(diags, alloc, file, member_range, .typeck, .sema_invalid_member_visibility_in_class);
        }
    }
}

/// 检查一条继承或接口实现边的策略合法性（替代原 `resolve/package.zig` 中零散的 `is_open`/`is_sealed` 分支）。
///
/// 指针内存约定：`diags` 与 `alloc` 由调用方传入，诊断文本分配在 `alloc` 中。
pub fn checkSuperEdge(
    alloc: std.mem.Allocator,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
    file: common.FileId,
    decl_range: common.TextRange,
    derived_pkg: PackageId,
    derived: *const DefEntry,
    super_entry: *const DefEntry,
    is_object: bool,
    super_is_thread_context: bool,
    thread_context_whitelisted: bool,
) std.mem.Allocator.Error!void {
    const super_attrs = ofEntry(super_entry);

    if (super_entry.kind == .class_) {
        if (!is_object) {
            switch (super_attrs.inheritability) {
                .closed => try emitter.emit(diags, alloc, file, decl_range, .typeck, .sema_inherit_non_open_class),
                .sealed => {
                    if (super_entry.id.pkg != derived_pkg) {
                        try emitter.emit(diags, alloc, file, decl_range, .typeck, .sema_cannot_inherit_sealed);
                    }
                },
                .open => {},
            }
        }
        return;
    }

    if (super_entry.kind == .interface_) {
        // `ThreadContext` 顶层接口可能来自预编译索引（未填充 `nominal.builtin_policy`），按名字与包路径判定。
        if (super_is_thread_context) {
            if (ofEntry(derived).inheritability != .closed) {
                try emitter.emit(diags, alloc, file, decl_range, .typeck, .sema_inherit_thread_context_not_open);
            } else if (!thread_context_whitelisted) {
                try emitter.emit(diags, alloc, file, decl_range, .typeck, .sema_inherit_thread_context_invalid);
            }
            return;
        }
        // `sealed interface` 不允许在包外继承或实现
        if (super_attrs.inheritability == .sealed and super_entry.id.pkg != derived_pkg) {
            try emitter.emit(diags, alloc, file, decl_range, .typeck, .sema_cannot_inherit_sealed);
        }

        // 内置接口策略
        switch (super_attrs.builtin_policy) {
            .c_type => {
                if (derived.kind == .interface_) {
                    try emitter.emit(diags, alloc, file, decl_range, .typeck, .sema_interface_is_not_inheritable);
                } else {
                    try emitter.emit(diags, alloc, file, decl_range, .typeck, .sema_interface_is_not_implementable);
                }
            },
            .copy_iface => {
                if (derived.kind != .struct_ and derived.kind != .interface_) {
                    try emitter.emit(diags, alloc, file, decl_range, .typeck, .sema_interface_is_not_implementable);
                }
            },
            .thread_context => {
                // 与 cjc CheckThreadContextInheritance 一致：带 open 的声明先报 not_open，否则非白名单报 invalid。
                if (ofEntry(derived).inheritability != .closed) {
                    try emitter.emit(diags, alloc, file, decl_range, .typeck, .sema_inherit_thread_context_not_open);
                } else if (!thread_context_whitelisted) {
                    try emitter.emit(diags, alloc, file, decl_range, .typeck, .sema_inherit_thread_context_invalid);
                }
            },
            .any_iface, .none => {},
        }
    }
}

/// 检查 `extend` 实现接口的策略合法性（`Any`/`CType` 不可作为 `extend` 实现接口、`sealed` 包外限制）。
///
/// 指针内存约定：`diags` 与 `alloc` 由调用方传入，诊断文本分配在 `alloc` 中。
pub fn checkExtendInterface(
    alloc: std.mem.Allocator,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
    file: common.FileId,
    decl_range: common.TextRange,
    extend_pkg: PackageId,
    iface_entry: *const DefEntry,
) std.mem.Allocator.Error!void {
    const attrs = ofEntry(iface_entry);
    if (attrs.inheritability == .sealed and iface_entry.id.pkg != extend_pkg) {
        try emitter.emit(diags, alloc, file, decl_range, .typeck, .sema_cannot_inherit_sealed);
    }
    switch (attrs.builtin_policy) {
        .c_type, .any_iface => {
            try emitter.emit(diags, alloc, file, decl_range, .typeck, .sema_interface_is_not_extendable);
        },
        else => {},
    }
}
