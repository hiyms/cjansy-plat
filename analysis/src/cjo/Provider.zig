// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! `.cjo` 包集合的 `PackageIndexProvider` 实现；支持 fallback 组合与按需装配。

const std = @import("std");
const cjo = @import("cjo");
const ids = @import("../ids.zig");
const db_mod = @import("../db/Database.zig");
const preload_index = @import("../db/PreloadIndex.zig");
const preload_view = @import("../preload/View.zig");
const file_state = @import("../db/FileState.zig");
const pkg_state = @import("../db/PackageState.zig");
const errors = @import("Errors.zig");
const loader_mod = @import("Loader.zig");

const Database = db_mod.Database;
const PackageId = ids.PackageId;
const PackageIndexProvider = preload_index.PackageIndexProvider;
const PackageState = pkg_state.PackageState;
const PlatformError = file_state.PlatformError;
const PreloadSymbolMatch = preload_index.PreloadSymbolMatch;

/// 挂载 `cjo.Set` 的 Provider 实例；地址必须在 `Database` 生命周期内保持稳定。
pub const Provider = struct {
    gpa: std.mem.Allocator,
    set: *cjo.Set,
    fallback: ?PackageIndexProvider = null,
    loading: std.AutoHashMapUnmanaged(PackageId, void) = .empty,

    /// 初始化 Provider；借用 `set` 与 `fallback`。
    pub fn init(gpa: std.mem.Allocator, set: *cjo.Set, fallback: ?PackageIndexProvider) Provider {
        return .{ .gpa = gpa, .set = set, .fallback = fallback };
    }

    /// 释放加载去重表。
    pub fn deinit(self: *Provider) void {
        self.loading.deinit(self.gpa);
        self.* = undefined;
    }

    /// 返回可挂载到 `DatabaseConfig.preload_provider` 的句柄。
    pub fn provider(self: *Provider) PackageIndexProvider {
        return .{ .ptr = self, .vtable = &vtable };
    }

    /// 判定包是否由本 Provider 的 `cjo.Set` 选中。
    pub fn owns(self: *const Provider, db: *Database, pkg: PackageId) bool {
        var buffer: [max_path_bytes]u8 = undefined;
        const key = writePackageIdPath(db, pkg, &buffer) orelse return false;
        return self.set.findPackage(key) != null;
    }

    /// 懒加载指定包；不属于本 Provider 时返回 `null` 或转发 fallback。
    pub fn loadPackage(self: *Provider, db: *Database, pkg: PackageId) PlatformError!?*PackageState {
        var buffer: [max_path_bytes]u8 = undefined;
        const key = writePackageIdPath(db, pkg, &buffer) orelse {
            if (self.fallback) |fallback| return fallback.vtable.loadPackage(fallback.ptr, db, pkg);
            return null;
        };
        const file = self.set.findPackage(key) orelse {
            if (self.fallback) |fallback| return fallback.vtable.loadPackage(fallback.ptr, db, pkg);
            return null;
        };
        const file_index = self.set.fileIndexOf(file) orelse {
            if (self.fallback) |fallback| return fallback.vtable.loadPackage(fallback.ptr, db, pkg);
            return null;
        };
        if (db.packages.contains(pkg)) return error.PackageAlreadyLoaded;
        if (self.loading.contains(pkg)) return error.PackageCycle;
        try self.loading.put(self.gpa, pkg, {});
        defer _ = self.loading.remove(pkg);

        const ps = try loader_mod.Loader.loadPackage(self.set, db, file_index, pkg);
        errdefer {
            ps.deinit();
            db.gpa.destroy(ps);
        }
        if (ps.pkg_id != pkg or ps.generation != 1 or !ps.is_preloaded or ps.is_bootstrap) {
            return error.InvalidPackageState;
        }
        return ps;
    }

    /// `hasPackage` 回调：本 Provider 拥有或转发 fallback。
    fn hasPackageCallback(ctx: *anyopaque, db: *Database, pkg: PackageId) bool {
        const self: *Provider = @ptrCast(@alignCast(ctx));
        if (self.owns(db, pkg)) return true;
        if (self.fallback) |fallback| return fallback.vtable.hasPackage(fallback.ptr, db, pkg);
        return false;
    }

    /// `loadPackage` 回调：懒加载选中包并转发 fallback。
    fn loadPackageCallback(ctx: *anyopaque, db: *Database, pkg: PackageId) PlatformError!?*PackageState {
        const self: *Provider = @ptrCast(@alignCast(ctx));
        return try self.loadPackage(db, pkg);
    }

    /// `listSubpackages` 回调：合并自身与 fallback 的直接子包列表。
    fn listSubpackagesCallback(
        ctx: *anyopaque,
        db: *Database,
        parent: ?PackageId,
        alloc: std.mem.Allocator,
    ) PlatformError![]PackageId {
        const self: *Provider = @ptrCast(@alignCast(ctx));
        const parent_info = if (parent) |parent_pkg|
            db.pkg_interner.tryGetPackage(parent_pkg) orelse return error.InvalidPackageId
        else
            null;

        var temp = std.heap.ArenaAllocator.init(self.gpa);
        defer temp.deinit();
        const scratch = temp.allocator();

        const Item = struct {
            pkg: PackageId,
            key: []const u8,
        };
        var items: std.ArrayListUnmanaged(Item) = .empty;

        var key_it = self.set.package_index.keyIterator();
        while (key_it.next()) |name_ptr| {
            const name = name_ptr.*;
            const pkg = try internPackageName(db, scratch, name);
            const info = db.pkg_interner.getPackage(pkg);
            if (parent_info) |parent_info_v| {
                if (info.org != parent_info_v.org) continue;
                if (info.segments.len != parent_info_v.segments.len + 1) continue;
                var matches = true;
                for (parent_info_v.segments, 0..) |left, j| {
                    if (left != info.segments[j]) {
                        matches = false;
                        break;
                    }
                }
                if (!matches) continue;
            } else if (info.segments.len != 1) {
                continue;
            }
            try items.append(scratch, .{ .pkg = pkg, .key = try scratch.dupe(u8, name) });
        }

        if (self.fallback) |fallback| {
            const other = try fallback.vtable.listSubpackages(fallback.ptr, db, parent, self.gpa);
            defer self.gpa.free(other);
            for (other) |pkg| {
                var exists = false;
                for (items.items) |item| {
                    if (item.pkg == pkg) {
                        exists = true;
                        break;
                    }
                }
                if (exists) continue;
                var buffer: [max_path_bytes]u8 = undefined;
                const key = writePackageIdPath(db, pkg, &buffer) orelse continue;
                try items.append(scratch, .{ .pkg = pkg, .key = try scratch.dupe(u8, key) });
            }
        }

        std.mem.sort(Item, items.items, {}, struct {
            /// 按完整包名排序。
            fn lessThan(_: void, a: Item, b: Item) bool {
                return std.mem.lessThan(u8, a.key, b.key);
            }
        }.lessThan);

        const result = try alloc.alloc(PackageId, items.items.len);
        for (result, items.items) |*slot, item| slot.* = item.pkg;
        return result;
    }

    /// `searchExportedSymbols` 回调：按前缀检索公开顶层导出符号。
    fn searchExportedSymbolsCallback(
        ctx: *anyopaque,
        db: *Database,
        prefix: []const u8,
        alloc: std.mem.Allocator,
    ) PlatformError![]PreloadSymbolMatch {
        const self: *Provider = @ptrCast(@alignCast(ctx));
        const Item = struct {
            pkg: PackageId,
            name: ids.InternedId,
            kind: ids.SymbolKind,
            path: []const u8,
        };
        var temp = std.heap.ArenaAllocator.init(self.gpa);
        defer temp.deinit();
        const scratch = temp.allocator();

        var items: std.ArrayListUnmanaged(Item) = .empty;

        var key_it = self.set.package_index.iterator();
        while (key_it.next()) |kv| {
            const pkg = try internPackageName(db, scratch, kv.key_ptr.*);
            const path = try scratch.dupe(u8, kv.key_ptr.*);
            const ps = db.packageState(pkg) catch continue;
            var export_it = ps.top_exports.iterator();
            while (export_it.next()) |export_kv| {
                const name_text = db.strings.get(export_kv.key_ptr.*);
                if (!std.mem.startsWith(u8, name_text, prefix)) continue;
                const name = export_kv.key_ptr.*;
                for (export_kv.value_ptr.*) |export_entry| {
                    if (export_entry.vis != .public) continue;
                    const def_entry = db.getDef(export_entry.def) catch continue;
                    const kind = def_entry.kind;
                    var known = false;
                    for (items.items) |existing| {
                        if (existing.pkg == pkg and existing.name == name and existing.kind == kind) {
                            known = true;
                            break;
                        }
                    }
                    if (known) continue;
                    try items.append(scratch, .{ .pkg = pkg, .name = name, .kind = kind, .path = path });
                }
            }
        }

        if (self.fallback) |fallback| {
            const other = try fallback.vtable.searchExportedSymbols(fallback.ptr, db, prefix, self.gpa);
            defer self.gpa.free(other);
            for (other) |match| {
                var exists = false;
                for (items.items) |existing| {
                    if (existing.pkg == match.pkg and existing.name == match.name and existing.kind == match.kind) {
                        exists = true;
                        break;
                    }
                }
                if (exists) continue;
                const path = try scratch.dupe(u8, try db.packageFullName(scratch, match.pkg));
                try items.append(scratch, .{
                    .pkg = match.pkg,
                    .name = match.name,
                    .kind = match.kind,
                    .path = path,
                });
            }
        }

        std.mem.sort(Item, items.items, db, struct {
            /// 按包名、符号名、种类排序。
            fn lessThan(database: *Database, a: Item, b: Item) bool {
                const order = std.mem.order(u8, a.path, b.path);
                if (order != .eq) return order == .lt;
                const a_name = database.strings.get(a.name);
                const b_name = database.strings.get(b.name);
                const name_order = std.mem.order(u8, a_name, b_name);
                if (name_order != .eq) return name_order == .lt;
                return @backingInt(a.kind) < @backingInt(b.kind);
            }
        }.lessThan);

        const result = try alloc.alloc(PreloadSymbolMatch, items.items.len);
        for (result, items.items) |*slot, item| {
            slot.* = .{ .pkg = item.pkg, .name = item.name, .kind = item.kind };
        }
        return result;
    }

    /// `materializeHeaderSource` 回调：为预编译声明生成只读视图。
    fn materializeHeaderSourceCallback(
        ctx: *anyopaque,
        db: *Database,
        def: ids.DefId,
    ) PlatformError!?@import("../view/Queries.zig").Location {
        const self: *Provider = @ptrCast(@alignCast(ctx));
        if (self.owns(db, def.pkg)) {
            const view = try preload_view.materialize(db, def) orelse return null;
            return .{ .file = view.file, .range = view.name_range };
        }
        if (self.fallback) |fallback| {
            return fallback.vtable.materializeHeaderSource(fallback.ptr, db, def);
        }
        return null;
    }

    const vtable = PackageIndexProvider.VTable{
        .hasPackage = hasPackageCallback,
        .loadPackage = loadPackageCallback,
        .listSubpackages = listSubpackagesCallback,
        .searchExportedSymbols = searchExportedSymbolsCallback,
        .materializeHeaderSource = materializeHeaderSourceCallback,
    };
};

