// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 统一成员与运算符候选查找（`MemberLookup`），覆盖名义成员、继承链、文件级 `extend`、
//! 理想字面量展开、类型名接收者与泛型形参上界。

const std = @import("std");
const common = @import("common");
const ids = @import("../ids.zig");
const file_state_mod = @import("../db/FileState.zig");
const pkg_state_mod = @import("../db/PackageState.zig");
const db_mod = @import("../db/Database.zig");
const scope_mod = @import("../resolve/scope.zig");
const access_mod = @import("../resolve/access.zig");
const type_interner_mod = @import("../interner/TypeInterner.zig");
const subtype_mod = @import("subtype.zig");
const nominal_model = @import("../nominal/Model.zig");

const Database = db_mod.Database;
const DefId = ids.DefId;
const EarlyCandidate = scope_mod.EarlyCandidate;
const InternedId = ids.InternedId;
const PlatformError = file_state_mod.PlatformError;
const PrimKind = ids.PrimKind;
const ThisMode = nominal_model.ThisMode;
const TypeId = ids.TypeId;
const TypeInterner = type_interner_mod.TypeInterner;
const TypeListId = ids.TypeListId;
const TypeParamRef = ids.TypeParamRef;
const VisibleExtendIndex = scope_mod.VisibleExtendIndex;

/// 成员查找的接收者分类。
pub const Receiver = union(enum) {
    nominal: TypeId,
    /// 类型名接收者（如 `Int8.foo`、`R.funca`）。
    type_name: DefId,
    prim: PrimKind,
    /// 理想字面量接收者：按全部候选数值基础类型展开（`Int64`..`UIntNative` 或 `Float64`..`Float16`）。
    ideal: PrimKind,
    type_param: TypeParamRef,
    /// 内建复合接收者（`CPointer`、`RawArray`、`VArray`、`Func`）。
    builtin: TypeId,
};

/// 成员查找请求。
pub const MemberQuery = struct {
    receiver: Receiver,
    name: InternedId,
    this_mode: ?ThisMode = null,
    operators_only: bool = false,
    /// 当前文件标识，用于文件级扩展索引与可见性判定。
    file: common.FileId,
};

/// 理想整数字面量展开的全部基础整数类型（对应编译器 `GetIdealTypesByKind`）。
const ideal_int_kinds = [_]PrimKind{
    .int64,  .int32,  .int16,  .int8,  .int_native,
    .uint64, .uint32, .uint16, .uint8, .uint_native,
};

/// 理想浮点字面量展开的全部基础浮点类型。
const ideal_float_kinds = [_]PrimKind{
    .float64, .float32, .float16,
};

/// 从 `TypeId` 构造成员查找接收者；保留 `ideal_int`/`ideal_float` 以便展开全部理想候选扩展。
pub fn receiverFromType(db: *Database, recv_ty: TypeId, is_type_name: bool) PlatformError!?Receiver {
    return switch (db.types.get(recv_ty)) {
        .err, .quest, .tuple => null,
        .ideal_int => .{ .ideal = .int64 },
        .ideal_float => .{ .ideal = .float64 },
        .prim => |pk| .{ .prim = pk },
        .type_param => |tp| .{ .type_param = tp },
        .nominal => |nom| if (is_type_name) .{ .type_name = nom.def } else .{ .nominal = recv_ty },
        .class_this => |def_id| blk: {
            if (is_type_name) break :blk .{ .type_name = def_id };
            const targs_id: TypeListId = if (db.nominalHeaderOf(def_id)) |nh| inner: {
                if (nh.type_params.len == 0) break :inner TypeListId.empty;
                const buf = try db.gpa.alloc(TypeId, nh.type_params.len);
                defer db.gpa.free(buf);
                for (nh.type_params, 0..) |tp, i| buf[i] = try db.types.intern(.{ .type_param = tp });
                break :inner try db.types.internList(buf);
            } else |_| TypeListId.empty;
            const as_nom = try db.types.intern(.{ .nominal = .{ .def = def_id, .args = targs_id } });
            break :blk .{ .nominal = as_nom };
        },
        .cpointer, .raw_array, .varray, .func => .{ .builtin = recv_ty },
    };
}

