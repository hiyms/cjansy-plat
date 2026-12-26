// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 名义类型与成员声明的泛型上界校验。

const std = @import("std");
const common = @import("common");
const ids = @import("../ids.zig");
const emitter = @import("../diag/Emitter.zig");
const pkg_state_mod = @import("../db/PackageState.zig");
const type_interner_mod = @import("../interner/TypeInterner.zig");
const db_mod = @import("../db/Database.zig");
const model_mod = @import("Model.zig");
const subtype_mod = @import("../typeck/subtype.zig");

const Database = db_mod.Database;
const PackageState = pkg_state_mod.PackageState;
const TypeInterner = type_interner_mod.TypeInterner;

/// 检查一组 `where` 泛型约束上界合法性：上界必须是单个类或接口，且不能是基础类型或类型形参。
fn checkWhereBounds(
    db: *Database,
    state: *const PackageState,
    a: std.mem.Allocator,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
    fid: common.FileId,
    range: common.TextRange,
    bounds: []const pkg_state_mod.GenericBoundSig,
) db_mod.PlatformError!void {
    for (bounds) |gb| {
        if (db.types.get(gb.subject) != .type_param) {
            try emitter.emit(diags, a, fid, range, .typeck, .sema_upper_bound_must_be_class_or_interface);
        }
        var class_bounds: [8]ids.TypeId = undefined;
        var class_bound_count: usize = 0;
        var declared_invalid = false;
        for (gb.upper_bounds) |ub| {
            if (ub == TypeInterner.err_ty) continue;
            switch (db.types.get(ub)) {
                .nominal => |n| {
                    const ub_entry = if (n.def.pkg == state.pkg_id)
                        state.getDef(n.def.idx)
                    else
                        db.getDef(n.def) catch null;
                    if (ub_entry) |ue| {
                        if (ue.kind == .class_) {
                            if (class_bound_count < class_bounds.len) class_bounds[class_bound_count] = ub;
                            class_bound_count += 1;
                        } else if (ue.kind != .interface_) {
                            declared_invalid = true;
                        }
                    }
                },
                .type_param => {
                    try emitter.emit(diags, a, fid, range, .typeck, .sema_upper_bound_must_be_class_or_interface);
                },
                else => {
                    declared_invalid = true;
                },
            }
        }
        if (declared_invalid) {
            try emitter.emit(diags, a, fid, range, .typeck, .sema_upper_bound_must_be_class_or_interface);
        }
        if (class_bound_count > 1) {
            const n = @min(class_bound_count, class_bounds.len);
            var comparable = true;
            for (0..n) |i| {
                for (i + 1..n) |j| {
                    const ab = subtype_mod.isSubtype(db, fid, class_bounds[i], class_bounds[j], .{}) catch false;
                    const ba = subtype_mod.isSubtype(db, fid, class_bounds[j], class_bounds[i], .{}) catch false;
                    if (!ab and !ba) comparable = false;
                }
            }
            if (!comparable) {
                try emitter.emit(diags, a, fid, range, .typeck, .sema_upper_bound_must_be_class_or_interface);
            }
        }
    }
}

