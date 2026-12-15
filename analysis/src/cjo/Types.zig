// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! `cjo` 语义类型（`SemaTy`）到 `analysis.TypeId` 的解码与别名展开。

const std = @import("std");
const cjo = @import("cjo");
const ids = @import("../ids.zig");
const db_mod = @import("../db/Database.zig");
const file_state = @import("../db/FileState.zig");
const type_interner = @import("../interner/TypeInterner.zig");
const subtype_mod = @import("../typeck/subtype.zig");
const errors = @import("Errors.zig");

const Database = db_mod.Database;
const DefId = ids.DefId;
const PackageId = ids.PackageId;
const PlatformError = file_state.PlatformError;
const PrimKind = ids.PrimKind;
const TypeData = type_interner.TypeData;
const TypeId = ids.TypeId;
const TypeInterner = type_interner.TypeInterner;
const TypeParamRef = ids.TypeParamRef;

/// 按 `(file_index, type_index)` 记忆化并带在途标记的类型解码器。
pub const Decoder = struct {
    set: *cjo.Set,
    db: *Database,
    scratch: std.mem.Allocator,
    package_ids: std.StringHashMapUnmanaged(PackageId) = .empty,
    cache: std.AutoHashMapUnmanaged(u64, TypeId) = .empty,
    visiting: std.AutoHashMapUnmanaged(u64, void) = .empty,

    /// 初始化解码器；`scratch` 用于临时切片与缓存表。
    pub fn init(set: *cjo.Set, db: *Database, scratch: std.mem.Allocator) Decoder {
        return .{ .set = set, .db = db, .scratch = scratch };
    }

    /// 释放临时映射表。
    pub fn deinit(self: *Decoder) void {
        self.package_ids.deinit(self.scratch);
        self.cache.deinit(self.scratch);
        self.visiting.deinit(self.scratch);
    }

    /// 把包完整名驻留为 `PackageId`，并在本次加载内缓存结果。
    pub fn packageIdOf(self: *Decoder, package_name: []const u8) PlatformError!PackageId {
        if (self.package_ids.get(package_name)) |pkg| return pkg;
        const path = cjo.PackagePath.parse(self.scratch, package_name) catch |err| return errors.map(err);
        const segs = try self.scratch.alloc(ids.InternedId, path.segments.len);
        for (path.segments, 0..) |segment, i| {
            segs[i] = try self.db.strings.internStatic(segment);
        }
        const org_id: ?ids.InternedId = if (path.org) |org| try self.db.strings.internStatic(org) else null;
        const pkg = try self.db.pkg_interner.internPackage(org_id, segs);
        try self.package_ids.put(self.scratch, package_name, pkg);
        return pkg;
    }

    /// 把已解析的跨包声明转换为稳定 `DefId`。
    pub fn defIdOfResolved(self: *Decoder, resolved: cjo.Set.ResolvedDecl) PlatformError!DefId {
        const pkg = try self.packageIdOf(resolved.package.package_name);
        return .{ .pkg = pkg, .pkg_gen = 1, .idx = resolved.decl_index };
    }

    /// 解析来自指定文件的声明引用并转换为 `DefId`。
    pub fn resolveDefId(self: *Decoder, from_file_index: u32, ref: cjo.DeclRef) PlatformError!DefId {
        const resolved = self.set.resolveDeclRef(from_file_index, ref) catch |err| return errors.map(err);
        return self.defIdOfResolved(resolved);
    }

    /// 解码指定文件的第 `type_index` 个语义类型。
    pub fn decodeFileType(self: *Decoder, file_index: u32, type_index: u32) PlatformError!TypeId {
        const file = self.set.fileAt(file_index) orelse return error.InvalidTypeRecord;
        if (type_index >= file.type_count) return errors.map(error.UnknownTypeIndex);
        const key = keyOf(file_index, type_index);
        if (self.cache.get(key)) |cached| return cached;
        if (self.visiting.contains(key)) return TypeInterner.err_ty;
        try self.visiting.put(self.scratch, key, {});
        defer _ = self.visiting.remove(key);

        const ty = file.typeAt(type_index) catch |err| return errors.map(err);
        const result = try self.decodeType(file_index, ty);
        try self.cache.put(self.scratch, key, result);
        return result;
    }

    /// 解码单个类型视图为 `TypeId`。
    fn decodeType(self: *Decoder, file_index: u32, ty: cjo.Type) PlatformError!TypeId {
        const intern = &self.db.types;
        return switch (ty.kind()) {
            .invalid => TypeInterner.err_ty,
            .unit => TypeInterner.prim(.unit),
            .int8 => TypeInterner.prim(.int8),
            .int16 => TypeInterner.prim(.int16),
            .int32 => TypeInterner.prim(.int32),
            .int64 => TypeInterner.prim(.int64),
            .int_native => TypeInterner.prim(.int_native),
            .uint8 => TypeInterner.prim(.uint8),
            .uint16 => TypeInterner.prim(.uint16),
            .uint32 => TypeInterner.prim(.uint32),
            .uint64 => TypeInterner.prim(.uint64),
            .uint_native => TypeInterner.prim(.uint_native),
            .float16 => TypeInterner.prim(.float16),
            .float32 => TypeInterner.prim(.float32),
            .float64 => TypeInterner.prim(.float64),
            .rune => TypeInterner.prim(.rune),
            .nothing => TypeInterner.prim(.nothing),
            .bool_ => TypeInterner.prim(.bool_),
            .cstring => TypeInterner.prim(.cstring),
            .tuple => blk: {
                const args = try self.decodeArgs(file_index, ty);
                const list = try intern.internList(args);
                break :blk try intern.intern(.{ .tuple = list });
            },
            .func_ => blk: {
                const args = try self.decodeArgs(file_index, ty);
                const params = try intern.internList(args);
                const ret_index = ty.funcRet() catch |err| return errors.map(err);
                const ret_ty = if (ret_index) |ri| try self.decodeFileType(file_index, ri) else TypeInterner.err_ty;
                break :blk try intern.intern(.{ .func = .{
                    .params = params,
                    .ret = ret_ty,
                    .is_cfunc = ty.funcIsC(),
                } });
            },
            .array => blk: {
                const elem_index = ty.arg(0) catch |err| return errors.map(err);
                var elem = try self.decodeFileType(file_index, elem_index);
                const dims = ty.arrayDimsOrSize() catch |err| return errors.map(err);
                if (dims <= 0) return TypeInterner.err_ty;
                var remaining: i64 = dims;
                while (remaining > 0) : (remaining -= 1) {
                    elem = try intern.intern(.{ .raw_array = elem });
                }
                break :blk elem;
            },
            .varray => blk: {
                const elem_index = ty.arg(0) catch |err| return errors.map(err);
                const elem = try self.decodeFileType(file_index, elem_index);
                const size = ty.arrayDimsOrSize() catch |err| return errors.map(err);
                if (size < 0) return error.InvalidTypeRecord;
                break :blk try intern.intern(.{ .varray = .{ .elem = elem, .len = @intCast(size) } });
            },
            .cpointer => blk: {
                const elem_index = ty.arg(0) catch |err| return errors.map(err);
                const elem = try self.decodeFileType(file_index, elem_index);
                break :blk try intern.intern(.{ .cpointer = elem });
            },
            .generic => try self.decodeGeneric(file_index, ty),
            .class_, .struct_, .enum_, .interface_ => try self.decodeNominal(file_index, ty),
            .type_alias => try self.decodeAliasApplication(file_index, ty),
            else => return errors.map(error.UnsupportedTypeKind),
        };
    }

    /// 解码类型的实参下标列表。
    fn decodeArgs(self: *Decoder, file_index: u32, ty: cjo.Type) PlatformError![]TypeId {
        const count = ty.argsCount();
        const slice = try self.scratch.alloc(TypeId, count);
        var i: u32 = 0;
        while (i < count) : (i += 1) {
            const arg_index = ty.arg(i) catch |err| return errors.map(err);
            slice[i] = try self.decodeFileType(file_index, arg_index);
        }
        return slice;
    }

    /// 解码泛型类型形参引用并定位所属声明。
    fn decodeGeneric(self: *Decoder, file_index: u32, ty: cjo.Type) PlatformError!TypeId {
        const ref = ty.genericDecl() catch |err| return errors.map(err);
        const resolved = self.set.resolveDeclRef(file_index, ref) catch |err| return errors.map(err);
        const target_meta = resolved.package.decl_meta[resolved.decl_index];
        if (!self.isAvailable(target_meta)) return TypeInterner.err_ty;
        const owner_ref = target_meta.generic_decl;
        var owner_resolved: cjo.Set.ResolvedDecl = undefined;
        var owner_meta: *const cjo.DeclMeta = undefined;
        if (owner_ref != .invalid) {
            owner_resolved = self.set.resolveDeclRef(resolved.file_index, owner_ref) catch |err| return errors.map(err);
            owner_meta = &owner_resolved.package.decl_meta[owner_resolved.decl_index];
        } else {
            var found = false;
            var i: u32 = 0;
            while (i < resolved.package.decl_count) : (i += 1) {
                const candidate = &resolved.package.decl_meta[i];
                const generic = candidate.generic orelse continue;
                for (generic.type_params) |param_index| {
                    if (param_index == resolved.decl_index) {
                        owner_resolved = .{
                            .package = resolved.package,
                            .file_index = resolved.file_index,
                            .decl_index = i,
                        };
                        owner_meta = candidate;
                        found = true;
                        break;
                    }
                }
                if (found) break;
            }
            if (!found) return error.InvalidTypeRecord;
        }
        if (!self.isAvailable(owner_meta.*)) return TypeInterner.err_ty;
        const generic = owner_meta.generic orelse return error.InvalidTypeRecord;
        var param_position: ?u32 = null;
        for (generic.type_params, 0..) |param_index, pos| {
            if (param_index == resolved.decl_index) {
                param_position = @intCast(pos);
                break;
            }
        }
        const index = param_position orelse return error.InvalidTypeRecord;
        const owner_def = try self.defIdOfResolved(owner_resolved);
        return self.db.types.intern(.{ .type_param = TypeParamRef{
            .owner = .{ .def = owner_def },
            .index = @intCast(index),
        } });
    }

    /// 解码名义类型及其类型实参。
    fn decodeNominal(self: *Decoder, file_index: u32, ty: cjo.Type) PlatformError!TypeId {
        const ref = ty.compositeDecl() catch |err| return errors.map(err);
        if (ref == .invalid) return TypeInterner.err_ty;
        const resolved = self.set.resolveDeclRef(file_index, ref) catch |err| return errors.map(err);
        const meta = resolved.package.decl_meta[resolved.decl_index];
        if (!self.isAvailable(meta)) return TypeInterner.err_ty;
        if (meta.kind == .type_alias) return self.decodeAliasDecl(file_index, ty, resolved);
        if (meta.kind == .built_in) return self.decodeBuiltin(file_index, ty, meta);
        const def_id = try self.defIdOfResolved(resolved);
        if (ty.isThis()) return self.db.types.intern(.{ .class_this = def_id });
        const args = try self.decodeArgs(file_index, ty);
        const list = try self.db.types.internList(args);
        return self.db.types.intern(.{ .nominal = .{ .def = def_id, .args = list } });
    }

    /// 解码编译器内置类型声明对应的类型。
    fn decodeBuiltin(self: *Decoder, file_index: u32, ty: cjo.Type, meta: cjo.DeclMeta) PlatformError!TypeId {
        if (!self.isAvailable(meta)) return TypeInterner.err_ty;
        const detail = switch (meta.detail) {
            .builtin => |b| b,
            else => return error.InvalidTypeRecord,
        };
        return switch (detail.builtin) {
            .cstring => TypeInterner.prim(.cstring),
            .cpointer => blk: {
                if (ty.argsCount() == 0) return TypeInterner.err_ty;
                const arg_index = ty.arg(0) catch |err| return errors.map(err);
                const elem = try self.decodeFileType(file_index, arg_index);
                break :blk try self.db.types.intern(.{ .cpointer = elem });
            },
            .raw_array => blk: {
                if (ty.argsCount() == 0) return TypeInterner.err_ty;
                const arg_index = ty.arg(0) catch |err| return errors.map(err);
                const elem = try self.decodeFileType(file_index, arg_index);
                break :blk try self.db.types.intern(.{ .raw_array = elem });
            },
            .varray => blk: {
                const def = self.db.types.known.varray_type orelse break :blk TypeInterner.err_ty;
                const args = try self.decodeArgs(file_index, ty);
                const list = try self.db.types.internList(args);
                break :blk try self.db.types.intern(.{ .nominal = .{ .def = def, .args = list } });
            },
            .cfunc => blk: {
                if (ty.argsCount() == 1) {
                    const arg_index = ty.arg(0) catch |err| return errors.map(err);
                    const arg = try self.decodeFileType(file_index, arg_index);
                    if (self.db.types.get(arg) == .func) break :blk arg;
                }
                const def = self.db.types.known.cfunc_type orelse break :blk TypeInterner.err_ty;
                const args = try self.decodeArgs(file_index, ty);
                const list = try self.db.types.internList(args);
                break :blk try self.db.types.intern(.{ .nominal = .{ .def = def, .args = list } });
            },
            .copy => TypeInterner.err_ty,
        };
    }

    /// 解码类型别名应用并展开目标类型。
    fn decodeAliasApplication(self: *Decoder, file_index: u32, ty: cjo.Type) PlatformError!TypeId {
        const ref = ty.compositeDecl() catch |err| return errors.map(err);
        if (ref == .invalid) return TypeInterner.err_ty;
        const resolved = self.set.resolveDeclRef(file_index, ref) catch |err| return errors.map(err);
        const meta = resolved.package.decl_meta[resolved.decl_index];
        if (meta.kind != .type_alias) return self.decodeNominal(file_index, ty);
        return self.decodeAliasDecl(file_index, ty, resolved);
    }

    /// 展开类型别名声明并做类型形参替换。
    fn decodeAliasDecl(
        self: *Decoder,
        file_index: u32,
        ty: cjo.Type,
        resolved: cjo.Set.ResolvedDecl,
    ) PlatformError!TypeId {
        const meta = resolved.package.decl_meta[resolved.decl_index];
        if (!self.isAvailable(meta)) return TypeInterner.err_ty;
        const target_index = switch (meta.detail) {
            .type_alias => |alias| alias.target orelse return TypeInterner.err_ty,
            else => return TypeInterner.err_ty,
        };
        const template = try self.decodeFileType(resolved.file_index, target_index);
        const args = try self.decodeArgs(file_index, ty);
        const expected_params: usize = if (meta.generic) |generic| generic.type_params.len else 0;
        if (args.len == 0) {
            return if (expected_params == 0) template else TypeInterner.err_ty;
        }
        if (expected_params == 0 or args.len != expected_params) return TypeInterner.err_ty;
        const alias_def = try self.defIdOfResolved(resolved);
        const generic = meta.generic.?;
        const params = try self.scratch.alloc(TypeParamRef, generic.type_params.len);
        for (params, 0..) |*slot, i| {
            slot.* = .{ .owner = .{ .def = alias_def }, .index = @intCast(i) };
        }
        return subtype_mod.substituteNominalParams(self.db, template, params, args);
    }

    /// 判定目标声明在当前实验性设置下是否可用。
    fn isAvailable(self: *Decoder, meta: cjo.DeclMeta) bool {
        return self.set.experimental() or !meta.attrs.is_experiment_only;
    }
};

/// 组合文件下标与类型下标为缓存键。
fn keyOf(file_index: u32, type_index: u32) u64 {
    return (@as(u64, file_index) << 32) | type_index;
}
