// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 多文件预编译索引组合：包索引、重入与循环检测、Provider 适配与导出检索。

const std = @import("std");
const ids = @import("../ids.zig");
const db_mod = @import("../db/Database.zig");
const pkg_state_mod = @import("../db/PackageState.zig");
const preload_index_mod = @import("../db/PreloadIndex.zig");
const bundle_mod = @import("Bundle.zig");
const view_mod = @import("View.zig");
const Format = @import("Format.zig").Format;

const Bundle = bundle_mod.Bundle;
const Database = db_mod.Database;
const DefId = ids.DefId;
const InternedId = ids.InternedId;
const Location = @import("../view/Queries.zig").Location;
const PackageId = ids.PackageId;
const PackageIndexProvider = preload_index_mod.PackageIndexProvider;
const PackagePathView = bundle_mod.PackagePathView;
const PackageState = pkg_state_mod.PackageState;
const PlatformError = @import("../db/FileState.zig").PlatformError;
const PreloadSymbolMatch = preload_index_mod.PreloadSymbolMatch;
const SymbolKind = ids.SymbolKind;

/// 多文件 Provider 组合。`Chain` 必须在 `Database` 之前构造、在 `Database.deinit` 之后释放；
/// 同一个 `Chain` 只能服务一个 `Database`，不支持并发加载。
pub const Chain = struct {
    /// 解析表使用的分配器。
    gpa: std.mem.Allocator,
    /// 按文件顺序排列的已解析文件。
    bundles: []Bundle,
    /// 规范化包路径到提供者的映射。
    owners: std.StringHashMapUnmanaged(Owner),
    /// 正在加载的包集合，用于阻断循环引用。
    loading: std.AutoHashMapUnmanaged(PackageId, void) = .empty,

    /// 单个包的提供者。
    pub const Owner = struct {
        /// 文件下标。
        bundle: u16,
        /// 文件内包 ordinal。
        package: u16,
    };

    /// 包路径文本缓冲长度上限；超过时视为非法路径。
    pub const max_path_bytes: usize = 1024;

    /// 解析全部文件并建立包索引；任一包被两个文件提供时返回 `DuplicatePackageProvider`。
    ///
    /// `direct_deps` 不要求同时挂载，缺失的依赖只在符号路径解析时按 `UnknownPackage` 报错。
    pub fn init(gpa: std.mem.Allocator, bundle_bytes: []const []const u8) Format.Result!Chain {
        const bundles = try gpa.alloc(Bundle, bundle_bytes.len);
        var parsed: usize = 0;
        errdefer {
            for (bundles[0..parsed]) |*bundle| bundle.deinit(gpa);
            gpa.free(bundles);
        }
        for (bundle_bytes, 0..) |bytes, i| {
            bundles[i] = try Bundle.parse(gpa, bytes);
            parsed += 1;
        }

        var owners: std.StringHashMapUnmanaged(Owner) = .empty;
        errdefer {
            var keys = owners.keyIterator();
            while (keys.next()) |key| gpa.free(key.*);
            owners.deinit(gpa);
        }
        for (bundles, 0..) |*bundle, bundle_index| {
            for (bundle.packages, 0..) |_, package_index| {
                const path = bundle.packagePath(@intCast(package_index));
                const key = try canonicalPathAlloc(gpa, path);
                const gop = owners.getOrPut(gpa, key) catch |err| {
                    gpa.free(key);
                    return err;
                };
                if (gop.found_existing) {
                    gpa.free(key);
                    return error.DuplicatePackageProvider;
                }
                gop.value_ptr.* = .{
                    .bundle = @intCast(bundle_index),
                    .package = @intCast(package_index),
                };
            }
        }

        return .{ .gpa = gpa, .bundles = bundles, .owners = owners };
    }

    /// 释放全部 `Bundle` 与包索引键；不释放宿主提供的 `bundle_bytes`。
    pub fn deinit(self: *Chain) void {
        var keys = self.owners.keyIterator();
        while (keys.next()) |key| self.gpa.free(key.*);
        self.owners.deinit(self.gpa);
        self.loading.deinit(self.gpa);
        for (self.bundles) |*bundle| bundle.deinit(self.gpa);
        self.gpa.free(self.bundles);
        self.* = undefined;
    }

    /// 返回可挂载到 `DatabaseConfig.preload_provider` 的句柄；`Chain` 地址在 Database 生命周期内不得移动。
    pub fn provider(self: *Chain) PackageIndexProvider {
        return .{ .ptr = self, .vtable = &vtable };
    }

    /// 判定包是否由本 Chain 提供。
    pub fn owns(self: *const Chain, db: *Database, pkg: PackageId) bool {
        var buffer: [max_path_bytes]u8 = undefined;
        const key = writePackageIdPath(db, pkg, &buffer) orelse return false;
        return self.owners.contains(key);
    }

    /// 读取 `def` 的声明种类；只读目标文件的 `defs` 段，不加载目标包。
    pub fn defKind(self: *const Chain, db: *Database, def: DefId) Format.Error!SymbolKind {
        if (def.pkg_gen != 1) return error.InvalidDefRecord;
        var buffer: [max_path_bytes]u8 = undefined;
        const key = writePackageIdPath(db, def.pkg, &buffer) orelse return error.UnknownPackage;
        const owner = self.owners.get(key) orelse return error.UnknownPackage;
        return self.localKind(owner, def.idx);
    }

    /// 按提供者记录读取声明种类。
    fn localKind(self: *const Chain, owner: Owner, local_idx: u32) Format.Error!SymbolKind {
        const bundle = &self.bundles[owner.bundle];
        const absolute = try bundle.defRecordOffset(owner.package, local_idx);
        var cursor = Format.Cursor{ .bytes = bundle.bytes, .at = absolute };
        return std.enums.fromInt(SymbolKind, try cursor.readU8()) orelse error.InvalidDefRecord;
    }

    /// 反序列化由本 Chain 提供的包；返回的 `*PackageState` 所有权移交 `Database`。
    fn loadOwned(self: *Chain, db: *Database, pkg: PackageId, owner: Owner) PlatformError!*PackageState {
        if (db.packages.contains(pkg)) return error.PackageAlreadyLoaded;
        if (self.loading.contains(pkg)) return error.PackageCycle;
        try self.loading.put(self.gpa, pkg, {});
        defer _ = self.loading.remove(pkg);

        const bundle = &self.bundles[owner.bundle];
        const ps = try bundle.loadPackage(db, self, owner.package);
        errdefer {
            ps.deinit();
            db.gpa.destroy(ps);
        }
        if (ps.pkg_id != pkg or ps.generation != 1 or !ps.is_preloaded or ps.is_bootstrap) {
            return error.InvalidPackageState;
        }
        return ps;
    }

    /// 查询给定包是否由本 Chain 提供。
    fn hasPackageCallback(ctx: *anyopaque, db: *Database, pkg: PackageId) bool {
        const self: *Chain = @ptrCast(@alignCast(ctx));
        return self.owns(db, pkg);
    }

    /// 懒加载指定包；不属于本 Chain 时返回 `null`。
    fn loadPackageCallback(
        ctx: *anyopaque,
        db: *Database,
        pkg: PackageId,
    ) PlatformError!?*PackageState {
        const self: *Chain = @ptrCast(@alignCast(ctx));
        var buffer: [max_path_bytes]u8 = undefined;
        const key = writePackageIdPath(db, pkg, &buffer) orelse return null;
        const owner = self.owners.get(key) orelse return null;
        return try self.loadOwned(db, pkg, owner);
    }

    /// 列举指定父包下的直接子包。
    fn listSubpackagesCallback(
        ctx: *anyopaque,
        db: *Database,
        parent: ?PackageId,
        alloc: std.mem.Allocator,
    ) PlatformError![]PackageId {
        const self: *Chain = @ptrCast(@alignCast(ctx));

        const parent_info = if (parent) |parent_pkg|
            db.pkg_interner.tryGetPackage(parent_pkg) orelse return error.InvalidPackageId
        else
            null;

        const Item = struct {
            pkg: PackageId,
            key: []const u8,
        };
        var items: std.ArrayListUnmanaged(Item) = .empty;
        defer {
            for (items.items) |item| self.gpa.free(item.key);
            items.deinit(self.gpa);
        }

        for (self.bundles) |bundle| {
            for (bundle.packages, 0..) |_, package_index| {
                const path = bundle.packagePath(@intCast(package_index));
                const pkg = try bundle_mod.internPackagePath(db, path);
                const info = db.pkg_interner.getPackage(pkg);
                if (parent_info) |parent_pkg_info| {
                    if (info.org != parent_pkg_info.org) continue;
                    if (info.segments.len != parent_pkg_info.segments.len + 1) continue;
                    var prefix_matches = true;
                    for (parent_pkg_info.segments, info.segments) |left, right| {
                        if (left != right) {
                            prefix_matches = false;
                            break;
                        }
                    }
                    if (!prefix_matches) continue;
                } else if (info.segments.len != 1) {
                    continue;
                }
                const key = try canonicalPathAlloc(self.gpa, path);
                items.append(self.gpa, .{ .pkg = pkg, .key = key }) catch |err| {
                    self.gpa.free(key);
                    return err;
                };
            }
        }

        std.mem.sort(Item, items.items, {}, struct {
            fn lessThan(_: void, a: Item, b: Item) bool {
                return std.mem.lessThan(u8, a.key, b.key);
            }
        }.lessThan);

        const result = try alloc.alloc(PackageId, items.items.len);
        for (result, items.items) |*slot, item| slot.* = item.pkg;
        return result;
    }

    /// 按标识符前缀检索尚未加载的预编译包中可自动导入的公开符号。
    fn searchExportedSymbolsCallback(
        ctx: *anyopaque,
        db: *Database,
        prefix: []const u8,
        alloc: std.mem.Allocator,
    ) PlatformError![]PreloadSymbolMatch {
        const self: *Chain = @ptrCast(@alignCast(ctx));

        const Item = struct {
            pkg: PackageId,
            name: InternedId,
            kind: SymbolKind,
            path: []const u8,
        };
        var items: std.ArrayListUnmanaged(Item) = .empty;
        defer {
            for (items.items) |item| self.gpa.free(item.path);
            items.deinit(self.gpa);
        }

        for (self.bundles) |*bundle| {
            const payload = bundle.section(.top_exports) orelse continue;
            var cursor = Format.Cursor{ .bytes = payload };
            const name_count = try cursor.readU32();
            for (0..name_count) |_| {
                const pkg_ordinal = try cursor.readU16();
                const entry_count = try cursor.readU16();
                const name_id = try cursor.readU32();
                const name_text = try bundle.string(name_id);
                if (!std.mem.startsWith(u8, name_text, prefix)) {
                    for (0..entry_count) |_| {
                        try skipTopExportEntry(&cursor);
                    }
                    continue;
                }
                const name = try db.strings.internStatic(name_text);
                const pkg = try bundle_mod.internPackagePath(db, bundle.packagePath(pkg_ordinal));
                for (0..entry_count) |_| {
                    const kind = try readDefRefKind(bundle, &cursor, pkg_ordinal);
                    const vis = try cursor.readU8();
                    const is_reexport = try cursor.readU8();
                    if (is_reexport > 1) return error.InvalidDefRecord;
                    const reserved = try cursor.readU16();
                    if (reserved != 0) return error.InvalidDefRecord;
                    if (vis != @backingInt(ids.Visibility.public)) continue;

                    var known = false;
                    for (items.items) |existing| {
                        if (existing.pkg == pkg and existing.name == name and existing.kind == kind) {
                            known = true;
                            break;
                        }
                    }
                    if (known) continue;
                    const path = try db.packageFullName(self.gpa, pkg);
                    items.append(self.gpa, .{
                        .pkg = pkg,
                        .name = name,
                        .kind = kind,
                        .path = path,
                    }) catch |err| {
                        self.gpa.free(path);
                        return err;
                    };
                }
            }
            if (cursor.at != payload.len) return error.InvalidDefRecord;
        }

        std.mem.sort(Item, items.items, db, struct {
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

    /// 按需生成预编译声明的只读声明视图并返回跳转位置。
    pub fn materializeHeaderSource(self: *Chain, db: *Database, def: DefId) PlatformError!?Location {
        if (!self.owns(db, def.pkg)) return null;
        const view = try view_mod.materialize(db, def) orelse return null;
        return .{ .file = view.file, .range = view.name_range };
    }

    /// 按需生成预编译声明的只读声明视图并返回跳转位置。
    fn materializeHeaderSourceCallback(
        ctx: *anyopaque,
        db: *Database,
        def: DefId,
    ) PlatformError!?Location {
        const self: *Chain = @ptrCast(@alignCast(ctx));
        return self.materializeHeaderSource(db, def);
    }

    /// 按点分包路径查找本 Chain 提供的包；未提供时返回 `null`。
    fn lookupPackagePathCallback(ctx: *anyopaque, db: *Database, path: []const u8) ?PackageId {
        const self: *Chain = @ptrCast(@alignCast(ctx));
        if (!self.owners.contains(path)) return null;
        var segments_buf: [64][]const u8 = undefined;
        var count: usize = 0;
        var it = std.mem.splitScalar(u8, path, '.');
        while (it.next()) |segment| {
            if (segment.len == 0 or count >= segments_buf.len) return null;
            segments_buf[count] = segment;
            count += 1;
        }
        if (count == 0) return null;
        var interned: [64]ids.InternedId = undefined;
        for (segments_buf[0..count], 0..) |segment, i| {
            interned[i] = db.strings.intern(segment) catch return null;
        }
        return db.pkg_interner.internPackage(null, interned[0..count]) catch null;
    }

    /// Provider 虚表。
    const vtable = PackageIndexProvider.VTable{
        .hasPackage = hasPackageCallback,
        .lookupPackagePath = lookupPackagePathCallback,
        .loadPackage = loadPackageCallback,
        .listSubpackages = listSubpackagesCallback,
        .searchExportedSymbols = searchExportedSymbolsCallback,
        .materializeHeaderSource = materializeHeaderSourceCallback,
    };
};

/// 跳过一条顶层导出条目（`DefRef`、可见性、重导出标志、保留字段）。
fn skipTopExportEntry(cursor: *Format.Cursor) Format.Error!void {
    try bundle_mod.skipDefRef(cursor);
    const vis = try cursor.readU8();
    _ = std.enums.fromInt(ids.Visibility, vis) orelse return error.InvalidDefRecord;
    const is_reexport = try cursor.readU8();
    if (is_reexport > 1) return error.InvalidDefRecord;
    const reserved = try cursor.readU16();
    if (reserved != 0) return error.InvalidDefRecord;
}

/// 读取顶层导出条目的 `DefRef` 并返回目标声明种类。
fn readDefRefKind(
    bundle: *const Bundle,
    cursor: *Format.Cursor,
    pkg_ordinal: u16,
) Format.Error!SymbolKind {
    const tag = try cursor.readU8();
    switch (tag) {
        0 => {
            const local_idx = try cursor.readU32();
            return localKindOf(bundle, pkg_ordinal, local_idx);
        },
        1 => {
            const ordinal = try cursor.readU16();
            const reserved = try cursor.readU16();
            if (reserved != 0) return error.InvalidSymbolPath;
            const local_idx = try cursor.readU32();
            return localKindOf(bundle, ordinal, local_idx);
        },
        2 => {
            const ref_idx = try cursor.readU32();
            return externalRefKind(bundle, ref_idx);
        },
        else => return error.InvalidSymbolPath,
    }
}

/// 按文件与包 ordinal 读取声明种类。
fn localKindOf(bundle: *const Bundle, ordinal: u16, local_idx: u32) Format.Error!SymbolKind {
    const absolute = try bundle.defRecordOffset(ordinal, local_idx);
    var cursor = Format.Cursor{ .bytes = bundle.bytes, .at = absolute };
    return std.enums.fromInt(SymbolKind, try cursor.readU8()) orelse error.InvalidDefRecord;
}

/// 读取外部符号路径表中的声明种类。
fn externalRefKind(bundle: *const Bundle, ref_idx: u32) Format.Error!SymbolKind {
    const payload = bundle.section(.external_refs) orelse return error.MissingSection;
    const absolute: u64 = 4 + 12 * @as(u64, ref_idx);
    if (absolute + 12 > @as(u64, payload.len)) return error.InvalidSymbolPath;
    const at: usize = @intCast(absolute);
    return std.enums.fromInt(SymbolKind, payload[at + 8]) orelse return error.InvalidSymbolPath;
}

/// 分配规范化包路径键。
fn canonicalPathAlloc(gpa: std.mem.Allocator, path: PackagePathView) std.mem.Allocator.Error![]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(gpa);
    if (path.org) |org| {
        try out.appendSlice(gpa, org);
        try out.appendSlice(gpa, "::");
    }
    for (path.segments, 0..) |segment, i| {
        if (i != 0) try out.append(gpa, '.');
        try out.appendSlice(gpa, segment);
    }
    return out.toOwnedSlice(gpa);
}

/// 把包路径视图写入固定缓冲；超长时返回 `null`。
fn writePathInto(path: PackagePathView, buffer: []u8) ?[]const u8 {
    var at: usize = 0;
    if (path.org) |org| {
        if (at + org.len + 2 > buffer.len) return null;
        @memcpy(buffer[at..][0..org.len], org);
        at += org.len;
        @memcpy(buffer[at..][0..2], "::");
        at += 2;
    }
    for (path.segments, 0..) |segment, i| {
        if (i != 0) {
            if (at + 1 > buffer.len) return null;
            buffer[at] = '.';
            at += 1;
        }
        if (at + segment.len > buffer.len) return null;
        @memcpy(buffer[at..][0..segment.len], segment);
        at += segment.len;
    }
    return buffer[0..at];
}

/// 把 `PackageId` 的完整路径写入固定缓冲；包未驻留或路径超长时返回 `null`。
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
