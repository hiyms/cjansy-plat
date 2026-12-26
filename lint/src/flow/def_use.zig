// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 局部与包级定义使用集合：收集局部符号、读取候选、常量折叠/不可达过滤与未使用判定辅助。

const std = @import("std");
const common = @import("common");
const frontend = @import("frontend");
const analysis = @import("analysis");
const cfg_mod = @import("cfg.zig");
const const_domain_mod = @import("const_domain.zig");
const side_effect_mod = @import("side_effect.zig");

const LocalSymId = analysis.LocalSymId;
const LocalSymbol = analysis.LocalSymbol;
const ReferenceKind = analysis.ReferenceKind;
const TextRange = common.TextRange;

/// 局部符号在源程序中的声明形态。
pub const LocalKind = enum(u8) {
    param,
    binding,
    pattern_binding,
    resource,
    catch_binding,
    for_binding,
    local_func,
    other,
};

/// 使用记录的分类。
pub const UseKind = enum(u8) {
    read,
    write,
    read_write,
    call,
    decl,
};

/// 单个使用位置。
pub const UseSite = struct {
    range: TextRange,
    kind: UseKind,
};

/// 单个局部定义的完整使用事实。
pub const LocalFacts = struct {
    symbol: LocalSymbol,
    id: LocalSymId,
    name: []const u8,
    decl_range: TextRange,
    name_range: TextRange,
    kind: LocalKind,
    is_mut: bool,
    is_const: bool,
    is_param: bool,
    is_block_head_binding: bool,
    is_exempt: bool,
    uses: []const UseSite,
    effective_read_count: u32,

    /// 判断该局部是否为未使用变量候选：非豁免名称且有效读取数为 0。
    pub fn isUnused(self: *const LocalFacts) bool {
        return !self.is_exempt and self.effective_read_count == 0;
    }
};

/// 单个顶层声明项的局部定义使用集合。
pub const DefUse = struct {
    file: common.FileId,
    item: common.ItemId,
    locals: []const LocalFacts,
};

/// 将引用种类映射为使用分类；声明与导入/命名标签不视为使用。
fn useKindOf(kind: ReferenceKind) ?UseKind {
    return switch (kind) {
        .decl => .decl,
        .read => .read,
        .write => .write,
        .read_write => .read_write,
        .call => .call,
        .type_ref => .read,
        .import_ref, .named_arg => null,
    };
}

/// 查找包含给定字节位置的最内层基本块；未找到返回 `null`。
fn findBlockAt(cfg: *const cfg_mod.Cfg, offset: u32) ?*const cfg_mod.Block {
    var best: ?*const cfg_mod.Block = null;
    for (cfg.blocks) |*block| {
        if (offset < block.range.start or offset > block.range.end) continue;
        if (best) |current| {
            if (block.range.len() < current.range.len()) best = block;
        } else {
            best = block;
        }
    }
    return best;
}

/// 判断位置是否位于 cjc DCE 口径不可达的基本块内。
fn isInUnreachableBlock(
    cfg: ?*const cfg_mod.Cfg,
    _: ?*const const_domain_mod.ConstDomainState,
    offset: u32,
) bool {
    const cfg_ptr = cfg orelse return false;
    return !cfg_ptr.dceReachableAt(offset);
}

/// 按名称与 HIR 节点推断局部符号的声明形态。
fn localKindOf(
    db: *analysis.Database,
    rd: *const analysis.FileResolveData,
    item: common.ItemId,
    lowered_item: frontend.LoweredItem,
    local: LocalSymbol,
) LocalKind {
    if (lowered_item.node(local.decl_key.hir)) |node| {
        switch (node) {
            .param => return .param,
            .resource => return .resource,
            .item => |it| if (it.* == .func) return .local_func,
            .pattern => {
                if (local.scope_idx < rd.scopes.len) {
                    const scope = rd.scopes[local.scope_idx];
                    switch (scope.kind) {
                        .catch_or_handle_clause => return .catch_binding,
                        .for_in_body => return .for_binding,
                        .match_case => return .pattern_binding,
                        else => {},
                    }
                }
                if (local.kind == .param) return .param;
                return .pattern_binding;
            },
            else => {},
        }
    }
    _ = db;
    _ = item;
    return switch (local.kind) {
        .param => .param,
        .func_ => .local_func,
        else => .binding,
    };
}

/// 判断局部名是否属于规则豁免集合。
fn isExemptName(name: []const u8) bool {
    return name.len == 0 or std.mem.eql(u8, name, "_") or std.mem.startsWith(u8, name, "__");
}

/// 把引用分类映射为使用位置，并过滤掉不可达块中的引用。
fn classifyUse(
    kind: ReferenceKind,
    range: TextRange,
    cfg: ?*const cfg_mod.Cfg,
    domain: ?*const const_domain_mod.ConstDomainState,
) ?UseSite {
    const mapped = useKindOf(kind) orelse return null;
    if (isInUnreachableBlock(cfg, domain, range.start)) return null;
    return .{ .range = range, .kind = mapped };
}