const max_path_bytes: usize = 1024;

/// 把 `PackageId` 完整名写入固定缓冲，格式为 `org::a.b`。
fn writePackageIdPath(db: *Database, pkg: PackageId, buffer: []u8) ?[]const u8 {
    const info = db.pkg_interner.tryGetPackage(pkg) orelse return null;
    var at: usize = 0;
    if (info.org) |org| {
        const text = db.strings.get(org);
        if (at + text.len + 2 > buffer.len) return null;
        @memcpy(buffer[at..][0..text.len], text);
        at += text.len;
        @memcpy(buffer[at..][0..2], "::");
        at += 2;
    }
    for (info.segments, 0..) |segment, i| {
        if (i != 0) {
            if (at + 1 > buffer.len) return null;
            buffer[at] = '.';
            at += 1;
        }
        const text = db.strings.get(segment);
        if (at + text.len > buffer.len) return null;
        @memcpy(buffer[at..][0..text.len], text);
        at += text.len;
    }
    return buffer[0..at];
}

/// 用临时分配器把完整包名解析并驻留为 `PackageId`。
fn internPackageName(db: *Database, alloc: std.mem.Allocator, full_name: []const u8) PlatformError!PackageId {
    const path = cjo.PackagePath.parse(alloc, full_name) catch |err| return errors.map(err);
    const segs = try alloc.alloc(ids.InternedId, path.segments.len);
    for (path.segments, 0..) |segment, i| {
        segs[i] = try db.strings.internStatic(segment);
    }
    const org_id: ?ids.InternedId = if (path.org) |org| try db.strings.internStatic(org) else null;
    return db.pkg_interner.internPackage(org_id, segs);
}

