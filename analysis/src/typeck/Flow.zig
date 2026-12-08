// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 控制流与初始化状态追踪（`FlowState`）及构造器/静态字段/初始化顺序检查。

const std = @import("std");
const common = @import("common");
const ids = @import("../ids.zig");
const file_state_mod = @import("../db/FileState.zig");
const pkg_state_mod = @import("../db/PackageState.zig");
const db_mod = @import("../db/Database.zig");
const diag_emitter = @import("../diag/Emitter.zig");
const package_mod = @import("../resolve/package.zig");
const context_mod = @import("Context.zig");

const Database = db_mod.Database;
const DefId = ids.DefId;
const PlatformError = file_state_mod.PlatformError;

/// 控制流与初始化路径状态。
pub const FlowState = struct {
    reachable: bool = true,
    /// 按所属类型实例字段下标的位图；仅在实例构造器与静态初始化器路径有效。
    members_initialized: std.DynamicBitSetUnmanaged = .{},
    /// 按文件 `resolve_data.locals` 下标的局部符号初始化位图。
    locals_initialized: std.DynamicBitSetUnmanaged = .{},
    /// 按文件 `resolve_data.locals` 下标的局部符号已越过定义点位图。
    locals_defined: std.DynamicBitSetUnmanaged = .{},
    this_called: bool = false,
    super_called: bool = false,

    /// 初始化空路径状态并分配指定容量的成员与局部符号位图。
    pub fn init(alloc: std.mem.Allocator, member_count: usize, local_count: usize) std.mem.Allocator.Error!FlowState {
        return .{
            .reachable = true,
            .members_initialized = try std.DynamicBitSetUnmanaged.initEmpty(alloc, member_count),
            .locals_initialized = try std.DynamicBitSetUnmanaged.initEmpty(alloc, local_count),
            .locals_defined = try std.DynamicBitSetUnmanaged.initEmpty(alloc, local_count),
            .this_called = false,
            .super_called = false,
        };
    }

    /// 释放位图缓冲。
    pub fn deinit(self: *FlowState, alloc: std.mem.Allocator) void {
        self.members_initialized.deinit(alloc);
        self.locals_initialized.deinit(alloc);
        self.locals_defined.deinit(alloc);
    }

    /// 克隆当前状态供分支探索使用；返回的新状态由调用者使用同一 `alloc` 调用 `deinit` 释放。
    pub fn fork(self: *const FlowState, alloc: std.mem.Allocator) std.mem.Allocator.Error!FlowState {
        return .{
            .reachable = self.reachable,
            .members_initialized = try self.members_initialized.clone(alloc),
            .locals_initialized = try self.locals_initialized.clone(alloc),
            .locals_defined = try self.locals_defined.clone(alloc),
            .this_called = self.this_called,
            .super_called = self.super_called,
        };
    }

    /// 将另一分支状态 `other` 汇合到当前状态：已初始化集合取交集，可达性取并集。
    pub fn join(self: *FlowState, other: *const FlowState) void {
        if (!self.reachable and other.reachable) {
            self.reachable = true;
            if (self.members_initialized.bit_length == other.members_initialized.bit_length) {
                self.members_initialized.setUnion(other.members_initialized);
            }
            if (self.locals_initialized.bit_length == other.locals_initialized.bit_length) {
                self.locals_initialized.setUnion(other.locals_initialized);
            }
            self.this_called = other.this_called;
            self.super_called = other.super_called;
            return;
        }
        if (!other.reachable) return;
        self.reachable = self.reachable or other.reachable;
        if (self.members_initialized.bit_length == other.members_initialized.bit_length) {
            self.members_initialized.setIntersection(other.members_initialized);
        }
        if (self.locals_initialized.bit_length == other.locals_initialized.bit_length) {
            self.locals_initialized.setIntersection(other.locals_initialized);
        }
        self.this_called = self.this_called and other.this_called;
        self.super_called = self.super_called and other.super_called;
    }

    /// 标记第 `idx` 个成员字段已完成初始化。
    pub inline fn markMember(self: *FlowState, idx: usize) void {
        if (idx < self.members_initialized.bit_length) {
            self.members_initialized.set(idx);
        }
    }

    /// 标记全部成员字段已完成初始化（如 `this(...)` 委托构造后）。
    pub inline fn markAllMembers(self: *FlowState) void {
        self.members_initialized.setRangeValue(.{ .start = 0, .end = self.members_initialized.bit_length }, true);
    }

    /// 查询第 `idx` 个成员字段是否已完成初始化。
    pub inline fn isMemberInitialized(self: *const FlowState, idx: usize) bool {
        if (idx >= self.members_initialized.bit_length) return true;
        return self.members_initialized.isSet(idx);
    }

    /// 标记第 `idx` 个局部符号已完成初始化。
    pub inline fn markLocal(self: *FlowState, idx: usize) void {
        if (idx < self.locals_initialized.bit_length) {
            self.locals_initialized.set(idx);
        }
    }

    /// 清除第 `idx` 个局部符号的已初始化标记（如进入循环重新声明）。
    pub inline fn unmarkLocal(self: *FlowState, idx: usize) void {
        if (idx < self.locals_initialized.bit_length) {
            self.locals_initialized.unset(idx);
        }
    }

    /// 查询第 `idx` 个局部符号是否已完成初始化。
    pub inline fn isLocalInitialized(self: *const FlowState, idx: usize) bool {
        if (idx >= self.locals_initialized.bit_length) return true;
        return self.locals_initialized.isSet(idx);
    }

    /// 标记第 `idx` 个局部符号已越过定义点。
    pub inline fn markLocalDefined(self: *FlowState, idx: usize) void {
        if (idx < self.locals_defined.bit_length) {
            self.locals_defined.set(idx);
        }
    }

    /// 查询第 `idx` 个局部符号是否已越过定义点。
    pub inline fn isLocalDefined(self: *const FlowState, idx: usize) bool {
        if (idx >= self.locals_defined.bit_length) return true;
        return self.locals_defined.isSet(idx);
    }

    /// 校验在构造器出口处所有受追踪成员是否均已初始化；返回首个未初始化成员下标或 `null`。
    pub fn requireComplete(self: *const FlowState) ?usize {
        if (!self.reachable) return null;
        var i: usize = 0;
        while (i < self.members_initialized.bit_length) : (i += 1) {
            if (!self.members_initialized.isSet(i)) return i;
        }
        return null;
    }
};

