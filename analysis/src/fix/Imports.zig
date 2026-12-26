// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 导入语句定位与编辑合成：把“要补的导入”合成为分组追加、单名改写或新语句插入。

const std = @import("std");
const common = @import("common");
const frontend = @import("frontend");
const ids = @import("../ids.zig");
const db_mod = @import("../db/Database.zig");
const package_mod = @import("../resolve/package.zig");
const Text = @import("Text.zig");

const Database = db_mod.Database;
const InternedId = ids.InternedId;
const PackageId = ids.PackageId;
const PlatformError = db_mod.PlatformError;

/// 单条待补导入：目标包与要导入的成员名（顶层符号名或枚举类型名）。
pub const Request = struct {
    pkg: PackageId,
    name: []const u8,
};

/// 顶层导入语句的分类结果。
const Classified = union(enum) {
    /// 分组导入 `import a.b.{c, d}`。
    group: struct { item: common.ImportItem, pkg: PackageId },
    /// 指向包成员的单名导入 `import a.b.c`。
    single: struct { item: common.ImportItem, pkg: PackageId, name: common.Name },
    /// 指向包成员的别名导入 `import a.b.c as d`。
    alias: struct {
        item: common.ImportItem,
        pkg: PackageId,
        name: common.Name,
        alias: common.Name,
    },
    /// 通配符导入 `import a.b.*`。
    glob: struct { item: common.ImportItem, pkg: PackageId },
    /// 导入包名本身 `import a.b` 或 `import a.b as c`，不绑定成员。
    package_name: struct { item: common.ImportItem },
};

/// 同一目标包的待补导入名集合；装配期使用 `Database.gpa`。
const PkgRequests = struct {
    pkg: PackageId,
    names: std.ArrayListUnmanaged([]const u8) = .empty,
};

/// 把待补导入合成为编辑并追加到 `out`。
///
/// 处理次序：同一包已有非重导出的分组导入时追加子项；否则把同包的非重导出单名或别名导入
/// 改写成分组；同包已通配符导入时视为已满足；其余情况在导入语句区域插入新语句。
///
/// 指针内存约定：`out` 是调用方的方案编辑列表，扩容与 `new_text` 都使用 `alloc`；装配期的
/// 临时容器使用 `db.gpa` 并在返回前释放。追加完成后将本次新增的编辑按区间升序排序。
pub fn appendImportEdits(
    db: *Database,
    alloc: std.mem.Allocator,
    file: common.FileId,
    requests: []const Request,
    out: *std.ArrayListUnmanaged(common.Edit),
) PlatformError!void {
    if (requests.len == 0) return;
    const start_index = out.items.len;
    const lowered = try db.lower(file);
    const content = try db.fileContent(file);
    const gpa = db.gpa;

    var stmts: std.ArrayListUnmanaged(Classified) = .empty;
    defer stmts.deinit(gpa);
    for (lowered.hir_file.imports) |item| {
        const classified = (try classify(db, gpa, item)) orelse continue;
        try stmts.append(gpa, classified);
    }

    var groups: std.ArrayListUnmanaged(PkgRequests) = .empty;
    defer {
        for (groups.items) |*group| group.names.deinit(gpa);
        groups.deinit(gpa);
    }
    for (requests) |request| {
        const target = try findOrAddRequests(&groups, gpa, request.pkg);
        var duplicated = false;
        for (target.names.items) |existing| {
            if (std.mem.eql(u8, existing, request.name)) {
                duplicated = true;
                break;
            }
        }
        if (!duplicated) try target.names.append(gpa, request.name);
    }

    // 没有可合并语句的目标包，新语句统一收集到最后一次性插入，避免前一次插入移动后续偏移。
    var new_lines: std.ArrayListUnmanaged(u8) = .empty;
    defer new_lines.deinit(gpa);

    for (groups.items) |group| {
        const missing = try missingNames(gpa, &stmts, group);
        defer gpa.free(missing);
        if (missing.len == 0) continue;

        if (findGroupStatement(&stmts, group.pkg)) |item| {
            if (try appendToGroup(alloc, content, item, missing, out)) continue;
        }
        if (findNamedStatement(&stmts, group.pkg)) |named| {
            try rewriteToGroup(alloc, content, named, missing, out);
            continue;
        }

        try appendNewStatement(db, gpa, &new_lines, group.pkg, missing);
    }

    if (new_lines.items.len > 0) {
        const anchor = importAnchor(lowered, content);
        var text: std.ArrayListUnmanaged(u8) = .empty;
        errdefer text.deinit(alloc);
        if (anchor > 0 and content[anchor - 1] != '\n') try text.append(alloc, '\n');
        try text.appendSlice(alloc, new_lines.items);
        const new_text = try text.toOwnedSlice(alloc);
        out.append(alloc, .{
            .range = .{ .start = anchor, .end = anchor },
            .new_text = new_text,
        }) catch |err| {
            alloc.free(new_text);
            return err;
        };
    }

    std.mem.sort(common.Edit, out.items[start_index..], {}, editLessThan);
}

