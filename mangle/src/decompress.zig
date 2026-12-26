// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 符号名字解压缩：把 `Y<序号编码>` 引用还原为它指向的名字片段。

const std = @import("std");
const consts = @import("consts.zig");
const number = @import("number.zig");
const symbol_parse = @import("symbol_parse.zig");

/// 解压缩可能产生的错误。
pub const Error = std.mem.Allocator.Error || error{InvalidManglingNumber};

/// 内部解压缩入口的返回值，显式标记切片所有权。
///
/// 指针内存约定：`owned` 为假时 `slice` 借用输入，调用方不得释放；`owned` 为真时
/// `slice` 由传入的 `alloc` 分配，调用方可用 `deinit` 释放。
pub const InResult = struct {
    /// 解压缩结果；所有权由 `owned` 标记。
    slice: []const u8,
    /// 为真表示 `slice` 由 `alloc` 分配。
    owned: bool,

    /// 释放拥有所有权的切片；借用结果不做任何操作。
    ///
    /// 指针内存约定：`alloc` 必须与生成该结果时为同一分配器；只释放 `owned` 为真的切片。
    pub fn deinit(self: InResult, alloc: std.mem.Allocator) void {
        if (self.owned) alloc.free(self.slice);
    }
};

/// 已登记的名字片段。
const Pos = struct {
    start: usize,
    len: usize,
};

/// 一次替换的起止位置。
const Span = struct {
    start: usize,
    end: usize,
};

/// 一次引用替换的结果。
const Update = struct {
    change: usize,
    idx: usize,
};

/// 解压缩一个符号。
///
/// 指针内存约定：返回值由 `gpa` 分配，调用方负责释放。
pub fn decompress(gpa: std.mem.Allocator, mangled: []const u8) Error![]const u8 {
    const result = try decompressIn(gpa, mangled, false);
    if (result.owned) return result.slice;
    return gpa.dupe(u8, result.slice);
}

/// 用内部 `alloc` 解压缩一个符号，返回带所有权标记的结果。
///
/// 指针内存约定：没有压缩引用、无法识别声明前缀或 `is_type` 为真时返回 `owned = false` 的
/// **借用**结果（`slice` 指向 `mangled`）；需要解压缩时 `owned = true`，`slice` 由 `alloc`
/// 分配，内部临时缓冲由实现自行释放，调用方只需通过 `InResult.deinit` 释放拥有所有权的切片。
pub fn decompressIn(alloc: std.mem.Allocator, mangled: []const u8, is_type: bool) Error!InResult {
    // 解析过程会反复重写临时文本，统一放在内部 arena 中，结束时一并释放。
    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    var state = Decompressor{ .alloc = arena.allocator(), .mangled_name = mangled };
    const result = try state.run(is_type);
    if (!state.result_owned) return .{ .slice = result, .owned = false };
    return .{ .slice = try alloc.dupe(u8, result), .owned = true };
}

