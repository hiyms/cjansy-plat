// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 统一运算符声明校验与表达式决议（`Operators`）：涵盖一元、二元、`[]` get/set、`()` 与不可重载/内置覆写规则。

const std = @import("std");
const common = @import("common");
const ids = @import("../ids.zig");
const file_state_mod = @import("../db/FileState.zig");
const pkg_state_mod = @import("../db/PackageState.zig");
const db_mod = @import("../db/Database.zig");
const type_interner_mod = @import("../interner/TypeInterner.zig");
const diag_emitter = @import("../diag/Emitter.zig");
const subtype_mod = @import("subtype.zig");
const overload_mod = @import("overload.zig");
const literal_mod = @import("literal.zig");
const member_lookup = @import("MemberLookup.zig");
const access_mod = @import("../resolve/access.zig");
const package_mod = @import("../resolve/package.zig");

const Database = db_mod.Database;
const DefId = ids.DefId;
const PlatformError = file_state_mod.PlatformError;
const PrimKind = ids.PrimKind;
const TypeId = ids.TypeId;
const TypeListId = ids.TypeListId;
const TypeInterner = type_interner_mod.TypeInterner;

/// 运算符决议形态（读取或下标赋值）。
pub const Form = enum(u8) {
    get,
    set,
};

/// 判定运算符文本是否属于仓颉语言允许通过 `operator func` 重载的运算符集合。
pub fn isOverloadableOperator(name: []const u8) bool {
    const allowed = [_][]const u8{
        "+",  "-",  "*",  "/",  "%",  "**",
        "!",  "~",  "<<", ">>", "&",  "^",
        "|",  "==", "!=", "<",  "<=", ">",
        ">=", "[]", "()",
    };
    for (allowed) |a| {
        if (std.mem.eql(u8, name, a)) return true;
    }
    return false;
}

/// 判定指定基础类型是否已内建实现了运算符 `op_name`（禁止在 `extend` 中覆写内置运算符）。
pub fn isBuiltinOperatorOnPrim(pk: PrimKind, op_name: []const u8) bool {
    if (pk.isInteger()) {
        const ops = [_][]const u8{
            "+",  "-",  "*",  "/",  "%",  "**",
            "!",  "~",  "<<", ">>", "&",  "^",
            "|",  "==", "!=", "<",  "<=", ">",
            ">=",
        };
        for (ops) |o| {
            if (std.mem.eql(u8, op_name, o)) return true;
        }
        return false;
    }
    if (pk.isFloat()) {
        const ops = [_][]const u8{ "+", "-", "*", "/", "**", "==", "!=", "<", "<=", ">", ">=" };
        for (ops) |o| {
            if (std.mem.eql(u8, op_name, o)) return true;
        }
        return false;
    }
    if (pk == .bool_) {
        const ops = [_][]const u8{ "!", "==", "!=", "&", "|", "^" };
        for (ops) |o| {
            if (std.mem.eql(u8, op_name, o)) return true;
        }
        return false;
    }
    if (pk == .rune) {
        const ops = [_][]const u8{ "==", "!=", "<", "<=", ">", ">=" };
        for (ops) |o| {
            if (std.mem.eql(u8, op_name, o)) return true;
        }
        return false;
    }
    if (pk == .unit) {
        return std.mem.eql(u8, op_name, "==") or std.mem.eql(u8, op_name, "!=");
    }
    return false;
}

/// 判定基础类型是否属于数值类型表（整数与浮点，对应 cjc GENERAL_ARITHMIC_TYPE_MAP）。
fn isArithmeticNumericPrim(pk: PrimKind) bool {
    return pk.isInteger() or pk.isFloat();
}

/// 判定一元运算符是否命中内置签名表（`-` 覆盖算术数值，`!` 覆盖整数与 Bool，`++`/`--` 覆盖整数）。
pub fn isBuiltinUnaryExpr(op_name: []const u8, pk: PrimKind) bool {
    if (std.mem.eql(u8, op_name, "-")) return isArithmeticNumericPrim(pk);
    if (std.mem.eql(u8, op_name, "!")) return pk.isInteger() or pk == .bool_;
    if (std.mem.eql(u8, op_name, "++") or std.mem.eql(u8, op_name, "--")) return pk.isInteger();
    return false;
}