/// 按区间起点、终点升序比较两条编辑。
fn editLessThan(_: void, a: common.Edit, b: common.Edit) bool {
    if (a.range.start != b.range.start) return a.range.start < b.range.start;
    return a.range.end < b.range.end;
}

test "本次新增的编辑按区间升序排列" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const dep = try db.addWorkspaceFile("/dep/lib.cj", "package dep\npublic func alpha() {}\npublic func gamma() {}\n", .{});
    const dep_pkg = try db.packageOfFile(dep);
    const other = try db.addWorkspaceFile("/other/lib.cj", "package other\npublic func beta() {}\npublic func delta() {}\n", .{});
    const other_pkg = try db.packageOfFile(other);
    const app = try db.addWorkspaceFile("/app/main.cj", "package app\nimport dep.alpha\nimport other.beta\n", .{});

    var out: std.ArrayListUnmanaged(common.Edit) = .empty;
    defer {
        for (out.items) |edit| gpa.free(edit.new_text);
        out.deinit(gpa);
    }
    // 请求次序与源码中的导入次序相反，用于验证返回前会按区间排序。
    try appendImportEdits(&db, gpa, app, &.{
        .{ .pkg = other_pkg, .name = "delta" },
        .{ .pkg = dep_pkg, .name = "gamma" },
    }, &out);
    try std.testing.expectEqual(@as(usize, 2), out.items.len);
    try std.testing.expect(out.items[0].range.start < out.items[1].range.start);
    try std.testing.expectEqualStrings("{alpha, gamma}", out.items[0].new_text);
    try std.testing.expectEqualStrings("{beta, delta}", out.items[1].new_text);
}

/// 在请求列表里查找目标包的条目，不存在时追加一个。
fn findOrAddRequests(
    groups: *std.ArrayListUnmanaged(PkgRequests),
    gpa: std.mem.Allocator,
    pkg: PackageId,
) PlatformError!*PkgRequests {
    for (groups.items) |*group| {
        if (group.pkg == pkg) return group;
    }
    try groups.append(gpa, .{ .pkg = pkg });
    return &groups.items[groups.items.len - 1];
}

/// 计算目标包里尚未出现在现有导入语句中的名字；返回切片分配于 `gpa`。
fn missingNames(
    gpa: std.mem.Allocator,
    stmts: *const std.ArrayListUnmanaged(Classified),
    group: PkgRequests,
) PlatformError![][]const u8 {
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer out.deinit(gpa);
    for (group.names.items) |name| {
        if (isNameImported(stmts, group.pkg, name)) continue;
        try out.append(gpa, name);
    }
    return out.toOwnedSlice(gpa);
}

/// 判断同名成员是否已由目标包的某条导入语句绑定。
fn isNameImported(
    stmts: *const std.ArrayListUnmanaged(Classified),
    pkg: PackageId,
    name: []const u8,
) bool {
    for (stmts.items) |stmt| {
        switch (stmt) {
            .glob => |glob| if (glob.pkg == pkg) return true,
            .single => |single| if (single.pkg == pkg and std.mem.eql(u8, single.name.text, name)) return true,
            .alias => |alias| if (alias.pkg == pkg and std.mem.eql(u8, alias.name.text, name)) return true,
            .group => |group| {
                if (group.pkg != pkg) continue;
                const subs = switch (group.item.kind) {
                    .group => |subs| subs,
                    else => continue,
                };
                for (subs) |sub| {
                    const simple = simpleMemberName(sub) orelse continue;
                    if (std.mem.eql(u8, simple, name)) return true;
                }
            },
            .package_name => continue,
        }
    }
    return false;
}

