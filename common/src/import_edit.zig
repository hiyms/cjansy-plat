// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 顶层导入表与嵌套下标路径驱动的无状态删除编辑，供 `lint` 修复与 `analysis/src/fix` 共用。

const std = @import("std");
const edit_mod = @import("source/Edit.zig");
const text_util = @import("source/Text.zig");
const hir_mod = @import("hir.zig");

const Edit = edit_mod.Edit;
const TextRange = edit_mod.TextRange;
const ImportItem = hir_mod.ImportItem;

/// 嵌套分组的最大层数；更深的导入结构不参与删除修复。
pub const max_group_depth: usize = 8;

/// 判断字节是否为水平空白（空格、制表、换页符）。
const isHorizontalSpace = text_util.isHorizontalSpace;

/// 返回包含 `offset` 的行首偏移，即 `offset` 之前最近换行符之后。
const lineStartOf = text_util.lineStartOf;

/// 返回包含 `offset` 的行尾偏移，越过行尾换行符；没有换行符时返回内容长度。
const lineEndAfter = text_util.lineEndAfter;

/// 判断区间内是否全为水平空白；区间越界返回 `false`。
const isBlankSpan = text_util.isBlankSpan;

/// 判断区间是否相等。
inline fn rangeEqual(a: TextRange, b: TextRange) bool {
    return a.start == b.start and a.end == b.end;
}

/// 判断外层区间是否完整包含内层区间。
inline fn rangeContains(outer: TextRange, inner: TextRange) bool {
    return outer.start <= inner.start and inner.end <= outer.end;
}

/// 计算顶层导入语句的删除区间；行首或行尾存在其它内容时退化为只删除语句本身。
fn statementDeletionRange(content: []const u8, range: TextRange) ?TextRange {
    if (range.start > range.end or range.end > content.len) return null;
    const line_start = lineStartOf(content, range.start);
    const line_end = lineEndAfter(content, range.end);
    var tail_end = line_end;
    if (tail_end > range.end and content[tail_end - 1] == '\n') tail_end -= 1;
    if (tail_end > range.end and content[tail_end - 1] == '\r') tail_end -= 1;
    if (!isBlankSpan(content, .{ .start = line_start, .end = range.start })) return range;
    if (!isBlankSpan(content, .{ .start = range.end, .end = tail_end })) return range;
    return .{ .start = line_start, .end = line_end };
}

/// 计算一条顶层导入按路径删除时的区间；空路径或无有效下标返回 `null`。
///
/// 指针内存约定：`imports` 与 `path` 仅作只读借用；返回的区间借用自 `content` 坐标。
fn deletionRangeByPath(
    content: []const u8,
    imports: []const ImportItem,
    path: []const usize,
) ?TextRange {
    if (path.len == 0 or imports.len == 0) return null;
    const top_index = path[0];
    if (top_index >= imports.len) return null;

    const ChainEntry = struct {
        siblings: []const ImportItem,
        index: usize,
    };
    var chain: [max_group_depth]ChainEntry = undefined;
    var item = imports[top_index];
    const nested = path[1..];
    if (nested.len > max_group_depth) return null;

    for (nested, 0..) |child_index, level| {
        const subs = switch (item.kind) {
            .group => |items| items,
            else => return null,
        };
        if (child_index >= subs.len) return null;
        chain[level] = .{ .siblings = subs, .index = child_index };
        item = subs[child_index];
    }

    var level = nested.len;
    while (level > 0) {
        level -= 1;
        const entry = chain[level];
        if (entry.siblings.len <= 1) continue;
        const sub = entry.siblings[entry.index];
        if (entry.index + 1 < entry.siblings.len) {
            const next = entry.siblings[entry.index + 1];
            if (sub.range.start > next.range.start) return null;
            return .{ .start = sub.range.start, .end = next.range.start };
        }
        if (entry.index == 0) return null;
        const prev = entry.siblings[entry.index - 1];
        if (prev.range.end > sub.range.end) return null;
        return .{ .start = prev.range.end, .end = sub.range.end };
    }
    return statementDeletionRange(content, imports[top_index].range);
}