const math_fixture = @embedFile("testdata/demo.math.cjo");
const rich_fixture = @embedFile("testdata/demo.rich.cjo");
const std_core_fixture = @embedFile("testdata/std.core.cjo");
const base_fixture = @embedFile("testdata/demo.base.cjo");
const user_fixture = @embedFile("testdata/demo.user.cjo");
const inferred_fixture = @embedFile("testdata/demo.inf.cjo");
const rbase_fixture = @embedFile("testdata/demo.rbase.cjo");
const ruser_fixture = @embedFile("testdata/demo.ruser.cjo");

test "Provider 按需装配 demo.math 并暴露声明与签名" {
    const gpa = std.testing.allocator;
    var set = try cjo.Set.init(gpa, &.{math_fixture}, .{});
    defer set.deinit();
    var provider = Provider.init(gpa, &set, null);
    defer provider.deinit();
    var db = try Database.init(gpa, .{ .preload_provider = provider.provider() });
    defer db.deinit();

    const s_demo = try db.strings.intern("demo");
    const s_math = try db.strings.intern("math");
    const pkg = try db.pkg_interner.internPackage(null, &.{ s_demo, s_math });
    const ps = try db.packageState(pkg);
    try std.testing.expect(ps.is_preloaded);
    try std.testing.expectEqual(@as(u32, 1), ps.generation);
    try std.testing.expectEqual(@as(usize, 8), ps.defs.len);

    const add_name = try db.strings.intern("add");
    const exports = ps.lookupTop(add_name);
    try std.testing.expectEqual(@as(usize, 1), exports.len);
    const add_def = exports[0].def;
    try std.testing.expectEqual(ids.SymbolKind.func_, (try db.getDef(add_def)).kind);
    const sig = try db.callableHeaderSig(.{ .def = add_def });
    try std.testing.expectEqual(@as(usize, 2), sig.params.len);
    try std.testing.expect(sig.explicit_ret != null);

    const version_name = try db.strings.intern("version");
    const version_exports = ps.lookupTop(version_name);
    try std.testing.expectEqual(@as(usize, 1), version_exports.len);
    try std.testing.expect(ps.explicit_var_types.get(version_exports[0].def.idx) != null);

    const prov = provider.provider();
    const matches = try prov.vtable.searchExportedSymbols(prov.ptr, &db, "ad", gpa);
    defer gpa.free(matches);
    try std.testing.expect(matches.len >= 1);
    try std.testing.expectEqualStrings("add", db.strings.get(matches[0].name));

    const loc = try prov.vtable.materializeHeaderSource(prov.ptr, &db, add_def);
    try std.testing.expect(loc != null);

    const demo_pkg = try db.pkg_interner.internPackage(null, &.{s_demo});
    const subs = try prov.vtable.listSubpackages(prov.ptr, &db, demo_pkg, gpa);
    defer gpa.free(subs);
    try std.testing.expectEqual(@as(usize, 1), subs.len);
    try std.testing.expectEqual(pkg, subs[0]);
}