/// 解压缩状态。
const Decompressor = struct {
    alloc: std.mem.Allocator,
    is_record: bool = false,
    mangled_name: []const u8,
    current_index: usize = 0,
    decompressed: std.ArrayListUnmanaged(u8) = .empty,
    tree_id_map: std.ArrayListUnmanaged(Pos) = .empty,
    /// 结果是否由 `alloc` 分配；为假表示结果借用输入符号。
    result_owned: bool = false,

    /// 执行一次完整解压缩。
    fn run(self: *Decompressor, is_type: bool) Error![]const u8 {
        if (!symbol_parse.isCompressed(self.mangled_name) or self.mangled_name.len == 0) return self.mangled_name;
        var pid: usize = 0;
        if (self.mangled_name[0] == consts.at_prefix[0]) pid += 1;
        const rest = self.mangled_name[pid..];
        if (rest.len == 0 or is_type) return self.mangled_name;
        if (!isSamePrefix(rest, consts.cangjie_prefix, 0)) return self.mangled_name;
        pid += consts.special_name_len;
        if (pid < self.mangled_name.len and self.mangled_name[pid] == 'V') pid += 1;
        const nested = self.mangled_name[pid..];
        if (symbol_parse.isGlobalEncode(nested)) return self.mangled_name;

        if (symbol_parse.isDefaultParamFuncEncode(nested)) {
            pid += consts.special_name_len;
            self.current_index = try self.tryParsePath(nested[consts.special_name_len..]);
            if (symbol_parse.isCompressed(self.decompressed.items)) try self.spanningFuncDeclTree();
            return try self.withPrefix(pid);
        }
        if (nested.len != 0 and nested[0] == consts.nested_prefix[0]) {
            pid += 1;
            self.current_index = try self.tryParsePath(nested[1..]);
            const rest_text = if (self.current_index >= self.decompressed.items.len)
                ""
            else
                self.decompressed.items[self.current_index..];
            if (!symbol_parse.isCompressed(rest_text)) return try self.withPrefix(pid);
            if (symbol_parse.isVarDeclEncode(rest_text)) {
                try self.spanningVarDeclTree();
            } else {
                try self.spanningFuncDeclTree();
            }
            return try self.withPrefix(pid);
        }
        return self.mangled_name;
    }

    /// 拼接原始前缀与当前解压缩结果。
    fn withPrefix(self: *Decompressor, pid: usize) Error![]const u8 {
        self.result_owned = true;
        if (pid == 0) return self.decompressed.items;
        var out = try self.alloc.alloc(u8, pid + self.decompressed.items.len);
        @memcpy(out[0..pid], self.mangled_name[0..pid]);
        @memcpy(out[pid..], self.decompressed.items);
        return out;
    }

    /// 生成变量声明的解压缩结果。
    fn spanningVarDeclTree(self: *Decompressor) Error!void {
        self.is_record = true;
        defer self.is_record = false;
        var idx = self.current_index;
        const change = (try self.replaceCompressedRefs(&self.decompressed, idx, true)).change;
        const text = self.decompressed.items;
        if (text.len != 0 and idx < text.len and std.ascii.isDigit(text[idx])) {
            idx = symbol_parse.forwardNamePlain(text, idx);
            if (idx != self.current_index and change == 0) {
                _ = try self.treeIdMapPushBack(text, .{ .start = self.current_index, .len = idx - self.current_index });
            }
        }
    }

    /// 生成函数声明的解压缩结果。
    fn spanningFuncDeclTree(self: *Decompressor) Error!void {
        var idx = self.current_index;
        if (self.decompressed.items.len == 0 or
            (idx < self.decompressed.items.len and self.decompressed.items[idx] == consts.lambda_prefix[0]))
        {
            return;
        }
        self.is_record = true;
        defer self.is_record = false;
        var text = self.decompressed.items;
        var change = (try self.replaceCompressedRefs(&self.decompressed, idx, true)).change;
        text = self.decompressed.items;
        if (idx < text.len and (std.ascii.isDigit(text[idx]) or
            symbol_parse.isOperatorName(text, idx) or symbol_parse.isPropName(text, idx)))
        {
            idx = symbol_parse.forwardNamePlain(text, idx);
            if (idx != self.current_index and change == 0) {
                _ = try self.treeIdMapPushBack(
                    text,
                    .{ .start = self.current_index, .len = text.len - self.current_index },
                );
                _ = try self.treeIdMapPushBack(text, .{ .start = self.current_index, .len = idx - self.current_index });
            }
        }
        change = (try self.replaceCompressedRefs(&self.decompressed, idx, true)).change;
        text = self.decompressed.items;
        if (idx < text.len and text[idx] == consts.count_prefix[0]) {
            const next = symbol_parse.forwardNumber(text, idx + 1);
            if (next != idx + 1 and change == 0) {
                _ = try self.treeIdMapPushBack(text, .{ .start = idx, .len = next - idx });
                idx = next;
            }
        }
        if (idx < text.len and text[idx] == consts.generic_prefix[0]) {
            var cnt: usize = 0;
            const next = try self.forwardTypes(&self.decompressed, &cnt, idx + 1);
            if (next != idx + 1) idx = next;
        }
        text = self.decompressed.items;
        if (idx < text.len and text[idx] == consts.func_param_type_prefix[0]) {
            var cnt: usize = 0;
            const next = try self.forwardTypes(&self.decompressed, &cnt, idx + 1);
            if (next != idx + 1) idx = next;
        }
    }

    /// 解析路径并解压缩，返回路径解析结束的位置。
    fn tryParsePath(self: *Decompressor, mangled: []const u8) Error!usize {
        self.is_record = true;
        defer self.is_record = false;
        var text: std.ArrayListUnmanaged(u8) = .empty;
        try text.appendSlice(self.alloc, mangled);
        var idx: usize = 0;
        while (idx < text.items.len) {
            const ch = text.items[idx];
            var next = idx;
            const change = (try self.replaceCompressedRefs(&text, next, true)).change;
            var copy: std.ArrayListUnmanaged(u8) = .empty;
            try copy.appendSlice(self.alloc, text.items);
            const pushed = try self.treeIdMapPushBack(text.items, .{ .start = idx, .len = 0 });
            var count: usize = if (pushed) 1 else 0;
            const entity_id = if (self.tree_id_map.items.len == 0) 0 else self.tree_id_map.items.len - 1;

            if (ch == consts.anonymous_variable_prefix[0]) {
                next = symbol_parse.forwardNumber(text.items, idx + 1);
                if (next != idx + 1) {
                    try self.treeIdMapAssign(&text, &copy, entity_id, &count, .{ .start = idx, .end = next });
                }
                if (next == idx + 1 or change > 0) next = idx;
            } else if (std.ascii.isDigit(ch) or symbol_parse.isOperatorName(text.items, idx) or
                symbol_parse.isPropName(text.items, idx))
            {
                next = try self.tryNamePrefixPath(&text, &copy, idx, entity_id, &count, change);
            } else if (ch == consts.extend_prefix[0]) {
                next = try self.tryExtendPath(&text, &copy, idx, entity_id, &count);
            } else if (ch == consts.lambda_prefix[0]) {
                next = try self.tryLambdaPath(&text, &copy, idx, entity_id, &count, change);
            } else if (symbol_parse.isStdPkgName(text.items, idx)) {
                next = try self.forwardPackageName(&text, &count, idx);
                if (next != idx or change == 0) {
                    try self.treeIdMapAssign(&text, &copy, entity_id, &count, .{ .start = idx, .end = next });
                }
            }

            if (next != idx) {
                idx = next;
            } else {
                self.treeIdMapPop(&count, 0);
                break;
            }
        }
        self.decompressed = text;
        return idx;
    }

    /// 解析名字前缀路径。
    fn tryNamePrefixPath(
        self: *Decompressor,
        text: *std.ArrayListUnmanaged(u8),
        copy: *std.ArrayListUnmanaged(u8),
        idx: usize,
        entity_id: usize,
        count: *usize,
        change_in: usize,
    ) Error!usize {
        var change = change_in;
        var id_flag: usize = 0;
        var next = symbol_parse.forwardNamePlain(text.items, idx);
        const name_idx = next;
        if (next < text.items.len and text.items[next] == consts.count_prefix[0]) {
            id_flag = next;
            next = symbol_parse.forwardNumber(text.items, next + 1);
        }
        if (next != idx and change == 0) {
            if (try self.treeIdMapPushBack(text.items, .{ .start = idx, .len = next - idx })) count.* += 1;
        }
        if (next < text.items.len) {
            id_flag = next;
            change = (try self.replaceCompressedRefs(text, id_flag, true)).change;
            next = id_flag;
            if (next >= text.items.len) {
                // 畸形引用替换可能缩短文本，回退到名字结束位置由外层继续解析。
                next = name_idx;
            }
            const current = if (next < text.items.len) text.items[next] else 0;
            if (current == consts.file_id_prefix[0]) {
                next = symbol_parse.forwardFileNameNumber(text.items, name_idx + 1);
                try self.treeIdMapAssign(text, copy, entity_id, count, .{ .start = idx, .end = next });
                if (next != id_flag + 1 and change == 0) {
                    if (try self.treeIdMapPushBack(text.items, .{ .start = id_flag, .len = next - id_flag })) count.* += 1;
                }
                if (next == name_idx + 1) next = name_idx;
            } else if (current == consts.generic_prefix[0]) {
                next = try self.tryGenericPrefixPath(text, copy, idx, entity_id, count, next);
            } else if (current == consts.func_param_type_prefix[0]) {
                next = try self.forwardTypes(text, count, name_idx + 1);
                if (next < text.items.len and text.items[next] == consts.suffix[0]) {
                    next += 1;
                    try self.treeIdMapAssign(text, copy, entity_id, count, .{ .start = idx, .end = next });
                } else if (next == text.items.len) {
                    try self.treeIdMapAssign(text, copy, entity_id, count, .{ .start = idx, .end = next });
                } else {
                    next = idx;
                }
            } else {
                next = name_idx;
            }
        }
        if (next == name_idx) {
            if (entity_id < self.tree_id_map.items.len) {
                self.tree_id_map.items[entity_id].len = name_idx - idx;
            }
            self.treeIdMapPop(count, 1);
        }
        return next;
    }

    /// 解析泛型前缀路径。
    fn tryGenericPrefixPath(
        self: *Decompressor,
        text: *std.ArrayListUnmanaged(u8),
        copy: *std.ArrayListUnmanaged(u8),
        idx: usize,
        entity_id: usize,
        count: *usize,
        start: usize,
    ) Error!usize {
        var next = try self.forwardTypes(text, count, start + 1);
        if (next < text.items.len and text.items[next] == consts.suffix[0]) {
            next += 1;
            try self.treeIdMapAssign(text, copy, entity_id, count, .{ .start = idx, .end = next });
        } else if (next < text.items.len and text.items[next] == consts.func_param_type_prefix[0]) {
            next = try self.forwardTypes(text, count, next + 1);
            if (next < text.items.len and text.items[next] == consts.suffix[0]) {
                next += 1;
                try self.treeIdMapAssign(text, copy, entity_id, count, .{ .start = idx, .end = next });
            } else if (next == text.items.len) {
                try self.treeIdMapAssign(text, copy, entity_id, count, .{ .start = idx, .end = next });
            } else {
                next = idx;
            }
        } else {
            next = idx;
        }
        return next;
    }

    /// 解析 lambda 路径。
    fn tryLambdaPath(
        self: *Decompressor,
        text: *std.ArrayListUnmanaged(u8),
        copy: *std.ArrayListUnmanaged(u8),
        idx: usize,
        entity_id: usize,
        count: *usize,
        change: usize,
    ) Error!usize {
        var next = symbol_parse.forwardNumber(text.items, idx + 1);
        if (next + 1 == text.items.len and next < text.items.len and text.items[next] == consts.suffix[0]) {
            next = idx;
        } else {
            next = if (next == idx + 1) idx else next;
            if (next != idx or change > 0) {
                try self.treeIdMapAssign(text, copy, entity_id, count, .{ .start = idx, .end = next });
            }
        }
        return next;
    }

    /// 解析扩展路径。
    fn tryExtendPath(
        self: *Decompressor,
        text: *std.ArrayListUnmanaged(u8),
        copy: *std.ArrayListUnmanaged(u8),
        idx: usize,
        entity_id: usize,
        count: *usize,
    ) Error!usize {
        var next = try self.forwardType(text, count, idx + 1);
        var change = (try self.replaceCompressedRefs(text, next, true)).change;
        const ty_id = next;
        if (next < text.items.len and text.items[next] == consts.file_id_prefix[0]) {
            const fid = next;
            next = symbol_parse.forwardFileNameNumber(text.items, fid + 1);
            if (next != fid + 1 and change == 0) {
                if (try self.treeIdMapPushBack(text.items, .{ .start = fid, .len = next - fid })) count.* += 1;
            }
            change = (try self.replaceCompressedRefs(text, next, true)).change;
            if (next < text.items.len and text.items[next] == consts.count_prefix[0]) {
                const lid = next;
                next = symbol_parse.forwardNumber(text.items, next + 1);
                try self.treeIdMapAssign(text, copy, entity_id, count, .{ .start = idx, .end = next });
                if (next != lid + 1 and change == 0) {
                    if (try self.treeIdMapPushBack(text.items, .{ .start = lid, .len = next - lid })) count.* += 1;
                }
            } else {
                next = idx;
            }
        } else {
            next = ty_id;
        }
        return next;
    }

    /// 把 `Y<序号>` 引用替换为它登记的名字片段，返回替换次数与新位置。
    ///
    /// `only_consecutive` 为真时只替换从 `start` 开始连续出现的引用并返回新位置；
    /// 为假时扫描替换 `start` 到文本末尾的所有引用。
    fn replaceCompressedRefs(
        self: *Decompressor,
        text: *std.ArrayListUnmanaged(u8),
        start: usize,
        only_consecutive: bool,
    ) Error!Update {
        var change: usize = 0;
        var idx = start;
        while (idx < text.items.len and self.tree_id_map.items.len != 0) {
            if (text.items[idx] == consts.compressed_prefix[0] and idx + 1 < text.items.len) {
                const cur_idx = symbol_parse.forwardNumber(text.items, idx + 1);
                if (cur_idx == idx + 1) {
                    if (only_consecutive) break;
                    idx += 1;
                    continue;
                }
                const digits = text.items[idx + 1 .. cur_idx];
                const map_idx = try getNumber(digits);
                if (map_idx >= self.tree_id_map.items.len) break;
                const mapped = self.tree_id_map.items[map_idx];
                if (mapped.len == 0) {
                    if (only_consecutive) break;
                    idx += 1;
                    continue;
                }
                const inserted = try self.substitute(text, idx, cur_idx, mapped);
                if (inserted == 0) {
                    // 旧偏移失效、内容重叠或与原文相同的畸形引用保持原样，避免破坏文本或死循环。
                    if (only_consecutive) break;
                    idx += 1;
                    continue;
                }
                change += 1;
                idx += inserted;
                continue;
            }
            if (only_consecutive) break;
            idx += 1;
        }
        return .{ .change = change, .idx = idx };
    }

    /// 把 `text[start..end)` 替换为登记片段，先把片段复制到临时缓冲以避免与列表缓冲区别名。
    ///
    /// 返回实际插入的字节数；偏移失效、源片段为空、与替换区间重叠或内容与原文相同时返回 0 且不修改文本。
    /// 替换后会同步修正 `tree_id_map` 中受影响片段的偏移。
    fn substitute(self: *Decompressor, text: *std.ArrayListUnmanaged(u8), start: usize, end: usize, mapped: Pos) Error!usize {
        if (end <= start or end > text.items.len or mapped.start >= text.items.len) return 0;
        const mapped_end = mapped.start + mapped.len;
        if (mapped.start < end and mapped_end > start) return 0;
        const source = sliceAt(text.items, mapped.start, mapped.len);
        if (source.len == 0) return 0;
        if (std.mem.eql(u8, source, text.items[start..end])) return 0;
        const copy = try self.alloc.alloc(u8, source.len);
        defer self.alloc.free(copy);
        @memcpy(copy, source);
        try text.replaceRange(self.alloc, start, end - start, copy);
        self.shiftTreeIdMap(start, end, copy.len);
        return copy.len;
    }

    /// 在 `text[start..end)` 被替换为 `inserted` 字节后修正 `tree_id_map` 的偏移。
    ///
    /// 位于替换区间之后的登记项按长度差平移；落在区间内或跨越区间的畸形登记项收缩为无效片段，
    /// 避免后续引用读取到混合片段或越界位置。
    fn shiftTreeIdMap(self: *Decompressor, start: usize, end: usize, inserted: usize) void {
        const removed = end - start;
        for (self.tree_id_map.items) |*entry| {
            if (entry.start >= end) {
                entry.start = entry.start - removed + inserted;
            } else if (entry.start >= start) {
                entry.start = start;
                entry.len = 0;
            } else if (entry.len != 0 and entry.start + entry.len > start) {
                entry.len = start - entry.start;
            }
        }
    }

    /// 弹出 `from` 到 `to` 之间的登记项。
    fn treeIdMapPop(self: *Decompressor, from: *usize, to: usize) void {
        while (from.* > to) {
            _ = self.tree_id_map.pop();
            from.* -= 1;
        }
    }

    /// 登记一个名字片段，重复片段不再登记。
    fn treeIdMapPushBack(self: *Decompressor, text: []const u8, pos: Pos) Error!bool {
        if (pos.len == 0) {
            try self.tree_id_map.append(self.alloc, pos);
            return true;
        }
        if (self.hasDuplicate(text, pos, null)) return false;
        try self.tree_id_map.append(self.alloc, pos);
        return true;
    }

    /// 判断片段是否与已登记片段重复；`skip_index` 指定需要忽略的登记项。
    fn hasDuplicate(self: *Decompressor, text: []const u8, pos: Pos, skip_index: ?usize) bool {
        const current = sliceAt(text, pos.start, pos.len);
        if (current.len == 0) return false;
        for (self.tree_id_map.items, 0..) |*entry, index| {
            if (skip_index) |skip| {
                if (index == skip) continue;
            }
            const existing = sliceAt(text, entry.start, entry.len);
            if (existing.len == 0) continue;
            if (std.mem.eql(u8, existing, current)) return true;
        }
        return false;
    }

    /// 更新登记项长度，出现重复时删除该登记项并回退到 `copy` 保存的文本。
    fn treeIdMapAssign(
        self: *Decompressor,
        text: *std.ArrayListUnmanaged(u8),
        copy: *std.ArrayListUnmanaged(u8),
        map_id: usize,
        count: *usize,
        span: Span,
    ) Error!void {
        if (map_id >= self.tree_id_map.items.len) return;
        self.tree_id_map.items[map_id].len = span.end - span.start;
        if (self.hasDuplicate(text.items, self.tree_id_map.items[map_id], map_id)) {
            _ = self.tree_id_map.orderedRemove(map_id);
            _ = try self.replaceCompressedRefs(copy, span.start, false);
            count.* -= 1;
            text.clearRetainingCapacity();
            try text.appendSlice(self.alloc, copy.items);
        }
    }

    /// 解析一个类型。
    fn forwardType(self: *Decompressor, text: *std.ArrayListUnmanaged(u8), count: *usize, start: usize) Error!usize {
        if (start >= text.items.len) return start;
        const ch = text.items[start];
        var next = start;
        const cur_count = count.*;
        var copy: std.ArrayListUnmanaged(u8) = .empty;
        try copy.appendSlice(self.alloc, text.items);
        const map_id = self.tree_id_map.items.len;
        if (self.is_record) {
            if (try self.treeIdMapPushBack(text.items, .{ .start = start, .len = 0 })) count.* += 1;
        }
        switch (ch) {
            'C', 'R', 'N' => next = try self.forwardClassType(text, count, start),
            'F' => {
                if (start + 1 < text.items.len and
                    (text.items[start + 1] == '0' or text.items[start + 1] == 'C'))
                {
                    next = try self.forwardFunctionType(text, count, start);
                }
            },
            'T' => next = try self.forwardTupleType(text, count, start),
            'P' => next = try self.forwardCPointer(text, count, start),
            'A', 'V' => next = try self.forwardArrayType(text, count, start),
            'k' => {
                next = start + 1;
                if (self.is_record) self.treeIdMapPop(count, cur_count);
                return next;
            },
            'G' => {
                const parsed = symbol_parse.forwardNumber(text.items, start + 1);
                next = if (parsed != start + 1) parsed else start;
            },
            'Y' => {
                const parsed = symbol_parse.forwardNumber(text.items, start + 1);
                next = parsed;
                var updated = Update{ .change = 0, .idx = parsed };
                if (parsed != start) updated = try self.replaceCompressedRefs(text, start, true);
                if (self.is_record) self.treeIdMapPop(count, cur_count);
                return if (updated.change == 0) start else updated.idx;
            },
            else => {
                if (symbol_parse.isPrimitiveType(ch)) {
                    next = symbol_parse.forwardPrimitiveType(text.items, start);
                    if (self.is_record) self.treeIdMapPop(count, cur_count);
                    return next;
                }
            },
        }
        if (self.is_record and next != start) {
            try self.treeIdMapAssign(text, &copy, map_id, count, .{ .start = start, .end = next });
        } else if (self.is_record and next == start) {
            self.treeIdMapPop(count, cur_count);
        }
        return next;
    }

    /// 解析连续多个类型。
    fn forwardTypes(self: *Decompressor, text: *std.ArrayListUnmanaged(u8), count: *usize, start: usize) Error!usize {
        var idx = start;
        while (idx < text.items.len and text.items[idx] != consts.suffix[0]) {
            const next = try self.forwardType(text, count, idx);
            if (next == idx) return next;
            idx = next;
        }
        return idx;
    }

    /// 解析用户定义类型。
    fn forwardClassType(self: *Decompressor, text: *std.ArrayListUnmanaged(u8), count: *usize, start: usize) Error!usize {
        const cur_count = count.*;
        if (!(start + consts.special_name_len < text.items.len and
            (text.items[start] == 'C' or text.items[start] == 'R' or text.items[start] == 'N') and
            text.items[start + 1] == consts.nested_prefix[0]))
        {
            return start;
        }
        var idx = start + consts.special_name_len;
        _ = try self.replaceCompressedRefs(text, idx, true);
        idx = try self.forwardPackageName(text, count, idx);
        const fid = idx;
        _ = try self.replaceCompressedRefs(text, fid, true);
        idx = symbol_parse.forwardNamePlain(text.items, fid);
        if (self.is_record and idx != fid) {
            if (try self.treeIdMapPushBack(text.items, .{ .start = fid, .len = idx - fid })) count.* += 1;
        }
        if (idx < text.items.len and text.items[idx] == consts.generic_prefix[0]) {
            const generic_idx = try self.forwardGenericTypes(text, count, idx);
            if (idx != generic_idx) return generic_idx;
        } else if (idx < text.items.len and text.items[idx] == consts.suffix[0]) {
            return idx + 1;
        }
        if (self.is_record) self.treeIdMapPop(count, cur_count);
        return start;
    }

    /// 解析函数类型。
    fn forwardFunctionType(self: *Decompressor, text: *std.ArrayListUnmanaged(u8), count: *usize, start: usize) Error!usize {
        const cur_count = count.*;
        var idx = try self.forwardType(text, count, start + consts.special_name_len);
        idx = try self.forwardTypes(text, count, idx);
        if (idx < text.items.len and text.items[idx] == consts.suffix[0]) return idx + 1;
        if (self.is_record) self.treeIdMapPop(count, cur_count);
        return start;
    }

    /// 解析元组类型。
    fn forwardTupleType(self: *Decompressor, text: *std.ArrayListUnmanaged(u8), count: *usize, start: usize) Error!usize {
        const idx = symbol_parse.forwardNumber(text.items, start + 1);
        if (idx == start + 1 or idx >= text.items.len or start + 1 >= text.items.len) return start;
        const cur_count = count.*;
        var remaining = try getNumber(text.items[start + 1 .. idx]);
        var end = idx;
        while (end < text.items.len and text.items[end] != consts.suffix[0] and remaining != 0) {
            const element = try self.forwardType(text, count, end);
            if (element == end) break;
            end = element;
            remaining -= 1;
        }
        if (idx != end and end < text.items.len and text.items[end] == consts.suffix[0]) return end + 1;
        if (self.is_record) self.treeIdMapPop(count, cur_count);
        return start;
    }

    /// 解析指针类型。
    fn forwardCPointer(self: *Decompressor, text: *std.ArrayListUnmanaged(u8), count: *usize, start: usize) Error!usize {
        return self.forwardType(text, count, start + 1);
    }

    /// 解析原始数组与变长数组类型。
    fn forwardArrayType(self: *Decompressor, text: *std.ArrayListUnmanaged(u8), count: *usize, start: usize) Error!usize {
        const cur_count = count.*;
        var idx = start + 1;
        if (idx < text.items.len) {
            idx = symbol_parse.forwardNumber(text.items, idx);
            if (idx < text.items.len) {
                const end = try self.forwardType(text, count, idx);
                if (end != idx) return end;
            }
        }
        if (self.is_record) self.treeIdMapPop(count, cur_count);
        return start;
    }

    /// 解析类型实参列表。
    fn forwardGenericTypes(self: *Decompressor, text: *std.ArrayListUnmanaged(u8), count: *usize, start: usize) Error!usize {
        const cur_count = count.*;
        const idx = try self.forwardTypes(text, count, start + 1);
        if (idx < text.items.len and text.items[idx] == consts.suffix[0]) return idx + 1;
        if (self.is_record) self.treeIdMapPop(count, cur_count);
        return start;
    }

    /// 解析包名。
    fn forwardPackageName(self: *Decompressor, text: *std.ArrayListUnmanaged(u8), count: *usize, start: usize) Error!usize {
        var idx = start;
        if (symbol_parse.isStdPkgName(text.items, idx)) {
            idx += consts.special_name_len;
        } else {
            idx = symbol_parse.forwardNamePlain(text.items, start);
        }
        if (self.is_record and idx != start) {
            if (try self.treeIdMapPushBack(text.items, .{ .start = start, .len = idx - start })) count.* += 1;
        }
        if (idx < text.items.len and text.items[idx] == consts.file_id_prefix[0]) {
            const fid = symbol_parse.forwardFileNameNumber(text.items, idx + 1);
            if (self.is_record and fid != idx + 1) {
                if (try self.treeIdMapPushBack(text.items, .{ .start = idx, .len = fid - idx })) count.* += 1;
            }
            idx = fid;
        }
        return idx;
    }
};

