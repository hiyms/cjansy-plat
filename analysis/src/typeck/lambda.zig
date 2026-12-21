// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! Lambda 表达式双向类型推导与泛型调用多轮迭代 `unsolvedAsQuest` 适配。

const std = @import("std");
const common = @import("common");
const ids = @import("../ids.zig");
const file_state_mod = @import("../db/FileState.zig");
const type_interner_mod = @import("../interner/TypeInterner.zig");
const solver_mod = @import("solver.zig");
const subtype_mod = @import("subtype.zig");
const context_mod = @import("Context.zig");
const package_mod = @import("../resolve/package.zig");
const when_mod = @import("../platform/When.zig");

const LocalSolver = solver_mod.LocalSolver;
const PlatformError = file_state_mod.PlatformError;
const SolverTyId = solver_mod.SolverTyId;
const SubstPack = solver_mod.SubstPack;
const TypeId = ids.TypeId;
const TypeInterner = type_interner_mod.TypeInterner;

/// 在泛型多轮迭代中将嵌套求解函数类型 `func_ty` 中尚未解出的返回位置 `TyVarId` 替换为 `SolverTyData.quest`。
/// 仅当全部形参类型均不含未解 `TyVarId` 时返回转换后的 `SolverTyId`（供 `(Int64) -> ?` 向下检查省略参数注解的 Lambda 表达式），否则返回 `null`。
pub fn unsolvedAsQuest(
    solver: *LocalSolver,
    func_ty: SolverTyId,
    pack: *const SubstPack,
) std.mem.Allocator.Error!?SolverTyId {
    return solver.unsolvedAsQuest(func_ty, pack);
}

/// 单个成员约束：参数 `param_idx` 需要在类型中具备成员 `name`（可带结果类型期望）。
const MemberConstraint = struct {
    param_idx: usize,
    name: []const u8,
    expected: ?TypeId,
};

/// Lambda 体类型反推的轻量状态（局部变量类型、参数候选与成员约束）。
const BodyInferState = struct {
    assignments: []?TypeId,
    param_index: std.StringHashMapUnmanaged(usize) = .empty,
    env: std.StringHashMapUnmanaged(TypeId) = .empty,
    members: std.ArrayListUnmanaged(MemberConstraint) = .empty,

    /// 释放临时容器。
    fn deinit(self: *BodyInferState, gpa: std.mem.Allocator) void {
        self.param_index.deinit(gpa);
        self.env.deinit(gpa);
        self.members.deinit(gpa);
    }
};

/// 构造仅含名义类型自身占位形参的名义类型。
fn nominalForOwner(db: anytype, def: ids.DefId) TypeId {
    const nh = db.nominalHeaderOf(def) catch {
        return db.types.intern(.{ .nominal = .{ .def = def, .args = ids.TypeListId.empty } }) catch TypeInterner.err_ty;
    };
    if (nh.type_params.len == 0) {
        return db.types.intern(.{ .nominal = .{ .def = def, .args = ids.TypeListId.empty } }) catch TypeInterner.err_ty;
    }
    const buf = db.gpa.alloc(TypeId, nh.type_params.len) catch return TypeInterner.err_ty;
    defer db.gpa.free(buf);
    for (nh.type_params, 0..) |tp, i| {
        buf[i] = db.types.intern(.{ .type_param = tp }) catch TypeInterner.err_ty;
    }
    const list = db.types.internList(buf) catch return TypeInterner.err_ty;
    return db.types.intern(.{ .nominal = .{ .def = def, .args = list } }) catch TypeInterner.err_ty;
}

/// 构造单元素泛型名义类型（Option/Array/Iterable 等已知句柄）。
fn genericNominal(db: anytype, def: ids.DefId, arg: TypeId) TypeId {
    const list = db.types.internList(&.{arg}) catch return TypeInterner.err_ty;
    return db.types.intern(.{ .nominal = .{ .def = def, .args = list } }) catch TypeInterner.err_ty;
}

/// 返回 `?T` 类型；`Option` 未注册时返回 `null`。
fn optionTypeOf(db: anytype, inner: TypeId) ?TypeId {
    const opt = db.types.known.option_enum orelse return null;
    const t = genericNominal(db, opt, inner);
    return if (t == TypeInterner.err_ty) null else t;
}

/// 返回 `Array<T>` 类型；`Array` 未注册时返回 `null`。
fn arrayTypeOf(db: anytype, elem: TypeId) ?TypeId {
    const arr = db.types.known.array_struct orelse return null;
    const t = genericNominal(db, arr, elem);
    return if (t == TypeInterner.err_ty) null else t;
}

/// 返回 `Iterable<T>` 类型；`Iterable` 未注册时返回 `null`。
fn iterableTypeOf(db: anytype, elem: TypeId) ?TypeId {
    const it = db.types.known.iterable_iface orelse return null;
    const t = genericNominal(db, it, elem);
    return if (t == TypeInterner.err_ty) null else t;
}

/// 返回 String 类型；未注册时返回 `null`。
fn stringTypeOf(db: anytype) ?TypeId {
    const sd = db.types.known.string_struct orelse return null;
    const t = nominalForOwner(db, sd);
    return if (t == TypeInterner.err_ty) null else t;
}

/// 沿名义类型继承链查找成员并返回成员类型（字段/属性/方法函数类型）；递归深度截断防环。
fn ownerMemberType(db: anytype, owner_def: ids.DefId, name: []const u8, depth: u8) ?TypeId {
    if (depth > 12) return null;
    const entry = db.getDef(owner_def) catch return null;
    for (entry.members) |md| {
        const me = db.getDef(md) catch continue;
        if (!std.mem.eql(u8, db.strings.get(me.name), name)) continue;
        switch (me.kind) {
            .field, .variable, .constant => {
                const t = db.varTypeOf(md) catch return null;
                if (t != TypeInterner.err_ty) return t;
            },
            .prop => {
                const t = db.propTypeOf(md) catch return null;
                if (t != TypeInterner.err_ty) return t;
            },
            .method, .func_ => {
                const sig = db.callableHeaderSig(.{ .def = md }) catch return null;
                const pbuf = db.gpa.alloc(TypeId, sig.params.len) catch return null;
                defer db.gpa.free(pbuf);
                for (sig.params, 0..) |sp, i| pbuf[i] = sp.ty;
                const plist = db.types.internList(pbuf) catch return null;
                const ret = sig.explicit_ret orelse TypeInterner.quest_ty;
                return db.types.intern(.{ .func = .{ .params = plist, .ret = ret } }) catch null;
            },
            else => {},
        }
    }
    const nh = db.nominalHeaderOf(owner_def) catch return null;
    for (nh.supertypes) |st| {
        const sd = db.types.get(st);
        if (sd != .nominal) continue;
        if (ownerMemberType(db, sd.nominal.def, name, depth + 1)) |t| return t;
    }
    return null;
}