/// 取分组子项绑定的成员名；子项自带前缀或为嵌套分组时返回 `null`。
fn simpleMemberName(item: common.ImportItem) ?[]const u8 {
    if (item.prefix.len != 0) return null;
    return switch (item.kind) {
        .single => |name| name.text,
        .alias => |alias| alias.name.text,
        .glob, .group => null,
    };
}

/// 查找目标包的第一条非重导出分组导入语句。
fn findGroupStatement(stmts: *const std.ArrayListUnmanaged(Classified), pkg: PackageId) ?common.ImportItem {
    for (stmts.items) |stmt| {
        switch (stmt) {
            .group => |group| {
                if (group.pkg != pkg) continue;
                // 重导出导入（带修饰符）改变包的公开 API，不参与合并。
                if (group.item.modifier != null) continue;
                return group.item;
            },
            else => continue,
        }
    }
    return null;
}

/// 查找到的同包单名或别名导入语句。
const NamedStatement = union(enum) {
    single: struct { item: common.ImportItem, name: common.Name },
    alias: struct { item: common.ImportItem, name: common.Name, alias: common.Name },
};

/// 查找目标包的第一条非重导出单名或别名导入语句。
fn findNamedStatement(stmts: *const std.ArrayListUnmanaged(Classified), pkg: PackageId) ?NamedStatement {
    for (stmts.items) |stmt| {
        switch (stmt) {
            .single => |single| {
                if (single.pkg != pkg or single.item.modifier != null) continue;
                return .{ .single = .{ .item = single.item, .name = single.name } };
            },
            .alias => |alias| {
                if (alias.pkg != pkg or alias.item.modifier != null) continue;
                return .{ .alias = .{
                    .item = alias.item,
                    .name = alias.name,
                    .alias = alias.alias,
                } };
            },
            else => continue,
        }
    }
    return null;
}

/// 判断目标包是否已被通配符导入。
fn hasGlobStatement(stmts: *const std.ArrayListUnmanaged(Classified), pkg: PackageId) bool {
    for (stmts.items) |stmt| {
        switch (stmt) {
            .glob => |glob| if (glob.pkg == pkg) return true,
            else => continue,
        }
    }
    return false;
}

/// 在分组导入的最后一个子项之后追加新成员。
///
/// 尾部无额外内容时插到最后一个子项之后；只存在一个尾逗号时插到逗号之后（省去重复逗号）。
/// 存在注释等其它内容时返回 `false`，调用方改用新语句形态。
///
/// 返回 `true` 表示已追加编辑，`false` 表示该分组不能安全追加。
fn appendToGroup(
    alloc: std.mem.Allocator,
    content: []const u8,
    item: common.ImportItem,
    missing: []const []const u8,
    out: *std.ArrayListUnmanaged(common.Edit),
) PlatformError!bool {
    const subs = switch (item.kind) {
        .group => |subs| subs,
        else => return false,
    };
    if (subs.len == 0) return false;
    const last = subs[subs.len - 1].range;
    const close = std.mem.lastIndexOfScalar(u8, content[item.range.start..item.range.end], '}') orelse return false;
    const close_offset: u32 = item.range.start + @as(u32, @intCast(close));

    var insert_at: u32 = last.end;
    var prefix: []const u8 = ", ";
    if (!Text.isBlankSpan(content, .{ .start = last.end, .end = close_offset })) {
        var cur = close_offset;
        while (cur > last.end and (content[cur - 1] == ' ' or content[cur - 1] == '\t')) cur -= 1;
        if (cur == last.end or content[cur - 1] != ',') return false;
        if (!Text.isBlankSpan(content, .{ .start = last.end, .end = cur - 1 })) return false;
        insert_at = cur;
        prefix = " ";
    }

    var text: std.ArrayListUnmanaged(u8) = .empty;
    errdefer text.deinit(alloc);
    try text.appendSlice(alloc, prefix);
    try text.appendSlice(alloc, missing[0]);
    for (missing[1..]) |name| {
        try text.appendSlice(alloc, ", ");
        try text.appendSlice(alloc, name);
    }
    const new_text = try text.toOwnedSlice(alloc);
    out.append(alloc, .{
        .range = .{ .start = insert_at, .end = insert_at },
        .new_text = new_text,
    }) catch |err| {
        alloc.free(new_text);
        return err;
    };
    return true;
}