/// 判断给定引用区间是否为丢弃值位置直接读取的路径表达式。
fn isDiscardedPathRead(
    range: TextRange,
    side_effects: ?[]const side_effect_mod.SideEffectFact,
) bool {
    const facts = side_effects orelse return false;
    for (facts) |fact| {
        if (fact.result_used) continue;
        if (fact.expr.* != .path) continue;
        if (fact.range.start == range.start and fact.range.end == range.end) return true;
    }
    return false;
}

/// 使用位置排序比较函数：按起点、终点与种类排序。
fn useSiteLessThan(_: void, a: UseSite, b: UseSite) bool {
    if (a.range.start != b.range.start) return a.range.start < b.range.start;
    if (a.range.end != b.range.end) return a.range.end < b.range.end;
    return @backingInt(a.kind) < @backingInt(b.kind);
}

/// 判断区间是否位于给定区间列表中的任一区间内。
fn rangeInRanges(range: TextRange, ranges: []const TextRange) bool {
    for (ranges) |outer| {
        if (range.start >= outer.start and range.end <= outer.end) return true;
    }
    return false;
}

/// 收集普通赋值右侧必然发散时不被求值的直接下标基表达式区间（赋值右侧先求值）。
fn collectSkippedAssignBaseRanges(
    alloc: std.mem.Allocator,
    db: *analysis.Database,
    tc: *const analysis.ItemTypeckData,
    lowered_item: frontend.LoweredItem,
) std.mem.Allocator.Error![]const TextRange {
    var out: std.ArrayListUnmanaged(TextRange) = .empty;
    errdefer out.deinit(alloc);
    for (lowered_item.exprs) |expr| {
        if (expr.* != .assign) continue;
        const asg = expr.assign;
        if (asg.op != .assign) continue;
        if (asg.lhs.* != .index) continue;
        const base = asg.lhs.index.base;
        if (base.* != .path or base.path.segments.len != 1) continue;
        if (!cfg_mod.exprAlwaysDiverges(db, tc, asg.rhs)) continue;
        try out.append(alloc, base.range());
    }
    return out.toOwnedSlice(alloc);
}

/// 局部事实排序比较函数：按声明位置与符号下标排序。
fn localFactsLessThan(_: void, a: LocalFacts, b: LocalFacts) bool {
    if (a.decl_range.start != b.decl_range.start) return a.decl_range.start < b.decl_range.start;
    return a.id.idx < b.id.idx;
}

/// 构建单个顶层声明项的定义使用集合；返回指针与切片分配于 `alloc`。
///
/// 指针内存约定：返回的 `*DefUse` 及其切片由 `alloc` 分配，调用者随所属内存池统一释放。
pub fn build(
    alloc: std.mem.Allocator,
    db: *analysis.Database,
    file: common.FileId,
    item: common.ItemId,
    lowered_item: frontend.LoweredItem,
    rd: *const analysis.FileResolveData,
    tc: *const analysis.ItemTypeckData,
    cfg: ?*const cfg_mod.Cfg,
    domain: ?*const const_domain_mod.ConstDomainState,
    side_effects: ?[]const side_effect_mod.SideEffectFact,
) std.mem.Allocator.Error!*DefUse {
    var locals_list: std.ArrayListUnmanaged(LocalFacts) = .empty;
    errdefer {
        for (locals_list.items) |fact| {
            if (fact.uses.len > 0) alloc.free(fact.uses);
        }
        locals_list.deinit(alloc);
    }
    const skipped_assign_bases = try collectSkippedAssignBaseRanges(alloc, db, tc, lowered_item);
    defer if (skipped_assign_bases.len > 0) alloc.free(skipped_assign_bases);

    for (rd.locals, 0..) |local, idx| {
        if (local.decl_key.item != item) continue;
        const id = LocalSymId{ .global_item = .{ .file = file, .item = item }, .idx = @intCast(idx) };
        const decl_node = lowered_item.node(local.decl_key.hir);
        const decl_range = if (decl_node) |node| node.range() else local.name_range;
        if (isInUnreachableBlock(cfg, domain, decl_range.start)) continue;

        var uses: std.ArrayListUnmanaged(UseSite) = .empty;
        errdefer uses.deinit(alloc);
        for (rd.early_occurrences) |occ| {
            if (occ.target != .local) continue;
            if (!LocalSymId.eql(occ.target.local, id)) continue;
            if (classifyUse(occ.kind, occ.range, cfg, domain)) |site| {
                if (site.kind == .read and (isDiscardedPathRead(site.range, side_effects) or
                    rangeInRanges(site.range, skipped_assign_bases))) continue;
                try uses.append(alloc, site);
            }
        }
        for (tc.late_occurrences) |occ| {
            if (occ.target != .local) continue;
            if (!LocalSymId.eql(occ.target.local, id)) continue;
            if (classifyUse(occ.kind, occ.range, cfg, domain)) |site| {
                if (site.kind == .read and (isDiscardedPathRead(site.range, side_effects) or
                    rangeInRanges(site.range, skipped_assign_bases))) continue;
                try uses.append(alloc, site);
            }
        }
        std.mem.sort(UseSite, uses.items, {}, useSiteLessThan);
        var write: usize = 0;
        for (uses.items) |site| {
            if (write > 0) {
                const prev = uses.items[write - 1];
                if (prev.range.start == site.range.start and prev.range.end == site.range.end and prev.kind == site.kind) continue;
            }
            uses.items[write] = site;
            write += 1;
        }
        uses.shrinkRetainingCapacity(write);

        var effective_reads: u32 = 0;
        for (uses.items) |site| {
            switch (site.kind) {
                .read, .read_write, .call => effective_reads += 1,
                .write, .decl => {},
            }
        }

        const name = db.strings.get(local.name);
        const kind = localKindOf(db, rd, item, lowered_item, local);
        const owned_uses = try uses.toOwnedSlice(alloc);
        locals_list.append(alloc, .{
            .symbol = local,
            .id = id,
            .name = name,
            .decl_range = decl_range,
            .name_range = local.name_range,
            .kind = kind,
            .is_mut = local.is_mut,
            .is_const = local.is_const_binding,
            .is_param = kind == .param,
            .is_block_head_binding = local.is_block_head_binding,
            .is_exempt = isExemptName(name),
            .uses = owned_uses,
            .effective_read_count = effective_reads,
        }) catch |err| {
            if (owned_uses.len > 0) alloc.free(owned_uses);
            return err;
        };
    }
    std.mem.sort(LocalFacts, locals_list.items, {}, localFactsLessThan);

    const locals_slice = try locals_list.toOwnedSlice(alloc);
    errdefer {
        for (locals_slice) |fact| {
            if (fact.uses.len > 0) alloc.free(fact.uses);
        }
        if (locals_slice.len > 0) alloc.free(locals_slice);
    }
    const out = try alloc.create(DefUse);
    errdefer alloc.destroy(out);
    out.* = .{
        .file = file,
        .item = item,
        .locals = locals_slice,
    };
    return out;
}