/// 判定二元运算符是否命中内置签名表（左右操作数均为基础类型时按 cjc BINARY_EXPR_TYPE_MAP 与 SEMA_EXP_TYPES 判定）。
pub fn isBuiltinBinaryExpr(op_name: []const u8, left: PrimKind, right: PrimKind) bool {
    if (std.mem.eql(u8, op_name, "**")) {
        if (left == .int64 and right == .uint64) return true;
        if (left == .float64 and (right == .float64 or right == .int64)) return true;
        return false;
    }
    if (std.mem.eql(u8, op_name, "<<") or std.mem.eql(u8, op_name, ">>")) {
        return left.isInteger() and right.isInteger();
    }
    if (left != right) return false;
    if (std.mem.eql(u8, op_name, "+") or std.mem.eql(u8, op_name, "-") or
        std.mem.eql(u8, op_name, "*") or std.mem.eql(u8, op_name, "/"))
    {
        return isArithmeticNumericPrim(left);
    }
    if (std.mem.eql(u8, op_name, "%") or std.mem.eql(u8, op_name, "&") or
        std.mem.eql(u8, op_name, "^") or std.mem.eql(u8, op_name, "|"))
    {
        return left.isInteger();
    }
    if (std.mem.eql(u8, op_name, "==") or std.mem.eql(u8, op_name, "!=")) {
        return isArithmeticNumericPrim(left) or left == .rune or left == .bool_ or left == .unit;
    }
    if (std.mem.eql(u8, op_name, "<") or std.mem.eql(u8, op_name, "<=") or
        std.mem.eql(u8, op_name, ">") or std.mem.eql(u8, op_name, ">="))
    {
        return isArithmeticNumericPrim(left) or left == .rune;
    }
    return false;
}

