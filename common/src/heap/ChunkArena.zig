// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 分块内存池（`ChunkArena`）：只支持整体回收的分配器，块容量有上限地增长。

const std = @import("std");

/// 分块内存池。
///
/// 分配按块推进：当前块的剩余空间不足时开一块新块。小请求的块容量从 `min_first_chunk_bytes` 起
/// 逐个翻倍，达到 `chunk_step_bytes` 后不再增长；单次请求超过步长时独占一块，只额外多拿有限余量，
/// 且不挤占小请求正在用的块。`std.heap.ArenaAllocator` 让块容量随累计用量持续倍增，
/// 每块尾部的空余会累加到文件尺寸量级（实测占 arena 容量的三成以上），这里把单个文件的总空余
/// 限制在步长量级。
///
/// 单个分配表现为一次 bump，`free` 与 `resize` 只在目标恰为最近一次分配时原地生效（缩小总能成功），
/// 与 `std.heap.ArenaAllocator` 的约定一致：`ArrayList` 之类的追加型容器可以把最近一次
/// 分配原地扩大，不必另开缓冲区。
///
/// 非线程安全：同一实例只能由一个线程访问，使用方需要多线程时由使用方各自持有实例。
pub const ChunkArena = struct {
    child_allocator: std.mem.Allocator,
    /// 最早分配的块；`reset(.retain_capacity)` 之后从这里重新开始分配。
    head: ?*Chunk = null,
    /// 最新分配的块。
    tail: ?*Chunk = null,
    /// 当前正在增长的块。
    cur: ?*Chunk = null,
    /// 最近一次小请求块的数据区容量，用于从 `min_first_chunk_bytes` 倍增长到步长后固定。
    last_capacity: usize = 0,
    /// 最近一次分配所在的块，供 `resize` 与 `free` 判定能否原地处理。
    ///
    /// 独立于 `cur`：大请求独占的块不会成为小请求的 bumper。
    last: ?*Chunk = null,

    /// 小请求块的最小初始容量；首个块从这里开始按倍增长到 `chunk_step_bytes` 后固定。
    pub const min_first_chunk_bytes: usize = 4 * 1024;
    /// 单块数据区的固定步长；不大于它的请求共用同一块。
    pub const chunk_step_bytes: usize = 16 * 1024;
    /// 大于步长的请求额外获得的余量上限，用于容纳 `ArrayList` 类似的原地扩容。
    pub const request_headroom_bytes: usize = 1024 * 1024;
    /// 数据区起始地址至少具备的对齐字节数。
    const min_data_alignment_bytes: usize = 16;

    /// 整体回收时保留哪些块。
    pub const ResetMode = union(enum) {
        /// 释放全部块，容量归零。
        free_all,
        /// 保留全部块，把分配游标移回最早的块。
        retain_capacity,
    };

    /// 单个块：块头与紧随其后的数据区在同一次分配中获得。
    const Chunk = struct {
        /// 链表中后一块。
        next: ?*Chunk = null,
        /// 整块分配的字节数，含块头与对齐余量。
        total: usize,
        /// 数据区相对块地址的偏移。
        data_offset: usize,
        /// 数据区容量。
        capacity: usize,
        /// 数据区已分配字节数。
        used: usize = 0,
        /// 整块分配时使用的对齐；释放时必须使用同一个值。
        alloc_alignment: std.mem.Alignment,
    };

    /// 以 `gpa` 为底层分配器创建空池；创建时不做任何分配。
    pub fn init(gpa: std.mem.Allocator) ChunkArena {
        return .{ .child_allocator = gpa };
    }

    /// 释放全部块。
    pub fn deinit(self: *ChunkArena) void {
        var it = self.head;
        while (it) |chunk| {
            const next = chunk.next;
            self.freeChunk(chunk);
            it = next;
        }
        self.* = undefined;
    }

    /// 返回以本池为后端的分配器句柄。
    ///
    /// 返回的分配器持有指向本结构的指针：本结构被移动之后旧句柄失效，需要重新取得。
    pub fn allocator(self: *ChunkArena) std.mem.Allocator {
        return .{
            .ptr = self,
            .vtable = &.{
                .alloc = alloc,
                .resize = resize,
                .remap = remap,
                .free = free,
            },
        };
    }

    /// 整体回收。
    ///
    /// `free_all` 之后容量归零；`retain_capacity` 之后全部块保留，块的已用字节清零，
    /// 后续分配从最早的块重新开始，已在池中的数据全部失效。返回是否还持有可用容量。
    pub fn reset(self: *ChunkArena, mode: ResetMode) bool {
        switch (mode) {
            .free_all => {
                var it = self.head;
                while (it) |chunk| {
                    const next = chunk.next;
                    self.freeChunk(chunk);
                    it = next;
                }
                self.head = null;
                self.tail = null;
                self.cur = null;
                self.last = null;
                self.last_capacity = 0;
                return true;
            },
            .retain_capacity => {
                var it = self.head;
                while (it) |chunk| : (it = chunk.next) chunk.used = 0;
                self.cur = self.head;
                self.last = null;
                return self.head != null;
            },
        }
    }

    /// 全部块的数据区容量之和（不含块头与对齐余量）。
    pub fn queryCapacity(self: *const ChunkArena) usize {
        var total: usize = 0;
        var it = self.head;
        while (it) |chunk| : (it = chunk.next) total += chunk.capacity;
        return total;
    }

    /// 全部块中已分配给调用方的字节数。
    pub fn queryUsage(self: *const ChunkArena) usize {
        var total: usize = 0;
        var it = self.head;
        while (it) |chunk| : (it = chunk.next) total += chunk.used;
        return total;
    }

    /// 释放单块内存。
    fn freeChunk(self: *ChunkArena, chunk: *Chunk) void {
        const ptr: [*]u8 = @ptrCast(chunk);
        self.child_allocator.rawFree(ptr[0..chunk.total], chunk.alloc_alignment, @returnAddress());
    }

    /// 数据区起始地址。
    inline fn dataAddress(chunk: *const Chunk) usize {
        return @intFromPtr(chunk) + chunk.data_offset;
    }

    /// 在块内按 `align_bytes` 对齐地分配 `n` 字节；空间不足返回 `null`。
    inline fn tryAllocIn(chunk: *Chunk, n: usize, align_bytes: usize) ?[*]u8 {
        const data_addr = dataAddress(chunk);
        const start = std.mem.alignForward(usize, data_addr + chunk.used, align_bytes);
        const end = start + n;
        if (end > data_addr + chunk.capacity) return null;
        chunk.used = end - data_addr;
        return @ptrFromInt(start);
    }

    /// 计算小请求块的数据区容量。
    ///
    /// 块尺寸不随文件规模无限倍增：首个块从小尺寸开始，逐个翻倍到 `chunk_step_bytes` 后固定，
    /// 于是单文件的总空余只取决于步长。`std.heap.ArenaAllocator` 让块尺寸随累计用量持续倍增，
    /// 每块尾部空余会累加到文件尺寸量级（实测占 arena 容量的三成以上）。
    fn nextSmallCapacity(self: *const ChunkArena, n: usize) usize {
        const grown = if (self.last_capacity == 0) min_first_chunk_bytes else self.last_capacity *| 2;
        return @min(chunk_step_bytes, @max(grown, n));
    }

    /// 追加一个数据区容量恰为 `capacity` 的新块；失败返回 `null`。
    fn newChunk(self: *ChunkArena, capacity: usize, align_bytes: usize, ret_addr: usize) ?*Chunk {
        std.debug.assert(capacity > 0);
        const data_alignment = @max(align_bytes, min_data_alignment_bytes);
        const data_offset = std.mem.alignForward(usize, @sizeOf(Chunk), data_alignment);
        const total = data_offset + capacity;
        const alloc_alignment = std.mem.Alignment.fromByteUnits(data_alignment);
        const raw = self.child_allocator.rawAlloc(total, alloc_alignment, ret_addr) orelse return null;
        const chunk: *Chunk = @ptrCast(@alignCast(raw));
        chunk.* = .{
            .total = total,
            .data_offset = data_offset,
            .capacity = capacity,
            .alloc_alignment = alloc_alignment,
        };
        if (self.tail) |tail| tail.next = chunk else self.head = chunk;
        self.tail = chunk;
        return chunk;
    }

    /// 分配 `n` 字节并把起始地址对齐到 `alignment`；失败返回 `null`。
    ///
    /// 超过步长的请求独占一块，当前 bump 块（`cur`）保持不动：否则一次大数组分配会把
    /// 半满的步长块直接弃用，空余随大分配个数累加。
    fn alloc(ctx: *anyopaque, n: usize, alignment: std.mem.Alignment, ret_addr: usize) ?[*]u8 {
        const self: *ChunkArena = @ptrCast(@alignCast(ctx));
        std.debug.assert(n > 0);
        const align_bytes = @max(alignment.toByteUnits(), min_data_alignment_bytes);
        const is_large = n > chunk_step_bytes or align_bytes > min_data_alignment_bytes;

        if (!is_large) {
            if (self.cur) |chunk| {
                if (tryAllocIn(chunk, n, align_bytes)) |ptr| {
                    self.last = chunk;
                    return ptr;
                }
            }

            // 当前块放不下：先找后续块，`reset(.retain_capacity)` 之后游标回到最早的块，
            // 后续块里可能仍有足够空间，跳过它们会让保留的容量白白闲置。
            var it = if (self.cur) |chunk| chunk.next else self.head;
            while (it) |chunk| : (it = chunk.next) {
                if (tryAllocIn(chunk, n, align_bytes)) |ptr| {
                    self.cur = chunk;
                    self.last = chunk;
                    return ptr;
                }
            }

            const chunk = self.newChunk(self.nextSmallCapacity(n), align_bytes, ret_addr) orelse return null;
            self.last_capacity = chunk.capacity;
            self.cur = chunk;
            self.last = chunk;
            return tryAllocIn(chunk, n, align_bytes).?;
        }

        // 大请求独占一块，不影响小请求的块尺寸与游标
        const capacity = n +| @min(n, request_headroom_bytes);
        const chunk = self.newChunk(capacity, align_bytes, ret_addr) orelse return null;
        self.last = chunk;
        return tryAllocIn(chunk, n, align_bytes).?;
    }

    /// 原地调整最近一次分配的长度；缩小总能成功（不一定回退游标），扩大要求目标恰为最后一次分配。
    fn resize(
        ctx: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        ret_addr: usize,
    ) bool {
        const self: *ChunkArena = @ptrCast(@alignCast(ctx));
        _ = ret_addr;
        std.debug.assert(memory.len > 0);
        if (new_len == 0) {
            free(ctx, memory, alignment, @returnAddress());
            return true;
        }

        const mem_addr = @intFromPtr(memory.ptr);
        const mem_end = mem_addr + memory.len;
        if (new_len <= memory.len) {
            // 缩小语义上总能成功，避免调用方另分配一份更小的缓冲；
            // 只有目标恰为最后一次分配时才真的把游标退回，其他情况数据留在原处。
            if (self.last) |chunk| {
                if (dataAddress(chunk) + chunk.used == mem_end) chunk.used -= memory.len - new_len;
            }
            return true;
        }

        const chunk = self.last orelse return false;
        const data_addr = dataAddress(chunk);
        if (data_addr + chunk.used != mem_end) return false;

        const align_bytes = @max(alignment.toByteUnits(), min_data_alignment_bytes);
        if (!std.mem.isAligned(mem_addr, align_bytes)) return false;
        const new_end = mem_addr + new_len;
        if (new_end > data_addr + chunk.capacity) return false;
        chunk.used = new_end - data_addr;
        return true;
    }

    /// 原地重映射；无法原地完成时返回 `null`，由调用方另分配并复制。
    fn remap(
        ctx: *anyopaque,
        memory: []u8,
        alignment: std.mem.Alignment,
        new_len: usize,
        ret_addr: usize,
    ) ?[*]u8 {
        return if (resize(ctx, memory, alignment, new_len, ret_addr)) memory.ptr else null;
    }

    /// 释放单个分配：仅当目标恰为最近一次分配时回退游标，其余情况不产生效果。
    fn free(ctx: *anyopaque, memory: []u8, alignment: std.mem.Alignment, ret_addr: usize) void {
        _ = alignment;
        _ = ret_addr;
        const self: *ChunkArena = @ptrCast(@alignCast(ctx));
        std.debug.assert(memory.len > 0);
        const chunk = self.last orelse return;
        if (dataAddress(chunk) + chunk.used != @intFromPtr(memory.ptr) + memory.len) return;
        chunk.used -= memory.len;
    }
};