/// 容器内受追踪的字段信息（用于构造器出口完整性与初始化顺序检查）。
pub const TrackedField = struct {
    def_id: DefId,
    name: []const u8,
    range: common.TextRange,
    is_static: bool,
    has_init: bool,
    /// 是否为主构造器声明的成员形参字段（在主构造器内由形参自动初始化）。
    is_primary_param: bool = false,
};

/// 收集容器声明的全部直接成员变量字段信息。
///
/// 指针内存约定：返回切片由调用者传入的 `alloc` 分配，使用结束后由调用者负责释放。
pub fn collectContainerFields(
    db: *Database,
    alloc: std.mem.Allocator,
    owner_def: DefId,
    members: []const common.HirItem,
) PlatformError![]TrackedField {
    var list: std.ArrayListUnmanaged(TrackedField) = .empty;
    errdefer list.deinit(alloc);

    const owner_entry = db.getDef(owner_def) catch return list.toOwnedSlice(alloc);
    for (owner_entry.members) |m_def| {
        const me = db.getDef(m_def) catch continue;
        if (me.kind != .field) continue;
        var has_init = false;
        var is_primary_param = false;
        var decl_range = common.TextRange.zero;
        if (me.origin) |orig| {
            if (orig == .binding_var) {
                if (orig.binding_var.member_idx) |midx| {
                    if (midx < members.len and members[midx] == .binding) {
                        has_init = members[midx].binding.init != null;
                        decl_range = members[midx].binding.range;
                    }
                }
            } else {
                is_primary_param = true;
            }
        } else {
            is_primary_param = true;
        }
        try list.append(alloc, .{
            .def_id = m_def,
            .name = db.strings.get(me.name),
            .range = decl_range,
            .is_static = me.flags.is_static,
            .has_init = has_init,
            .is_primary_param = is_primary_param,
        });
    }
    return list.toOwnedSlice(alloc);
}

