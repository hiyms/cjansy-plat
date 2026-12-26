// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 单个文件的表示：内容缓冲、附加信息、换行缓存、两个内存池、文本释放状态，以及文件的可编辑性。

const std = @import("std");
const Edit = @import("Edit.zig");
const FileId = @import("FileId.zig").FileId;
const LineIndex = @import("LineIndex.zig").LineIndex;

/// 文件的附加信息。
///
/// 所有字符串与哈希表的键都是切片，`Source` 在创建文件时一律深拷贝一份
/// （`clone`），因此调用方传完之后可以立即释放。
pub const FileExtraInfo = struct {
    /// 期望的包名约束，空表示不约束。
    requirePackageName: ?PackageNameConstraint = null,
    /// 特性开关，键与值都由本结构持有。
    features: std.StringHashMapUnmanaged(bool) = .empty,
    typ: FileType = .Source,
    /// 文本是否允许释放后由宿主重新供给。只对 `FileKind.external` 有效，其他文件类型在创建时强制为 `false`。
    reloadable: bool = false,

    /// 深拷贝。所有字符串与 `features` 的键都重新分配，返回的结构由调用方释放。
    ///
    /// 中途分配失败时已经复制的部分会释放，不留下半初始化的结果。
    pub fn clone(self: FileExtraInfo, gpa: std.mem.Allocator) std.mem.Allocator.Error!FileExtraInfo {
        var result: FileExtraInfo = .{ .typ = self.typ, .reloadable = self.reloadable };
        errdefer result.deinit(gpa);

        if (self.requirePackageName) |constraint| {
            result.requirePackageName = try constraint.clone(gpa);
        }

        if (self.features.count() > 0) {
            try result.features.ensureTotalCapacity(gpa, self.features.count());
            var it = self.features.keyIterator();
            while (it.next()) |key| {
                const owned_key = try gpa.dupe(u8, key.*);
                result.features.putAssumeCapacity(owned_key, self.features.get(key.*).?);
            }
        }
        return result;
    }

    /// 释放 `clone` 分配的全部内存，并把结构置为未定义状态。
    pub fn deinit(self: *FileExtraInfo, gpa: std.mem.Allocator) void {
        if (self.requirePackageName) |*constraint| constraint.deinit(gpa);
        var it = self.features.keyIterator();
        while (it.next()) |key| gpa.free(key.*);
        self.features.deinit(gpa);
        self.* = undefined;
    }
};

/// 包名约束：`org` 为组织名，`root_package` 为根包名，`sub_package` 为子包路径。
///
/// 三个字段都是切片，所有权规则与 `FileExtraInfo` 一致：交给 `Source` 之前由调用方持有
/// 原有内存，`Source` 内部持有的是 `clone` 的副本。
pub const PackageNameConstraint = struct {
    org: ?[]const u8 = null,
    root_package: []const u8,
    sub_package: ?[][]const u8 = null,

    /// 深拷贝三个字段。`root_package` 必填，`org` 与 `sub_package` 为空表示未指定。
    pub fn clone(self: PackageNameConstraint, gpa: std.mem.Allocator) std.mem.Allocator.Error!PackageNameConstraint {
        var result: PackageNameConstraint = .{ .root_package = "" };
        errdefer result.deinit(gpa);

        result.root_package = try gpa.dupe(u8, self.root_package);
        if (self.org) |org| result.org = try gpa.dupe(u8, org);
        if (self.sub_package) |sub| {
            const owned = try gpa.alloc([]const u8, sub.len);
            result.sub_package = owned;
            var filled: usize = 0;
            errdefer {
                for (owned[0..filled]) |item| gpa.free(item);
                gpa.free(owned);
                result.sub_package = null;
            }
            for (sub, 0..) |item, i| {
                owned[i] = try gpa.dupe(u8, item);
                filled = i + 1;
            }
        }
        return result;
    }

    /// 释放 `clone` 分配的全部内存。
    pub fn deinit(self: *PackageNameConstraint, gpa: std.mem.Allocator) void {
        if (self.org) |org| gpa.free(org);
        gpa.free(self.root_package);
        if (self.sub_package) |sub| {
            for (sub) |item| gpa.free(item);
            gpa.free(sub);
        }
        self.* = undefined;
    }
};

/// 文件类型。
/// - `Source`: 源文件
/// - `Header`: 不包含具体代码的索引文件
pub const FileType = enum { Source, Header };

/// 文件的可编辑性。
///
/// 完整态下四类文件的存储形状相同；符号态的外部文件可以没有文本与行索引。外部文件可以
/// 单向转为工作区文件，工作区文件不能转回外部文件。合成源与声明视图没有磁盘来源，只由
/// `Source.addExpansion` / `Source.addReadOnlyView` 创建，在删除之前不可编辑、内容不变。
pub const FileKind = enum {
    /// 工作区文件，允许应用 Edit。
    workspace,
    /// 非工作区文件，内容在程序运行期间不变。只允许从磁盘载入或在创建时给定内容。
    external,
    /// 宏展开产物构成的合成源，内容由 `Source.addExpansion` 给定，禁止编辑。
    expansion,
    /// 预编译声明视图：无磁盘路径、只读、不参与包归属。
    view,
};