/// 在顶层导入表中按嵌套下标路径删除目标导入项并返回空文本编辑。
///
/// `path` 至少包含一项：第一项是顶层导入表下标，其余项逐层给出分组成员表下标；
/// `path` 为空、找不到目标或路径越界返回 `null`。命中项是某层唯一成员时逐层向上退化，
/// 退化到顶层语句时按整行规则删除。返回的 `new_text` 为空切片字面量，调用方需要独立所有
/// 内存时自行复制为空切片。
pub fn deleteImportByPath(
    content: []const u8,
    imports: []const ImportItem,
    path: []const usize,
) ?Edit {
    const range = deletionRangeByPath(content, imports, path) orelse return null;
    return .{ .range = range, .new_text = "" };
}

/// 递归查找与目标区间完全相等的导入项，命中时把路径写入 `path_buf`。
fn findExactImport(
    items: []const ImportItem,
    range: TextRange,
    path_buf: *[max_group_depth + 1]usize,
    depth: usize,
) ?usize {
    if (depth >= path_buf.len) return null;
    for (items, 0..) |item, i| {
        path_buf[depth] = i;
        if (rangeEqual(item.range, range)) return depth + 1;
        const subs = switch (item.kind) {
            .group => |group_items| group_items,
            else => continue,
        };
        if (findExactImport(subs, range, path_buf, depth + 1)) |found| return found;
    }
    return null;
}

/// 返回导入项引入的绑定名区间；分组与通配符导入不引入单一绑定名，返回 `null`。
fn bindingNameRange(item: ImportItem) ?TextRange {
    return switch (item.kind) {
        .single => |name| name.range,
        .alias => |alias| alias.alias.range,
        .glob, .group => null,
    };
}

/// 判断两个半开区间是否相交。
fn rangesIntersect(a: TextRange, b: TextRange) bool {
    return a.start < b.end and b.start < a.end;
}

/// 递归查找完整包含目标区间且绑定名区间与目标相交的最深导入项，命中时把路径写入 `path_buf`。
fn findContainingImport(
    items: []const ImportItem,
    range: TextRange,
    path_buf: *[max_group_depth + 1]usize,
    depth: usize,
) ?usize {
    if (depth >= path_buf.len) return null;
    for (items, 0..) |item, i| {
        if (!rangeContains(item.range, range)) continue;
        switch (item.kind) {
            .group => |group_items| {
                path_buf[depth] = i;
                if (findContainingImport(group_items, range, path_buf, depth + 1)) |found| return found;
            },
            else => {
                const name_range = bindingNameRange(item) orelse continue;
                if (!rangesIntersect(name_range, range)) continue;
                path_buf[depth] = i;
                return depth + 1;
            },
        }
    }
    return null;
}

/// 按诊断区间在顶层导入表中定位并生成删除编辑；无匹配区间返回 `null`。
///
/// 先匹配区间完全相等的导入项或分组成员，再退到包含该区间且绑定名区间与目标相交的最深导入项，
/// 因此既接受 `ImportItem.range` 也接受别名或具名绑定名区间。返回的 `new_text` 为空切片字面量。
pub fn deleteImportAtRange(
    content: []const u8,
    imports: []const ImportItem,
    range: TextRange,
) ?Edit {
    if (range.start > range.end) return null;
    var path_buf: [max_group_depth + 1]usize = undefined;
    if (findExactImport(imports, range, &path_buf, 0)) |depth| {
        return deleteImportByPath(content, imports, path_buf[0..depth]);
    }
    if (findContainingImport(imports, range, &path_buf, 0)) |depth| {
        return deleteImportByPath(content, imports, path_buf[0..depth]);
    }
    return null;
}