/// 取 `text[start..start+len]`，越界时截断。
fn sliceAt(text: []const u8, start: usize, len: usize) []const u8 {
    if (start >= text.len) return "";
    const end = @min(text.len, start + len);
    return text[start..end];
}

/// 解析带结尾 `_` 的 base62 数字编码。
fn getNumber(encoded: []const u8) Error!usize {
    return number.decodeManglingNumberEncoded(encoded) orelse error.InvalidManglingNumber;
}

/// 判断两段文本在 `idx` 开始的两个字符上是否相同。
fn isSamePrefix(first: []const u8, second: []const u8, idx: usize) bool {
    for (idx..idx + consts.special_name_len) |i| {
        if (i < first.len and i < second.len and first[i] != second[i]) return false;
    }
    return true;
}

test "解压缩还原被压缩的引用" {
    const gpa = std.testing.allocator;
    const decompressed = try decompress(gpa, "_CN5helloY0_Hv");
    defer gpa.free(decompressed);
    try std.testing.expectEqualStrings("_CN5hello5helloHv", decompressed);
}

test "没有压缩引用时原样返回" {
    const gpa = std.testing.allocator;
    const decompressed = try decompress(gpa, "_CN1a3fooHv");
    defer gpa.free(decompressed);
    try std.testing.expectEqualStrings("_CN1a3fooHv", decompressed);
}