/// 校验容器内全部成员的构造器初始化完整性、`this`/`super` 位置与实参、父类无参构造器、
/// 静态成员初始化、递归构造与成员初始化顺序。
pub fn checkContainerInitRules(
    db: *Database,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
    arena: std.mem.Allocator,
    file: common.FileId,
    owner_def: DefId,
    members: []const common.HirItem,
) PlatformError!void {
    const owner_entry = db.getDef(owner_def) catch return;
    if (owner_entry.kind != .class_ and owner_entry.kind != .struct_) return;

    const fields = try collectContainerFields(db, db.gpa, owner_def, members);
    defer db.gpa.free(fields);

    // 1. 静态成员未初始化检查
    var has_static_init = false;
    var static_init_body: ?*const common.BlockExpr = null;
    var static_init_range = common.TextRange.zero;
    for (members) |*mem| {
        if (mem.* == .init) {
            if (std.mem.indexOfScalar(common.Modifier, mem.init.modifiers, .static) != null) {
                has_static_init = true;
                static_init_body = mem.init.body;
                static_init_range = mem.init.range;
            }
        }
    }
    for (fields) |f| {
        if (!f.is_static or f.has_init) continue;
        if (!has_static_init) {
            try diag_emitter.emit(diags, arena, file, f.range, .typeck, .sema_type_uninitialized_static_field);
        } else if (static_init_body) |body| {
            if (!blockAssignsField(body, f.name)) {
                try diag_emitter.emit(diags, arena, file, static_init_range, .typeck, .sema_type_uninitialized_static_field);
            }
        }
    }

    // 2. 成员声明初始化顺序检查：字段初值中不得引用声明在后且未初始化的同类字段
    for (members, 0..) |*mem, idx| {
        if (mem.* != .binding) continue;
        const init_e = mem.binding.init orelse continue;
        const cur_static = std.mem.indexOfScalar(common.Modifier, mem.binding.modifiers, .static) != null;
        for (members[idx + 1 ..]) |*later| {
            if (later.* != .binding) continue;
            const later_static = std.mem.indexOfScalar(common.Modifier, later.binding.modifiers, .static) != null;
            if (later_static != cur_static) continue;
            if (patternFirstIdentName(later.binding.pattern)) |later_name| {
                if (exprMentionsIdent(init_e, later_name)) {
                    try diag_emitter.emit(diags, arena, file, init_e.range(), .typeck, .sema_member_used_before_init);
                }
            }
        }
    }

    // 3. 检查父类是否存在无参构造器（当 class 存在直接父类且构造器未显式调用 this/super 时需要）
    const super_needs_explicit_call = try superClassLacksNoArgCtor(db, owner_def);

    // 4. 构造器体逐项检查（this/super 位置、实参引用成员、主构造器禁 this、出口未初始化字段、父类无参构造器、递归构造）
    var ctor_count: usize = 0;
    var this_delegators: usize = 0;
    for (members) |*mem| {
        switch (mem.*) {
            .init => |in| {
                if (std.mem.indexOfScalar(common.Modifier, in.modifiers, .static) != null) continue;
                ctor_count += 1;
                const info = try checkCtorBody(db, diags, arena, file, owner_def, fields, in.body, in.range, false, super_needs_explicit_call);
                if (info.calls_this) this_delegators += 1;
            },
            .primary_ctor => |pc| {
                ctor_count += 1;
                const info = try checkCtorBody(db, diags, arena, file, owner_def, fields, pc.body, pc.range, true, super_needs_explicit_call);
                if (info.calls_this) this_delegators += 1;
            },
            else => {},
        }
    }
    // 全部实例构造器均通过 `this(...)` 委托而无基础构造器时必然构成递归构造环
    if (ctor_count > 0 and this_delegators == ctor_count) {
        for (members) |*mem| {
            if (mem.* == .init and std.mem.indexOfScalar(common.Modifier, mem.init.modifiers, .static) == null) {
                try diag_emitter.emit(diags, arena, file, mem.init.range, .typeck, .sema_recursive_constructor_call);
                break;
            }
        }
    }
}

/// 单个构造器体扫描结果。
const CtorBodySummary = struct {
    calls_this: bool = false,
    calls_super: bool = false,
};