/// 构造测试用简单单名导入项；名字文本借用自调用方静态字符串。
fn testImportItem(source: []const u8, needle: []const u8) ImportItem {
    const start: u32 = @intCast(std.mem.indexOf(u8, source, needle).?);
    const end: u32 = start + @as(u32, @intCast(needle.len));
    return .{
        .prefix = &.{},
        .kind = .{ .single = .{ .text = needle, .is_raw = false, .range = .{ .start = start, .end = end } } },
        .range = .{ .start = start, .end = end },
    };
}

test "deleteImportByPath 删除顶层整行与分组子项" {
    const content = "import a.b\nimport dep.{ok, missing}\n";
    const first = testImportItem(content, "import a.b");
    const second = testImportItem(content, "import dep.{ok, missing}");
    const sub_ok = ImportItem{
        .prefix = &.{},
        .kind = .{ .single = .{ .text = "ok", .is_raw = false, .range = .{ .start = 23, .end = 25 } } },
        .range = .{ .start = 23, .end = 25 },
    };
    const sub_missing = ImportItem{
        .prefix = &.{},
        .kind = .{ .single = .{ .text = "missing", .is_raw = false, .range = .{ .start = 27, .end = 34 } } },
        .range = .{ .start = 27, .end = 34 },
    };
    const group_item = ImportItem{
        .prefix = &.{},
        .kind = .{ .group = &.{ sub_ok, sub_missing } },
        .range = second.range,
    };
    const imports = [_]ImportItem{ first, group_item };

    const top_edit = deleteImportByPath(content, &imports, &.{0}).?;
    try std.testing.expectEqualStrings("import a.b\n", content[top_edit.range.start..top_edit.range.end]);
    try std.testing.expectEqual(@as(usize, 0), top_edit.new_text.len);

    const last_edit = deleteImportByPath(content, &imports, &.{ 1, 1 }).?;
    try std.testing.expectEqualStrings(", missing", content[last_edit.range.start..last_edit.range.end]);
    const first_edit = deleteImportByPath(content, &imports, &.{ 1, 0 }).?;
    try std.testing.expectEqualStrings("ok, ", content[first_edit.range.start..first_edit.range.end]);
    try std.testing.expect(deleteImportByPath(content, &imports, &.{ 1, 2 }) == null);
    try std.testing.expect(deleteImportByPath(content, &imports, &.{2}) == null);
    try std.testing.expect(deleteImportByPath(content, &imports, &.{}) == null);
}

test "deleteImportByPath 在嵌套分组唯一成员时向上退化并删除整行" {
    const content = "import dep.{only}\nfunc f() {}\n";
    const sub = ImportItem{
        .prefix = &.{},
        .kind = .{ .single = .{ .text = "only", .is_raw = false, .range = .{ .start = 12, .end = 16 } } },
        .range = .{ .start = 12, .end = 16 },
    };
    const top = ImportItem{
        .prefix = &.{},
        .kind = .{ .group = &.{sub} },
        .range = .{ .start = 0, .end = 18 },
    };
    const imports = [_]ImportItem{top};
    const edit = deleteImportByPath(content, &imports, &.{ 0, 0 }).?;
    try std.testing.expectEqualStrings("import dep.{only}\n", content[edit.range.start..edit.range.end]);

    const inner = ImportItem{
        .prefix = &.{},
        .kind = .{ .group = &.{sub} },
        .range = .{ .start = 12, .end = 18 },
    };
    const outer_sub = ImportItem{
        .prefix = &.{},
        .kind = .{ .group = &.{inner} },
        .range = .{ .start = 12, .end = 18 },
    };
    const nested_content = "import dep.{{only}}\n";
    const nested_top = ImportItem{
        .prefix = &.{},
        .kind = .{ .group = &.{outer_sub} },
        .range = .{ .start = 0, .end = nested_content.len },
    };
    const nested_imports = [_]ImportItem{nested_top};
    const nested_edit = deleteImportByPath(nested_content, &nested_imports, &.{ 0, 0, 0 }).?;
    try std.testing.expectEqualStrings("import dep.{{only}}\n", nested_content[nested_edit.range.start..nested_edit.range.end]);
}