/// 合成源的来源记录：哪个调用点、哪个宏、同一文件内的第几次展开。
///
/// `macro_name` 指向 `File.arena` 内的副本，随文件释放；其余字段是值类型。
pub const ExpansionOrigin = struct {
    /// 调用点文件。
    file: FileId,
    /// 根调用在调用点文件中的区间。
    call_range: Edit.TextRange,
    /// 宏全名（`a.b.Foo`）。
    macro_name: []const u8,
    /// 同一调用点文件内的展开序号。
    expansion_id: u32,
};

/// 单个文件。由 `Source` 独占持有，文本写入只能通过 `Source.applyEdits`，
/// 两个内存池分别通过 `allocator` 与 `contractAlloc`/`contractDupe` 写入。
pub const File = struct {
    kind: FileKind,
    /// 合成源的来源记录；工作区文件与外部文件为 null。
    ///
    /// `macro_name` 分配在本文件的 `arena` 中，`deinit` 随内存池一并释放。
    origin: ?ExpansionOrigin = null,
    /// 规范化之后的绝对路径；未关联磁盘的工作区文件为 null。非空时与
    /// `Source.path_index` 中的键是同一块内存。
    path: ?[]const u8 = null,
    extra: FileExtraInfo,
    /// 文本内容。`len` 是当前长度，容量供编辑预留。
    ///
    /// 编辑、释放或恢复文本都会移动或替换缓冲区，因此之前取得的切片在这些操作之后全部失效。
    text: std.ArrayListUnmanaged(u8) = .empty,
    /// 文本是否已经通过 `Source.releaseText` 释放；释放后 `text` 与 `line_index` 为空状态。
    text_released: bool = false,
    /// 每次成功应用一批 Edit 或完成文本释放/恢复递增。调用方可以拿它做缓存失效的判据。
    version: u32 = 0,
    /// 换行缓存，与 `text` 一同维护。
    line_index: LineIndex = .{},
    /// 文件内部使用的内存池，创建文件时建立，删除文件时整体释放。编辑不会清空。
    arena: std.heap.ArenaAllocator,
    /// 供平台使用者读取的内存池，创建文件时建立，删除文件时整体释放。
    ///
    /// 写入之后的值在文件存续期间不再更改，编辑不会清空。
    contract_arena: std.heap.ArenaAllocator,

    /// 当前文本。切片在使用期间只读；再次编辑、释放或恢复之后需要重新取得。
    ///
    /// 文本已释放时返回空切片，且无法报告错误；带错误检查的读取入口是 `Source.content`。
    pub fn content(self: *const File) []const u8 {
        return self.text.items;
    }

    /// 文件内部使用的分配器，从 `arena` 取内存。
    ///
    /// 分配的内容随文件释放，编辑不会清空。返回的分配器持有指向本结构的指针：
    /// `Source` 新建文件可能重新分配槽位数组，使这个句柄失效。继续分配时从
    /// `Source.get` 重新取得的 `File` 上取新的分配器，已经分配的内容不受影响。
    pub fn allocator(self: *File) std.mem.Allocator {
        return self.arena.allocator();
    }

    /// 平台使用者申请内存，从 `contract_arena` 取。
    ///
    /// 返回的空间只用于一次填充，填充完成后按只读数据使用。内容在文件存续期间
    /// 不变，编辑不会清空，调用方不得释放。已经填好的数据用 `contractDupe` 复制。
    pub fn contractAlloc(self: *File, comptime T: type, n: usize) std.mem.Allocator.Error![]T {
        return self.contract_arena.allocator().alloc(T, n);
    }

    /// 把 `values` 复制进 `contract_arena`，返回只读切片。
    ///
    /// 内容在文件存续期间不变，编辑不会清空，调用方不得释放。
    pub fn contractDupe(self: *File, comptime T: type, values: []const T) std.mem.Allocator.Error![]const T {
        return self.contract_arena.allocator().dupe(T, values);
    }

    /// 释放内容缓冲、换行缓存、两个内存池、附加信息与路径。
    pub fn deinit(self: *File, gpa: std.mem.Allocator) void {
        self.text.deinit(gpa);
        self.line_index.deinit(gpa);
        self.arena.deinit();
        self.contract_arena.deinit();
        self.extra.deinit(gpa);
        if (self.path) |path| gpa.free(path);
        self.* = undefined;
    }
};

test "FileExtraInfo 深拷贝" {
    const gpa = std.testing.allocator;

    var raw_features: std.StringHashMapUnmanaged(bool) = .empty;
    defer raw_features.deinit(gpa);
    const key = try gpa.dupe(u8, "compiler");
    try raw_features.put(gpa, key, true);

    var sub = try gpa.alloc([]const u8, 1);
    sub[0] = "inner";

    const raw: FileExtraInfo = .{
        .requirePackageName = .{ .org = "myorg", .root_package = "root", .sub_package = sub },
        .features = raw_features,
        .typ = .Header,
        .reloadable = true,
    };

    var cloned = try raw.clone(gpa);
    defer cloned.deinit(gpa);

    // 原始数据全部失效之后，克隆仍然可以读取
    gpa.free(key);
    gpa.free(sub);

    try std.testing.expectEqual(FileType.Header, cloned.typ);
    try std.testing.expectEqualStrings("myorg", cloned.requirePackageName.?.org.?);
    try std.testing.expectEqualStrings("root", cloned.requirePackageName.?.root_package);
    try std.testing.expectEqualStrings("inner", cloned.requirePackageName.?.sub_package.?[0]);
    try std.testing.expectEqual(true, cloned.features.get("compiler").?);
    try std.testing.expectEqual(true, cloned.reloadable);
}