test "Provider 装配包含类、接口、枚举、扩展与类型别名的颗粒包" {
    const gpa = std.testing.allocator;
    var set = try cjo.Set.init(gpa, &.{ std_core_fixture, rich_fixture }, .{});
    defer set.deinit();
    var provider = Provider.init(gpa, &set, null);
    defer provider.deinit();
    var db = try Database.init(gpa, .{ .preload_provider = provider.provider() });
    defer db.deinit();

    const s_demo = try db.strings.intern("demo");
    const s_rich = try db.strings.intern("rich");
    const pkg = try db.pkg_interner.internPackage(null, &.{ s_demo, s_rich });
    const ps = try db.packageState(pkg);
    try std.testing.expect(ps.is_preloaded);

    const dog_name = try db.strings.intern("Dog");
    const dog_exports = ps.lookupTop(dog_name);
    try std.testing.expectEqual(@as(usize, 1), dog_exports.len);
    const dog_def = dog_exports[0].def;
    const dog_entry = try db.getDef(dog_def);
    try std.testing.expectEqual(ids.SymbolKind.class_, dog_entry.kind);
    try std.testing.expect(dog_entry.members.len >= 1);
    const dog_header = try db.nominalHeaderOf(dog_def);
    try std.testing.expectEqual(@as(usize, 1), dog_header.supertypes.len);
    const super_ty = dog_header.supertypes[0];
    try std.testing.expect(db.types.get(super_ty) == .nominal);
    const super_def = db.types.get(super_ty).nominal.def;
    const super_entry = try db.getDef(super_def);
    try std.testing.expectEqual(ids.SymbolKind.class_, super_entry.kind);
    try std.testing.expectEqualStrings("Animal", db.strings.get(super_entry.name));
    const animal_header = try db.nominalHeaderOf(super_def);
    try std.testing.expect(animal_header.supertypes.len >= 1);

    const color_name = try db.strings.intern("Color");
    const color_exports = ps.lookupTop(color_name);
    try std.testing.expectEqual(@as(usize, 1), color_exports.len);
    const color_def = color_exports[0].def;
    const color_entry = try db.getDef(color_def);
    try std.testing.expectEqual(ids.SymbolKind.enum_, color_entry.kind);
    try std.testing.expect(color_entry.members.len >= 2);
    const red_name = try db.strings.intern("Red");
    const red_ctors = ps.enum_ctors.get(red_name) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 1), red_ctors.len);
    try std.testing.expect(ps.explicit_var_types.get(red_ctors[0].idx) != null);
    const blue_name = try db.strings.intern("Blue");
    const blue_ctors = ps.enum_ctors.get(blue_name) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 1), blue_ctors.len);
    const blue_sig = try db.callableHeaderSig(.{ .def = blue_ctors[0] });
    try std.testing.expect(blue_sig.is_enum_ctor);

    const pair_name = try db.strings.intern("Pair");
    const pair_exports = ps.lookupTop(pair_name);
    try std.testing.expectEqual(@as(usize, 1), pair_exports.len);
    const pair_header = try db.typeAliasHeaderOf(pair_exports[0].def);
    try std.testing.expectEqual(@as(usize, 1), pair_header.type_params.len);
    try std.testing.expect(db.types.get(pair_header.target) == .tuple);
    const tuple_elems = db.types.getList(db.types.get(pair_header.target).tuple);
    try std.testing.expectEqual(@as(usize, 2), tuple_elems.len);
    try std.testing.expect(db.types.get(tuple_elems[0]) == .type_param);

    try std.testing.expect(ps.extends.len >= 1);
    const extend_entry = ps.extends[0];
    try std.testing.expect(extend_entry.target_kind == .nominal);
    try std.testing.expectEqual(@as(usize, 1), extend_entry.implemented_interfaces.len);
    try std.testing.expectEqual(@as(usize, 1), extend_entry.member_ifaces.len);

    const prov = provider.provider();
    const matches = try prov.vtable.searchExportedSymbols(prov.ptr, &db, "D", gpa);
    defer gpa.free(matches);
    try std.testing.expect(matches.len >= 1);
}