/// 把单名或别名导入改写成分组导入，新成员追加到分组末尾。
fn rewriteToGroup(
    alloc: std.mem.Allocator,
    content: []const u8,
    named: NamedStatement,
    missing: []const []const u8,
    out: *std.ArrayListUnmanaged(common.Edit),
) PlatformError!void {
    const start = switch (named) {
        .single => |single| single.name.range.start,
        .alias => |alias| alias.name.range.start,
    };
    const end = switch (named) {
        .single => |single| single.name.range.end,
        .alias => |alias| alias.alias.range.end,
    };
    var text: std.ArrayListUnmanaged(u8) = .empty;
    errdefer text.deinit(alloc);
    try text.append(alloc, '{');
    try text.appendSlice(alloc, content[start..end]);
    for (missing) |name| {
        try text.appendSlice(alloc, ", ");
        try text.appendSlice(alloc, name);
    }
    try text.append(alloc, '}');
    const new_text = try text.toOwnedSlice(alloc);
    out.append(alloc, .{
        .range = .{ .start = start, .end = end },
        .new_text = new_text,
    }) catch |err| {
        alloc.free(new_text);
        return err;
    };
}

/// 把目标包的新导入语句追加到 `new_lines` 缓冲区。
fn appendNewStatement(
    db: *Database,
    gpa: std.mem.Allocator,
    new_lines: *std.ArrayListUnmanaged(u8),
    pkg: PackageId,
    missing: []const []const u8,
) PlatformError!void {
    const full_name = try db.packageFullName(gpa, pkg);
    defer gpa.free(full_name);
    try new_lines.appendSlice(gpa, "import ");
    try new_lines.appendSlice(gpa, full_name);
    try new_lines.append(gpa, '.');
    if (missing.len == 1) {
        try new_lines.appendSlice(gpa, missing[0]);
    } else {
        try new_lines.append(gpa, '{');
        for (missing, 0..) |name, i| {
            if (i > 0) try new_lines.appendSlice(gpa, ", ");
            try new_lines.appendSlice(gpa, name);
        }
        try new_lines.append(gpa, '}');
    }
    try new_lines.append(gpa, '\n');
}

/// 计算新导入语句的插入位置：最后一条顶层导入语句所在行之后、包声明行之后、文件开头。
fn importAnchor(lowered: *const frontend.LoweredFile, content: []const u8) u32 {
    if (lowered.hir_file.imports.len > 0) {
        const last = lowered.hir_file.imports[lowered.hir_file.imports.len - 1];
        return Text.lineEndAfter(content, last.range.end);
    }
    if (lowered.hir_file.package) |pkg| return Text.lineEndAfter(content, pkg.range.start);
    return 0;
}

/// 把单条顶层导入语句分类；包路径无法解析时返回 `null`。
///
/// 单名与别名导入优先按“完整路径是否为包”判定，与包构建阶段的导入消解次序一致。
fn classify(
    db: *Database,
    gpa: std.mem.Allocator,
    item: common.ImportItem,
) PlatformError!?Classified {
    const org: ?InternedId = if (item.org) |o| try db.strings.intern(o.text) else null;
    const prefix = try internSegments(db, gpa, item.prefix);
    defer gpa.free(prefix);

    switch (item.kind) {
        .group => |subs| {
            if (subs.len == 0) return null;
            const pkg = package_mod.resolveImportPackage(db, org, prefix) orelse return null;
            return .{ .group = .{ .item = item, .pkg = pkg } };
        },
        .glob => {
            const pkg = package_mod.resolveImportPackage(db, org, prefix) orelse return null;
            return .{ .glob = .{ .item = item, .pkg = pkg } };
        },
        .single => |name| return try classifyNamed(db, gpa, org, item, prefix, name, null),
        .alias => |alias| return try classifyNamed(db, gpa, org, item, prefix, alias.name, alias.alias),
    }
}