/// 声明期校验 `operator func` 的运算符名、形参个数、命名形参、下标 set 返回 `Unit`、不可变类型声明 set 与内置覆写。
pub fn checkOperatorDecl(
    db: *Database,
    diags: *std.ArrayListUnmanaged(common.Diagnostic),
    arena: std.mem.Allocator,
    file: common.FileId,
    owner_def: ?DefId,
    fn_item: *const common.FuncItem,
    def_id: ?DefId,
) PlatformError!void {
    const is_op = switch (fn_item.name) {
        .operator => true,
        .ident => std.mem.indexOfScalar(common.Modifier, fn_item.modifiers, .operator) != null,
    };
    if (!is_op) return;

    const op_name = switch (fn_item.name) {
        .operator => |n| n.text,
        .ident => |n| n.text,
    };
    const op_range = switch (fn_item.name) {
        .operator => |n| n.range,
        .ident => |n| n.range,
    };

    if (!isOverloadableOperator(op_name)) {
        try diag_emitter.emit(diags, arena, file, op_range, .typeck, .sema_cannot_overload_operator);
        return;
    }

    // 检查内置运算符覆写：仅当扩展目标基础类型与形参签名完全命中内置运算符表时拒绝（cjc CheckOperatorOverloadFunc）。
    if (owner_def) |od| {
        const owner_entry = db.getDef(od) catch |err| switch (err) {
            error.FileCompacted => return err,
            else => null,
        };
        if (owner_entry != null and owner_entry.?.kind == .extend_) {
            const ps = db.packageState(od.pkg) catch |err| switch (err) {
                error.FileCompacted => return err,
                else => null,
            };
            if (ps) |pkg_s| {
                if (pkg_s.findExtend(od)) |ext| {
                    if (ext.is_direct and ext.target_kind == .prim) {
                        const base_prim = ext.target_kind.prim;
                        const sig = if (def_id) |did| (db.callableHeaderSig(.{ .def = did }) catch |err| switch (err) {
                            error.FileCompacted => return err,
                            else => null,
                        }) else null;
                        var builtin_hit = false;
                        if (sig) |sg| {
                            if (sg.params.len == 0) {
                                builtin_hit = isBuiltinUnaryExpr(op_name, base_prim);
                            } else if (sg.params.len == 1) {
                                const pt = db.types.get(sg.params[0].ty);
                                if (pt == .prim) builtin_hit = isBuiltinBinaryExpr(op_name, base_prim, pt.prim);
                            }
                        }
                        if (builtin_hit) {
                            try diag_emitter.emit(diags, arena, file, op_range, .typeck, .sema_builtin_operator_override);
                        }
                    }
                }
            }
        }
    }

    // 收集形参统计
    var total_params: usize = 0;
    var named_params: usize = 0;
    var last_is_value_named = false;
    var has_non_value_named_in_subscript = false;
    for (fn_item.params) |p| {
        const hp = package_mod.unwrapHirParam(p) orelse continue;
        total_params += 1;
        if (hp.is_named) {
            named_params += 1;
            const pname = if (hp.name) |n| n.text else "";
            if (std.mem.eql(u8, pname, "value")) {
                last_is_value_named = true;
            } else {
                last_is_value_named = false;
                has_non_value_named_in_subscript = true;
            }
        } else {
            last_is_value_named = false;
        }
    }

    if (std.mem.eql(u8, op_name, "[]")) {
        if (total_params == 0) {
            try diag_emitter.emit(diags, arena, file, fn_item.range, .typeck, .sema_invalid_operator_param_count);
            return;
        }
        const is_set_form = named_params == 1 and last_is_value_named and total_params >= 2;
        if (named_params > 1 or has_non_value_named_in_subscript or (named_params == 1 and !last_is_value_named)) {
            try diag_emitter.emit(diags, arena, file, fn_item.range, .typeck, .sema_invalid_operator_named_param);
        }
        if (is_set_form) {
            // 下标 set 形式返回类型必须为 Unit
            if (def_id) |did| {
                const sig = db.callableHeaderSig(.{ .def = did }) catch null;
                if (sig) |s| {
                    if (s.explicit_ret) |ret_ty| {
                        if (ret_ty != TypeInterner.err_ty and ret_ty != TypeInterner.unit_ty) {
                            try diag_emitter.emit(diags, arena, file, fn_item.range, .typeck, .sema_subscript_set_return_unit);
                        }
                    }
                }
            }
            // 不可变类型（enum / prim）不允许声明下标 set 形式
            if (owner_def) |od| {
                if (try isImmutableSubscriptOwner(db, od)) {
                    try diag_emitter.emit(diags, arena, file, fn_item.range, .typeck, .sema_index_set_on_immutable);
                }
            }
        }
        return;
    }

    if (std.mem.eql(u8, op_name, "()")) {
        // 调用运算符接受任意个数形参（含命名形参）
        return;
    }

    // 一元与二元运算符不支持命名形参
    if (named_params > 0) {
        try diag_emitter.emit(diags, arena, file, fn_item.range, .typeck, .sema_invalid_operator_named_param);
    }

    const valid_arity = if (std.mem.eql(u8, op_name, "!") or std.mem.eql(u8, op_name, "~"))
        total_params == 0
    else if (std.mem.eql(u8, op_name, "-"))
        total_params == 0 or total_params == 1
    else
        total_params == 1;

    if (!valid_arity) {
        try diag_emitter.emit(diags, arena, file, fn_item.range, .typeck, .sema_invalid_operator_param_count);
    }
}

/// 判定容器是否为不允许声明下标 set 形式的不可变类型（`enum` 或基础类型扩展）。
fn isImmutableSubscriptOwner(db: *Database, owner_def: DefId) PlatformError!bool {
    const entry = db.getDef(owner_def) catch |err| switch (err) {
        error.FileCompacted => return err,
        else => return false,
    };
    if (entry.kind == .extend_) {
        const ps = db.packageState(owner_def.pkg) catch |err| switch (err) {
            error.FileCompacted => return err,
            else => return false,
        };
        if (ps.findExtend(owner_def)) |ext| {
            return ext.target_kind == .prim;
        }
    }
    return false;
}