/// 统一收集满足 `query` 的全部成员或运算符候选，保留宿主泛型替换元数据。
///
/// 指针内存约定：返回切片由调用者传入的 `alloc` 分配，使用结束后由调用者负责释放。
pub fn collect(
    db: *Database,
    alloc: std.mem.Allocator,
    visible_extends: *const VisibleExtendIndex,
    query: MemberQuery,
) PlatformError![]const EarlyCandidate {
    var list: std.ArrayListUnmanaged(EarlyCandidate) = .empty;
    var seen: std.AutoHashMapUnmanaged(SeenKey, void) = .empty;
    defer seen.deinit(db.gpa);

    try collectInto(db, alloc, visible_extends, query, &list, &seen, 0);
    return pruneShadowedMembers(db, alloc, list.items);
}

/// 判定接口 `child` 是否直接或间接继承接口 `ancestor`。
fn interfaceInheritsDef(db: *Database, child: DefId, ancestor: DefId, depth: u8) PlatformError!bool {
    if (depth > 12) return false;
    const ce = db.getDef(child) catch |err| switch (err) {
        error.FileCompacted => return err,
        else => return false,
    };
    if (ce.kind != .interface_) return false;
    const nh = db.nominalHeaderOf(child) catch |err| switch (err) {
        error.FileCompacted => return err,
        else => return false,
    };
    for (nh.supertypes) |st| {
        const sd = db.types.get(st);
        if (sd != .nominal) continue;
        if (DefId.eql(sd.nominal.def, ancestor)) return true;
        if (try interfaceInheritsDef(db, sd.nominal.def, ancestor, depth + 1)) return true;
    }
    return false;
}

/// 取得候选成员的实例化后类型（按宿主泛型实参替换）。
fn candidateMemberType(db: *Database, cand: EarlyCandidate) PlatformError!?TypeId {
    const d = cand.ref.def;
    const entry = db.getDef(d) catch |err| switch (err) {
        error.FileCompacted => return err,
        else => return null,
    };
    const ps = db.packageState(d.pkg) catch |err| switch (err) {
        error.FileCompacted => return err,
        else => return null,
    };
    var ty = nominal_model.memberTypeFromPackage(db, ps, entry) catch |err| switch (err) {
        error.FileCompacted => return err,
        else => return null,
    };
    if (cand.member_type_params.len > 0 and cand.member_type_args != TypeListId.empty) {
        const args = db.types.getList(cand.member_type_args);
        if (args.len == cand.member_type_params.len) {
            ty = subtype_mod.substituteNominalParams(db, ty, cand.member_type_params, args) catch ty;
        }
    }
    return ty;
}

/// 判定两个候选成员是否为同名同签名（方法按 α 等价形参列表，其它成员按种类与名称）。
fn sameCandidateSignature(db: *Database, a: EarlyCandidate, b: EarlyCandidate) PlatformError!bool {
    if (a.ref != .def or b.ref != .def) return false;
    const ea = db.getDef(a.ref.def) catch |err| switch (err) {
        error.FileCompacted => return err,
        else => return false,
    };
    const eb = db.getDef(b.ref.def) catch |err| switch (err) {
        error.FileCompacted => return err,
        else => return false,
    };
    if (ea.name != eb.name or ea.kind != eb.kind or ea.flags.is_static != eb.flags.is_static) return false;
    if (ea.kind == .method or ea.kind == .func_) {
        const ta = (try candidateMemberType(db, a)) orelse return false;
        const tb = (try candidateMemberType(db, b)) orelse return false;
        return nominal_model.sameMethodParamsAlpha(db, ta, tb);
    }
    return true;
}