/// 在失败分配器下构建定义使用集合，成功后释放全部切片，用于校验分配失败路径不泄漏。
fn defUseAllocFailure(alloc: std.mem.Allocator) !void {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func f(a: Int64): Int64 {
        \\    let used = a + 1
        \\    let unused = 2
        \\    used
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/defuse_alloc.cj", src, .{});
    const item = common.ItemId.fromIndex(0);
    const lowered = try db.lower(file);
    const rd = try db.resolve(file);
    const tc = try db.typeCheckItem(.{ .file = file, .item = item });
    const def_use = try build(alloc, &db, file, item, lowered.lowered_items[0], rd, tc, null, null, null);
    defer {
        for (def_use.locals) |fact| {
            if (fact.uses.len > 0) alloc.free(fact.uses);
        }
        if (def_use.locals.len > 0) alloc.free(def_use.locals);
        alloc.destroy(def_use);
    }
    try std.testing.expectEqual(@as(usize, 3), def_use.locals.len);
}

test "def_use.build 在任意分配失败点不泄漏" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, defUseAllocFailure, .{});
}

test "def_use.build 收集局部定义、使用次数与未使用候选" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\func f(a: Int64): Int64 {
        \\    let used = a + 1
        \\    let unused = 2
        \\    used
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/defuse.cj", src, .{});
    const item = common.ItemId.fromIndex(0);
    const lowered = try db.lower(file);
    const rd = try db.resolve(file);
    const tc = try db.typeCheckItem(.{ .file = file, .item = item });
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const alloc = arena.allocator();
    const cfg = try cfg_mod.build(alloc, &db, file, item, lowered.lowered_items[0], tc);
    const def_use = try build(alloc, &db, file, item, lowered.lowered_items[0], rd, tc, cfg, null, null);
    try std.testing.expectEqual(@as(usize, 3), def_use.locals.len);
    var found_param = false;
    var found_used = false;
    var found_unused = false;
    var unused_count: usize = 0;
    for (def_use.locals) |local| {
        if (local.isUnused()) unused_count += 1;
        if (std.mem.eql(u8, local.name, "a")) {
            found_param = true;
            try std.testing.expectEqual(LocalKind.param, local.kind);
            try std.testing.expect(local.effective_read_count >= 1);
        } else if (std.mem.eql(u8, local.name, "used")) {
            found_used = true;
            try std.testing.expect(local.effective_read_count >= 1);
            try std.testing.expect(!local.isUnused());
        } else if (std.mem.eql(u8, local.name, "unused")) {
            found_unused = true;
            try std.testing.expectEqual(@as(u32, 0), local.effective_read_count);
            try std.testing.expect(local.isUnused());
        }
    }
    try std.testing.expect(found_param);
    try std.testing.expect(found_used);
    try std.testing.expect(found_unused);
    try std.testing.expectEqual(@as(usize, 1), unused_count);
}