test "展开结果超出当前容量时输出仍然正确" {
    const gpa = std.testing.allocator;
    for ([_]usize{ 1, 2, 16, 200 }) |count| {
        var raw: std.ArrayListUnmanaged(u8) = .empty;
        defer raw.deinit(gpa);
        try raw.appendSlice(gpa, "_CN1a3fooH");
        for (0..count) |_| try raw.appendSlice(gpa, "CN1a8abcdefghE");

        const compressed = try @import("compress.zig").compress(gpa, raw.items);
        defer gpa.free(compressed);
        const restored = try decompress(gpa, compressed);
        defer gpa.free(restored);
        try std.testing.expectEqualStrings(raw.items, restored);
    }
}

test "变量声明判定识别压缩引用前缀" {
    try std.testing.expect(symbol_parse.isVarDeclEncode("Y_E"));
    try std.testing.expect(symbol_parse.isVarDeclEncode("Y0_E"));
    try std.testing.expect(!symbol_parse.isVarDeclEncode("Y_H"));
    try std.testing.expect(symbol_parse.isVarDeclEncode("3fooK_E"));
}

test "无法按声明解析时保留完整原符号" {
    const gpa = std.testing.allocator;
    const input = "_C5helloY0_Hv";
    const result = try decompress(gpa, input);
    defer gpa.free(result);
    try std.testing.expectEqualStrings(input, result);
}