/// 检查单个实例构造器或主构造器体内的初始化完整性与 `this`/`super` 规则。
fn checkCtorBody(
    db: *Database,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
    arena: std.mem.Allocator,
    file: common.FileId,
    owner_def: DefId,
    fields: []const TrackedField,
    body: *const common.BlockExpr,
    ctor_range: common.TextRange,
    is_primary: bool,
    super_needs_explicit_call: bool,
) PlatformError!CtorBodySummary {
    var summary: CtorBodySummary = .{};
    const is_open_or_abstract = try context_mod.isOpenOrAbstractClass(db, owner_def);

    var stmt_index: usize = 0;
    for (body.stmts) |*stmt| {
        const call_kind = stmtDelegateCtorCall(stmt);
        if (call_kind != .none) {
            if (stmt_index > 0) {
                try diag_emitter.emit(diags, arena, file, stmt.range(), .typeck, .sema_illegal_place_of_calling_this_or_super);
            }
            if (call_kind == .this_) {
                summary.calls_this = true;
                if (is_primary) {
                    try diag_emitter.emit(diags, arena, file, stmt.range(), .typeck, .sema_invalid_calling_this_in_primary_ctor);
                }
            } else if (call_kind == .super_) {
                summary.calls_super = true;
            }
            // 检查 this(...)/super(...) 实参是否引用当前类型实例成员
            if (stmt.* == .expr and stmt.expr.value.* == .call) {
                for (stmt.expr.value.call.args) |arg| {
                    for (fields) |f| {
                        if (!f.is_static and exprMentionsIdent(arg.value, f.name)) {
                            try diag_emitter.emit(diags, arena, file, arg.range, .typeck, .sema_member_in_ctor_args);
                            break;
                        }
                    }
                }
            }
        }

        // open/abstract 类构造器内禁止把 `this` 当作独立值表达式使用
        if (is_open_or_abstract and stmtUsesThisAsValue(stmt)) {
            try diag_emitter.emit(diags, arena, file, stmt.range(), .typeck, .sema_this_as_expr_in_ctor);
        }

        stmt_index += 1;
    }

    // 同时检查尾表达式（单语句构造器体如 `{ super(x) }` 在 HIR 中位于 `body.tail`）
    if (body.tail) |tail_e| {
        const tail_call_kind = exprDelegateCtorCall(tail_e);
        if (tail_call_kind != .none) {
            if (stmt_index > 0) {
                try diag_emitter.emit(diags, arena, file, tail_e.range(), .typeck, .sema_illegal_place_of_calling_this_or_super);
            }
            if (tail_call_kind == .this_) {
                summary.calls_this = true;
                if (is_primary) {
                    try diag_emitter.emit(diags, arena, file, tail_e.range(), .typeck, .sema_invalid_calling_this_in_primary_ctor);
                }
            } else if (tail_call_kind == .super_) {
                summary.calls_super = true;
            }
            if (tail_e.* == .call) {
                for (tail_e.call.args) |arg| {
                    for (fields) |f| {
                        if (!f.is_static and exprMentionsIdent(arg.value, f.name)) {
                            try diag_emitter.emit(diags, arena, file, arg.range, .typeck, .sema_member_in_ctor_args);
                            break;
                        }
                    }
                }
            }
        }
        if (is_open_or_abstract and exprUsesThisAsValue(tail_e)) {
            try diag_emitter.emit(diags, arena, file, tail_e.range(), .typeck, .sema_this_as_expr_in_ctor);
        }
    }

    // 检查省略 super(...) 时父类是否缺少无参构造器
    if (super_needs_explicit_call and !summary.calls_this and !summary.calls_super) {
        try diag_emitter.emit(diags, arena, file, ctor_range, .typeck, .sema_no_non_param_constructor_in_super_class);
    }

    // 出口处检查所有无声明初值的实例字段是否已完成初始化（调用 `this(...)` 后视为全部已初始化）
    if (!summary.calls_this) {
        for (fields) |f| {
            if (f.is_static or f.has_init) continue;
            if (is_primary and f.is_primary_param) continue;
            if (!blockAssignsField(body, f.name)) {
                try diag_emitter.emit(diags, arena, file, ctor_range, .typeck, .sema_class_uninitialized_field);
            }
        }
    }
    return summary;
}