/// 统一决议下标索引表达式 `base[idx...]` 的 get 形态（保留 `Tuple`/`VArray` 与核心数组/字符串快速路径，
/// 其余所有类型含 `prim`/`type_param`/`raw_array`/`cpointer`/`nominal` 统一走 `operator func []` 决议）。
pub fn resolveIndexGet(
    checker: anytype,
    raw_base: TypeId,
    idx: *const common.IndexExpr,
) PlatformError!TypeId {
    const db = checker.db;
    const base_ty = try db.types.replaceIdeal(raw_base);
    if (base_ty == TypeInterner.err_ty) {
        for (idx.indices) |*i_expr| _ = try checker.synthExpr(i_expr, .none);
        return TypeInterner.err_ty;
    }

    switch (db.types.get(base_ty)) {
        .tuple => |list_id| {
            const elems = db.types.getList(list_id);
            if (idx.indices.len != 1) {
                try checker.emitDiag(idx.range, .err, "元组下标索引必须恰好提供 1 个整数字面量");
                for (idx.indices) |*i_expr| _ = try checker.synthExpr(i_expr, .none);
                return TypeInterner.err_ty;
            }
            const idx0 = &idx.indices[0];
            _ = try checker.checkExpr(idx0, TypeInterner.int64_ty);
            if (idx0.* != .int_lit) {
                try checker.emitDiag(idx0.range(), .err, "元组下标索引必须为非负整数字面量");
                return TypeInterner.err_ty;
            }
            const mag = literal_mod.parseIntegerMagnitude(idx0.int_lit.text) orelse {
                try checker.emitDiag(idx0.range(), .err, "元组下标索引必须为合法非负整数字面量");
                return TypeInterner.err_ty;
            };
            if (mag >= elems.len) {
                try checker.emitDiag(idx0.range(), .err, "元组下标索引越界");
                return TypeInterner.err_ty;
            }
            return elems[@intCast(mag)];
        },
        .varray => |va| {
            if (idx.indices.len != 1) {
                try checker.emitDiag(idx.range, .err, "VArray 下标索引必须恰好提供 1 个 Int64 参数");
                for (idx.indices) |*i_expr| _ = try checker.synthExpr(i_expr, .none);
                return TypeInterner.err_ty;
            }
            _ = try checker.checkExpr(&idx.indices[0], TypeInterner.int64_ty);
            return va.elem;
        },
        .raw_array => |elem| {
            if (idx.indices.len == 1) {
                // 若存在显式 `operator func []` 扩展则走运算符决议，否则使用内建 RawArray 索引
                const op_id = try db.strings.intern("[]");
                const cands = try checker.collectMemberCandidates(raw_base, op_id, true);
                if (cands.len > 0) {
                    return resolveIndexOperatorCall(checker, raw_base, base_ty, idx, cands, "未找到匹配的下标运算符 [] 实现");
                }
                _ = try checker.checkExpr(&idx.indices[0], TypeInterner.int64_ty);
                return elem;
            }
            const op_id = try db.strings.intern("[]");
            const cands = try checker.collectMemberCandidates(raw_base, op_id, true);
            return resolveIndexOperatorCall(checker, raw_base, base_ty, idx, cands, "RawArray 下标索引必须恰好提供 1 个 Int64 参数");
        },
        .nominal => |nom| {
            if (db.types.known.array_struct != null and DefId.eql(nom.def, db.types.known.array_struct.?)) {
                const args = db.types.getList(nom.args);
                if (idx.indices.len == 1) {
                    const range_i64 = if (db.types.known.range_struct) |rdef|
                        try db.types.intern(.{ .nominal = .{ .def = rdef, .args = try db.types.internList(&.{TypeInterner.int64_ty}) } })
                    else
                        TypeInterner.err_ty;
                    const idx_ty = try checker.synthExpr(&idx.indices[0], .none);
                    if (range_i64 != TypeInterner.err_ty and try subtype_mod.isSubtype(db, checker.global_item.file, idx_ty, range_i64, .{})) {
                        try checker.checkAssignable(idx.indices[0].range(), idx_ty, range_i64);
                        return base_ty;
                    }
                    try checker.checkAssignable(idx.indices[0].range(), idx_ty, TypeInterner.int64_ty);
                    return if (args.len == 1) args[0] else TypeInterner.err_ty;
                }
            }
            if (db.types.known.string_struct != null and DefId.eql(nom.def, db.types.known.string_struct.?)) {
                if (idx.indices.len == 1) {
                    const range_i64 = if (db.types.known.range_struct) |rdef|
                        try db.types.intern(.{ .nominal = .{ .def = rdef, .args = try db.types.internList(&.{TypeInterner.int64_ty}) } })
                    else
                        TypeInterner.err_ty;
                    const idx_ty = try checker.synthExpr(&idx.indices[0], .none);
                    if (range_i64 != TypeInterner.err_ty and try subtype_mod.isSubtype(db, checker.global_item.file, idx_ty, range_i64, .{})) {
                        try checker.checkAssignable(idx.indices[0].range(), idx_ty, range_i64);
                        return base_ty;
                    }
                    try checker.checkAssignable(idx.indices[0].range(), idx_ty, TypeInterner.int64_ty);
                    return TypeInterner.uint8_ty;
                }
            }
            const op_id = try db.strings.intern("[]");
            const cands = try checker.collectMemberCandidates(raw_base, op_id, true);
            return resolveIndexOperatorCall(checker, raw_base, base_ty, idx, cands, "该类型未定义下标索引运算符 []");
        },
        .cpointer => {
            const op_id = try db.strings.intern("[]");
            const cands = try checker.collectMemberCandidates(raw_base, op_id, true);
            return resolveIndexOperatorCall(checker, raw_base, base_ty, idx, cands, "CPointer 类型没有内建下标索引，且当前文件未声明可见的 operator func []");
        },
        else => {
            // `prim`、`type_param`、`func` 等全部统一走 `operator func []` 决议
            const op_id = try db.strings.intern("[]");
            const cands = try checker.collectMemberCandidates(raw_base, op_id, true);
            return resolveIndexOperatorCall(checker, raw_base, base_ty, idx, cands, "该类型未定义下标索引运算符 []");
        },
    }
}