/// 判定名义类型 `owner_def` 是否直接或继承拥有指定名称成员。
fn ownerHasMember(db: anytype, owner_def: ids.DefId, name: []const u8, depth: u8) bool {
    if (depth > 12) return false;
    const entry = db.getDef(owner_def) catch return false;
    for (entry.members) |md| {
        const me = db.getDef(md) catch continue;
        if (std.mem.eql(u8, db.strings.get(me.name), name)) return true;
    }
    const nh = db.nominalHeaderOf(owner_def) catch return false;
    for (nh.supertypes) |st| {
        const sd = db.types.get(st);
        if (sd != .nominal) continue;
        if (ownerHasMember(db, sd.nominal.def, name, depth + 1)) return true;
    }
    return false;
}

/// 从名义类型继承链中查找运算符 `op_name` 重载的第一个形参类型（用于 `CC() + (a)` 等反向推导）。
fn operatorParamType(db: anytype, recv_ty: TypeId, op_name: []const u8, depth: u8) ?TypeId {
    if (depth > 8) return null;
    const data = db.types.get(recv_ty);
    if (data != .nominal) return null;
    const owner_def = data.nominal.def;
    const entry = db.getDef(owner_def) catch return null;
    for (entry.members) |md| {
        const me = db.getDef(md) catch continue;
        if (!me.flags.is_operator) continue;
        if (!std.mem.eql(u8, db.strings.get(me.name), op_name)) continue;
        const sig = db.callableHeaderSig(.{ .def = md }) catch continue;
        if (sig.params.len > 0) return sig.params[0].ty;
    }
    const nh = db.nominalHeaderOf(owner_def) catch return null;
    for (nh.supertypes) |st| {
        const sd = db.types.get(st);
        if (sd != .nominal) continue;
        if (operatorParamType(db, st, op_name, depth + 1)) |t| return t;
    }
    return null;
}

/// 判定两个类型是否兼容（任一为另一方子类型）。
fn typesCompatible(db: anytype, file: common.FileId, a: TypeId, b: TypeId) bool {
    if (a == b) return true;
    if (subtype_mod.isSubtype(db, file, a, b, .{})) |ok| {
        if (ok) return true;
    } else |_| {}
    if (subtype_mod.isSubtype(db, file, b, a, .{})) |ok| {
        if (ok) return true;
    } else |_| {}
    return false;
}

/// 获取表达式对应的解析后类型标注（来自 `resolved_types`）。
fn resolvedHirType(checker: anytype, ht: *const common.HirType) ?TypeId {
    return checker.resolve_data.resolved_types.get(.{ .item = checker.global_item.item, .hir = ht.id() });
}

/// 若表达式为单一参数路径则返回其参数下标。
fn paramPathIndex(expr: *const common.HirExpr, state: *BodyInferState) ?usize {
    if (expr.* != .path) return null;
    const p = expr.path;
    if (p.segments.len != 1) return null;
    return state.param_index.get(p.segments[0].name.text);
}

/// 在名下写入参数推断类型（仅首次确定时写入，避免后续低置信推断覆盖）。
fn assignParam(state: *BodyInferState, idx: usize, ty: TypeId) void {
    if (ty == TypeInterner.err_ty) return;
    if (state.assignments[idx] == null) state.assignments[idx] = ty;
}