test "decompressIn 返回带所有权标记的结果且 is_type 借用输入" {
    const gpa = std.testing.allocator;
    const compressed = try @import("compress.zig").compress(gpa, "_CN1a3fooHCN1a5AlphaECN1a5AlphaECN1a5AlphaEE");
    defer gpa.free(compressed);
    const restored = try decompressIn(gpa, compressed, false);
    defer restored.deinit(gpa);
    try std.testing.expect(restored.owned);
    try std.testing.expectEqualStrings("_CN1a3fooHCN1a5AlphaECN1a5AlphaECN1a5AlphaEE", restored.slice);

    const borrowed = try decompressIn(gpa, compressed, true);
    try std.testing.expect(!borrowed.owned);
    try std.testing.expectEqual(compressed.len, borrowed.slice.len);
    try std.testing.expectEqual(compressed.ptr, borrowed.slice.ptr);
}

test "畸形 Y 引用替换缩短文本后仍按边界访问" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var state = Decompressor{ .alloc = alloc, .mangled_name = "" };
    // 登记项偏移已越界，替换时源片段为空，不应删除原引用或越界访问 `text.items[next]`。
    try state.tree_id_map.append(alloc, .{ .start = 100, .len = 3 });

    var text: std.ArrayListUnmanaged(u8) = .empty;
    defer text.deinit(alloc);
    // `Y_` 引用 0 号登记项；该登记项偏移已越界，源片段为空。
    try text.appendSlice(alloc, "1aY_");
    var copy: std.ArrayListUnmanaged(u8) = .empty;
    defer copy.deinit(alloc);
    try copy.appendSlice(alloc, text.items);
    var count: usize = 0;
    const next = try state.tryNamePrefixPath(&text, &copy, 0, 0, &count, 0);
    try std.testing.expectEqual(@as(usize, 2), next);
    try std.testing.expectEqualStrings("1aY_", text.items);
}

test "替换缩短文本后同步平移后续已登记片段偏移" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    var state = Decompressor{ .alloc = alloc, .mangled_name = "" };
    try state.tree_id_map.append(alloc, .{ .start = 0, .len = 2 });
    try state.tree_id_map.append(alloc, .{ .start = 5, .len = 2 });

    var text: std.ArrayListUnmanaged(u8) = .empty;
    defer text.deinit(alloc);
    // `Y0_` 引用 1 号登记项（原指向 `cd`）；第一次替换缩短文本后其偏移应随之左移。
    try text.appendSlice(alloc, "abY0_cdY0_");
    const first = try state.replaceCompressedRefs(&text, 2, true);
    try std.testing.expectEqual(@as(usize, 1), first.change);
    try std.testing.expectEqual(@as(usize, 4), state.tree_id_map.items[1].start);

    const second = try state.replaceCompressedRefs(&text, 6, true);
    try std.testing.expectEqual(@as(usize, 1), second.change);
    try std.testing.expectEqualStrings("abcdcdcd", text.items);
}
