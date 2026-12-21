// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 内置类型构造约束：`CPointer<T>`、`CFunc<F>` 与 `VArray<T, $N>` 的类型实参校验。
//!
//! 这些检查只服务于编译器直接创建的内置类型，不改变 `subtype.isCType` 的通用语义。

const std = @import("std");
const ids = @import("../ids.zig");
const file_state_mod = @import("../db/FileState.zig");
const db_mod = @import("../db/Database.zig");
const subtype_mod = @import("subtype.zig");

const Database = db_mod.Database;
const DefId = ids.DefId;
const PlatformError = file_state_mod.PlatformError;
const TypeId = ids.TypeId;
const TypeInterner = @import("../interner/TypeInterner.zig").TypeInterner;

/// `CFunc<F>` 类型实参违反的约束。
pub const CFuncViolation = enum(u8) {
    /// 形参类型不属于 `CType`。
    param_not_ctype,
    /// 形参类型为 `Unit`。
    param_unit,
    /// 形参类型为局部类型（如 `This`）。
    param_local,
    /// 返回类型为 `VArray`。
    ret_varray,
    /// 返回类型不属于 `CType`。
    ret_not_ctype,
};

/// 判定 `ty` 是否可作为内置 `CPointer<T>` 的元素类型。
///
/// `subtype.isCType` 当前把 `Float16` 计入数值类型；内置构造规则要求 `Float16` 不属于 `CType`，
/// 因此这里在通用判定前先排除它。错误类型视为通过，避免级联诊断。
pub fn isValidCPointerElement(db: *Database, ty: TypeId) PlatformError!bool {
    if (ty == TypeInterner.err_ty) return true;
    switch (db.types.get(ty)) {
        .prim => |p| if (p == .float16) return false,
        .type_param, .quest => return true,
        else => {},
    }
    return subtype_mod.isCType(db, ty);
}

/// 校验 `CFunc<F>` 的函数类型实参；返回 `null` 表示通过。
///
/// 形参不能为 `Unit` 或局部类型，返回类型不能为 `VArray`；二者仍须满足 `CType`。
pub fn cfuncViolation(db: *Database, func_ty: TypeId) PlatformError!?CFuncViolation {
    const data = db.types.get(func_ty);
    if (data != .func) return .param_not_ctype;
    const f = data.func;
    for (db.types.getList(f.params)) |param| {
        if (param == TypeInterner.unit_ty) return .param_unit;
        if (isLocalType(db, param)) return .param_local;
        if (!try isValidCPointerElement(db, param)) return .param_not_ctype;
    }
    if (db.types.get(f.ret) == .varray) return .ret_varray;
    if (!try isValidCPointerElement(db, f.ret)) return .ret_not_ctype;
    return null;
}

/// 判定 `ty` 是否为禁止出现在 `CFunc` 形参中的局部类型。
fn isLocalType(db: *Database, ty: TypeId) bool {
    return db.types.get(ty) == .class_this;
}

/// 校验 `VArray<T, $N>` 的元素类型限制：拒绝引用类型、枚举、`Array`、`RawArray`、普通 Lambda 与未实例化泛型。
///
/// `CPointer<T>`、`CString`、`CFunc` 与普通值类型接受；`struct` 与元组递归检查成员。
pub fn isValidVArrayElement(db: *Database, ty: TypeId) PlatformError!bool {
    var visited: std.AutoHashMapUnmanaged(TypeId, void) = .empty;
    defer visited.deinit(db.gpa);
    return isValidVArrayElementDepth(db, ty, &visited, 0);
}

/// `isValidVArrayElement` 的递归实现；`depth` 截断异常深层嵌套。
fn isValidVArrayElementDepth(
    db: *Database,
    ty: TypeId,
    visited: *std.AutoHashMapUnmanaged(TypeId, void),
    depth: u32,
) PlatformError!bool {
    if (depth > 16) return false;
    if (ty == TypeInterner.err_ty) return true;
    return switch (db.types.get(ty)) {
        .prim => true,
        .ideal_int, .ideal_float => true,
        .cpointer => true,
        .raw_array => false,
        .varray => |v| try isValidVArrayElementDepth(db, v.elem, visited, depth + 1),
        .func => |f| f.is_cfunc,
        .tuple => |list| blk: {
            for (db.types.getList(list)) |elem| {
                if (!try isValidVArrayElementDepth(db, elem, visited, depth + 1)) break :blk false;
            }
            break :blk true;
        },
        .type_param, .class_this, .quest => false,
        .nominal => |n| try isValidVArrayElementNominal(db, ty, n.def, n.args, visited, depth),
        .err => true,
    };
}

/// 判定错误是否属于“句柄失效或声明未登记”（成员尚未构造，可按不确定处理）。
///
/// 其余平台错误（内存耗尽、展开未准备、类型推断不收敛等）必须向上传播，不能降级为
/// “类型约束不满足”之类的语义诊断。
fn isMissingSymbol(err: PlatformError) bool {
    return switch (err) {
        error.InvalidDefId, error.InvalidPackageId, error.InvalidItemId, error.InvalidScopeId => true,
        else => false,
    };
}

/// 递归检查名义类型的实例成员；`class`、`enum`、`interface` 与内建引用类型直接拒绝。
fn isValidVArrayElementNominal(
    db: *Database,
    nominal_ty: TypeId,
    def: DefId,
    args: ids.TypeListId,
    visited: *std.AutoHashMapUnmanaged(TypeId, void),
    depth: u32,
) PlatformError!bool {
    if (db.types.known.array_struct) |array_def| {
        if (DefId.eql(def, array_def)) return false;
    }
    if (db.types.known.string_struct) |string_def| {
        if (DefId.eql(def, string_def)) return false;
    }
    const entry = db.getDef(def) catch |err| {
        if (isMissingSymbol(err)) return false;
        return err;
    };
    switch (entry.kind) {
        .struct_ => {},
        .class_, .enum_, .interface_, .type_alias => return false,
        else => return false,
    }
    if (visited.contains(nominal_ty)) return true;
    try visited.put(db.gpa, nominal_ty, {});
    defer _ = visited.remove(nominal_ty);

    const nh = db.nominalHeaderOf(def) catch |err| blk: {
        if (!isMissingSymbol(err)) return err;
        break :blk null;
    };
    const ps = db.packageState(def.pkg) catch |err| {
        if (isMissingSymbol(err)) return true;
        return err;
    };
    const type_params: []const ids.TypeParamRef = if (nh) |h| h.type_params else &.{};
    const type_args = db.types.getList(args);
    for (entry.members) |member| {
        const member_entry = db.getDef(member) catch |err| {
            if (isMissingSymbol(err)) continue;
            return err;
        };
        if (member_entry.flags.is_static) continue;
        // 仅使用已消解的显式成员类型，避免在声明消解阶段触发无标注成员初始化推断重入。
        const member_ty: TypeId = switch (member_entry.kind) {
            .field, .variable, .constant => ps.explicit_var_types.get(member.idx) orelse continue,
            .prop => ps.prop_types.get(member.idx) orelse continue,
            else => continue,
        };
        const concrete = try subtype_mod.substituteNominalParams(db, member_ty, type_params, type_args);
        if (!try isValidVArrayElementDepth(db, concrete, visited, depth + 1)) return false;
    }
    return true;
}

/// 判定 `VArray<T, $N>` 的常量长度是否位于 `Int64` 非负范围。
pub inline fn isValidVArrayLength(len: u128) bool {
    return len <= @as(u128, @intCast(std.math.maxInt(i64)));
}