/// 推断表达式结果类型（仅覆盖反推所需的常见表达式形态，未知返回 `null`）。
fn inferExprType(checker: anytype, expr: *const common.HirExpr, state: *BodyInferState, depth: u8) ?TypeId {
    if (depth > 24) return null;
    const db = checker.db;
    switch (expr.*) {
        .int_lit => return TypeInterner.int64_ty,
        .float_lit => return TypeInterner.float64_ty,
        .bool_lit => return TypeInterner.bool_ty,
        .rune_lit => return TypeInterner.rune_ty,
        .string_lit => return stringTypeOf(db),
        .unit_lit => return TypeInterner.unit_ty,
        .path => |p| {
            if (p.segments.len == 0) return null;
            if (p.segments.len == 1) {
                const nm = p.segments[0].name.text;
                if (state.param_index.get(nm)) |pi| return state.assignments[pi];
                return state.env.get(nm);
            }
            const first_nm = p.segments[0].name.text;
            const base_ty: ?TypeId = blk: {
                if (state.param_index.get(first_nm)) |pi| break :blk state.assignments[pi];
                break :blk state.env.get(first_nm);
            };
            const bt = base_ty orelse return null;
            return ownerMemberType(db, if (db.types.get(bt) == .nominal) db.types.get(bt).nominal.def else return null, p.segments[p.segments.len - 1].name.text, 0);
        },
        .field => |f| {
            const base_ty = inferExprType(checker, f.base, state, depth + 1) orelse return null;
            if (db.types.get(base_ty) != .nominal) return null;
            return ownerMemberType(db, db.types.get(base_ty).nominal.def, f.name.text, 0);
        },
        .call => |c| {
            switch (c.callee.*) {
                .path => |p| {
                    if (p.segments.len == 0) return null;
                    if (p.segments.len == 1) {
                        const nm = p.segments[0].name.text;
                        // 基础类型构造/转换
                        if (std.mem.eql(u8, nm, "Int8")) return TypeInterner.int8_ty;
                        if (std.mem.eql(u8, nm, "Int16")) return TypeInterner.int16_ty;
                        if (std.mem.eql(u8, nm, "Int32")) return TypeInterner.int32_ty;
                        if (std.mem.eql(u8, nm, "Int64")) return TypeInterner.int64_ty;
                        if (std.mem.eql(u8, nm, "UInt8") or std.mem.eql(u8, nm, "Byte")) return TypeInterner.uint8_ty;
                        if (std.mem.eql(u8, nm, "UInt16")) return TypeInterner.uint16_ty;
                        if (std.mem.eql(u8, nm, "UInt32")) return TypeInterner.uint32_ty;
                        if (std.mem.eql(u8, nm, "UInt64")) return TypeInterner.uint64_ty;
                        if (std.mem.eql(u8, nm, "Float16")) return TypeInterner.float16_ty;
                        if (std.mem.eql(u8, nm, "Float32")) return TypeInterner.float32_ty;
                        if (std.mem.eql(u8, nm, "Float64")) return TypeInterner.float64_ty;
                        if (std.mem.eql(u8, nm, "Bool")) return TypeInterner.bool_ty;
                        if (std.mem.eql(u8, nm, "String")) return stringTypeOf(db);
                        // 参数/局部函数值调用
                        var fty: ?TypeId = null;
                        if (state.param_index.get(nm)) |pi| {
                            fty = state.assignments[pi];
                        } else if (state.env.get(nm)) |et| {
                            fty = et;
                        }
                        if (fty) |ft| {
                            if (db.types.get(ft) == .func) return db.types.get(ft).func.ret;
                        }
                        // 本地类型构造调用
                        const exps = checker.pkg_state.lookupTop(db.strings.intern(nm) catch return null);
                        for (exps) |ex| {
                            const de = db.getDef(ex.def) catch continue;
                            if (de.kind == .class_ or de.kind == .struct_ or de.kind == .enum_) {
                                return nominalForOwner(db, ex.def);
                            }
                        }
                        return null;
                    }
                    // 多段路径成员调用：pkg.Type... 或 base.method
                    const first_nm = p.segments[0].name.text;
                    var base_ty: ?TypeId = null;
                    if (state.param_index.get(first_nm)) |pi| {
                        base_ty = state.assignments[pi];
                    } else if (state.env.get(first_nm)) |et| {
                        base_ty = et;
                    }
                    const bt = base_ty orelse return null;
                    if (db.types.get(bt) != .nominal) return null;
                    const mt = ownerMemberType(db, db.types.get(bt).nominal.def, p.segments[p.segments.len - 1].name.text, 0) orelse return null;
                    if (db.types.get(mt) == .func) return db.types.get(mt).func.ret;
                    return mt;
                },
                .field => |f| {
                    const base_ty = inferExprType(checker, f.base, state, depth + 1) orelse return null;
                    if (db.types.get(base_ty) != .nominal) return null;
                    const mt = ownerMemberType(db, db.types.get(base_ty).nominal.def, f.name.text, 0) orelse return null;
                    if (db.types.get(mt) == .func) return db.types.get(mt).func.ret;
                    return mt;
                },
                else => return null,
            }
        },
        .unary => |u| {
            if (u.op == .not) return TypeInterner.bool_ty;
            return inferExprType(checker, u.operand, state, depth + 1);
        },
        .binary => |b| switch (b.op) {
            .logical_and, .logical_or, .eq, .ne, .lt, .le, .gt, .ge => return TypeInterner.bool_ty,
            .coalescing => {
                if (inferExprType(checker, b.rhs, state, depth + 1)) |rt| return rt;
                if (inferExprType(checker, b.lhs, state, depth + 1)) |lt| {
                    if (db.types.get(lt) == .nominal) {
                        const args = db.types.getList(db.types.get(lt).nominal.args);
                        if (args.len == 1) return args[0];
                    }
                }
                return null;
            },
            .exp => {
                if (inferExprType(checker, b.lhs, state, depth + 1)) |lt| {
                    if (db.types.get(lt) == .prim and db.types.get(lt).prim == .float64) return TypeInterner.uint64_ty;
                    return null;
                }
                return null;
            },
            else => {
                if (inferExprType(checker, b.lhs, state, depth + 1)) |lt| return lt;
                if (inferExprType(checker, b.rhs, state, depth + 1)) |rt| return rt;
                return null;
            },
        },
        .tuple_lit => |tl| {
            const buf = db.gpa.alloc(TypeId, tl.elements.len) catch return null;
            defer db.gpa.free(buf);
            for (tl.elements, 0..) |*el, i| {
                buf[i] = inferExprType(checker, el, state, depth + 1) orelse return null;
            }
            const list = db.types.internList(buf) catch return null;
            return db.types.intern(.{ .tuple = list }) catch null;
        },
        .array_lit => |al| {
            if (al.elements.len == 0) return null;
            var elem: ?TypeId = null;
            for (al.elements) |el| {
                const t = inferExprType(checker, el.value, state, depth + 1) orelse return null;
                if (elem) |e| {
                    if (e != t and !typesCompatible(db, checker.global_item.file, e, t)) return null;
                } else elem = t;
            }
            return arrayTypeOf(db, elem orelse return null);
        },
        .index => |ix| {
            const bt = inferExprType(checker, ix.base, state, depth + 1) orelse return null;
            const bd = db.types.get(bt);
            if (bd == .varray) return bd.varray.elem;
            if (bd == .nominal) {
                if (db.types.known.array_struct) |arr_def| {
                    if (ids.DefId.eql(bd.nominal.def, arr_def)) {
                        const args = db.types.getList(bd.nominal.args);
                        if (args.len == 1) return args[0];
                    }
                }
            }
            return null;
        },
        .if_expr => |ie| {
            const t1 = if (ie.then_branch.tail) |tail| inferExprType(checker, tail, state, depth + 1) else null;
            if (ie.else_branch) |eb| {
                const t2 = inferExprType(checker, eb, state, depth + 1);
                if (t1 != null and t2 != null and typesCompatible(db, checker.global_item.file, t1.?, t2.?)) return t1;
            }
            return t1;
        },
        .match_expr => |me| {
            for (me.cases) |mc| switch (mc) {
                .pattern => |pc| {
                    if (pc.body.tail) |tail| return inferExprType(checker, tail, state, depth + 1);
                },
                .expr => |ec| return if (ec.body.tail) |t| inferExprType(checker, t, state, depth + 1) else null,
            };
            return null;
        },
        .block => |*b| {
            if (b.tail) |tail| return inferExprType(checker, tail, state, depth + 1);
            return null;
        },
        .as_expr => |as_e| return resolvedHirType(checker, as_e.ty),
        .type_conv => |tc| return resolvedHirType(checker, tc.ty),
        else => return null,
    }
}

/// 将已知类型约束反向传播到表达式（参数路径、成员访问、下标、二元算术、字面量/元组等）。
fn constrainExprType(checker: anytype, expr: *const common.HirExpr, state: *BodyInferState, ty: TypeId) PlatformError!void {
    const db = checker.db;
    switch (expr.*) {
        .path => |p| {
            if (p.segments.len == 1) {
                const nm = p.segments[0].name.text;
                if (state.param_index.get(nm)) |pi| {
                    assignParam(state, pi, ty);
                } else if (!std.mem.eql(u8, nm, "_")) {
                    try state.env.put(db.gpa, nm, ty);
                }
                return;
            }
            if (p.segments.len >= 2) {
                const nm = p.segments[0].name.text;
                if (state.param_index.get(nm)) |pi| {
                    try state.members.append(db.gpa, .{ .param_idx = pi, .name = p.segments[p.segments.len - 1].name.text, .expected = ty });
                }
            }
        },
        .field => |f| {
            if (paramPathIndex(f.base, state)) |pi| {
                try state.members.append(db.gpa, .{ .param_idx = pi, .name = f.name.text, .expected = ty });
                return;
            }
            if (inferExprType(checker, f.base, state, 0) == null) try constrainExprType(checker, f.base, state, ty);
        },
        .index => |ix| {
            if (arrayTypeOf(db, ty)) |arr_ty| try constrainExprType(checker, ix.base, state, arr_ty);
            for (ix.indices) |*ind| try constrainExprType(checker, ind, state, TypeInterner.int64_ty);
        },
        .binary => |b| {
            switch (b.op) {
                .add, .sub, .mul, .div, .mod, .bit_and, .bit_or, .bit_xor, .lshift, .rshift, .logical_and, .logical_or => {
                    try constrainExprType(checker, b.lhs, state, ty);
                    try constrainExprType(checker, b.rhs, state, ty);
                },
                else => {},
            }
        },
        .unary => |u| try constrainExprType(checker, u.operand, state, ty),
        .tuple_lit => |tl| {
            if (db.types.get(ty) == .tuple) {
                const elems = db.types.getList(db.types.get(ty).tuple);
                if (elems.len == tl.elements.len) {
                    for (tl.elements, elems) |*el, et| try constrainExprType(checker, el, state, et);
                }
            }
        },
        .array_lit => |al| {
            if (arrayOfElem(db, ty)) |et| {
                for (al.elements) |el| try constrainExprType(checker, el.value, state, et);
            }
        },
        .if_expr => |ie| {
            if (ie.then_branch.tail) |t| try constrainExprType(checker, t, state, ty);
            if (ie.else_branch) |eb| try constrainExprType(checker, eb, state, ty);
        },
        .block => |*b| if (b.tail) |tail| try constrainExprType(checker, tail, state, ty),
        else => {},
    }
}