/// 检查包内为名义类型、可调用声明与 `extend` 声明的 `where` 泛型约束上界合法性。
///
/// 指针内存约定：诊断文本分配于 `state.arena`。
pub fn checkPackageGenerics(
    db: *Database,
    state: *PackageState,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
) db_mod.PlatformError!void {
    const a = state.arena.allocator();

    for (state.defs) |*entry| {
        if (!model_mod.isNominalKind(entry.kind)) continue;
        try checkNestedGenericInstantiation(db, state, a, diags, entry);
        const nh = state.nominal_headers.get(entry.id.idx) orelse continue;
        if (nh.where_bounds.len == 0) continue;

        const orig = entry.origin orelse continue;
        const fid = orig.fileId();
        const lowered = try db.lower(fid);
        const range = model_mod.memberOriginRange(lowered, orig);
        try checkWhereBounds(db, state, a, diags, fid, range, nh.where_bounds);
        try checkSelfNestedWhereBounds(db, state, a, diags, entry, nh, fid, range);
    }

    var callable_it = state.callable_headers.valueIterator();
    while (callable_it.next()) |hdr_ptr| {
        const hdr = hdr_ptr.*;
        if (hdr.where_bounds.len == 0) continue;
        const def_id = switch (hdr.owner) {
            .def => |d| d,
            .local => continue,
        };
        const entry = if (def_id.pkg == state.pkg_id) state.getDef(def_id.idx) else db.getDef(def_id) catch null;
        const orig = (entry orelse continue).origin orelse continue;
        const fid = orig.fileId();
        const lowered = try db.lower(fid);
        const range = model_mod.memberOriginRange(lowered, orig);
        try checkWhereBounds(db, state, a, diags, fid, range, hdr.where_bounds);
    }

    for (state.extends) |ext| {
        if (ext.where_bounds.len == 0) continue;
        const entry = state.getDef(ext.def.idx) orelse continue;
        const orig = entry.origin orelse continue;
        const fid = orig.fileId();
        const lowered = try db.lower(fid);
        const range = model_mod.memberOriginRange(lowered, orig);
        try checkWhereBounds(db, state, a, diags, fid, range, ext.where_bounds);
    }
}

/// 判定类型实参内部是否包含所属泛型类型的类型形参（嵌套位置）或对其自身的一次应用。
fn argHasNestedOwner(
    db: *Database,
    ty: ids.TypeId,
    owner: ids.DefId,
    owner_params: []const ids.TypeParamRef,
    depth: u8,
    inside_container: bool,
) bool {
    if (depth > 16 or ty == TypeInterner.err_ty) return false;
    switch (db.types.get(ty)) {
        .type_param => |tp| {
            if (!inside_container) return false;
            for (owner_params) |p| {
                if (p.index == tp.index) return true;
            }
            return false;
        },
        .nominal => |n| {
            if (ids.DefId.eql(n.def, owner)) return true;
            for (db.types.getList(n.args)) |arg| {
                if (argHasNestedOwner(db, arg, owner, owner_params, depth + 1, true)) return true;
            }
            return false;
        },
        .tuple => |elems| {
            for (db.types.getList(elems)) |el| {
                if (argHasNestedOwner(db, el, owner, owner_params, depth + 1, true)) return true;
            }
            return false;
        },
        .cpointer => |elem| return argHasNestedOwner(db, elem, owner, owner_params, depth + 1, true),
        .raw_array => |elem| return argHasNestedOwner(db, elem, owner, owner_params, depth + 1, true),
        .varray => |v| return argHasNestedOwner(db, v.elem, owner, owner_params, depth + 1, true),
        .func => |f| {
            for (db.types.getList(f.params)) |p| {
                if (argHasNestedOwner(db, p, owner, owner_params, depth + 1, true)) return true;
            }
            return argHasNestedOwner(db, f.ret, owner, owner_params, depth + 1, true);
        },
        else => return false,
    }
}

/// 判定类型中出现形如 `A<... A ...>` 的自嵌套实例化（`A<T>` 这类直接引用不算）。
fn typeCausesInfiniteInstantiation(
    db: *Database,
    ty: ids.TypeId,
    owner: ids.DefId,
    owner_params: []const ids.TypeParamRef,
) bool {
    return typeCausesInfiniteInstantiationDepth(db, ty, owner, owner_params, 0);
}