/// 统一校验下标赋值 `base[idx...] = val` 的 set 形态是否存在可见的 `operator func [](..., value!: V)`。
pub fn checkIndexSetForm(
    checker: anytype,
    base_ty: TypeId,
    idx: *const common.IndexExpr,
    is_plain_assign: bool,
) PlatformError!void {
    const db = checker.db;
    switch (db.types.get(base_ty)) {
        .tuple => {
            try checker.emitDiag(idx.range, .err, "元组元素不可通过下标修改");
        },
        .varray => {
            try checker.checkAssignableLValue(idx.base, is_plain_assign);
        },
        .raw_array, .cpointer => {},
        .nominal => |nom| {
            if (db.types.known.string_struct != null and DefId.eql(nom.def, db.types.known.string_struct.?)) {
                try checker.emitDiag(idx.range, .err, "String 字符不可通过下标修改");
                return;
            }
            if (db.types.known.array_struct != null and DefId.eql(nom.def, db.types.known.array_struct.?)) {
                return;
            }
            try verifyHasSubscriptSetter(checker, base_ty, idx);
        },
        else => {
            try verifyHasSubscriptSetter(checker, base_ty, idx);
        },
    }
}

/// 决议下标赋值 `base[idx...] = value` 中赋值值的期望类型：优先取匹配 setter 的 `value` 形参类型（含接收者泛型替换），
/// 对无显式 setter 的内建容器回退到 get 形态元素类型。无可用 setter 时返回 `null`。
pub fn resolveIndexSetValueType(
    checker: anytype,
    base_ty: TypeId,
    idx: *const common.IndexExpr,
) PlatformError!?TypeId {
    const db = checker.db;
    switch (db.types.get(base_ty)) {
        .varray => |va| return va.elem,
        .raw_array => |elem| return elem,
        .tuple => |list_id| {
            const elems = db.types.getList(list_id);
            if (idx.indices.len == 1 and idx.indices[0] == .int_lit) {
                const mag = literal_mod.parseIntegerMagnitude(idx.indices[0].int_lit.text) orelse return null;
                if (mag < elems.len) return elems[@intCast(mag)];
            }
            return null;
        },
        .nominal => |nom| {
            if (db.types.known.array_struct) |arr_def| {
                if (DefId.eql(nom.def, arr_def)) {
                    const args = db.types.getList(nom.args);
                    if (args.len == 1) return args[0];
                }
            }
        },
        else => {},
    }
    const op_id = try db.strings.intern("[]");
    const cands = try checker.collectMemberCandidates(base_ty, op_id, true);
    for (cands) |c| {
        if (c.ref != .def) continue;
        const sig = db.callableHeaderSig(.{ .def = c.ref.def }) catch continue;
        if (sig.params.len != idx.indices.len + 1) continue;
        var value_ty = sig.params[sig.params.len - 1].ty;
        if (c.member_type_params.len > 0 and c.member_type_args != TypeListId.empty) {
            value_ty = try subtype_mod.substituteNominalParams(db, value_ty, c.member_type_params, db.types.getList(c.member_type_args));
        } else if (db.types.get(base_ty) == .nominal) {
            const nom = db.types.get(base_ty).nominal;
            if (db.nominalHeaderOf(nom.def)) |nh| {
                value_ty = try subtype_mod.substituteNominalParams(db, value_ty, nh.type_params, db.types.getList(nom.args));
            } else |_| {}
        }
        return value_ty;
    }
    return null;
}

