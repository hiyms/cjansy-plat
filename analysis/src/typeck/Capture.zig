// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 闭包与嵌套函数捕获校验（`Capture`）：涵盖构造器、`mut` 函数、`finalizer`、`CFunc`、
//! 静态上下文、可变捕获单独使用、传递捕获与未初始化捕获规则。

const std = @import("std");
const common = @import("common");
const ids = @import("../ids.zig");
const file_state_mod = @import("../db/FileState.zig");
const db_mod = @import("../db/Database.zig");
const diag_emitter = @import("../diag/Emitter.zig");
const context_mod = @import("Context.zig");
const subtype_mod = @import("subtype.zig");

const CallableFrame = context_mod.CallableFrame;
const CaptureEntry = context_mod.CaptureEntry;
const Database = db_mod.Database;
const DefId = ids.DefId;
const PlatformError = file_state_mod.PlatformError;
const SymbolRef = ids.SymbolRef;

/// 捕获检查上下文参数。
pub const CaptureCheckContext = struct {
    db: *Database,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
    arena: std.mem.Allocator,
    file: common.FileId,
    frame: *const CallableFrame,
    /// 当前是否处于期望类型为 `CFunc` 的 lambda 体内。
    is_cfunc_lambda: bool = false,
};

/// 校验在嵌套函数或 lambda 中捕获 `this` 时的全部规则。
pub fn checkCaptureThis(ctx: CaptureCheckContext, range: common.TextRange) PlatformError!void {
    if (ctx.is_cfunc_lambda) {
        try diag_emitter.emit(ctx.diags, ctx.arena, ctx.file, range, .typeck, .sema_cfunc_cannot_capture_this);
        return;
    }

    const member_frame = ctx.frame.nearestMemberFrame() orelse return;
    const owner = member_frame.owner orelse return;
    const owner_entry = try ctx.db.getDef(owner);
    if (try ctorCaptureThisDiag(ctx, member_frame, owner, owner_entry, range)) return;

    if (member_frame.kind == .finalizer) {
        try diag_emitter.emit(ctx.diags, ctx.arena, ctx.file, range, .typeck, .sema_capture_this_or_instance_field_in_func);
    } else if (member_frame.isMutMember() and owner_entry.kind == .struct_) {
        try diag_emitter.emit(ctx.diags, ctx.arena, ctx.file, range, .typeck, .sema_capture_this_or_instance_field_in_func);
    }
}

/// 检查在实例构造器内嵌套函数捕获 `this` 的限制；发出诊断时返回 `true`。
fn ctorCaptureThisDiag(
    ctx: CaptureCheckContext,
    member_frame: *const CallableFrame,
    owner: DefId,
    owner_entry: *const @import("../db/PackageState.zig").DefEntry,
    range: common.TextRange,
) PlatformError!bool {
    if (!member_frame.isInstanceCtor()) return false;
    if (owner_entry.kind == .struct_) {
        try diag_emitter.emit(ctx.diags, ctx.arena, ctx.file, range, .typeck, .sema_capture_this_in_ctor);
        return true;
    }
    if (owner_entry.kind == .class_ and try context_mod.isOpenOrAbstractClass(ctx.db, owner)) {
        try diag_emitter.emit(ctx.diags, ctx.arena, ctx.file, range, .typeck, .sema_capture_this_in_inheritable_ctor);
        return true;
    }
    return false;
}

/// 校验在嵌套函数或 lambda 中捕获局部符号时的规则（`CFunc` 禁止捕获变量、未初始化捕获）。
pub fn checkCaptureLocal(
    ctx: CaptureCheckContext,
    range: common.TextRange,
    is_initialized: bool,
) PlatformError!void {
    if (ctx.is_cfunc_lambda) {
        try diag_emitter.emit(ctx.diags, ctx.arena, ctx.file, range, .typeck, .sema_cfunc_cannot_capture_var);
        return;
    }
    if (!is_initialized) {
        try diag_emitter.emit(ctx.diags, ctx.arena, ctx.file, range, .typeck, .sema_capture_before_initialization);
    }
}