/// 带递归深度上限的自嵌套实例化搜索实现。
fn typeCausesInfiniteInstantiationDepth(
    db: *Database,
    ty: ids.TypeId,
    owner: ids.DefId,
    owner_params: []const ids.TypeParamRef,
    depth: u8,
) bool {
    if (depth > 16 or ty == TypeInterner.err_ty) return false;
    switch (db.types.get(ty)) {
        .nominal => |n| {
            if (ids.DefId.eql(n.def, owner)) {
                for (db.types.getList(n.args)) |arg| {
                    if (argHasNestedOwner(db, arg, owner, owner_params, depth + 1, false)) return true;
                }
            }
            for (db.types.getList(n.args)) |arg| {
                if (typeCausesInfiniteInstantiationDepth(db, arg, owner, owner_params, depth + 1)) return true;
            }
            return false;
        },
        .tuple => |elems| {
            for (db.types.getList(elems)) |el| {
                if (typeCausesInfiniteInstantiationDepth(db, el, owner, owner_params, depth + 1)) return true;
            }
            return false;
        },
        .cpointer => |elem| return typeCausesInfiniteInstantiationDepth(db, elem, owner, owner_params, depth + 1),
        .raw_array => |elem| return typeCausesInfiniteInstantiationDepth(db, elem, owner, owner_params, depth + 1),
        .varray => |v| return typeCausesInfiniteInstantiationDepth(db, v.elem, owner, owner_params, depth + 1),
        .func => |f| {
            for (db.types.getList(f.params)) |p| {
                if (typeCausesInfiniteInstantiationDepth(db, p, owner, owner_params, depth + 1)) return true;
            }
            return typeCausesInfiniteInstantiationDepth(db, f.ret, owner, owner_params, depth + 1);
        },
        else => return false,
    }
}

/// 检查 `where` 约束中自引用嵌套上界（如 `X <: C<C<C<Int32>>>`）的实参不能自身满足该上界约束的情况。
fn checkSelfNestedWhereBounds(
    db: *Database,
    state: *const PackageState,
    a: std.mem.Allocator,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
    entry: *const pkg_state_mod.DefEntry,
    nh: *const pkg_state_mod.NominalHeader,
    fid: common.FileId,
    range: common.TextRange,
) db_mod.PlatformError!void {
    for (nh.where_bounds) |gb| {
        for (gb.upper_bounds) |ub| {
            const ud = db.types.get(ub);
            if (ud != .nominal or !ids.DefId.eql(ud.nominal.def, entry.id)) continue;
            const uargs = db.types.getList(ud.nominal.args);
            if (uargs.len != nh.type_params.len) continue;
            for (uargs) |arg| {
                if (typeEqualSimple(db, arg, ub) or typeEqualSimple(db, arg, gb.subject)) continue;
                _ = state;
                try emitter.emit(diags, a, fid, range, .typeck, .sema_generic_arg_constraint_mismatch);
                return;
            }
        }
    }
}

/// 递归比较两个类型的结构相等性（用于自嵌套 `where` 上界合法性判定）。
fn typeEqualSimple(db: *Database, x: ids.TypeId, y: ids.TypeId) bool {
    if (x == y) return true;
    if (x == TypeInterner.err_ty or y == TypeInterner.err_ty) return true;
    const dx = db.types.get(x);
    const dy = db.types.get(y);
    if (@backingInt(std.meta.activeTag(dx)) != @backingInt(std.meta.activeTag(dy))) return false;
    return switch (dx) {
        .nominal => |nx| dy == .nominal and ids.DefId.eql(nx.def, dy.nominal.def) and typeListEqualSimple(db, nx.args, dy.nominal.args),
        .type_param => |tx| dy == .type_param and ids.TypeParamRef.eql(tx, dy.type_param),
        .prim => |px| dy == .prim and px == dy.prim,
        else => false,
    };
}

/// 递归比较两个类型列表的结构相等性。
fn typeListEqualSimple(db: *Database, x: ids.TypeListId, y: ids.TypeListId) bool {
    if (x == y) return true;
    const lx = db.types.getList(x);
    const ly = db.types.getList(y);
    if (lx.len != ly.len) return false;
    for (lx, ly) |a_ty, b_ty| {
        if (!typeEqualSimple(db, a_ty, b_ty)) return false;
    }
    return true;
}