test "跨包 .cjo 类型与接口引用解析到目标包声明" {
    const gpa = std.testing.allocator;
    var set = try cjo.Set.init(gpa, &.{ std_core_fixture, base_fixture, user_fixture }, .{});
    defer set.deinit();
    var provider = Provider.init(gpa, &set, null);
    defer provider.deinit();
    var db = try Database.init(gpa, .{ .preload_provider = provider.provider() });
    defer db.deinit();

    const s_demo = try db.strings.intern("demo");
    const s_user = try db.strings.intern("user");
    const user_pkg = try db.pkg_interner.internPackage(null, &.{ s_demo, s_user });
    const user_ps = try db.packageState(user_pkg);
    try std.testing.expect(user_ps.is_preloaded);

    const user_name = try db.strings.intern("User");
    const user_exports = user_ps.lookupTop(user_name);
    try std.testing.expectEqual(@as(usize, 1), user_exports.len);
    const user_def = user_exports[0].def;
    const user_header = try db.nominalHeaderOf(user_def);
    try std.testing.expectEqual(@as(usize, 1), user_header.supertypes.len);
    const base_ty = user_header.supertypes[0];
    try std.testing.expect(db.types.get(base_ty) == .nominal);
    const base_def = db.types.get(base_ty).nominal.def;
    const base_entry = try db.getDef(base_def);
    try std.testing.expectEqualStrings("Base", db.strings.get(base_entry.name));
    try std.testing.expect(base_def.pkg != user_pkg);

    try std.testing.expectEqual(@as(usize, 1), user_ps.extends.len);
    const extend_entry = user_ps.extends[0];
    try std.testing.expectEqual(@as(usize, 1), extend_entry.implemented_interfaces.len);
    const named_ty = extend_entry.implemented_interfaces[0];
    try std.testing.expect(db.types.get(named_ty) == .nominal);
    const named_def = db.types.get(named_ty).nominal.def;
    try std.testing.expectEqualStrings("Named", db.strings.get((try db.getDef(named_def)).name));
    try std.testing.expectEqual(@as(usize, 1), extend_entry.member_ifaces.len);
    const member_iface = extend_entry.member_ifaces[0];
    try std.testing.expect(member_iface.implemented_iface != null);
    try std.testing.expectEqual(named_def, member_iface.implemented_iface.?);
}