/// 校验在嵌套函数或 lambda 中捕获容器实例成员（字段、属性或实例方法）时的规则。
pub fn checkCaptureInstanceMember(
    ctx: CaptureCheckContext,
    range: common.TextRange,
    member_def: DefId,
) PlatformError!void {
    const member_entry = ctx.db.getDef(member_def) catch return;
    if (member_entry.owner == null) return;
    if (member_entry.kind != .field and member_entry.kind != .method and member_entry.kind != .prop) return;
    if (member_entry.flags.is_static) return;

    if (ctx.frame.isStatic()) {
        try diag_emitter.emit(ctx.diags, ctx.arena, ctx.file, range, .typeck, .sema_static_lambdaExpr_cannot_access_non_static);
        return;
    }

    if (ctx.is_cfunc_lambda) {
        try diag_emitter.emit(ctx.diags, ctx.arena, ctx.file, range, .typeck, .sema_cfunc_cannot_capture_this);
        return;
    }

    const member_frame = ctx.frame.nearestMemberFrame() orelse return;
    const owner = member_frame.owner orelse return;
    const owner_entry = try ctx.db.getDef(owner);
    if (try ctorCaptureThisDiag(ctx, member_frame, owner, owner_entry, range)) return;

    if (member_frame.kind == .finalizer and (member_entry.kind == .method or member_entry.kind == .prop)) {
        try diag_emitter.emit(ctx.diags, ctx.arena, ctx.file, range, .typeck, .sema_capture_this_or_instance_field_in_func);
        return;
    }

    // `mut` 函数内嵌套函数/lambda 不允许捕获 struct 实例字段
    if (member_frame.isMutMember() and owner_entry.kind == .struct_ and member_entry.kind == .field) {
        try diag_emitter.emit(ctx.diags, ctx.arena, ctx.file, range, .typeck, .sema_capture_this_or_instance_field_in_func);
    }
}

/// 判定接收者类型是否满足 cjc `MaybeStruct`（值类型 struct、上界可为 struct 的泛型形参或无显式上界的泛型形参）。
fn maybeStructType(db: *Database, ty: ids.TypeId, depth: u8) bool {
    if (depth > 16) return false;
    return switch (db.types.get(ty)) {
        .nominal => |nom| blk: {
            const e = db.getDef(nom.def) catch break :blk false;
            break :blk e.kind == .struct_;
        },
        .type_param => |tp| blk: {
            const bounds = subtype_mod.getTypeParamUpperBounds(db, db.gpa, tp) catch break :blk false;
            defer db.gpa.free(bounds);
            if (bounds.len == 0) break :blk true;
            var has_non_interface = false;
            for (bounds) |b| {
                switch (db.types.get(b)) {
                    .nominal => |n| {
                        const e = db.getDef(n.def) catch continue;
                        if (e.kind == .struct_) break :blk true;
                        if (e.kind != .interface_) has_non_interface = true;
                    },
                    else => {
                        if (maybeStructType(db, b, depth + 1)) break :blk true;
                        has_non_interface = true;
                    },
                }
            }
            break :blk !has_non_interface;
        },
        else => false,
    };
}

/// 校验在非调用表达式位置单独引用 `mut` 函数（`sema_use_mutable_func_alone`）。
/// 仅当接收者类型满足 `MaybeStruct` 时限制（对齐 cjc `CheckLetInstanceAccessMutableFunc`）。
pub fn checkMutableFuncAsValue(
    db: *Database,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
    arena: std.mem.Allocator,
    file: common.FileId,
    range: common.TextRange,
    target: SymbolRef,
    receiver_ty: ?ids.TypeId,
) PlatformError!void {
    if (target != .def) return;
    const entry = db.getDef(target.def) catch return;
    if (entry.kind == .method and entry.flags.is_mut) {
        const rty = receiver_ty orelse return;
        if (!maybeStructType(db, rty, 0)) return;
        try diag_emitter.emit(diags, arena, file, range, .typeck, .sema_use_mutable_func_alone);
    }
}

/// 校验捕获了可变变量的局部函数被当作值单独使用或传递捕获被赋值。
pub fn checkCapturedFuncValueUse(
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
    arena: std.mem.Allocator,
    file: common.FileId,
    range: common.TextRange,
    captures: []const CaptureEntry,
    is_assigned: bool,
) std.mem.Allocator.Error!void {
    var has_mut = false;
    var has_transitive_mut = false;
    for (captures) |c| {
        if (!c.is_mut) continue;
        has_mut = true;
        if (c.kind == .transitive) has_transitive_mut = true;
    }
    if (is_assigned and has_transitive_mut) {
        try diag_emitter.emit(diags, arena, file, range, .typeck, .sema_transitive_capture_assigned);
    } else if (has_mut) {
        try diag_emitter.emit(diags, arena, file, range, .typeck, .sema_use_func_capture_var_alone);
    }
}

test "Capture 可变捕获单独使用与传递捕获校验" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var diags: std.ArrayListUnmanaged(common.Diagnostic) = .empty;
    defer diags.deinit(arena.allocator());

    const caps = [_]CaptureEntry{
        .{ .target = .{ .prim = .int64 }, .is_mut = true, .kind = .transitive, .first_use = common.TextRange.zero },
    };
    try checkCapturedFuncValueUse(&diags, arena.allocator(), common.FileId.invalid, common.TextRange.zero, &caps, true);
    try std.testing.expectEqual(@as(usize, 1), diags.items.len);
    try std.testing.expectEqualStrings("sema_transitive_capture_assigned", diags.items[0].id.?);
}