/// 判定直接父类是否存在且没有可用的无参构造器。
fn superClassLacksNoArgCtor(db: *Database, owner_def: DefId) PlatformError!bool {
    const owner_entry = db.getDef(owner_def) catch return false;
    if (owner_entry.kind != .class_) return false;
    const nh = db.nominalHeaderOf(owner_def) catch return false;
    if (nh.supertypes.len == 0) return false;
    const super_ty = nh.supertypes[0];
    if (db.types.get(super_ty) != .nominal) return false;
    const super_def = db.types.get(super_ty).nominal.def;
    const super_entry = db.getDef(super_def) catch return false;
    if (super_entry.kind != .class_) return false;

    var has_any_ctor = false;
    var has_no_arg_ctor = false;
    for (super_entry.members) |m_def| {
        const me = db.getDef(m_def) catch continue;
        if ((me.kind == .constructor and !me.flags.is_static) or me.kind == .primary_ctor) {
            has_any_ctor = true;
            const sig = db.callableHeaderSig(.{ .def = m_def }) catch continue;
            var required_params: usize = 0;
            for (sig.params) |p| {
                if (!p.has_default) required_params += 1;
            }
            if (required_params == 0) {
                has_no_arg_ctor = true;
                break;
            }
        }
    }
    return has_any_ctor and !has_no_arg_ctor;
}

/// 构造器委托调用分类。
const DelegateKind = enum(u8) { none, this_, super_ };

/// 判定语句是否为构造器委托调用 `this(...)` 或 `super(...)`。
fn stmtDelegateCtorCall(stmt: *const common.HirStmt) DelegateKind {
    if (stmt.* != .expr) return .none;
    return exprDelegateCtorCall(stmt.expr.value);
}

/// 判定表达式是否为构造器委托调用 `this(...)` 或 `super(...)`。
fn exprDelegateCtorCall(e: *const common.HirExpr) DelegateKind {
    if (e.* != .call) return .none;
    if (e.call.callee.* != .path) return .none;
    const segs = e.call.callee.path.segments;
    if (segs.len != 1 or segs[0].name.is_raw) return .none;
    if (std.mem.eql(u8, segs[0].name.text, "this")) return .this_;
    if (std.mem.eql(u8, segs[0].name.text, "super")) return .super_;
    return .none;
}

/// 判定语句块是否对指定字段名（`x = ...` 或 `this.x = ...`）执行了赋值。
fn blockAssignsField(block: *const common.BlockExpr, field_name: []const u8) bool {
    for (block.stmts) |*stmt| {
        if (stmtAssignsField(stmt, field_name)) return true;
    }
    if (block.tail) |te| {
        if (exprAssignsField(te, field_name)) return true;
    }
    return false;
}

/// 判定单条语句是否对指定字段执行了赋值。
fn stmtAssignsField(stmt: *const common.HirStmt, field_name: []const u8) bool {
    return switch (stmt.*) {
        .expr => |e| exprAssignsField(e.value, field_name),
        .binding, .item => false,
    };
}

/// 判定表达式是否为对指定字段的直接赋值或在所有分支均赋值的控制流表达式。
fn exprAssignsField(expr: *const common.HirExpr, field_name: []const u8) bool {
    return switch (expr.*) {
        .assign => |a| lhsMatchesField(a.lhs, field_name),
        .block => |*b| blockAssignsField(b, field_name),
        .if_expr => |ie| blk: {
            const eb = ie.else_branch orelse break :blk false;
            break :blk blockAssignsField(ie.then_branch, field_name) and exprAssignsField(eb, field_name);
        },
        else => false,
    };
}

/// 判定赋值左值是否为当前类型的 `field_name` 或 `this.field_name`。
fn lhsMatchesField(lhs: *const common.HirExpr, field_name: []const u8) bool {
    return switch (lhs.*) {
        .path => |p| blk: {
            if (p.segments.len == 1) break :blk std.mem.eql(u8, p.segments[0].name.text, field_name);
            if (p.segments.len == 2 and !p.segments[0].name.is_raw and std.mem.eql(u8, p.segments[0].name.text, "this")) {
                break :blk std.mem.eql(u8, p.segments[1].name.text, field_name);
            }
            break :blk false;
        },
        .field => |f| blk: {
            if (!std.mem.eql(u8, f.name.text, field_name)) break :blk false;
            if (f.base.* == .path and f.base.path.segments.len == 1 and
                !f.base.path.segments[0].name.is_raw and
                std.mem.eql(u8, f.base.path.segments[0].name.text, "this"))
            {
                break :blk true;
            }
            break :blk false;
        },
        else => false,
    };
}