test "ChunkArena 分配、对齐与小请求复用同一块" {
    var arena = ChunkArena.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const first = try a.alloc(u8, 3);
    first[0] = 'a';
    try std.testing.expectEqual(@as(usize, 1), countChunks(&arena));
    try std.testing.expectEqual(@as(usize, 3), arena.queryUsage());

    const aligned = try a.alignedAlloc(u64, .@"32", 4);
    try std.testing.expect(@intFromPtr(aligned.ptr) % 32 == 0);
    // 对齐要求超过步长块的对齐时独占一块，不挤占小请求的 bumper
    try std.testing.expectEqual(@as(usize, 2), countChunks(&arena));
    try std.testing.expect(arena.queryUsage() >= 3 + 32);
    try std.testing.expect(arena.queryCapacity() >= arena.queryUsage());
}

test "ChunkArena 单次大请求独占一块并保留有限余量" {
    var arena = ChunkArena.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const big_len = ChunkArena.chunk_step_bytes * 100;
    const big = try a.alloc(u8, big_len);
    big[big_len - 1] = 7;
    try std.testing.expectEqual(@as(usize, 1), countChunks(&arena));
    try std.testing.expect(arena.queryCapacity() >= big_len);
    try std.testing.expect(arena.queryCapacity() <= big_len + ChunkArena.request_headroom_bytes);
}