test "deleteImportAtRange 匹配精确项区间与绑定名包含区间" {
    const content = "package app\nimport p1.foo\nimport dep.{ok, missing}\n";
    const top1_start: u32 = @intCast(std.mem.indexOf(u8, content, "import p1.foo").?);
    const top1_end = top1_start + @as(u32, @intCast("import p1.foo".len));
    const top1_single = ImportItem{
        .prefix = &.{},
        .kind = .{ .single = .{ .text = "foo", .is_raw = false, .range = .{ .start = top1_end - 3, .end = top1_end } } },
        .range = .{ .start = top1_start, .end = top1_end },
    };
    const group_start: u32 = @intCast(std.mem.indexOf(u8, content, "import dep.{ok, missing}").?);
    const ok_start: u32 = @intCast(std.mem.indexOf(u8, content, "ok,").?);
    const missing_start: u32 = @intCast(std.mem.indexOf(u8, content, "missing}").?);
    const sub_ok = ImportItem{
        .prefix = &.{},
        .kind = .{ .single = .{ .text = "ok", .is_raw = false, .range = .{ .start = ok_start, .end = ok_start + 2 } } },
        .range = .{ .start = ok_start, .end = ok_start + 2 },
    };
    const sub_missing = ImportItem{
        .prefix = &.{},
        .kind = .{ .single = .{ .text = "missing", .is_raw = false, .range = .{ .start = missing_start, .end = missing_start + 7 } } },
        .range = .{ .start = missing_start, .end = missing_start + 7 },
    };
    const group = ImportItem{
        .prefix = &.{},
        .kind = .{ .group = &.{ sub_ok, sub_missing } },
        .range = .{ .start = group_start, .end = missing_start + 8 },
    };
    const imports = [_]ImportItem{ top1_single, group };

    const binding_edit = deleteImportAtRange(content, &imports, .{ .start = top1_end - 3, .end = top1_end }).?;
    try std.testing.expectEqualStrings("import p1.foo\n", content[binding_edit.range.start..binding_edit.range.end]);

    const missing_start_u: u32 = missing_start;
    const sub_edit = deleteImportAtRange(content, &imports, .{ .start = missing_start_u, .end = missing_start_u + 7 }).?;
    try std.testing.expectEqualStrings(", missing", content[sub_edit.range.start..sub_edit.range.end]);

    try std.testing.expect(deleteImportAtRange(content, &imports, .{ .start = 0, .end = 1 }) == null);
    try std.testing.expect(deleteImportAtRange(content, &imports, .{ .start = 4, .end = 2 }) == null);
    try std.testing.expect(deleteImportAtRange(content, &imports, .{ .start = top1_start, .end = top1_start + 6 }) == null);
}

test "deleteImportAtRange 包含回退要求目标与别名绑定名相交" {
    const content = "package app\nimport p1.foo as pn\n";
    const start: u32 = @intCast(std.mem.indexOf(u8, content, "import p1.foo as pn").?);
    const end = start + @as(u32, @intCast("import p1.foo as pn".len));
    const pn_start = start + @as(u32, @intCast("import p1.foo as ".len));
    const top = ImportItem{
        .prefix = &.{},
        .kind = .{ .alias = .{
            .name = .{ .text = "foo", .is_raw = false, .range = .{ .start = start + 10, .end = start + 13 } },
            .alias = .{ .text = "pn", .is_raw = false, .range = .{ .start = pn_start, .end = pn_start + 2 } },
        } },
        .range = .{ .start = start, .end = end },
    };
    const imports = [_]ImportItem{top};

    const alias_edit = deleteImportAtRange(content, &imports, .{ .start = pn_start, .end = pn_start + 2 }).?;
    try std.testing.expectEqualStrings("import p1.foo as pn\n", content[alias_edit.range.start..alias_edit.range.end]);
    try std.testing.expect(deleteImportAtRange(content, &imports, .{ .start = start + 7, .end = start + 9 }) == null);
}