/// 沿父类型链递归替换类型实参，检测传递展开后是否出现 `A<... A ...>` 形式的无限实例化。
fn supertypeChainInfinite(
    db: *Database,
    state: *const PackageState,
    owner: ids.DefId,
    owner_params: []const ids.TypeParamRef,
    ty: ids.TypeId,
    visited: *std.AutoHashMapUnmanaged(ids.DefId, void),
    depth: u8,
) db_mod.PlatformError!bool {
    if (depth > 8 or ty == TypeInterner.err_ty) return false;
    if (typeCausesInfiniteInstantiation(db, ty, owner, owner_params)) return true;
    const data = db.types.get(ty);
    if (data != .nominal) return false;
    const nom = data.nominal;
    if (visited.contains(nom.def)) return false;
    try visited.put(db.gpa, nom.def, {});
    const ps = if (nom.def.pkg == state.pkg_id) state else db.packageState(nom.def.pkg) catch |err| switch (err) {
        error.FileCompacted => return err,
        else => return false,
    };
    const h = ps.nominal_headers.get(nom.def.idx) orelse return false;
    const args = db.types.getList(nom.args);
    for (h.supertypes) |st| {
        const inst = if (h.type_params.len > 0 and args.len == h.type_params.len)
            try subtype_mod.substituteNominalParams(db, st, h.type_params, args)
        else
            st;
        if (try supertypeChainInfinite(db, state, owner, owner_params, inst, visited, depth + 1)) return true;
    }
    return false;
}

/// 检查泛型名义类型的父类型与成员签名中是否构造了 `A<... A ...>` 的自嵌套实例化。
fn checkNestedGenericInstantiation(
    db: *Database,
    state: *const PackageState,
    a: std.mem.Allocator,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
    entry: *const pkg_state_mod.DefEntry,
) db_mod.PlatformError!void {
    if (entry.type_param_names.len == 0) return;
    const nh = state.nominal_headers.get(entry.id.idx) orelse return;
    const owner_params = nh.type_params;
    const orig = entry.origin orelse return;
    const fid = orig.fileId();
    const lowered = try db.lower(fid);
    for (nh.supertypes) |st| {
        var visited: std.AutoHashMapUnmanaged(ids.DefId, void) = .empty;
        defer visited.deinit(db.gpa);
        if (try supertypeChainInfinite(db, state, entry.id, owner_params, st, &visited, 0)) {
            try emitter.emit(diags, a, fid, model_mod.memberOriginRange(lowered, orig), .typeck, .sema_generic_infinite_instantiation);
            return;
        }
    }
    for (entry.members) |m_def| {
        const me = state.getDef(m_def.idx) orelse continue;
        const morig = me.origin orelse continue;
        if (!common.FileId.eql(morig.fileId(), fid)) continue;
        const mrange = model_mod.memberOriginRange(lowered, morig);
        if (me.kind == .method or me.kind == .func_ or me.kind == .constructor or me.kind == .primary_ctor) {
            const hdr = db.callableHeaderSig(.{ .def = m_def }) catch continue;
            for (hdr.params) |p| {
                if (typeCausesInfiniteInstantiation(db, p.ty, entry.id, owner_params)) {
                    try emitter.emit(diags, a, fid, mrange, .typeck, .sema_generic_infinite_instantiation);
                    return;
                }
            }
            if (!hdr.is_ctor) {
                if (hdr.explicit_ret) |ret| {
                    if (typeCausesInfiniteInstantiation(db, ret, entry.id, owner_params)) {
                        try emitter.emit(diags, a, fid, mrange, .typeck, .sema_generic_infinite_instantiation);
                        return;
                    }
                }
            }
        } else if (me.kind == .prop) {
            if (db.propTypeOf(m_def)) |pty| {
                if (typeCausesInfiniteInstantiation(db, pty, entry.id, owner_params)) {
                    try emitter.emit(diags, a, fid, mrange, .typeck, .sema_generic_infinite_instantiation);
                    return;
                }
            } else |_| {}
        }
    }
}