/// 取 `Array<E>` 的元素类型 `E`；非 Array 返回 `null`。
fn arrayOfElem(db: anytype, ty: TypeId) ?TypeId {
    const arr_def = db.types.known.array_struct orelse return null;
    const data = db.types.get(ty);
    if (data != .nominal or !ids.DefId.eql(data.nominal.def, arr_def)) return null;
    const args = db.types.getList(data.nominal.args);
    if (args.len != 1) return null;
    return args[0];
}

/// 条件中的 `let pat <- expr` 绑定项。
const CondLet = struct { pat: *const common.HirPattern, value: *const common.HirExpr };

/// 收集条件中的 `let pat <- expr` 绑定项（含 `&&`/`||` 组合与模式中的绑定变量）。
fn collectConditionLets(
    cond: *const common.HirExpr,
    list: *std.ArrayListUnmanaged(CondLet),
    gpa: std.mem.Allocator,
) std.mem.Allocator.Error!void {
    switch (cond.*) {
        .let_destructor => |ld| {
            for (ld.patterns) |*pat| try list.append(gpa, .{ .pat = pat, .value = ld.value });
        },
        .binary => |b| {
            if (b.op == .logical_and or b.op == .logical_or) {
                try collectConditionLets(b.lhs, list, gpa);
                try collectConditionLets(b.rhs, list, gpa);
            }
        },
        else => {},
    }
}

/// 提取模式内的绑定名（绑定模式或 `Some(v)` 载荷绑定）。
fn patternBindingName(pat: *const common.HirPattern) ?[]const u8 {
    return switch (pat.*) {
        .binding => |bp| bp.name.text,
        .enum_ => |ep| blk: {
            if (ep.args.len == 1) break :blk patternBindingName(&ep.args[0]);
            break :blk null;
        },
        else => null,
    };
}

/// 模式是否为枚举构造器模式 `Name(...)` 且返回构造器名。
fn patternEnumName(pat: *const common.HirPattern) ?[]const u8 {
    return switch (pat.*) {
        .enum_ => |ep| if (ep.path.segments.len > 0) ep.path.segments[ep.path.segments.len - 1].name.text else null,
        else => null,
    };
}

/// 分析条件表达式与随附语句块：处理 `let 模式 <- 值`（含 `Some(x)` 与绑定别名）并约束普通布尔条件。
fn analyzeCondition(checker: anytype, cond: *const common.HirExpr, state: *BodyInferState, body: ?*const common.BlockExpr, depth: u8) PlatformError!void {
    const db = checker.db;
    var lets: std.ArrayListUnmanaged(CondLet) = .empty;
    defer lets.deinit(db.gpa);
    try collectConditionLets(cond, &lets, db.gpa);

    // 先按已知值类型填充模式绑定变量
    for (lets.items) |item| {
        if (patternBindingName(item.pat)) |bn| {
            if (!state.env.contains(bn)) {
                if (patternEnumName(item.pat) != null) {} else if (inferExprType(checker, item.value, state, depth + 1)) |vt| {
                    try state.env.put(db.gpa, bn, vt);
                }
            }
        }
    }
    if (lets.items.len > 0) {
        if (body) |b| try analyzeBlock(checker, b, state, depth + 1);
        for (lets.items) |item| {
            if (patternEnumName(item.pat)) |en| {
                if (patternBindingName(item.pat)) |bn| {
                    const bt = state.env.get(bn);
                    if (bt) |t| {
                        if (std.mem.eql(u8, en, "Some")) {
                            if (optionTypeOf(db, t)) |opt_ty| try constrainExprType(checker, item.value, state, opt_ty);
                        }
                    }
                }
            } else if (patternBindingName(item.pat)) |bn| {
                if (state.env.get(bn)) |bt| {
                    try constrainExprType(checker, item.value, state, bt);
                } else if (inferExprType(checker, item.value, state, depth + 1)) |vt| {
                    try state.env.put(db.gpa, bn, vt);
                }
            }
        }
    } else {
        try constrainExprType(checker, cond, state, TypeInterner.bool_ty);
        if (body) |b| try analyzeBlock(checker, b, state, depth + 1);
    }
}