/// 按具体声明遮蔽抽象/接口成员、子接口默认实现遮蔽父接口默认实现；无关接口成员保留供二义性判定。
fn pruneShadowedMembers(db: *Database, alloc: std.mem.Allocator, items: []const EarlyCandidate) PlatformError![]const EarlyCandidate {
    if (items.len <= 1) return items;
    const keep = try alloc.alloc(bool, items.len);
    @memset(keep, true);
    for (items, 0..) |a, i| {
        if (a.ref != .def) continue;
        const ea = db.getDef(a.ref.def) catch |err| switch (err) {
            error.FileCompacted => return err,
            else => continue,
        };
        const a_iface_owner: ?DefId = blk: {
            const ow = ea.owner orelse break :blk null;
            const oe = db.getDef(ow) catch |err| switch (err) {
                error.FileCompacted => return err,
                else => break :blk null,
            };
            break :blk if (oe.kind == .interface_) ow else null;
        };
        for (items[i + 1 ..], i + 1..) |bobj, j| {
            if (!keep[i]) break;
            if (!keep[j] or bobj.ref != .def) continue;
            if (!(try sameCandidateSignature(db, a, bobj))) continue;
            const eb = db.getDef(bobj.ref.def) catch |err| switch (err) {
                error.FileCompacted => return err,
                else => continue,
            };
            const b_iface_owner: ?DefId = blk: {
                const ow = eb.owner orelse break :blk null;
                const oe = db.getDef(ow) catch |err| switch (err) {
                    error.FileCompacted => return err,
                    else => break :blk null,
                };
                break :blk if (oe.kind == .interface_) ow else null;
            };
            const b_concrete = b_iface_owner == null and !eb.flags.is_abstract and eb.flags.has_body;
            const a_concrete = a_iface_owner == null and !ea.flags.is_abstract and ea.flags.has_body;
            if (a_iface_owner) |ao| {
                if (b_iface_owner) |bo| {
                    if (try interfaceInheritsDef(db, bo, ao, 0)) keep[i] = false else if (try interfaceInheritsDef(db, ao, bo, 0)) keep[j] = false;
                } else if (b_concrete) {
                    // 具体声明（类/结构体/枚举/extend）遮蔽接口抽象/默认成员
                    keep[i] = false;
                }
            } else if (b_iface_owner != null) {
                if (a_concrete) keep[j] = false;
            }
        }
    }
    var out: std.ArrayListUnmanaged(EarlyCandidate) = .empty;
    for (items, 0..) |it, i| if (keep[i]) try out.append(alloc, it);
    return out.items;
}

/// 早期绑定阶段沿名义继承链与文件级扩展收集继承成员（替换旧 `collectInheritedMembers`）：
/// 跳过构造器、终结器、主构造器与基类 `private` 成员；函数成员追加为候选，首个非函数成员立即返回其 `DefId`。
pub fn collectInheritedForEarlyBind(
    db: *Database,
    alloc: std.mem.Allocator,
    visible_extends: *const VisibleExtendIndex,
    visibility: access_mod.ImportVisibilityView,
    root_def: DefId,
    name_id: InternedId,
    cands: *std.ArrayListUnmanaged(EarlyCandidate),
) PlatformError!?DefId {
    var visited: std.AutoHashMapUnmanaged(DefId, void) = .empty;
    defer visited.deinit(db.gpa);
    try visited.put(db.gpa, root_def, {});
    return collectInheritedRecursive(db, alloc, visible_extends, visibility, root_def, name_id, cands, &visited);
}