test "ChunkArena 大请求不弃用半满的步长块" {
    var arena = ChunkArena.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    _ = try a.alloc(u64, 1);
    const small_chunk = arena.cur.?;
    // 大请求独占一块
    _ = try a.alloc(u8, ChunkArena.chunk_step_bytes * 4);
    try std.testing.expectEqual(@as(usize, 2), countChunks(&arena));
    // 大请求不劫持小请求的 bumper，后续小请求继续填原来那一块
    _ = try a.alloc(u64, 1);
    try std.testing.expect(arena.cur.? == small_chunk);
    try std.testing.expectEqual(@as(usize, 2), countChunks(&arena));
}

test "ChunkArena 保留容量重置后可复用且容量不增长" {
    var arena = ChunkArena.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var i: usize = 0;
    while (i < 5000) : (i += 1) _ = try a.alloc(u64, 1);
    const capacity_before = arena.queryCapacity();
    try std.testing.expect(capacity_before > 0);

    try std.testing.expect(arena.reset(.retain_capacity));
    try std.testing.expectEqual(@as(usize, 0), arena.queryUsage());
    try std.testing.expectEqual(capacity_before, arena.queryCapacity());

    i = 0;
    while (i < 5000) : (i += 1) _ = try a.alloc(u64, 1);
    try std.testing.expectEqual(capacity_before, arena.queryCapacity());

    try std.testing.expect(arena.reset(.free_all));
    try std.testing.expectEqual(@as(usize, 0), arena.queryCapacity());
    try std.testing.expect(!arena.reset(.retain_capacity));
}