/// 检查 `base_ty` 上是否存在与 `idx.indices.len` 匹配的可见下标 setter 运算符。
fn verifyHasSubscriptSetter(
    checker: anytype,
    base_ty: TypeId,
    idx: *const common.IndexExpr,
) PlatformError!void {
    const db = checker.db;
    const op_id = try db.strings.intern("[]");
    const cands = try checker.collectMemberCandidates(base_ty, op_id, true);
    const access_ctx = checker.currentAccessContext();
    var has_setter = false;
    for (cands) |c| {
        if (c.ref != .def) continue;
        if (!try access_mod.checkAccess(db, c.ref.def, access_ctx)) continue;
        const sig = db.callableHeaderSig(.{ .def = c.ref.def }) catch continue;
        if (sig.params.len == idx.indices.len + 1) {
            has_setter = true;
            break;
        }
    }
    if (!has_setter) {
        try checker.emitDiagWithId(.sema_index_set_not_supported, idx.range, "该类型未定义可写下标运算符 []");
    }
}

/// 内部执行 `operator func []` 候选的重载决议。
fn resolveIndexOperatorCall(
    checker: anytype,
    raw_base: TypeId,
    base_ty: TypeId,
    idx: *const common.IndexExpr,
    cands: []const @import("../resolve/scope.zig").EarlyCandidate,
    no_candidates_msg: []const u8,
) PlatformError!TypeId {
    _ = raw_base;
    if (cands.len == 0) {
        for (idx.indices) |*i_expr| _ = try checker.synthExpr(i_expr, .none);
        try checker.emitDiag(idx.range, .err, no_candidates_msg);
        return TypeInterner.err_ty;
    }
    const scratch = checker.scratch.allocator();
    const call_args = try scratch.alloc(common.HirCallArg, idx.indices.len);
    for (idx.indices, 0..) |*i_expr, i| {
        call_args[i] = .{ .name = null, .is_inout = false, .value = i_expr, .range = i_expr.range() };
    }
    const outcome = try overload_mod.resolveCallOverload(checker, .{
        .file = checker.global_item.file,
        .access_ctx = checker.currentAccessContext(),
        .call_range = idx.range,
        .candidates = cands,
        .args = call_args,
        .receiver_ty = base_ty,
    });
    return switch (outcome) {
        .resolved => |r| blk: {
            try checker.recordLateRef(idx.id, idx.range, r.target, .call);
            try checker.checkUnsafeCallTarget(idx.range, r.target);
            break :blk r.ret_ty;
        },
        .ambiguous => blk: {
            try checker.emitDiag(idx.range, .err, "下标运算符 [] 命中多个重载候选，存在二义性");
            break :blk TypeInterner.err_ty;
        },
        .no_match => |nm| blk: {
            try checker.emitCallNoMatchDiag(idx.range, nm, "未找到匹配的下标运算符 [] 实现");
            break :blk TypeInterner.err_ty;
        },
    };
}