/// 递归沿 `supertypes` 收集继承成员与父类型的可见扩展成员。
fn collectInheritedRecursive(
    db: *Database,
    alloc: std.mem.Allocator,
    visible_extends: *const VisibleExtendIndex,
    visibility: access_mod.ImportVisibilityView,
    nominal_def: DefId,
    name_id: InternedId,
    cands: *std.ArrayListUnmanaged(EarlyCandidate),
    visited: *std.AutoHashMapUnmanaged(DefId, void),
) PlatformError!?DefId {
    const nh = db.nominalHeaderOf(nominal_def) catch |err| switch (err) {
        error.FileCompacted => return err,
        else => return null,
    };
    for (nh.supertypes) |st_ty| {
        const st_data = db.types.get(st_ty);
        if (st_data != .nominal) continue;
        const super_def = st_data.nominal.def;
        if (visited.contains(super_def)) continue;
        try visited.put(db.gpa, super_def, {});

        const super_entry = db.getDef(super_def) catch |err| switch (err) {
            error.FileCompacted => return err,
            else => continue,
        };
        const super_nh = db.nominalHeaderOf(super_def) catch |err| switch (err) {
            error.FileCompacted => return err,
            else => null,
        };
        for (super_entry.members) |m_def| {
            const me = db.getDef(m_def) catch |err| switch (err) {
                error.FileCompacted => return err,
                else => continue,
            };
            if (me.kind == .primary_ctor or me.kind == .constructor or me.kind == .finalizer) continue;
            if (me.declared_vis == .private) continue;
            if (me.name != name_id) continue;
            if (me.kind == .method or me.kind == .func_) {
                if (!containsCandidateDef(cands.items, m_def)) {
                    try cands.append(alloc, .{
                        .ref = .{ .def = m_def },
                        .scope_level = 1,
                        .is_reexport = false,
                        .member_type_params = if (super_nh) |sh| sh.type_params else &.{},
                        .member_type_args = st_data.nominal.args,
                    });
                }
            } else {
                return m_def;
            }
        }

        // 父类型自身的可见 extend 成员参与子类型早期绑定查找
        if (try appendExtendMembersForEarlyBind(
            db,
            alloc,
            visibility,
            visible_extends.getForNominal(super_def),
            st_data.nominal.args,
            name_id,
            cands,
        )) |non_fn| {
            return non_fn;
        }

        if (try collectInheritedRecursive(db, alloc, visible_extends, visibility, super_def, name_id, cands, visited)) |nf| {
            return nf;
        }
    }
    return null;
}

/// 早期绑定阶段将父类型可见 `extend` 的匹配成员追加至候选列表；命中首个非函数成员时返回其 `DefId`。
fn appendExtendMembersForEarlyBind(
    db: *Database,
    alloc: std.mem.Allocator,
    visibility: access_mod.ImportVisibilityView,
    ext_defs: []const DefId,
    target_args: TypeListId,
    name_id: InternedId,
    cands: *std.ArrayListUnmanaged(EarlyCandidate),
) PlatformError!?DefId {
    for (ext_defs) |ext_def| {
        const ps = db.packageState(ext_def.pkg) catch |err| switch (err) {
            error.FileCompacted => return err,
            else => continue,
        };
        const ext = ps.findExtend(ext_def) orelse continue;
        const oe = db.getDef(ext_def) catch |err| switch (err) {
            error.FileCompacted => return err,
            else => continue,
        };
        for (oe.members) |m_def| {
            const me = db.getDef(m_def) catch |err| switch (err) {
                error.FileCompacted => return err,
                else => continue,
            };
            if (me.kind == .primary_ctor or me.kind == .constructor or me.kind == .finalizer) continue;
            if (me.declared_vis == .private) continue;
            if (me.name != name_id) continue;
            if (!try access_mod.isExtendMemberAccessibleWithView(db, visibility, ext_def, m_def)) continue;
            if (me.kind == .method or me.kind == .func_) {
                if (!containsCandidateDef(cands.items, m_def)) {
                    try cands.append(alloc, .{
                        .ref = .{ .def = m_def },
                        .scope_level = 1,
                        .is_reexport = false,
                        .member_type_params = ext.type_params,
                        .member_type_args = target_args,
                    });
                }
            } else {
                return m_def;
            }
        }
    }
    return null;
}

/// 成员去重键：同一泛型声明在不同实例化实参下视为不同成员实例。
const SeenKey = struct {
    def: DefId,
    args: ids.TypeListId,
};