/// 分类单名与别名导入：完整路径命中包时视为包名导入，否则视为包成员导入。
fn classifyNamed(
    db: *Database,
    gpa: std.mem.Allocator,
    org: ?InternedId,
    item: common.ImportItem,
    prefix: []const InternedId,
    name: common.Name,
    alias: ?common.Name,
) PlatformError!?Classified {
    const name_id = try db.strings.intern(name.text);
    const full = try gpa.alloc(InternedId, prefix.len + 1);
    defer gpa.free(full);
    @memcpy(full[0..prefix.len], prefix);
    full[prefix.len] = name_id;
    if (package_mod.resolveImportPackage(db, org, full) != null) {
        return .{ .package_name = .{ .item = item } };
    }
    const pkg = package_mod.resolveImportPackage(db, org, prefix) orelse return null;
    if (alias) |alias_name| {
        return .{ .alias = .{ .item = item, .pkg = pkg, .name = name, .alias = alias_name } };
    }
    return .{ .single = .{ .item = item, .pkg = pkg, .name = name } };
}

/// 把包路径的各个名字驻留为 `InternedId`；返回切片分配于 `gpa`。
fn internSegments(
    db: *Database,
    gpa: std.mem.Allocator,
    names: []const common.Name,
) PlatformError![]InternedId {
    const out = try gpa.alloc(InternedId, names.len);
    errdefer gpa.free(out);
    for (names, out) |name, *slot| slot.* = try db.strings.intern(name.text);
    return out;
}

test "新语句插入到包声明之后" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const dep = try db.addWorkspaceFile("/dep/lib.cj", "package dep\npublic func helper() {}\n", .{});
    const dep_pkg = try db.packageOfFile(dep);
    const app = try db.addWorkspaceFile("/app/main.cj", "package app\n\nfunc use() {}\n", .{});

    var out: std.ArrayListUnmanaged(common.Edit) = .empty;
    defer {
        for (out.items) |edit| gpa.free(edit.new_text);
        out.deinit(gpa);
    }
    try appendImportEdits(&db, gpa, app, &.{.{ .pkg = dep_pkg, .name = "helper" }}, &out);
    try std.testing.expectEqual(@as(usize, 1), out.items.len);
    try std.testing.expectEqualStrings("import dep.helper\n", out.items[0].new_text);
    try std.testing.expectEqual(@as(u32, 12), out.items[0].range.start);
    try std.testing.expectEqual(out.items[0].range.start, out.items[0].range.end);
}

test "分组导入追加子项" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const dep = try db.addWorkspaceFile("/dep/lib.cj", "package dep\npublic func alpha() {}\n", .{});
    const dep_pkg = try db.packageOfFile(dep);
    const app = try db.addWorkspaceFile("/app/main.cj", "package app\nimport dep.{alpha}\n", .{});

    var out: std.ArrayListUnmanaged(common.Edit) = .empty;
    defer {
        for (out.items) |edit| gpa.free(edit.new_text);
        out.deinit(gpa);
    }
    try appendImportEdits(&db, gpa, app, &.{.{ .pkg = dep_pkg, .name = "helper" }}, &out);
    try std.testing.expectEqual(@as(usize, 1), out.items.len);
    try std.testing.expectEqualStrings(", helper", out.items[0].new_text);
}

test "单名导入改写为分组" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const dep = try db.addWorkspaceFile("/dep/lib.cj", "package dep\npublic func alpha() {}\n", .{});
    const dep_pkg = try db.packageOfFile(dep);
    const app = try db.addWorkspaceFile("/app/main.cj", "package app\nimport dep.alpha\n", .{});

    var out: std.ArrayListUnmanaged(common.Edit) = .empty;
    defer {
        for (out.items) |edit| gpa.free(edit.new_text);
        out.deinit(gpa);
    }
    try appendImportEdits(&db, gpa, app, &.{.{ .pkg = dep_pkg, .name = "helper" }}, &out);
    try std.testing.expectEqual(@as(usize, 1), out.items.len);
    try std.testing.expectEqualStrings("{alpha, helper}", out.items[0].new_text);
    const content = try db.fileContent(app);
    try std.testing.expectEqualStrings("alpha", content[out.items[0].range.start..out.items[0].range.end]);
}

