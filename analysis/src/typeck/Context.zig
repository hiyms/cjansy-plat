// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 可调用体与容器的调用上下文帧（`CallableFrame`）及静态/实例/可变性/unsafe/const/open 构造器判定。

const std = @import("std");
const common = @import("common");
const ids = @import("../ids.zig");
const pkg_state_mod = @import("../db/PackageState.zig");
const db_mod = @import("../db/Database.zig");
const file_state_mod = @import("../db/FileState.zig");

const Database = db_mod.Database;
const DefId = ids.DefId;
const PlatformError = file_state_mod.PlatformError;
const SymbolRef = ids.SymbolRef;
const TypeId = ids.TypeId;

/// 可调用体或作用域帧的种类。
pub const CallableKind = enum(u8) {
    /// 模块顶层或容器成员体外的占位帧。
    top,
    func,
    main,
    method,
    prop_get,
    prop_set,
    init,
    primary_ctor,
    static_init,
    finalizer,
    lambda,
    nested_func,
    macro,
};

/// 当前上下文的静态性。
pub const Staticness = enum(u8) {
    static_,
    instance,
};

/// 当前上下文的可变性与常量性。
pub const Mutability = enum(u8) {
    immutable,
    mutable,
    const_,
};

/// 捕获记录的来源层级。
pub const CaptureKind = enum(u8) {
    direct,
    transitive,
};

/// 单条闭包/嵌套函数捕获记录。
pub const CaptureEntry = struct {
    target: SymbolRef,
    /// 捕获目标是否可变（`var` 局部、可变字段、`mut` 函数）。
    is_mut: bool,
    /// 捕获发生在哪一层帧；跨多层传递捕获记为 `transitive`。
    kind: CaptureKind,
    first_use: common.TextRange,
};

/// 调用上下文帧，统一承载静态性、可变性、`unsafe`、`const`、构造器与封闭容器信息。
pub const CallableFrame = struct {
    kind: CallableKind = .top,
    def: ?DefId = null,
    /// 封闭的名义类型或 `extend` 定义（用于 `this`/`super`、可见性与构造器归属判定）。
    owner: ?DefId = null,
    self_ty: ?TypeId = null,
    staticness: Staticness = .static_,
    mutability: Mutability = .immutable,
    unsafe_: bool = false,
    /// lambda 与嵌套函数的父帧；顶层可调用体为 `null`。
    parent: ?*const CallableFrame = null,
    /// 最近一层成员函数帧；捕获规则读取它的 `mut` 与构造器种类。
    enclosing_member_frame: ?*const CallableFrame = null,
    captures: []const CaptureEntry = &.{},
    frame_index: u32 = 0,

    /// 判定当前帧是否位于实例构造器（`init` 或主构造器）内部。
    pub inline fn isInstanceCtor(self: *const CallableFrame) bool {
        return self.kind == .init or self.kind == .primary_ctor;
    }

    /// 判定当前帧是否位于静态初始化器 `static init` 内部。
    pub inline fn isStaticCtor(self: *const CallableFrame) bool {
        return self.kind == .static_init;
    }

    /// 判定当前帧是否位于任意构造器（实例构造器或静态初始化器）内部。
    pub inline fn isAnyCtor(self: *const CallableFrame) bool {
        return self.isInstanceCtor() or self.isStaticCtor();
    }

    /// 判定当前帧是否位于 `mut` 成员方法或 `mut` 属性访问器内部。
    pub inline fn isMutMember(self: *const CallableFrame) bool {
        return self.mutability == .mutable and self.owner != null;
    }

    /// 判定当前帧是否位于 `const` 函数或 `const` 构造器内部。
    pub inline fn isConst(self: *const CallableFrame) bool {
        return self.mutability == .const_;
    }

    /// 判定当前帧是否处于静态上下文。
    pub inline fn isStatic(self: *const CallableFrame) bool {
        return self.staticness == .static_;
    }

    /// 返回当前帧的最近成员函数帧（若自身即成员帧则返回自身）。
    pub inline fn nearestMemberFrame(self: *const CallableFrame) ?*const CallableFrame {
        return switch (self.kind) {
            .method, .prop_get, .prop_set, .init, .primary_ctor, .static_init, .finalizer => self,
            else => self.enclosing_member_frame,
        };
    }

    /// 派生一个进入 `unsafe { ... }` 块的子帧，其余上下文属性保持不变。
    pub inline fn withUnsafe(self: *const CallableFrame) CallableFrame {
        var next = self.*;
        next.unsafe_ = true;
        return next;
    }

    /// 构造容器作用域帧（用于字段初始化、成员签名与无主体成员）。
    pub inline fn forContainer(owner_def: DefId, self_ty: ?TypeId) CallableFrame {
        return .{
            .kind = .top,
            .owner = owner_def,
            .self_ty = self_ty,
            .staticness = .instance,
            .mutability = .immutable,
            .unsafe_ = false,
        };
    }

    /// 构造静态成员初始化帧（用于 `static let`/`static var`/`static const` 字段初值）。
    pub inline fn forStaticFieldInit(owner_def: DefId, self_ty: ?TypeId, is_const: bool) CallableFrame {
        return .{
            .kind = .top,
            .owner = owner_def,
            .self_ty = self_ty,
            .staticness = .static_,
            .mutability = if (is_const) .const_ else .immutable,
            .unsafe_ = false,
        };
    }

    /// 构造顶层函数、`main` 或宏调用体帧。
    pub inline fn forTopCallable(
        kind: CallableKind,
        def_id: ?DefId,
        is_unsafe: bool,
        is_const: bool,
    ) CallableFrame {
        return .{
            .kind = kind,
            .def = def_id,
            .owner = null,
            .self_ty = null,
            .staticness = .static_,
            .mutability = if (is_const) .const_ else .immutable,
            .unsafe_ = is_unsafe,
        };
    }

    /// 构造容器成员函数、属性访问器、构造器或终结器帧。
    pub inline fn forMemberCallable(
        kind: CallableKind,
        def_id: ?DefId,
        owner_def: DefId,
        self_ty: ?TypeId,
        is_static: bool,
        is_mut: bool,
        is_const: bool,
        is_unsafe: bool,
    ) CallableFrame {
        const mut_kind: Mutability = if (is_const)
            .const_
        else if (is_mut)
            .mutable
        else
            .immutable;
        return .{
            .kind = kind,
            .def = def_id,
            .owner = owner_def,
            .self_ty = self_ty,
            .staticness = if (is_static or kind == .static_init) .static_ else .instance,
            .mutability = mut_kind,
            .unsafe_ = is_unsafe,
        };
    }

    /// 构造嵌套函数或 Lambda 帧：继承外层静态性与成员帧可变性，不继承外层 `unsafe { ... }` 块。
    pub inline fn forNestedCallable(
        parent_frame: *const CallableFrame,
        kind: CallableKind,
        is_unsafe: bool,
        is_const: bool,
    ) CallableFrame {
        const member_frame = parent_frame.nearestMemberFrame();
        const mut_kind: Mutability = if (is_const)
            .const_
        else if (member_frame) |mf|
            mf.mutability
        else
            parent_frame.mutability;
        return .{
            .kind = kind,
            .def = null,
            .owner = parent_frame.owner,
            .self_ty = parent_frame.self_ty,
            .staticness = parent_frame.staticness,
            .mutability = mut_kind,
            .unsafe_ = is_unsafe,
            .parent = parent_frame,
            .enclosing_member_frame = member_frame,
            .frame_index = parent_frame.frame_index + 1,
        };
    }

    /// 返回供 `AccessContext.enclosing_defs` 使用的封闭定义切片。
    pub inline fn ownerSlice(self: *const CallableFrame) []const DefId {
        return if (self.owner != null) @as(*const [1]DefId, &self.owner.?) else &.{};
    }
};