/// 内部递归收集实现（`depth` 防止类型形参循环上界导致无限递归）。
fn collectInto(
    db: *Database,
    alloc: std.mem.Allocator,
    visible_extends: *const VisibleExtendIndex,
    query: MemberQuery,
    list: *std.ArrayListUnmanaged(EarlyCandidate),
    seen: *std.AutoHashMapUnmanaged(SeenKey, void),
    depth: u8,
) PlatformError!void {
    if (depth > 16) return;
    switch (query.receiver) {
        .nominal => |recv_ty| {
            if (db.types.get(recv_ty) != .nominal) return;
            const nom = db.types.get(recv_ty).nominal;
            try addFromDef(db, alloc, list, seen, nom.def, query, typeParamsOf(db, nom.def), nom.args);

            const supers = try subtype_mod.collectAllSupertypes(db, db.gpa, query.file, recv_ty);
            defer db.gpa.free(supers);
            for (supers) |st| {
                if (st == recv_ty) continue;
                if (db.types.get(st) != .nominal) continue;
                const sup_nom = db.types.get(st).nominal;
                try addFromDef(db, alloc, list, seen, sup_nom.def, query, typeParamsOf(db, sup_nom.def), sup_nom.args);
                try appendExtendCandidates(
                    db,
                    alloc,
                    list,
                    seen,
                    visible_extends.getForNominal(sup_nom.def),
                    st,
                    TypeListId.empty,
                    query,
                );
            }

            try appendExtendCandidates(
                db,
                alloc,
                list,
                seen,
                visible_extends.getForNominal(nom.def),
                recv_ty,
                TypeListId.empty,
                query,
            );
        },
        .type_name => |type_def| {
            const tps = typeParamsOf(db, type_def);
            try addFromDef(db, alloc, list, seen, type_def, query, tps, TypeListId.empty);

            // 构造默认名义类型用于继承链与静态扩展匹配
            const arg_tys = try db.gpa.alloc(TypeId, tps.len);
            defer db.gpa.free(arg_tys);
            for (tps, 0..) |tp, i| arg_tys[i] = try db.types.intern(.{ .type_param = tp });
            const args_id = try db.types.internList(arg_tys);
            const self_nom = try db.types.intern(.{ .nominal = .{ .def = type_def, .args = args_id } });

            const supers = try subtype_mod.collectAllSupertypes(db, db.gpa, query.file, self_nom);
            defer db.gpa.free(supers);
            for (supers) |st| {
                if (st == self_nom) continue;
                if (db.types.get(st) != .nominal) continue;
                const sup_nom = db.types.get(st).nominal;
                try addFromDef(db, alloc, list, seen, sup_nom.def, query, typeParamsOf(db, sup_nom.def), sup_nom.args);
                try appendExtendCandidates(
                    db,
                    alloc,
                    list,
                    seen,
                    visible_extends.getForNominal(sup_nom.def),
                    st,
                    TypeListId.empty,
                    query,
                );
            }

            // 类型名接收者同样包含该类型的静态扩展成员
            try appendExtendCandidates(
                db,
                alloc,
                list,
                seen,
                visible_extends.getForNominal(type_def),
                null,
                args_id,
                query,
            );
        },
        .prim => |pk| {
            try appendExtendCandidates(
                db,
                alloc,
                list,
                seen,
                visible_extends.getForPrim(pk),
                null,
                TypeListId.empty,
                query,
            );
        },
        .ideal => |pk| {
            const kinds: []const PrimKind = if (pk.isFloat()) &ideal_float_kinds else &ideal_int_kinds;
            for (kinds) |cand_pk| {
                try appendExtendCandidates(
                    db,
                    alloc,
                    list,
                    seen,
                    visible_extends.getForPrim(cand_pk),
                    null,
                    TypeListId.empty,
                    query,
                );
            }
        },
        .builtin => |recv_ty| {
            const builtin_target = subtype_mod.builtinExtendTargetOf(db, recv_ty) orelse return;
            try appendExtendCandidates(
                db,
                alloc,
                list,
                seen,
                visible_extends.getForBuiltin(builtin_target),
                recv_ty,
                TypeListId.empty,
                query,
            );
        },
        .type_param => |tp| {
            const bounds = try subtype_mod.getTypeParamUpperBounds(db, db.gpa, tp);
            defer db.gpa.free(bounds);
            for (bounds) |bty| {
                const sub_recv = (try receiverFromType(db, bty, false)) orelse continue;
                var sub_query = query;
                sub_query.receiver = sub_recv;
                // 同一泛型接口在不同上界实参下是不同候选实例，不能按成员 DefId 去重。
                var bound_seen: std.AutoHashMapUnmanaged(SeenKey, void) = .empty;
                defer bound_seen.deinit(db.gpa);
                try collectInto(db, alloc, visible_extends, sub_query, list, &bound_seen, depth + 1);
            }
        },
    }
}