/// 判定语句中是否将 `this` 单独作为值表达式使用（如 `let a = this`、`f(this)`、`return this`）。
fn stmtUsesThisAsValue(stmt: *const common.HirStmt) bool {
    return switch (stmt.*) {
        .binding => |b| if (b.init) |ie| exprUsesThisAsValue(ie) else false,
        .item => |it| switch (it) {
            .binding => |b| if (b.init) |ie| exprUsesThisAsValue(ie) else false,
            else => false,
        },
        .expr => |e| exprUsesThisAsValue(e.value),
    };
}

/// 判定表达式中是否包含单独作为值使用的 `this`。
fn exprUsesThisAsValue(expr: *const common.HirExpr) bool {
    return switch (expr.*) {
        .path => |p| p.segments.len == 1 and !p.segments[0].name.is_raw and std.mem.eql(u8, p.segments[0].name.text, "this"),
        .return_expr => |r| if (r.value) |v| exprUsesThisAsValue(v) else false,
        .assign => |a| exprUsesThisAsValue(a.rhs),
        .call => |c| blk: {
            for (c.args) |arg| {
                if (exprUsesThisAsValue(arg.value)) break :blk true;
            }
            break :blk false;
        },
        .tuple_lit => |t| blk: {
            for (t.elements) |*el| {
                if (exprUsesThisAsValue(el)) break :blk true;
            }
            break :blk false;
        },
        else => false,
    };
}

/// 从简单绑定模式提取首个标识符名称。
fn patternFirstIdentName(pat: *const common.HirPattern) ?[]const u8 {
    return switch (pat.*) {
        .binding => |b| b.name.text,
        else => null,
    };
}

/// 判定表达式子树中是否引用了指定标识符（用于成员声明初始化顺序与构造器实参检查）。
fn exprMentionsIdent(expr: *const common.HirExpr, name: []const u8) bool {
    return switch (expr.*) {
        .path => |p| blk: {
            if (p.segments.len == 1 and std.mem.eql(u8, p.segments[0].name.text, name)) break :blk true;
            if (p.segments.len == 2 and !p.segments[0].name.is_raw and std.mem.eql(u8, p.segments[0].name.text, "this") and
                std.mem.eql(u8, p.segments[1].name.text, name)) break :blk true;
            break :blk false;
        },
        .field => |f| exprMentionsIdent(f.base, name) or
            (f.base.* == .path and f.base.path.segments.len == 1 and std.mem.eql(u8, f.base.path.segments[0].name.text, "this") and std.mem.eql(u8, f.name.text, name)),
        .binary => |b| exprMentionsIdent(b.lhs, name) or exprMentionsIdent(b.rhs, name),
        .unary => |u| exprMentionsIdent(u.operand, name),
        .call => |c| blk: {
            if (exprMentionsIdent(c.callee, name)) break :blk true;
            for (c.args) |arg| {
                if (exprMentionsIdent(arg.value, name)) break :blk true;
            }
            break :blk false;
        },
        .tuple_lit => |t| blk: {
            for (t.elements) |*el| {
                if (exprMentionsIdent(el, name)) break :blk true;
            }
            break :blk false;
        },
        .array_lit => |al| blk: {
            for (al.elements) |*el| {
                if (exprMentionsIdent(el.value, name)) break :blk true;
            }
            break :blk false;
        },
        else => false,
    };
}

test "FlowState 分支 fork 与 join 语义" {
    const gpa = std.testing.allocator;
    var s0 = try FlowState.init(gpa, 2, 2);
    defer s0.deinit(gpa);
    s0.markMember(0);

    var s1 = try s0.fork(gpa);
    defer s1.deinit(gpa);
    s1.markMember(1);
    s1.markLocal(0);

    var s2 = try s0.fork(gpa);
    defer s2.deinit(gpa);
    s2.markMember(1);

    s1.join(&s2);
    try std.testing.expect(s1.isMemberInitialized(0));
    try std.testing.expect(s1.isMemberInitialized(1));
    try std.testing.expect(!s1.isLocalInitialized(0));
    try std.testing.expect(s1.requireComplete() == null);
}