test "省略返回类型标注的函数从声明语义类型冻结返回类型" {
    const gpa = std.testing.allocator;
    var set = try cjo.Set.init(gpa, &.{ std_core_fixture, inferred_fixture }, .{});
    defer set.deinit();
    var provider = Provider.init(gpa, &set, null);
    defer provider.deinit();
    var db = try Database.init(gpa, .{ .preload_provider = provider.provider() });
    defer db.deinit();

    const s_demo = try db.strings.intern("demo");
    const s_inf = try db.strings.intern("inf");
    const pkg = try db.pkg_interner.internPackage(null, &.{ s_demo, s_inf });
    const ps = try db.packageState(pkg);
    const name = try db.strings.intern("inferred");
    const exports = ps.lookupTop(name);
    try std.testing.expectEqual(@as(usize, 1), exports.len);
    const sig = try db.callableHeaderSig(.{ .def = exports[0].def });
    const ret = sig.explicit_ret orelse return error.TestUnexpectedResult;
    try std.testing.expect(db.types.get(ret) == .prim);
    try std.testing.expectEqual(ids.PrimKind.int64, db.types.get(ret).prim);
}

test "fallback Provider 承担未拥有的包与相关回调" {
    const gpa = std.testing.allocator;
    var main_set = try cjo.Set.init(gpa, &.{math_fixture}, .{});
    defer main_set.deinit();
    var fallback_set = try cjo.Set.init(gpa, &.{ std_core_fixture, base_fixture }, .{});
    defer fallback_set.deinit();
    var fallback_provider = Provider.init(gpa, &fallback_set, null);
    defer fallback_provider.deinit();
    var main_provider = Provider.init(gpa, &main_set, fallback_provider.provider());
    defer main_provider.deinit();
    var db = try Database.init(gpa, .{ .preload_provider = main_provider.provider() });
    defer db.deinit();

    const s_demo = try db.strings.intern("demo");
    const s_math = try db.strings.intern("math");
    const s_base = try db.strings.intern("base");
    const math_pkg = try db.pkg_interner.internPackage(null, &.{ s_demo, s_math });
    const base_pkg = try db.pkg_interner.internPackage(null, &.{ s_demo, s_base });
    const math_ps = try db.packageState(math_pkg);
    const base_ps = try db.packageState(base_pkg);
    try std.testing.expect(math_ps.is_preloaded);
    try std.testing.expect(base_ps.is_preloaded);

    const prov = main_provider.provider();
    const demo_pkg = try db.pkg_interner.internPackage(null, &.{s_demo});
    const subs = try prov.vtable.listSubpackages(prov.ptr, &db, demo_pkg, gpa);
    defer gpa.free(subs);
    try std.testing.expectEqual(@as(usize, 2), subs.len);

    const math_matches = try prov.vtable.searchExportedSymbols(prov.ptr, &db, "add", gpa);
    defer gpa.free(math_matches);
    try std.testing.expect(math_matches.len >= 1);
    const base_matches = try prov.vtable.searchExportedSymbols(prov.ptr, &db, "Base", gpa);
    defer gpa.free(base_matches);
    try std.testing.expect(base_matches.len >= 1);

    const base_name = try db.strings.intern("Base");
    const base_exports = base_ps.lookupTop(base_name);
    try std.testing.expectEqual(@as(usize, 1), base_exports.len);
    const loc = try prov.vtable.materializeHeaderSource(prov.ptr, &db, base_exports[0].def);
    try std.testing.expect(loc != null);
}