/// 将指定容器声明中匹配 `query` 的成员追加至候选列表并去重。
fn addFromDef(
    db: *Database,
    alloc: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(EarlyCandidate),
    seen: *std.AutoHashMapUnmanaged(SeenKey, void),
    owner_def: DefId,
    query: MemberQuery,
    type_params: []const TypeParamRef,
    type_args: TypeListId,
) std.mem.Allocator.Error!void {
    const oe = db.getDef(owner_def) catch return;
    for (oe.members) |m_def| {
        const me = db.getDef(m_def) catch continue;
        if (me.name != query.name) continue;
        if (query.operators_only and !me.flags.is_operator and !isOverloadableOperatorName(db.strings.get(me.name))) continue;
        if (query.this_mode) |req_mode| {
            if (!matchesThisMode(me, req_mode)) continue;
        }
        const sk: SeenKey = .{ .def = m_def, .args = type_args };
        if (seen.contains(sk)) continue;
        try seen.put(db.gpa, sk, {});
        try out.append(alloc, .{
            .ref = .{ .def = m_def },
            .scope_level = 1,
            .is_reexport = false,
            .member_type_params = type_params,
            .member_type_args = type_args,
        });
    }
}

/// 追加 `ext_defs` 中匹配 `query` 的可见 `extend` 成员候选。
fn appendExtendCandidates(
    db: *Database,
    alloc: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(EarlyCandidate),
    seen: *std.AutoHashMapUnmanaged(SeenKey, void),
    ext_defs: []const DefId,
    match_ty: ?TypeId,
    fixed_args: TypeListId,
    query: MemberQuery,
) PlatformError!void {
    for (ext_defs) |ext_def| {
        const ps = db.packageState(ext_def.pkg) catch |err| switch (err) {
            error.FileCompacted => return err,
            else => continue,
        };
        const ext = ps.findExtend(ext_def) orelse continue;
        var ext_args = fixed_args;
        if (match_ty) |mty| {
            const matched = (try subtype_mod.matchExtendTarget(db, db.gpa, query.file, mty, ext.*)) orelse continue;
            defer db.gpa.free(matched);
            ext_args = try db.types.internList(matched);
        }
        const oe = db.getDef(ext_def) catch |err| switch (err) {
            error.FileCompacted => return err,
            else => continue,
        };
        for (oe.members) |m_def| {
            const me = db.getDef(m_def) catch |err| switch (err) {
                error.FileCompacted => return err,
                else => continue,
            };
            if (me.name != query.name) continue;
            if (query.operators_only and !me.flags.is_operator and !isOverloadableOperatorName(db.strings.get(me.name))) continue;
            if (query.this_mode) |req_mode| {
                if (!matchesThisMode(me, req_mode)) continue;
            }
            if (!try access_mod.isExtendMemberAccessible(db, query.file, ext_def, m_def)) continue;
            const sk: SeenKey = .{ .def = m_def, .args = ext_args };
            if (seen.contains(sk)) continue;
            try seen.put(db.gpa, sk, {});
            try out.append(alloc, .{
                .ref = .{ .def = m_def },
                .scope_level = 1,
                .is_reexport = false,
                .member_type_params = ext.type_params,
                .member_type_args = ext_args,
            });
        }
        try appendExtendInterfaceCandidates(db, alloc, out, seen, ext, ext_args, query);
    }
}