test "别名导入改写为分组" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const dep = try db.addWorkspaceFile("/dep/lib.cj", "package dep\npublic func alpha() {}\n", .{});
    const dep_pkg = try db.packageOfFile(dep);
    const app = try db.addWorkspaceFile("/app/main.cj", "package app\nimport dep.alpha as al\n", .{});

    var out: std.ArrayListUnmanaged(common.Edit) = .empty;
    defer {
        for (out.items) |edit| gpa.free(edit.new_text);
        out.deinit(gpa);
    }
    try appendImportEdits(&db, gpa, app, &.{.{ .pkg = dep_pkg, .name = "helper" }}, &out);
    try std.testing.expectEqual(@as(usize, 1), out.items.len);
    try std.testing.expectEqualStrings("{alpha as al, helper}", out.items[0].new_text);
    const content = try db.fileContent(app);
    try std.testing.expectEqualStrings("alpha as al", content[out.items[0].range.start..out.items[0].range.end]);
}

test "通配符导入视为已满足，包名导入追加新语句" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const dep = try db.addWorkspaceFile("/dep/lib.cj", "package dep\npublic func alpha() {}\n", .{});
    const dep_pkg = try db.packageOfFile(dep);

    const glob_file = try db.addWorkspaceFile("/app/glob.cj", "package app\nimport dep.*\n", .{});
    var glob_out: std.ArrayListUnmanaged(common.Edit) = .empty;
    defer {
        for (glob_out.items) |edit| gpa.free(edit.new_text);
        glob_out.deinit(gpa);
    }
    try appendImportEdits(&db, gpa, glob_file, &.{.{ .pkg = dep_pkg, .name = "alpha" }}, &glob_out);
    try std.testing.expectEqual(@as(usize, 0), glob_out.items.len);

    const pkg_file = try db.addWorkspaceFile("/app/pkg.cj", "package app\nimport dep\n", .{});
    var pkg_out: std.ArrayListUnmanaged(common.Edit) = .empty;
    defer {
        for (pkg_out.items) |edit| gpa.free(edit.new_text);
        pkg_out.deinit(gpa);
    }
    try appendImportEdits(&db, gpa, pkg_file, &.{.{ .pkg = dep_pkg, .name = "alpha" }}, &pkg_out);
    try std.testing.expectEqual(@as(usize, 1), pkg_out.items.len);
    try std.testing.expectEqualStrings("import dep.alpha\n", pkg_out.items[0].new_text);
}

test "多个包的新语句合并为一次插入" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const dep = try db.addWorkspaceFile("/dep/lib.cj", "package dep\npublic func alpha() {}\n", .{});
    const dep_pkg = try db.packageOfFile(dep);
    const other = try db.addWorkspaceFile("/other/lib.cj", "package other\npublic func beta() {}\n", .{});
    const other_pkg = try db.packageOfFile(other);
    const app = try db.addWorkspaceFile("/app/main.cj", "package app\n", .{});

    var out: std.ArrayListUnmanaged(common.Edit) = .empty;
    defer {
        for (out.items) |edit| gpa.free(edit.new_text);
        out.deinit(gpa);
    }
    try appendImportEdits(&db, gpa, app, &.{
        .{ .pkg = dep_pkg, .name = "alpha" },
        .{ .pkg = other_pkg, .name = "beta" },
    }, &out);
    try std.testing.expectEqual(@as(usize, 1), out.items.len);
    try std.testing.expectEqualStrings("import dep.alpha\nimport other.beta\n", out.items[0].new_text);
}

test "同一包多个新名写成分组语句" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const dep = try db.addWorkspaceFile("/dep/lib.cj", "package dep\npublic func alpha() {}\npublic func beta() {}\n", .{});
    const dep_pkg = try db.packageOfFile(dep);
    const app = try db.addWorkspaceFile("/app/main.cj", "package app\n", .{});

    var out: std.ArrayListUnmanaged(common.Edit) = .empty;
    defer {
        for (out.items) |edit| gpa.free(edit.new_text);
        out.deinit(gpa);
    }
    try appendImportEdits(&db, gpa, app, &.{
        .{ .pkg = dep_pkg, .name = "alpha" },
        .{ .pkg = dep_pkg, .name = "beta" },
    }, &out);
    try std.testing.expectEqual(@as(usize, 1), out.items.len);
    try std.testing.expectEqualStrings("import dep.{alpha, beta}\n", out.items[0].new_text);
}