/// 顶层默认帧常量。
pub const root_frame: CallableFrame = .{};

/// 判定容器类型是否为 `open` 或 `abstract` 类（用于构造器内实例方法/属性访问限制）。
pub fn isOpenOrAbstractClass(db: *Database, owner_def: DefId) PlatformError!bool {
    const entry = db.getDef(owner_def) catch return false;
    if (entry.kind != .class_) return false;
    if (entry.nominal) |nom| {
        return nom.abstractness == .abstract or nom.inheritability != .closed;
    }
    return entry.flags.is_open or entry.flags.is_abstract or entry.flags.is_sealed;
}

/// 判定给定成员定义是否属于 `owner_def` 或其继承祖先链（类/接口/被扩展目标）。
pub fn isMemberOfOrInheritedBy(db: *Database, owner_def: DefId, member_def: DefId) PlatformError!bool {
    const member_entry = db.getDef(member_def) catch |err| switch (err) {
        error.FileCompacted => return err,
        else => return false,
    };
    const m_owner = member_entry.owner orelse return false;
    if (DefId.eql(m_owner, owner_def)) return true;

    const owner_entry = db.getDef(owner_def) catch |err| switch (err) {
        error.FileCompacted => return err,
        else => return false,
    };
    if (owner_entry.kind == .extend_) {
        const ps = db.packageState(owner_def.pkg) catch |err| switch (err) {
            error.FileCompacted => return err,
            else => return false,
        };
        if (ps.findExtend(owner_def)) |ext| {
            if (ext.target_kind == .nominal and DefId.eql(ext.target_kind.nominal, m_owner)) return true;
        }
        return false;
    }

    if (db.nominalModel(owner_def)) |model_opt| {
        if (model_opt) |model| {
            for (model.inherited) |im| {
                if (DefId.eql(im.def, member_def)) return true;
            }
            for (model.declared) |dm| {
                if (DefId.eql(dm.def, member_def)) return true;
            }
        }
    } else |_| {}
    return false;
}

test "CallableFrame 基本构造与属性继承" {
    const dummy_owner: DefId = .{ .pkg = ids.PackageId.fromIndex(1), .pkg_gen = 1, .idx = 1 };
    const member = CallableFrame.forMemberCallable(.method, null, dummy_owner, null, false, true, false, false);
    try std.testing.expect(!member.isStatic());
    try std.testing.expect(member.isMutMember());
    try std.testing.expect(!member.isAnyCtor());

    const nested = CallableFrame.forNestedCallable(&member, .lambda, false, false);
    try std.testing.expectEqual(Mutability.mutable, nested.mutability);
    try std.testing.expectEqual(Staticness.instance, nested.staticness);
    try std.testing.expectEqual(member.owner, nested.owner);
    try std.testing.expectEqual(@as(u32, 1), nested.frame_index);

    const unsafe_blk = nested.withUnsafe();
    try std.testing.expect(unsafe_blk.unsafe_);
    const inner_fn = CallableFrame.forNestedCallable(&unsafe_blk, .nested_func, false, false);
    try std.testing.expect(!inner_fn.unsafe_);
}