test "内置一元与二元运算符签名判定按 cjc 类型表" {
    // 一元：算术数值允许 `-`，`!` 覆盖整数与 Bool，浮点与 Bool 不属于整数表
    try std.testing.expect(isBuiltinUnaryExpr("-", .int8));
    try std.testing.expect(isBuiltinUnaryExpr("-", .float64));
    try std.testing.expect(!isBuiltinUnaryExpr("-", .bool_));
    try std.testing.expect(isBuiltinUnaryExpr("!", .bool_));
    try std.testing.expect(isBuiltinUnaryExpr("!", .int64));
    try std.testing.expect(!isBuiltinUnaryExpr("!", .float64));
    try std.testing.expect(isBuiltinUnaryExpr("++", .int32));
    try std.testing.expect(!isBuiltinUnaryExpr("++", .float32));
    // 二元：同型数值运算、移位允许异型整数、幂运算限于 Int64/Float64 组合
    try std.testing.expect(isBuiltinBinaryExpr("+", .int64, .int64));
    try std.testing.expect(!isBuiltinBinaryExpr("+", .int8, .int64));
    try std.testing.expect(isBuiltinBinaryExpr("==", .int8, .int8));
    try std.testing.expect(isBuiltinBinaryExpr("==", .rune, .rune));
    try std.testing.expect(isBuiltinBinaryExpr("!=", .bool_, .bool_));
    try std.testing.expect(isBuiltinBinaryExpr("==", .unit, .unit));
    try std.testing.expect(!isBuiltinBinaryExpr("==", .int8, .int64));
    try std.testing.expect(isBuiltinBinaryExpr("<<", .int8, .uint8));
    try std.testing.expect(!isBuiltinBinaryExpr("<<", .int8, .float64));
    try std.testing.expect(isBuiltinBinaryExpr("**", .int64, .uint64));
    try std.testing.expect(isBuiltinBinaryExpr("**", .float64, .int64));
    try std.testing.expect(isBuiltinBinaryExpr("**", .float64, .float64));
    try std.testing.expect(!isBuiltinBinaryExpr("**", .int32, .uint32));
    try std.testing.expect(!isBuiltinBinaryExpr("**", .int64, .int64));
    try std.testing.expect(!isBuiltinBinaryExpr("%", .float64, .float64));
}

test "可重载运算符集合与内置基础类型运算符判定" {
    try std.testing.expect(isOverloadableOperator("+"));
    try std.testing.expect(isOverloadableOperator("[]"));
    try std.testing.expect(isOverloadableOperator("()"));
    try std.testing.expect(!isOverloadableOperator("&&"));
    try std.testing.expect(!isOverloadableOperator("||"));
    try std.testing.expect(isBuiltinOperatorOnPrim(.int64, "+"));
    try std.testing.expect(!isBuiltinOperatorOnPrim(.int64, "[]"));
    try std.testing.expect(isBuiltinOperatorOnPrim(.bool_, "!"));
    try std.testing.expect(!isBuiltinOperatorOnPrim(.bool_, "+"));
}