test "ChunkArena 最近一次分配可原地扩容与回退" {
    var arena = ChunkArena.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var list: std.ArrayListUnmanaged(u8) = .empty;
    defer list.deinit(a);
    try list.appendSlice(a, "hello");
    const capacity = arena.queryCapacity();
    // 追加到块容量之内不应开新块
    try list.appendNTimes(a, 'x', 64);
    try std.testing.expectEqual(capacity, arena.queryCapacity());
    try std.testing.expectEqualStrings("hello", list.items[0..5]);

    // 非最近一次分配的扩容请求必须失败，由调用方另分配
    const other = try a.alloc(u8, 8);
    try std.testing.expect(!a.resize(list.items, list.items.len + 128));

    // 最近一次分配缩小后游标回退，再分配不改变容量
    const used_before = arena.queryUsage();
    try std.testing.expect(a.resize(other, 4));
    try std.testing.expectEqual(used_before - 4, arena.queryUsage());
}

test "ChunkArena 跨块分配与块间空余不回退" {
    var arena = ChunkArena.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    var i: usize = 0;
    const request = ChunkArena.chunk_step_bytes * 4;
    while (i < 64) : (i += 1) {
        // 每轮请求大于步长，块不按前一块倍增
        _ = try a.alloc(u8, request);
    }
    const usage = arena.queryUsage();
    const capacity = arena.queryCapacity();
    try std.testing.expectEqual(@as(usize, 64 * request), usage);
    // 块尺寸只比请求大一个有限余量，不会因逐次倍增而明显超出总用量
    try std.testing.expect(capacity >= usage);
    try std.testing.expect(capacity <= usage * 2);
    try std.testing.expectEqual(@as(usize, 64), countChunks(&arena));
}

/// 统计池内块数（仅用于测试断言）。
fn countChunks(arena: *const ChunkArena) usize {
    var count: usize = 0;
    var it = arena.head;
    while (it) |chunk| : (it = chunk.next) count += 1;
    return count;
}
