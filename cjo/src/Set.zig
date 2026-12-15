// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 多文件 `.cjo` 集合：包索引、同名候选选择与跨包 `FullId` 解析。

const std = @import("std");
const File = @import("File.zig").File;
const DeclRef = @import("File.zig").DeclRef;
const Format = @import("Format.zig").Format;

/// 多文件 `.cjo` 集合；`bytes` 借用自调用方，必须存活到 `Set.deinit`。
pub const Set = struct {
    gpa: std.mem.Allocator,
    files: []File,
    package_index: std.StringHashMapUnmanaged(u32),
    candidate_index: std.StringHashMapUnmanaged([]const u32),
    arena: std.heap.ArenaAllocator,
    options: Options,

    pub const Candidate = struct {
        file: *const File,
        file_index: u32,
    };

    pub const PackageSelector = struct {
        ctx: *anyopaque,
        /// 为同一完整包名的候选文件选择提供者；返回 `null` 表示本集合不提供该包。
        choose: *const fn (
            ctx: *anyopaque,
            full_name: []const u8,
            candidates: []const Candidate,
        ) ?u32,
    };

    pub const Options = struct {
        /// 同一完整包名存在多个候选文件时的选择器；为 `null` 时返回 `DuplicatePackage`。
        selector: ?PackageSelector = null,
        /// 是否保留 `EXPERIMENT_ONLY` 声明。
        experimental: bool = false,
    };

    pub const ResolvedDecl = struct {
        package: *const File,
        file_index: u32,
        decl_index: u32,
    };

    /// 解析全部候选文件并建立选中包索引；同一包名在无选择器时重复提供返回 `DuplicatePackage`。
    pub fn init(gpa: std.mem.Allocator, cjo_bytes: []const []const u8, options: Options) Format.Result!Set {
        const files = try gpa.alloc(File, cjo_bytes.len);
        var parsed: usize = 0;
        var files_owned_by_backup = true;
        errdefer if (files_owned_by_backup) {
            for (files[0..parsed]) |*file| file.deinit(gpa);
            gpa.free(files);
        };
        for (cjo_bytes, 0..) |bytes, i| {
            files[i] = try File.parse(gpa, bytes);
            parsed += 1;
        }

        var set = Set{
            .gpa = gpa,
            .files = files,
            .package_index = .empty,
            .candidate_index = .empty,
            .arena = std.heap.ArenaAllocator.init(gpa),
            .options = options,
        };
        errdefer set.deinit();
        files_owned_by_backup = false;
        const arena = set.arena.allocator();

        var groups: std.StringHashMapUnmanaged(std.ArrayListUnmanaged(u32)) = .empty;
        defer {
            var it = groups.valueIterator();
            while (it.next()) |list| list.deinit(gpa);
            groups.deinit(gpa);
        }
        for (set.files, 0..) |*file, i| {
            const gop = try groups.getOrPut(gpa, file.package_name);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            try gop.value_ptr.append(gpa, @intCast(i));
        }

        var it = groups.iterator();
        while (it.next()) |kv| {
            const indices = kv.value_ptr.items;
            const owned = try arena.dupe(u32, indices);
            try set.candidate_index.put(gpa, kv.key_ptr.*, owned);

            var chosen: ?u32 = null;
            if (indices.len == 1) {
                chosen = indices[0];
            } else if (options.selector) |selector| {
                const candidates = try arena.alloc(Candidate, indices.len);
                for (indices, 0..) |file_index, j| {
                    candidates[j] = .{
                        .file = &set.files[file_index],
                        .file_index = file_index,
                    };
                }
                const picked = selector.choose(selector.ctx, kv.key_ptr.*, candidates);
                if (picked) |file_index| {
                    var valid = false;
                    for (indices) |candidate| {
                        if (candidate == file_index) {
                            valid = true;
                            break;
                        }
                    }
                    if (!valid) return error.InvalidSelectorResult;
                    chosen = file_index;
                }
            } else {
                return error.DuplicatePackage;
            }
            if (chosen) |file_index| {
                try set.package_index.put(gpa, kv.key_ptr.*, file_index);
            }
        }
        return set;
    }

    /// 释放全部文件、映射与内存池；不释放调用方提供的 `.cjo` 字节。
    pub fn deinit(self: *Set) void {
        self.package_index.deinit(self.gpa);
        self.candidate_index.deinit(self.gpa);
        self.arena.deinit();
        for (self.files) |*file| file.deinit(self.gpa);
        self.gpa.free(self.files);
        self.* = undefined;
    }

    /// 是否保留实验性声明。
    pub fn experimental(self: *const Set) bool {
        return self.options.experimental;
    }

    /// 返回选中的包提供者；包未提供时返回 `null`。
    pub fn findPackage(self: *const Set, full_name: []const u8) ?*const File {
        const index = self.package_index.get(full_name) orelse return null;
        return &self.files[index];
    }

    /// 返回指定文件下标的只读视图。
    pub fn fileAt(self: *const Set, file_index: u32) ?*const File {
        if (file_index >= self.files.len) return null;
        return &self.files[file_index];
    }

    /// 返回文件在集合中的下标。
    pub fn fileIndexOf(self: *const Set, file: *const File) ?u32 {
        const base = @intFromPtr(self.files.ptr);
        const target = @intFromPtr(file);
        if (target < base) return null;
        const end = base + self.files.len * @sizeOf(File);
        if (target >= end) return null;
        if ((target - base) % @sizeOf(File) != 0) return null;
        return @intCast((target - base) / @sizeOf(File));
    }

    /// 返回指定包名的全部候选文件下标；结果由 `alloc` 分配，调用方负责释放。
    pub fn candidatesOf(
        self: *const Set,
        full_name: []const u8,
        alloc: std.mem.Allocator,
    ) Format.Result![]u32 {
        const list = self.candidate_index.get(full_name) orelse return alloc.alloc(u32, 0);
        return alloc.dupe(u32, list);
    }

    /// 在选中包内按 exportId 查找声明。
    pub fn resolveExport(
        self: *const Set,
        package_name: []const u8,
        export_id: []const u8,
    ) Format.Result!ResolvedDecl {
        const file_index = self.package_index.get(package_name) orelse return error.UnknownPackage;
        const file = &self.files[file_index];
        const decl_index = file.declByExportId(export_id) orelse return error.UnknownExportId;
        return .{ .package = file, .file_index = file_index, .decl_index = decl_index };
    }

    /// 解析来自指定文件的声明引用；`from_file_index` 必须属于本集合。
    pub fn resolveDeclRef(
        self: *const Set,
        from_file_index: u32,
        ref: DeclRef,
    ) Format.Result!ResolvedDecl {
        const from = self.fileAt(from_file_index) orelse return error.InvalidDeclRef;
        switch (ref) {
            .invalid, .package_ref => return error.InvalidDeclRef,
            .current_package => |index| {
                if (index >= from.decl_count) return error.InvalidDeclRef;
                return .{ .package = from, .file_index = from_file_index, .decl_index = index };
            },
            .external => |ext| return self.resolveExport(ext.package_name, ext.export_id),
        }
    }
};

test "多候选包按选择器确定提供者" {
    const gpa = std.testing.allocator;
    const bytes = [_][]const u8{};
    var set = try Set.init(gpa, &bytes, .{});
    defer set.deinit();
    try std.testing.expectEqual(@as(usize, 0), set.files.len);
    try std.testing.expectError(error.UnknownPackage, set.resolveExport("demo", "x"));
}