/// 递归分析 Lambda 体内表达式，收集参数类型约束与成员/操作数线索。
fn analyzeExpr(checker: anytype, expr: *const common.HirExpr, state: *BodyInferState, expected: ?TypeId, depth: u8) PlatformError!void {
    if (depth > 24) return;
    const db = checker.db;
    switch (expr.*) {
        .path => |p| {
            if (p.segments.len >= 2) {
                const first = p.segments[0].name.text;
                if (state.param_index.get(first)) |pi| {
                    try state.members.append(db.gpa, .{ .param_idx = pi, .name = p.segments[p.segments.len - 1].name.text, .expected = expected });
                }
            }
        },
        .field => |f| {
            if (state.param_index.get(if (f.base.* == .path and f.base.path.segments.len == 1) f.base.path.segments[0].name.text else "")) |pi| {
                try state.members.append(db.gpa, .{ .param_idx = pi, .name = f.name.text, .expected = expected });
            } else {
                try analyzeExpr(checker, f.base, state, null, depth + 1);
            }
        },
        .call => |c| {
            switch (c.callee.*) {
                .path => |p| {
                    if (p.segments.len >= 2) {
                        const first = p.segments[0].name.text;
                        if (state.param_index.get(first)) |pi| {
                            try state.members.append(db.gpa, .{ .param_idx = pi, .name = p.segments[p.segments.len - 1].name.text, .expected = null });
                        } else if (inferExprType(checker, c.callee, state, depth + 1) == null) {
                            try analyzeExpr(checker, c.callee, state, null, depth + 1);
                        }
                    }
                },
                .field => |f| {
                    if (f.base.* == .path and f.base.path.segments.len == 1) {
                        if (state.param_index.get(f.base.path.segments[0].name.text)) |pi| {
                            try state.members.append(db.gpa, .{ .param_idx = pi, .name = f.name.text, .expected = null });
                        }
                    } else {
                        try analyzeExpr(checker, f.base, state, null, depth + 1);
                    }
                },
                else => {},
            }
            for (c.args) |arg| try analyzeExpr(checker, arg.value, state, null, depth + 1);
            if (c.trailing_lambda) |tl| try analyzeExpr(checker, tl, state, null, depth + 1);
        },
        .binary => |b| {
            switch (b.op) {
                .logical_and, .logical_or => {
                    try constrainExprType(checker, b.lhs, state, TypeInterner.bool_ty);
                    try constrainExprType(checker, b.rhs, state, TypeInterner.bool_ty);
                    try analyzeExpr(checker, b.lhs, state, null, depth + 1);
                    try analyzeExpr(checker, b.rhs, state, null, depth + 1);
                },
                .coalescing => {
                    const rt = inferExprType(checker, b.rhs, state, depth + 1);
                    if (rt) |t| {
                        if (optionTypeOf(db, t)) |opt_ty| try constrainExprType(checker, b.lhs, state, opt_ty);
                    }
                    const lt = inferExprType(checker, b.lhs, state, depth + 1);
                    if (lt) |t| {
                        if (db.types.get(t) == .nominal) {
                            const args = db.types.getList(db.types.get(t).nominal.args);
                            if (args.len == 1) try analyzeExpr(checker, b.rhs, state, args[0], depth + 1);
                        }
                    }
                    try analyzeExpr(checker, b.lhs, state, null, depth + 1);
                    try analyzeExpr(checker, b.rhs, state, null, depth + 1);
                },
                .exp => {
                    const lhs_param = paramPathIndex(b.lhs, state);
                    const rhs_param = paramPathIndex(b.rhs, state);
                    const lhs_lit_int = b.lhs.* == .int_lit;
                    const lhs_lit_float = b.lhs.* == .float_lit;
                    const rhs_lit_int = b.rhs.* == .int_lit;
                    const rhs_lit_float = b.rhs.* == .float_lit;
                    if (lhs_param) |pi| {
                        if (rhs_lit_int or rhs_lit_float or rhs_param != null) assignParam(state, pi, TypeInterner.float64_ty);
                    }
                    if (rhs_param) |pi| {
                        if (lhs_lit_int) assignParam(state, pi, TypeInterner.uint64_ty) else if (lhs_lit_float) assignParam(state, pi, TypeInterner.int64_ty);
                        if (lhs_param != null) assignParam(state, pi, TypeInterner.float64_ty);
                    }
                    try analyzeExpr(checker, b.lhs, state, null, depth + 1);
                    try analyzeExpr(checker, b.rhs, state, null, depth + 1);
                },
                .eq, .ne, .lt, .le, .gt, .ge => {
                    const lt = inferExprType(checker, b.lhs, state, depth + 1);
                    const rt = inferExprType(checker, b.rhs, state, depth + 1);
                    if (rt) |t| {
                        if (lt == null) try constrainExprType(checker, b.lhs, state, t);
                    }
                    if (lt) |t| {
                        if (rt == null) try constrainExprType(checker, b.rhs, state, t);
                    }
                    try analyzeExpr(checker, b.lhs, state, null, depth + 1);
                    try analyzeExpr(checker, b.rhs, state, null, depth + 1);
                },
                else => {
                    const lt = inferExprType(checker, b.lhs, state, depth + 1);
                    const rt = inferExprType(checker, b.rhs, state, depth + 1);
                    if (lt == null and rt != null) {
                        try constrainExprType(checker, b.lhs, state, rt.?);
                    } else if (lt != null and rt == null) {
                        if (db.types.get(lt.?) == .nominal) {
                            const op_name: []const u8 = switch (b.op) {
                                .add => "+",
                                .sub => "-",
                                .mul => "*",
                                .div => "/",
                                .mod => "%",
                                .bit_and => "&",
                                .bit_or => "|",
                                .bit_xor => "^",
                                .lshift => "<<",
                                .rshift => ">>",
                                else => "",
                            };
                            if (op_name.len > 0) {
                                if (operatorParamType(db, lt.?, op_name, 0)) |pt| try constrainExprType(checker, b.rhs, state, pt);
                            }
                        } else {
                            try constrainExprType(checker, b.rhs, state, lt.?);
                        }
                    }
                    try analyzeExpr(checker, b.lhs, state, null, depth + 1);
                    try analyzeExpr(checker, b.rhs, state, null, depth + 1);
                },
            }
        },
        .unary => |u| {
            if (u.op == .not) try constrainExprType(checker, u.operand, state, TypeInterner.bool_ty);
            try analyzeExpr(checker, u.operand, state, null, depth + 1);
        },
        .assign => |a| {
            if (a.lhs.* == .index) {
                const ix = a.lhs.index;
                if (inferExprType(checker, ix.base, state, depth + 1)) |bt| {
                    if (db.types.get(bt) == .varray) {
                        try constrainExprType(checker, a.rhs, state, db.types.get(bt).varray.elem);
                    } else if (arrayOfElem(db, bt)) |et| {
                        try constrainExprType(checker, a.rhs, state, et);
                    } else if (db.types.get(bt) == .nominal) {
                        if (db.types.known.array_struct) |arr_def| {
                            if (ids.DefId.eql(db.types.get(bt).nominal.def, arr_def)) {
                                const args = db.types.getList(db.types.get(bt).nominal.args);
                                if (args.len == 1) try constrainExprType(checker, a.rhs, state, args[0]);
                            }
                        }
                    }
                }
                for (ix.indices) |*ind| try constrainExprType(checker, ind, state, TypeInterner.int64_ty);
            } else if (a.lhs.* == .path and a.lhs.path.segments.len == 1) {
                const nm = a.lhs.path.segments[0].name.text;
                if (inferExprType(checker, a.rhs, state, depth + 1)) |rt| {
                    if (state.param_index.get(nm)) |pi| assignParam(state, pi, rt) else try state.env.put(db.gpa, nm, rt);
                }
            }
            try analyzeExpr(checker, a.rhs, state, null, depth + 1);
        },
        .index => |ix| {
            for (ix.indices) |*ind| try constrainExprType(checker, ind, state, TypeInterner.int64_ty);
            try analyzeExpr(checker, ix.base, state, null, depth + 1);
        },
        .if_expr => |ie| {
            try analyzeCondition(checker, ie.condition, state, ie.then_branch, depth + 1);
            if (ie.else_branch) |eb| try analyzeExpr(checker, eb, state, null, depth + 1);
        },
        .while_expr => |we| try analyzeCondition(checker, we.condition, state, we.body, depth + 1),
        .do_while_expr => |dw| {
            try analyzeBlock(checker, dw.body, state, depth + 1);
            try analyzeCondition(checker, dw.condition, state, null, depth + 1);
        },
        .for_in_expr => |fe| {
            var elem_ty: ?TypeId = null;
            if (fe.pattern.* == .binding) {
                const bn = fe.pattern.binding.name.text;
                if (state.env.get(bn)) |et| elem_ty = et;
            }
            if (fe.iterable.* == .range_expr) {
                elem_ty = TypeInterner.int64_ty;
            } else if (inferExprType(checker, fe.iterable, state, depth + 1)) |it_ty| {
                if (db.types.get(it_ty) == .varray) {
                    elem_ty = db.types.get(it_ty).varray.elem;
                } else if (db.types.get(it_ty) == .nominal) {
                    if (arrayOfElem(db, it_ty)) |et| elem_ty = et;
                    if (db.types.known.iterable_iface) |itf| {
                        if (ids.DefId.eql(db.types.get(it_ty).nominal.def, itf)) {
                            const args = db.types.getList(db.types.get(it_ty).nominal.args);
                            if (args.len == 1) elem_ty = args[0];
                        }
                    }
                }
            }
            if (fe.pattern.* == .binding) {
                if (elem_ty) |et| try state.env.put(db.gpa, fe.pattern.binding.name.text, et);
            }
            try analyzeBlock(checker, fe.body, state, depth + 1);
            if (fe.guard) |g| try analyzeExpr(checker, g, state, null, depth + 1);
            if (elem_ty == null) {
                if (fe.pattern.* == .binding) elem_ty = state.env.get(fe.pattern.binding.name.text);
            }
            if (elem_ty) |et| {
                if (iterableTypeOf(db, et)) |it_ty| try constrainExprType(checker, fe.iterable, state, it_ty);
            }
        },
        .match_expr => |me| {
            var sel_param: ?usize = null;
            if (me.selector) |sel| sel_param = paramPathIndex(sel, state);
            for (me.cases) |mc| switch (mc) {
                .pattern => |pc| {
                    for (pc.patterns) |pat| {
                        if (patternEnumName(&pat)) |en| {
                            if (patternBindingName(&pat)) |bn| {
                                _ = en;
                                _ = bn;
                            }
                        }
                    }
                    if (pc.body.tail) |tail| try analyzeExpr(checker, tail, state, null, depth + 1);
                    for (pc.body.stmts) |st| switch (st) {
                        .expr => |es| try analyzeExpr(checker, es.value, state, null, depth + 1),
                        .binding => |bd| {
                            if (bd.init) |ini| try analyzeExpr(checker, ini, state, null, depth + 1);
                        },
                        else => {},
                    };
                    if (sel_param) |pi| {
                        for (pc.patterns) |pat| {
                            if (patternEnumName(&pat)) |en| {
                                if (std.mem.eql(u8, en, "Some")) {
                                    if (patternBindingName(&pat)) |bn| {
                                        if (state.env.get(bn)) |bt| {
                                            if (optionTypeOf(db, bt)) |opt_ty| assignParam(state, pi, opt_ty);
                                        }
                                    }
                                }
                            }
                        }
                    }
                },
                .expr => |ec| try analyzeBlock(checker, ec.body, state, depth + 1),
            };
        },
        .block => |*b| try analyzeBlock(checker, b, state, depth + 1),
        .lambda => |l| try analyzeBlock(checker, l.body, state, depth + 1),
        .spawn => |sp| try analyzeExpr(checker, sp.task, state, null, depth + 1),
        .unsafe => |ue| try analyzeBlock(checker, ue.body, state, depth + 1),
        .try_expr => |te| {
            try analyzeBlock(checker, te.body, state, depth + 1);
            if (te.finally) |f| try analyzeBlock(checker, f, state, depth + 1);
        },
        .tuple_lit => |tl| for (tl.elements) |*el| try analyzeExpr(checker, el, state, null, depth + 1),
        .array_lit => |al| for (al.elements) |el| try analyzeExpr(checker, el.value, state, null, depth + 1),
        .let_destructor => try analyzeCondition(checker, expr, state, null, depth + 1),
        .return_expr => |re| if (re.value) |v| try analyzeExpr(checker, v, state, null, depth + 1),
        .is_expr => |ie| try analyzeExpr(checker, ie.operand, state, null, depth + 1),
        .as_expr => |ae| try analyzeExpr(checker, ae.operand, state, null, depth + 1),
        .type_conv => |tc| try analyzeExpr(checker, tc.value, state, null, depth + 1),
        .optional => |op| try analyzeExpr(checker, op.operand, state, null, depth + 1),
        .inc_dec => |id| try analyzeExpr(checker, id.operand, state, null, depth + 1),
        else => {},
    }
}