/// 追加 `extend` 所实现接口（含父接口）中匹配 `query` 的成员候选，按接口具体化实参映射形参/实参。
fn appendExtendInterfaceCandidates(
    db: *Database,
    alloc: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(EarlyCandidate),
    seen: *std.AutoHashMapUnmanaged(SeenKey, void),
    ext: *const pkg_state_mod.ExtendEntry,
    ext_args: TypeListId,
    query: MemberQuery,
) PlatformError!void {
    if (ext.implemented_interfaces.len == 0) return;
    var worklist: std.ArrayListUnmanaged(TypeId) = .empty;
    defer worklist.deinit(db.gpa);
    var visited: std.AutoHashMapUnmanaged(DefId, void) = .empty;
    defer visited.deinit(db.gpa);
    const ext_arg_list = db.types.getList(ext_args);
    for (ext.implemented_interfaces) |iface_template| {
        const inst = try subtype_mod.substituteNominalParams(db, iface_template, ext.type_params, ext_arg_list);
        if (db.types.get(inst) == .nominal) try worklist.append(db.gpa, inst);
    }
    while (worklist.pop()) |iface_ty| {
        const iface_nom = db.types.get(iface_ty).nominal;
        if (visited.contains(iface_nom.def)) continue;
        try visited.put(db.gpa, iface_nom.def, {});
        const ps = db.packageState(iface_nom.def.pkg) catch |err| switch (err) {
            error.FileCompacted => return err,
            else => continue,
        };
        const iface_entry = ps.getDef(iface_nom.def.idx) orelse continue;
        const header = ps.nominal_headers.get(iface_nom.def.idx);
        const tps: []const TypeParamRef = if (header) |h| h.type_params else &.{};
        for (iface_entry.members) |m_def| {
            const me = db.getDef(m_def) catch |err| switch (err) {
                error.FileCompacted => return err,
                else => continue,
            };
            if (me.declared_vis == .private) continue;
            if (me.name != query.name) continue;
            if (query.operators_only and !me.flags.is_operator and !isOverloadableOperatorName(db.strings.get(me.name))) continue;
            if (query.this_mode) |req_mode| {
                if (!matchesThisMode(me, req_mode)) continue;
            }
            const sk: SeenKey = .{ .def = m_def, .args = iface_nom.args };
            if (seen.contains(sk)) continue;
            try seen.put(db.gpa, sk, {});
            try out.append(alloc, .{
                .ref = .{ .def = m_def },
                .scope_level = 1,
                .is_reexport = false,
                .member_type_params = tps,
                .member_type_args = iface_nom.args,
            });
        }
        if (header) |h| {
            const iface_arg_list = db.types.getList(iface_nom.args);
            for (h.supertypes) |sup_template| {
                const sup_inst = try subtype_mod.substituteNominalParams(db, sup_template, h.type_params, iface_arg_list);
                if (db.types.get(sup_inst) == .nominal) try worklist.append(db.gpa, sup_inst);
            }
        }
    }
}

/// 判定成员名文本是否为可重载运算符名称（兼容预编译索引中缺失 `is_operator` 标记的情况）。
fn isOverloadableOperatorName(text: []const u8) bool {
    const ops = [_][]const u8{ "+", "-", "*", "/", "%", "**", "!", "~", "<<", ">>", "&", "^", "|", "==", "!=", "<", "<=", ">", ">=", "[]", "()" };
    for (ops) |op| {
        if (std.mem.eql(u8, op, text)) return true;
    }
    return false;
}

/// 判定成员定义是否匹配期望的 `ThisMode`（静态、不可变实例或可变实例）。
fn matchesThisMode(me: *const pkg_state_mod.DefEntry, mode: ThisMode) bool {
    return switch (mode) {
        .static_ => me.flags.is_static,
        .immutable => !me.flags.is_static and !me.flags.is_mut,
        .mutable => !me.flags.is_static and me.flags.is_mut,
        .const_ => !me.flags.is_static and me.flags.is_const,
    };
}

/// 获取名义声明的泛型形参列表。
fn typeParamsOf(db: *Database, def_id: DefId) []const TypeParamRef {
    const nh = db.nominalHeaderOf(def_id) catch return &.{};
    return nh.type_params;
}

/// 判定候选切片中是否已包含指定 `DefId`。
fn containsCandidateDef(cands: []const EarlyCandidate, target: DefId) bool {
    for (cands) |c| {
        if (c.ref == .def and DefId.eql(c.ref.def, target)) return true;
    }
    return false;
}

test "理想字面量接收者构造与静态扩展候选展开" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const r_int = (try receiverFromType(&db, TypeInterner.ideal_int_ty, false)).?;
    try std.testing.expect(r_int == .ideal);
    try std.testing.expectEqual(PrimKind.int64, r_int.ideal);

    const r_flt = (try receiverFromType(&db, TypeInterner.ideal_float_ty, false)).?;
    try std.testing.expect(r_flt == .ideal);
    try std.testing.expectEqual(PrimKind.float64, r_flt.ideal);
}