test "已导入的名字不再重复追加" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const dep = try db.addWorkspaceFile("/dep/lib.cj", "package dep\npublic func alpha() {}\npublic func beta() {}\n", .{});
    const dep_pkg = try db.packageOfFile(dep);
    const app = try db.addWorkspaceFile("/app/main.cj", "package app\nimport dep.{alpha, beta}\n", .{});

    var out: std.ArrayListUnmanaged(common.Edit) = .empty;
    defer {
        for (out.items) |edit| gpa.free(edit.new_text);
        out.deinit(gpa);
    }
    try appendImportEdits(&db, gpa, app, &.{
        .{ .pkg = dep_pkg, .name = "alpha" },
        .{ .pkg = dep_pkg, .name = "beta" },
    }, &out);
    try std.testing.expectEqual(@as(usize, 0), out.items.len);
}

test "分组导入一次追加多个缺失名" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const dep = try db.addWorkspaceFile("/dep/lib.cj", "package dep\npublic func alpha() {}\npublic func beta() {}\npublic func gamma() {}\n", .{});
    const dep_pkg = try db.packageOfFile(dep);
    const app = try db.addWorkspaceFile("/app/main.cj", "package app\nimport dep.{alpha}\n", .{});

    var out: std.ArrayListUnmanaged(common.Edit) = .empty;
    defer {
        for (out.items) |edit| gpa.free(edit.new_text);
        out.deinit(gpa);
    }
    try appendImportEdits(&db, gpa, app, &.{
        .{ .pkg = dep_pkg, .name = "beta" },
        .{ .pkg = dep_pkg, .name = "gamma" },
    }, &out);
    try std.testing.expectEqual(@as(usize, 1), out.items.len);
    try std.testing.expectEqualStrings(", beta, gamma", out.items[0].new_text);
}

test "尾逗号分组插到逗号之后" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const dep = try db.addWorkspaceFile("/dep/lib.cj", "package dep\npublic func alpha() {}\npublic func beta() {}\n", .{});
    const dep_pkg = try db.packageOfFile(dep);
    const app = try db.addWorkspaceFile("/app/main.cj", "package app\nimport dep.{alpha,}\n", .{});

    var out: std.ArrayListUnmanaged(common.Edit) = .empty;
    defer {
        for (out.items) |edit| gpa.free(edit.new_text);
        out.deinit(gpa);
    }
    try appendImportEdits(&db, gpa, app, &.{.{ .pkg = dep_pkg, .name = "beta" }}, &out);
    try std.testing.expectEqual(@as(usize, 1), out.items.len);
    try std.testing.expectEqualStrings(" beta", out.items[0].new_text);
    const content = try db.fileContent(app);
    try std.testing.expectEqual(@as(u8, ','), content[out.items[0].range.start - 1]);
}

test "重导出导入不参与合并" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const dep = try db.addWorkspaceFile("/dep/lib.cj", "package dep\npublic func alpha() {}\npublic func helper() {}\n", .{});
    const dep_pkg = try db.packageOfFile(dep);
    const app = try db.addWorkspaceFile("/app/main.cj", "package app\npublic import dep.alpha\n", .{});

    var out: std.ArrayListUnmanaged(common.Edit) = .empty;
    defer {
        for (out.items) |edit| gpa.free(edit.new_text);
        out.deinit(gpa);
    }
    try appendImportEdits(&db, gpa, app, &.{.{ .pkg = dep_pkg, .name = "helper" }}, &out);
    try std.testing.expectEqual(@as(usize, 1), out.items.len);
    try std.testing.expectEqualStrings("import dep.helper\n", out.items[0].new_text);
}

test "新语句锚点为最后一条导入所在行之后" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const dep = try db.addWorkspaceFile("/dep/lib.cj", "package dep\npublic func alpha() {}\npublic func helper() {}\n", .{});
    const dep_pkg = try db.packageOfFile(dep);
    const app = try db.addWorkspaceFile("/app/main.cj", "package app\nimport dep\nfunc f() {}\n", .{});

    var out: std.ArrayListUnmanaged(common.Edit) = .empty;
    defer {
        for (out.items) |edit| gpa.free(edit.new_text);
        out.deinit(gpa);
    }
    try appendImportEdits(&db, gpa, app, &.{.{ .pkg = dep_pkg, .name = "helper" }}, &out);
    try std.testing.expectEqual(@as(usize, 1), out.items.len);
    const content = try db.fileContent(app);
    try std.testing.expectEqualStrings("package app\nimport dep\n", content[0..out.items[0].range.start]);
    try std.testing.expectEqualStrings("import dep.helper\n", out.items[0].new_text);
}