/// 分析语句块（绑定与表达式语句）。
fn analyzeBlock(checker: anytype, block: *const common.BlockExpr, state: *BodyInferState, depth: u8) PlatformError!void {
    const db = checker.db;
    for (block.stmts) |*st| switch (st.*) {
        .binding => |b| {
            var ty: ?TypeId = null;
            if (b.ty) |ht| ty = resolvedHirType(checker, ht);
            const name: ?[]const u8 = switch (b.pattern.*) {
                .binding => |bp| bp.name.text,
                else => null,
            };
            if (name) |nm| {
                if (ty == null) ty = state.env.get(nm);
                if (ty == null) {
                    if (b.init) |init| ty = inferExprType(checker, init, state, depth + 1);
                }
                if (ty) |t| try state.env.put(db.gpa, nm, t);
                if (b.init) |init| {
                    if (ty) |t| try constrainExprType(checker, init, state, t) else try analyzeExpr(checker, init, state, null, depth + 1);
                }
            } else if (b.init) |init| {
                try analyzeExpr(checker, init, state, null, depth + 1);
            }
        },
        .expr => |es| try analyzeExpr(checker, es.value, state, null, depth + 1),
        else => {},
    };
    if (block.tail) |tail| try analyzeExpr(checker, tail, state, null, depth + 1);
}