test "公开导入重导出进入 top_exports 并可被检索" {
    const gpa = std.testing.allocator;
    var set = try cjo.Set.init(gpa, &.{ std_core_fixture, rbase_fixture, ruser_fixture }, .{});
    defer set.deinit();
    var provider = Provider.init(gpa, &set, null);
    defer provider.deinit();
    var db = try Database.init(gpa, .{ .preload_provider = provider.provider() });
    defer db.deinit();

    const s_demo = try db.strings.intern("demo");
    const s_ruser = try db.strings.intern("ruser");
    const ruser_pkg = try db.pkg_interner.internPackage(null, &.{ s_demo, s_ruser });
    const ps = try db.packageState(ruser_pkg);
    const helper_name = try db.strings.intern("helper");
    const exports = ps.lookupTop(helper_name);
    try std.testing.expectEqual(@as(usize, 1), exports.len);
    try std.testing.expect(exports[0].is_reexport);
    const helper_entry = try db.getDef(exports[0].def);
    try std.testing.expectEqualStrings("helper", db.strings.get(helper_entry.name));
    try std.testing.expect(exports[0].def.pkg != ruser_pkg);

    const prov = provider.provider();
    const matches = try prov.vtable.searchExportedSymbols(prov.ptr, &db, "help", gpa);
    defer gpa.free(matches);
    var found_ruser = false;
    for (matches) |match| {
        if (match.pkg == ruser_pkg and std.mem.eql(u8, db.strings.get(match.name), "helper")) {
            found_ruser = true;
            break;
        }
    }
    try std.testing.expect(found_ruser);
}

test "工作区源码通过 .cjo 依赖完成名称消解与类型检查" {
    const gpa = std.testing.allocator;
    var set = try cjo.Set.init(gpa, &.{ std_core_fixture, rich_fixture }, .{});
    defer set.deinit();
    var provider = Provider.init(gpa, &set, null);
    defer provider.deinit();
    var db = try Database.init(gpa, .{ .preload_provider = provider.provider() });
    defer db.deinit();

    const source =
        \\package app
        \\import demo.rich.*
        \\
        \\public func use(): Int64 {
        \\    add(1, 2)
        \\}
        \\
        \\public func make(): Int64 {
        \\    let d = Dog(3)
        \\    d.age
        \\}
    ;
    const fid = try db.addWorkspaceFile("/virtual/app.cj", source, .{});
    const pkg = try db.packageOfFile(fid);
    _ = try db.packageState(pkg);
    const diags = try db.allDiagnostics(gpa, fid);
    defer gpa.free(diags);
    var error_count: usize = 0;
    for (diags) |diag| {
        if (diag.severity == .err) error_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), error_count);
}