/// 解析成员约束：为每个参数在候选声明类型中筛选同时满足所有成员（及字段结果类型）的所有者。
fn resolveMemberConstraints(checker: anytype, state: *BodyInferState) PlatformError!void {
    const db = checker.db;
    const file = checker.global_item.file;
    for (state.assignments, 0..) |cur, pi| {
        if (cur != null) continue;
        var cands: std.ArrayListUnmanaged(ids.DefId) = .empty;
        defer cands.deinit(db.gpa);
        // 合并所有成员约束的候选所有者（并集），逐一验证满足全部成员存在性约束。
        for (state.members.items) |mc| {
            if (mc.param_idx != pi) continue;
            const name_id = db.strings.intern(mc.name) catch continue;
            const owners = checker.pkg_state.member_to_owners.get(name_id) orelse continue;
            for (owners) |ow| {
                var exists = false;
                for (cands.items) |c| if (ids.DefId.eql(c, ow)) {
                    exists = true;
                    break;
                };
                if (!exists) try cands.append(db.gpa, ow);
            }
        }
        if (cands.items.len == 0) continue;
        var exist_filtered: std.ArrayListUnmanaged(ids.DefId) = .empty;
        defer exist_filtered.deinit(db.gpa);
        for (cands.items) |ow| {
            var all_have = true;
            for (state.members.items) |mc| {
                if (mc.param_idx != pi) continue;
                if (!ownerHasMember(db, ow, mc.name, 0)) {
                    all_have = false;
                    break;
                }
            }
            if (all_have) try exist_filtered.append(db.gpa, ow);
        }
        if (exist_filtered.items.len == 0) continue;
        // 过滤字段/属性结果类型期望
        var filtered: std.ArrayListUnmanaged(ids.DefId) = .empty;
        defer filtered.deinit(db.gpa);
        for (exist_filtered.items) |ow| {
            var ok = true;
            for (state.members.items) |mc| {
                if (mc.param_idx != pi) continue;
                if (mc.expected) |exp| {
                    if (ownerMemberType(db, ow, mc.name, 0)) |mt| {
                        if (!typesCompatible(db, file, mt, exp)) {
                            ok = false;
                            break;
                        }
                    }
                }
            }
            if (ok) try filtered.append(db.gpa, ow);
        }
        if (filtered.items.len == 0) continue;
        var chosen: ?ids.DefId = null;
        if (filtered.items.len == 1) {
            chosen = filtered.items[0];
        } else {
            // 选择最具体者：其类型是其余全部候选类型的子类型
            for (filtered.items) |ow| {
                const ty = nominalForOwner(db, ow);
                var most = true;
                for (filtered.items) |other| {
                    if (ids.DefId.eql(ow, other)) continue;
                    const oty = nominalForOwner(db, other);
                    const ok = subtype_mod.isSubtype(db, file, ty, oty, .{}) catch false;
                    if (!ok) {
                        most = false;
                        break;
                    }
                }
                if (most) {
                    chosen = ow;
                    break;
                }
            }
        }
        if (chosen) |ow| assignParam(state, pi, nominalForOwner(db, ow));
    }
}

/// 从 Lambda 体反推未标注形参类型；返回与 `lam.params` 等长切片，元素为 `null` 表示无法推断。
/// 切片由调用者使用 `db.gpa` 释放。
pub fn inferParamTypesFromBody(checker: anytype, lam: *const common.LambdaExpr) PlatformError![]?TypeId {
    const db = checker.db;
    const out = try db.gpa.alloc(?TypeId, lam.params.len);
    @memset(out, null);
    var state: BodyInferState = .{ .assignments = out };
    defer state.deinit(db.gpa);
    for (lam.params, 0..) |param, i| {
        const hp = package_mod.unwrapHirParam(param) orelse continue;
        if (hp.ty) |ht| {
            out[i] = resolvedHirType(checker, ht);
        }
        if (hp.name) |nm| {
            if (!std.mem.eql(u8, nm.text, "_")) try state.param_index.put(db.gpa, nm.text, i);
        }
    }
    // 固定点迭代：局部变量类型与成员约束在后续轮次传播回参数
    var round: usize = 0;
    while (round < 8) : (round += 1) {
        state.members.shrinkRetainingCapacity(0);
        try analyzeBlock(checker, lam.body, &state, 0);
        try resolveMemberConstraints(checker, &state);
    }
    return out;
}

/// 判定 Lambda 体内的显式类型标注（如 `let _: String = param`）与候选形参类型是否兼容。
pub fn lambdaParamsConstraintCompatible(checker: anytype, lam: common.LambdaExpr, param_tys: []const TypeId) PlatformError!bool {
    const db = checker.db;
    const file = checker.global_item.file;
    // 建立形参名到目标类型映射
    var name_map: std.StringHashMapUnmanaged(TypeId) = .empty;
    defer name_map.deinit(db.gpa);
    var ti: usize = 0;
    for (lam.params) |param| {
        const hp = package_mod.unwrapHirParam(param) orelse continue;
        if (hp.name) |nm| {
            if (ti < param_tys.len) try name_map.put(db.gpa, nm.text, param_tys[ti]);
        }
        ti += 1;
    }
    return try checkBlockParamCompatible(checker, lam.body, &name_map, file);
}

/// 扫描语句块中的绑定类型标注并核对参数绑定兼容性。
fn checkBlockParamCompatible(checker: anytype, block: *const common.BlockExpr, name_map: *std.StringHashMapUnmanaged(TypeId), file: common.FileId) PlatformError!bool {
    const db = checker.db;
    for (block.stmts) |*st| switch (st.*) {
        .binding => |b| {
            if (b.ty) |ht| {
                const has_init = b.init != null;
                const is_bound_or_wild = b.pattern.* == .binding or b.pattern.* == .wildcard;
                if (is_bound_or_wild and has_init) {
                    if (b.init.?.* == .path and b.init.?.path.segments.len == 1) {
                        const init_name = b.init.?.path.segments[0].name.text;
                        if (name_map.get(init_name)) |pt| {
                            if (resolvedHirType(checker, ht)) |at| {
                                if (!typesCompatible(db, file, pt, at)) return false;
                            }
                        }
                    }
                }
            }
        },
        else => {},
    };
    return true;
}

/// 测试辅助用：判断两个类型是否兼容（导出给同模块单测）。
pub fn typesCompatibleForTest(checker: anytype, a: TypeId, b: TypeId) bool {
    return typesCompatible(checker.db, checker.global_item.file, a, b);
}

/// 在 Check 模式下检查 Lambda 表达式：剥离外层 `Option` 提取期望 `FuncTy`，
/// 为省略注解的形参注入目标形参类型，对显式注解形参校验逆变子类型（禁用装箱），
/// 再以目标返回类型（含 `QuestTy` 迭代中间态）检查 Lambda 语句块。
pub fn checkLambda(
    checker: anytype,
    lam: *const common.LambdaExpr,
    target_ty: TypeId,
) PlatformError!TypeId {
    const db = checker.db;
    const unboxed = db.types.unboxOption(target_ty);
    const t_data = db.types.get(unboxed);
    if (t_data != .func) {
        const syn = try synthLambda(checker, lam);
        try checker.checkAssignable(lam.range, syn, target_ty);
        return syn;
    }

    const tgt_params = db.types.getList(t_data.func.params);
    const param_count = lam.params.len;
    const final_params = try db.gpa.alloc(TypeId, param_count);
    defer db.gpa.free(final_params);
    var inferred_opt: ?[]?TypeId = null;
    defer if (inferred_opt) |inf| db.gpa.free(inf);
    for (lam.params) |param| {
        if (package_mod.unwrapHirParam(param)) |hp| {
            if (hp.ty == null) {
                inferred_opt = try inferParamTypesFromBody(checker, lam);
                break;
            }
        }
    }

    const no_box: subtype_mod.SubtypeOptions = .{ .implicit_boxed = false, .allow_option_box = false };
    var idx: usize = 0;
    for (lam.params, 0..) |param, param_i| {
        if (!try when_mod.isParamActive(.{ .db = db, .file = checker.global_item.file, .arena = checker.arena }, &param)) continue;
        if (package_mod.unwrapHirParam(param)) |hp| {
            const p_ty: TypeId = if (hp.ty) |ht| blk: {
                const ann = checker.resolve_data.resolved_types.get(.{ .item = checker.global_item.item, .hir = ht.id() }) orelse TypeInterner.err_ty;
                if (idx < tgt_params.len and ann != TypeInterner.err_ty and tgt_params[idx] != TypeInterner.quest_ty) {
                    if (!try subtype_mod.isSubtype(db, checker.global_item.file, tgt_params[idx], ann, no_box)) {
                        try checker.emitDiag(hp.range, .err, "Lambda 显式形参类型与期望函数形参类型不兼容");
                    }
                }
                break :blk ann;
            } else blk: {
                if (idx < tgt_params.len and tgt_params[idx] != TypeInterner.quest_ty and tgt_params[idx] != TypeInterner.err_ty) {
                    break :blk tgt_params[idx];
                }
                if (inferred_opt) |inf| {
                    if (inf[param_i]) |it| break :blk it;
                }
                if (idx < tgt_params.len) break :blk tgt_params[idx];
                break :blk TypeInterner.err_ty;
            };

            final_params[idx] = p_ty;
            try checker.setLocalTypeByDeclHir(hp.id, p_ty);
            checker.setNodeType(hp.id, p_ty);
            idx += 1;
        }
    }

    if (idx != tgt_params.len) {
        try checker.emitDiag(lam.range, .err, "Lambda 表达式形参个数与期望函数类型不匹配");
    }

    const lam_frame = context_mod.CallableFrame.forNestedCallable(checker.frame, .lambda, false, false);
    const prev_frame = checker.frame;
    const prev_cfunc_range = checker.cfunc_lambda_range;
    checker.frame = &lam_frame;
    if (t_data.func.is_cfunc) {
        checker.cfunc_lambda_range = lam.range;
    }
    defer {
        checker.frame = prev_frame;
        checker.cfunc_lambda_range = prev_cfunc_range;
    }

    const prev_loop_depth = checker.loop_depth;
    checker.loop_depth = 0;
    defer checker.loop_depth = prev_loop_depth;
    const tgt_ret = t_data.func.ret;
    const body_ret = if (tgt_ret == TypeInterner.quest_ty)
        try checker.synthCallableBody(lam.body)
    else
        try checker.checkCallableBody(lam.body, tgt_ret);
    // 期望返回类型可能带有求解中间态占位符（如 `(Int64) -> ?quest`）：此时若函数体给出了更具体的类型，
    // 以函数体类型作为 Lambda 类型，避免占位符随 Lambda 类型泄漏到外层求解。
    const ret_ty = if (tgt_ret == TypeInterner.quest_ty)
        body_ret
    else if (db.types.hasQuest(tgt_ret) and body_ret != TypeInterner.err_ty and !db.types.hasQuest(body_ret) and
        try subtype_mod.isSubtype(db, checker.global_item.file, body_ret, tgt_ret, .{}))
        body_ret
    else
        tgt_ret;

    const param_list = try db.types.internList(final_params[0..idx]);
    const fn_ty = try db.types.intern(.{ .func = .{
        .params = param_list,
        .ret = ret_ty,
        .is_cfunc = t_data.func.is_cfunc,
    } });
    checker.setNodeType(lam.id, fn_ty);
    return fn_ty;
}

/// 在 Synthesize 模式下推导 Lambda 表达式：读取显式形参注解，无注解时尝试在语句块中按成员用法反向推导，
/// 最后综合推导 Lambda 语句块返回类型。
pub fn synthLambda(
    checker: anytype,
    lam: *const common.LambdaExpr,
) PlatformError!TypeId {
    const db = checker.db;
    const param_count = lam.params.len;
    const final_params = try db.gpa.alloc(TypeId, param_count);
    defer db.gpa.free(final_params);
    const inferred = try inferParamTypesFromBody(checker, lam);
    defer db.gpa.free(inferred);

    var idx: usize = 0;
    for (lam.params, 0..) |param, param_i| {
        if (!try when_mod.isParamActive(.{ .db = db, .file = checker.global_item.file, .arena = checker.arena }, &param)) continue;
        if (package_mod.unwrapHirParam(param)) |hp| {
            const p_ty = if (hp.ty) |ht|
                checker.resolve_data.resolved_types.get(.{ .item = checker.global_item.item, .hir = ht.id() }) orelse TypeInterner.err_ty
            else if (inferred[param_i]) |it|
                it
            else blk: {
                if (checker.in_func_arg_lambda_depth == 0) {
                    try checker.emitDiag(hp.range, .err, "无上下文目标类型的 Lambda 形参缺少显式类型标注");
                }
                break :blk TypeInterner.err_ty;
            };
            final_params[idx] = p_ty;
            try checker.setLocalTypeByDeclHir(hp.id, p_ty);
            checker.setNodeType(hp.id, p_ty);
            idx += 1;
        }
    }

    const lam_frame = context_mod.CallableFrame.forNestedCallable(checker.frame, .lambda, false, false);
    const prev_frame = checker.frame;
    checker.frame = &lam_frame;
    defer checker.frame = prev_frame;

    const prev_loop_depth = checker.loop_depth;
    checker.loop_depth = 0;
    defer checker.loop_depth = prev_loop_depth;
    const ret_ty = try checker.synthCallableBody(lam.body);
    const param_list = try db.types.internList(final_params[0..idx]);
    const fn_ty = try db.types.intern(.{ .func = .{
        .params = param_list,
        .ret = ret_ty,
        .is_cfunc = false,
    } });
    checker.setNodeType(lam.id, fn_ty);
    return fn_ty;
}
