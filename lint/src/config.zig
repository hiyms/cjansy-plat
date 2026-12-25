// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! lint 配置模型、JSON 解析、优先级合并、目标匹配与路径通配匹配。

const std = @import("std");
const api = @import("api.zig");
const registry_mod = @import("registry.zig");

const Level = api.Level;
const Category = api.Category;
const RuleMeta = api.RuleMeta;
const LintError = api.LintError;

/// 集合级别条目。
pub const SetLevel = struct {
    name: []const u8,
    level: ?Level,
};

/// 类别级别条目。
pub const CategoryLevel = struct {
    category: Category,
    level: ?Level,
};

/// 单规则级别条目。
pub const RuleLevel = struct {
    id: []const u8,
    level: ?Level,
};

/// CLI 级别覆盖条目，按命令行出现次序保存。
pub const CliOverride = struct {
    target: []const u8,
    level: ?Level,
};

/// 路径通配覆盖条目；启用条件为 `matchPathGlob` 命中诊断文件。
pub const PathOverride = struct {
    path_glob: []const u8,
    disable: []const []const u8 = &.{},
    enable: []const []const u8 = &.{},
    sets: []const SetLevel = &.{},
    categories: []const CategoryLevel = &.{},
    rules: []const RuleLevel = &.{},
};

/// 一次会话的 lint 配置，由调用方读取 JSON 后调用 `parse` 构造。
pub const Config = struct {
    enabled: bool = true,
    global_default: ?Level = null,
    cap_lints: ?Level = null,
    enable: []const []const u8 = &.{},
    disable: []const []const u8 = &.{},
    sets: []const SetLevel = &.{},
    categories: []const CategoryLevel = &.{},
    rules: []const RuleLevel = &.{},
    overrides: []const PathOverride = &.{},
    cli_overrides: []const CliOverride = &.{},

    /// 解析 JSON 配置文本；返回的切片内存由 `alloc` 分配，调用者须使用同一分配器调用
    /// `Config.deinit` 释放。空数组字段返回静态空切片，`deinit` 可安全跳过。
    pub fn parse(alloc: std.mem.Allocator, text: []const u8) LintError!Config {
        var arena = std.heap.ArenaAllocator.init(alloc);
        defer arena.deinit();
        const tmp_alloc = arena.allocator();
        const value = std.json.parseFromSliceLeaky(std.json.Value, tmp_alloc, text, .{}) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidConfig,
        };
        if (value != .object) return error.InvalidConfig;

        const object = value.object;
        var it = object.iterator();
        while (it.next()) |entry| {
            if (!isKnownTopLevelKey(entry.key_ptr.*)) return error.InvalidConfig;
        }

        var cfg: Config = .{};
        errdefer freeConfig(alloc, cfg);

        if (object.get("enabled")) |enabled_value| {
            if (enabled_value != .bool) return error.InvalidConfig;
            cfg.enabled = enabled_value.bool;
        }
        if (object.get("global_default")) |level_value| {
            cfg.global_default = try parseOptionalLevelValue(level_value);
        }
        if (object.get("cap_lints")) |level_value| {
            cfg.cap_lints = try parseOptionalLevelValue(level_value);
        }
        if (object.get("enable")) |enable_value| {
            cfg.enable = try parseStringArray(alloc, enable_value);
        }
        if (object.get("disable")) |disable_value| {
            cfg.disable = try parseStringArray(alloc, disable_value);
        }
        if (object.get("sets")) |sets_value| {
            cfg.sets = try parseSets(alloc, sets_value);
        }
        if (object.get("categories")) |categories_value| {
            cfg.categories = try parseCategories(alloc, categories_value);
        }
        if (object.get("rules")) |rules_value| {
            cfg.rules = try parseRules(alloc, rules_value);
        }
        if (object.get("overrides")) |overrides_value| {
            cfg.overrides = try parseOverrides(alloc, overrides_value);
        }
        return cfg;
    }

    /// 释放 `parse` 分配的全部切片并把配置恢复为默认空值；`alloc` 必须与 `parse` 使用的分配器一致。
    pub fn deinit(self: *Config, alloc: std.mem.Allocator) void {
        freeConfig(alloc, self.*);
        self.* = .{};
    }

    /// 计算规则的基础级别，不含指令与 `cap_lints`；`path` 为诊断文件路径，`null` 时跳过路径覆盖。
    ///
    /// 合并顺序：默认级别 → `global_default` → `sets` → `categories` → `disable`（置空）→
    /// `enable`（恢复 `disable` 前基准级别）→ `rules` → 路径覆盖（每条内部依次为 `disable`、
    /// `enable`（恢复该条进入时级别）、`sets`、`categories`、`rules`）→ `cli_overrides`。
    pub fn effectiveLevel(self: *const Config, meta: *const RuleMeta, path: ?[]const u8) ?Level {
        if (!self.enabled) return null;

        var level: ?Level = if (meta.default_enabled) nonOff(meta.default_level) else null;

        if (self.global_default) |global_level| level = nonOff(global_level);

        for (self.sets) |entry| {
            if (ruleBelongsToSet(meta, entry.name)) level = nonOff(entry.level);
        }
        for (self.categories) |entry| {
            if (entry.category == meta.category) level = nonOff(entry.level);
        }

        const baseline = level;
        for (self.disable) |target| {
            if (matchTarget(target, meta)) level = null;
        }
        for (self.enable) |target| {
            if (matchTarget(target, meta)) level = baseline;
        }

        for (self.rules) |entry| {
            if (std.mem.eql(u8, entry.id, meta.id)) level = nonOff(entry.level);
        }

        if (path) |file_path| {
            for (self.overrides) |override_entry| {
                if (!matchPathGlob(override_entry.path_glob, file_path)) continue;
                const entry_level = level;
                for (override_entry.disable) |target| {
                    if (matchTarget(target, meta)) level = null;
                }
                for (override_entry.enable) |target| {
                    if (matchTarget(target, meta)) level = entry_level;
                }
                for (override_entry.sets) |entry| {
                    if (ruleBelongsToSet(meta, entry.name)) level = nonOff(entry.level);
                }
                for (override_entry.categories) |entry| {
                    if (entry.category == meta.category) level = nonOff(entry.level);
                }
                for (override_entry.rules) |entry| {
                    if (std.mem.eql(u8, entry.id, meta.id)) level = nonOff(entry.level);
                }
            }
        }

        for (self.cli_overrides) |entry| {
            if (matchTarget(entry.target, meta)) level = nonOff(entry.level);
        }
        return level;
    }

    /// 按 §4.2 第 10 步对最终级别施加 `cap_lints` 上限。
    pub fn capLint(self: *const Config, level: ?Level) ?Level {
        const current = level orelse return null;
        const cap = self.cap_lints orelse return current;
        if (cap == .off) return null;
        if (@backingInt(current) > @backingInt(cap)) return cap;
        return current;
    }

    /// 计算规范化配置文本的哈希，作为视图缓存键的一部分。
    pub fn fingerprint(self: *const Config) u64 {
        var hasher = std.hash.Wyhash.init(0);
        feedBool(&hasher, self.enabled);
        feedLevel(&hasher, self.global_default);
        feedLevel(&hasher, self.cap_lints);
        feedStrings(&hasher, self.enable);
        feedStrings(&hasher, self.disable);
        feedTag(&hasher, 0x11);
        for (self.sets) |entry| {
            feedString(&hasher, entry.name);
            feedLevel(&hasher, entry.level);
        }
        feedTag(&hasher, 0x12);
        for (self.categories) |entry| {
            feedTag(&hasher, @backingInt(entry.category));
            feedLevel(&hasher, entry.level);
        }
        feedTag(&hasher, 0x13);
        for (self.rules) |entry| {
            feedString(&hasher, entry.id);
            feedLevel(&hasher, entry.level);
        }
        feedTag(&hasher, 0x14);
        for (self.overrides) |entry| {
            feedString(&hasher, entry.path_glob);
            feedStrings(&hasher, entry.disable);
            feedStrings(&hasher, entry.enable);
            feedTag(&hasher, 0x15);
            for (entry.sets) |set_entry| {
                feedString(&hasher, set_entry.name);
                feedLevel(&hasher, set_entry.level);
            }
            feedTag(&hasher, 0x16);
            for (entry.categories) |category_entry| {
                feedTag(&hasher, @backingInt(category_entry.category));
                feedLevel(&hasher, category_entry.level);
            }
            feedTag(&hasher, 0x17);
            for (entry.rules) |rule_entry| {
                feedString(&hasher, rule_entry.id);
                feedLevel(&hasher, rule_entry.level);
            }
        }
        feedTag(&hasher, 0x18);
        for (self.cli_overrides) |entry| {
            feedString(&hasher, entry.target);
            feedLevel(&hasher, entry.level);
        }
        return hasher.final();
    }
};

/// 判断配置目标是否命中给定规则；目标取精确规则标识、类别标识、集合标识，或 `opencj::<category>_*` / `opencj::*` / `*` 通配。
pub fn matchTarget(target: []const u8, meta: *const RuleMeta) bool {
    if (std.mem.eql(u8, target, "*")) return true;
    if (std.mem.eql(u8, target, meta.id)) return true;
    if (std.mem.eql(u8, target, meta.category.name())) return true;
    if (ruleBelongsToSet(meta, target)) return true;
    if (meta.cjc_warn_group) |group| {
        if (std.mem.eql(u8, target, group)) return true;
    }
    for (meta.cjc_warn_group_aliases) |group| {
        if (std.mem.eql(u8, target, group)) return true;
    }
    if (std.mem.endsWith(u8, target, "*")) {
        const prefix = target[0 .. target.len - 1];
        return std.mem.startsWith(u8, meta.id, prefix);
    }
    return false;
}

/// 把 `Level.off` 归一化为 `null`，其余级别原样返回。
fn nonOff(level: ?Level) ?Level {
    const value = level orelse return null;
    return if (value == .off) null else value;
}

/// 判断规则是否属于指定集合；集合成员关系取自 `RuleMeta.sets` 反向索引。
pub fn ruleBelongsToSet(meta: *const RuleMeta, set_name: []const u8) bool {
    for (meta.sets) |name| {
        if (std.mem.eql(u8, name, set_name)) return true;
    }
    return false;
}

/// 判断路径是否命中通配模式；`*` 匹配除 `/` 外的任意字符序列，`**` 匹配含 `/` 的任意字符序列，`?` 匹配单个非 `/` 字符，前置 `!` 表示反向匹配。
pub fn matchPathGlob(pattern: []const u8, path: []const u8) bool {
    if (pattern.len > 0 and pattern[0] == '!') {
        return !matchPathGlob(pattern[1..], path);
    }
    return matchGlobNormalized(pattern, path);
}

/// 通配模式匹配单元；连续两个及以上 `*` 表示可跨 `/` 的 `**`。
const GlobToken = struct {
    kind: enum { literal, any, star, double_star },
    byte: u8 = 0,
};

/// 栈上模式缓冲可容纳的最大模式字节数；超出时退回有步骤上限的递归匹配。
const max_stack_glob_pattern = 512;

/// 栈上路径行缓冲可容纳的最大路径字节数；超出时退回有步骤上限的递归匹配。
const max_stack_glob_path = 2048;

/// 私有递归匹配的步骤上限，避免超大模式/路径组合退化为指数回溯。
const max_glob_fallback_steps = 1_000_000;

/// 将通配模式编译为匹配单元；连续多个 `*` 折叠为单个 `**`，其余字符逐字节编码。
fn tokenizeGlob(pattern: []const u8, out: []GlobToken) usize {
    var count: usize = 0;
    var i: usize = 0;
    while (i < pattern.len) {
        const byte = pattern[i];
        if (byte == '*') {
            var j = i + 1;
            while (j < pattern.len and pattern[j] == '*') : (j += 1) {}
            out[count] = .{ .kind = if (j - i >= 2) .double_star else .star };
            count += 1;
            i = j;
        } else if (byte == '?') {
            out[count] = .{ .kind = .any };
            count += 1;
            i += 1;
        } else {
            out[count] = .{ .kind = .literal, .byte = byte };
            count += 1;
            i += 1;
        }
    }
    return count;
}

/// 以记忆化动态规划匹配模式单元与路径；两行缓冲由调用方提供且长度至少为 `path.len + 1`。
fn matchGlobTokens(
    tokens: []const GlobToken,
    path: []const u8,
    next_row: []u8,
    cur_row: []u8,
) bool {
    var next = next_row;
    var cur = cur_row;
    @memset(next, 0);
    next[path.len] = 1;
    var ti = tokens.len;
    while (ti > 0) {
        ti -= 1;
        const token = tokens[ti];
        var j = path.len + 1;
        while (j > 0) {
            j -= 1;
            const zero = next[j] != 0;
            const consume = if (j < path.len) blk: {
                const ch = path[j];
                break :blk switch (token.kind) {
                    .double_star => cur[j + 1] != 0,
                    .star => ch != '/' and cur[j + 1] != 0,
                    .any => ch != '/' and next[j + 1] != 0,
                    .literal => ch == token.byte and next[j + 1] != 0,
                };
            } else false;
            cur[j] = @intFromBool(switch (token.kind) {
                .star, .double_star => zero or consume,
                else => consume,
            });
        }
        const tmp = next;
        next = cur;
        cur = tmp;
    }
    return next[0] != 0;
}

/// 递归匹配的超大输入回退实现；每一步消耗一次预算，预算耗尽按不匹配处理。
fn matchGlobBounded(pattern: []const u8, path: []const u8, steps: *usize) bool {
    if (steps.* == 0) return false;
    steps.* -= 1;
    if (pattern.len == 0) return path.len == 0;
    if (pattern[0] == '*') {
        if (pattern.len >= 2 and pattern[1] == '*') {
            var i: usize = 0;
            while (i <= path.len) : (i += 1) {
                if (matchGlobBounded(pattern[2..], path[i..], steps)) return true;
            }
            return false;
        }
        var i: usize = 0;
        while (true) {
            if (matchGlobBounded(pattern[1..], path[i..], steps)) return true;
            if (i >= path.len or path[i] == '/') break;
            i += 1;
        }
        return false;
    }
    if (path.len == 0) return false;
    if (pattern[0] == '?') {
        if (path[0] == '/') return false;
        return matchGlobBounded(pattern[1..], path[1..], steps);
    }
    if (pattern[0] != path[0]) return false;
    return matchGlobBounded(pattern[1..], path[1..], steps);
}

/// 匹配规范化后的通配模式与路径；常见规模使用栈上动态规划，超大输入退回有步骤上限的递归。
fn matchGlobNormalized(pattern: []const u8, path: []const u8) bool {
    if (pattern.len <= max_stack_glob_pattern and path.len <= max_stack_glob_path) {
        var tokens: [max_stack_glob_pattern]GlobToken = undefined;
        var next_row: [max_stack_glob_path + 1]u8 = undefined;
        var cur_row: [max_stack_glob_path + 1]u8 = undefined;
        const count = tokenizeGlob(pattern, &tokens);
        return matchGlobTokens(tokens[0..count], path, next_row[0 .. path.len + 1], cur_row[0 .. path.len + 1]);
    }
    var steps: usize = max_glob_fallback_steps;
    return matchGlobBounded(pattern, path, &steps);
}

/// 判断顶层 JSON 配置对象是否只包含已定义的键。
fn isKnownTopLevelKey(key: []const u8) bool {
    const known = [_][]const u8{
        "enabled",
        "global_default",
        "cap_lints",
        "enable",
        "disable",
        "sets",
        "categories",
        "rules",
        "overrides",
    };
    for (known) |name| {
        if (std.mem.eql(u8, key, name)) return true;
    }
    return false;
}

/// 判断覆盖条目 JSON 对象是否只包含已定义的键。
fn isKnownOverrideKey(key: []const u8) bool {
    const known = [_][]const u8{
        "path_glob",
        "disable",
        "enable",
        "sets",
        "categories",
        "rules",
    };
    for (known) |name| {
        if (std.mem.eql(u8, key, name)) return true;
    }
    return false;
}

/// 把 JSON 字符串解析为配置级别；接受 `off`/`allow`、`warning`/`warn`、`err`/`deny`。
fn parseLevelValue(value: std.json.Value) LintError!?Level {
    if (value != .string) return error.InvalidConfig;
    const text = value.string;
    if (std.mem.eql(u8, text, "off") or std.mem.eql(u8, text, "allow")) return null;
    if (std.mem.eql(u8, text, "warning") or std.mem.eql(u8, text, "warn")) return .warning;
    if (std.mem.eql(u8, text, "err") or std.mem.eql(u8, text, "deny")) return .err;
    return error.InvalidConfig;
}

/// 解析允许 JSON `null` 的可选级别字段。
fn parseOptionalLevelValue(value: std.json.Value) LintError!?Level {
    if (value == .null) return null;
    return parseLevelValue(value);
}

/// 判断配置目标是否合法：支持 `*`、`opencj::` 前缀通配、规则/类别/集合标识与 cjc 警告组名。
fn isKnownConfigTarget(target: []const u8) bool {
    if (target.len == 0) return false;
    if (std.mem.eql(u8, target, "*")) return true;
    if (std.mem.endsWith(u8, target, "*")) {
        return std.mem.startsWith(u8, target, "opencj::") and target.len > "opencj::".len;
    }
    if (Category.fromName(target) != null) return true;
    if (registry_mod.bySetName(target) != null) return true;
    if (registry_mod.byId(target) != null) return true;
    for (registry_mod.builtinRules()) |rule| {
        if (rule.meta.cjc_warn_group) |group| {
            if (std.mem.eql(u8, group, target)) return true;
        }
        for (rule.meta.cjc_warn_group_aliases) |alias| {
            if (std.mem.eql(u8, alias, target)) return true;
        }
    }
    return false;
}

/// 解析目标字符串数组字段，每个元素复制到 `alloc`；未知目标返回 `InvalidConfig`。
///
/// 指针内存约定：返回的字符串副本与外层切片由 `alloc` 分配，调用方通过 `Config.deinit` 或
/// 路径覆盖释放逻辑统一释放。
fn parseStringArray(alloc: std.mem.Allocator, value: std.json.Value) LintError![]const []const u8 {
    if (value != .array) return error.InvalidConfig;
    if (value.array.items.len == 0) return &.{};
    var list: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer {
        for (list.items) |item| alloc.free(item);
        list.deinit(alloc);
    }
    for (value.array.items) |item| {
        if (item != .string) return error.InvalidConfig;
        if (!isKnownConfigTarget(item.string)) return error.InvalidConfig;
        const copy = try alloc.dupe(u8, item.string);
        list.append(alloc, copy) catch |err| {
            alloc.free(copy);
            return err;
        };
    }
    return list.toOwnedSlice(alloc);
}

/// 解析集合适用级别表，校验集合标识已登记且按键排序。
fn parseSets(alloc: std.mem.Allocator, value: std.json.Value) LintError![]const SetLevel {
    if (value != .object) return error.InvalidConfig;
    var tmp: std.ArrayListUnmanaged(SetLevel) = .empty;
    defer tmp.deinit(alloc);
    var it = value.object.iterator();
    while (it.next()) |entry| {
        if (registry_mod.bySetName(entry.key_ptr.*) == null) return error.InvalidConfig;
        const level = try parseLevelValue(entry.value_ptr.*);
        try tmp.append(alloc, .{ .name = entry.key_ptr.*, .level = level });
    }
    if (tmp.items.len == 0) return &.{};
    std.mem.sort(SetLevel, tmp.items, {}, lessSetLevel);
    const out = try alloc.alloc(SetLevel, tmp.items.len);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |item| alloc.free(item.name);
        alloc.free(out);
    }
    for (tmp.items, 0..) |item, i| {
        out[i] = .{ .name = try alloc.dupe(u8, item.name), .level = item.level };
        filled = i + 1;
    }
    return out;
}

/// 解析类别适用级别表，校验类别标识且按键排序。
fn parseCategories(alloc: std.mem.Allocator, value: std.json.Value) LintError![]const CategoryLevel {
    if (value != .object) return error.InvalidConfig;
    var tmp: std.ArrayListUnmanaged(CategoryLevel) = .empty;
    defer tmp.deinit(alloc);
    var it = value.object.iterator();
    while (it.next()) |entry| {
        const category = Category.fromName(entry.key_ptr.*) orelse return error.InvalidConfig;
        const level = try parseLevelValue(entry.value_ptr.*);
        try tmp.append(alloc, .{ .category = category, .level = level });
    }
    if (tmp.items.len == 0) return &.{};
    std.mem.sort(CategoryLevel, tmp.items, {}, lessCategoryLevel);
    return alloc.dupe(CategoryLevel, tmp.items);
}

/// 解析单规则适用级别表，校验规则标识已登记且按键排序。
fn parseRules(alloc: std.mem.Allocator, value: std.json.Value) LintError![]const RuleLevel {
    if (value != .object) return error.InvalidConfig;
    var tmp: std.ArrayListUnmanaged(RuleLevel) = .empty;
    defer tmp.deinit(alloc);
    var it = value.object.iterator();
    while (it.next()) |entry| {
        if (registry_mod.byId(entry.key_ptr.*) == null) return error.InvalidConfig;
        const level = try parseLevelValue(entry.value_ptr.*);
        try tmp.append(alloc, .{ .id = entry.key_ptr.*, .level = level });
    }
    if (tmp.items.len == 0) return &.{};
    std.mem.sort(RuleLevel, tmp.items, {}, lessRuleLevel);
    const out = try alloc.alloc(RuleLevel, tmp.items.len);
    var filled: usize = 0;
    errdefer {
        for (out[0..filled]) |item| alloc.free(item.id);
        alloc.free(out);
    }
    for (tmp.items, 0..) |item, i| {
        out[i] = .{ .id = try alloc.dupe(u8, item.id), .level = item.level };
        filled = i + 1;
    }
    return out;
}

/// 解析路径通配覆盖数组。
fn parseOverrides(alloc: std.mem.Allocator, value: std.json.Value) LintError![]const PathOverride {
    if (value != .array) return error.InvalidConfig;
    if (value.array.items.len == 0) return &.{};
    var list: std.ArrayListUnmanaged(PathOverride) = .empty;
    errdefer {
        for (list.items) |item| freePathOverride(alloc, item);
        list.deinit(alloc);
    }
    for (value.array.items) |item| {
        const override_entry = try parsePathOverride(alloc, item);
        list.append(alloc, override_entry) catch |err| {
            freePathOverride(alloc, override_entry);
            return err;
        };
    }
    return list.toOwnedSlice(alloc);
}

/// 解析单个路径通配覆盖对象。
fn parsePathOverride(alloc: std.mem.Allocator, value: std.json.Value) LintError!PathOverride {
    if (value != .object) return error.InvalidConfig;
    const object = value.object;
    var it = object.iterator();
    while (it.next()) |entry| {
        if (!isKnownOverrideKey(entry.key_ptr.*)) return error.InvalidConfig;
    }
    const path_value = object.get("path_glob") orelse return error.InvalidConfig;
    if (path_value != .string) return error.InvalidConfig;
    var result: PathOverride = .{
        .path_glob = try alloc.dupe(u8, path_value.string),
    };
    errdefer freePathOverride(alloc, result);
    if (object.get("disable")) |disable_value| {
        result.disable = try parseStringArray(alloc, disable_value);
    }
    if (object.get("enable")) |enable_value| {
        result.enable = try parseStringArray(alloc, enable_value);
    }
    if (object.get("sets")) |sets_value| {
        result.sets = try parseSets(alloc, sets_value);
    }
    if (object.get("categories")) |categories_value| {
        result.categories = try parseCategories(alloc, categories_value);
    }
    if (object.get("rules")) |rules_value| {
        result.rules = try parseRules(alloc, rules_value);
    }
    return result;
}

/// 释放字符串数组的每个副本与底层切片；空数组来自静态空切片，跳过释放。
fn freeStringArray(alloc: std.mem.Allocator, items: []const []const u8) void {
    if (items.len == 0) return;
    for (items) |item| if (item.len > 0) alloc.free(item);
    alloc.free(items);
}

/// 释放集合级别表的名称副本与底层切片；空表来自静态空切片，跳过释放。
fn freeSetLevels(alloc: std.mem.Allocator, items: []const SetLevel) void {
    if (items.len == 0) return;
    for (items) |item| if (item.name.len > 0) alloc.free(item.name);
    alloc.free(items);
}

/// 释放单规则级别表的标识副本与底层切片；空表来自静态空切片，跳过释放。
fn freeRuleLevels(alloc: std.mem.Allocator, items: []const RuleLevel) void {
    if (items.len == 0) return;
    for (items) |item| if (item.id.len > 0) alloc.free(item.id);
    alloc.free(items);
}

/// 释放类别级别表的底层切片；空表来自静态空切片，跳过释放。
fn freeCategoryLevels(alloc: std.mem.Allocator, items: []const CategoryLevel) void {
    if (items.len == 0) return;
    alloc.free(items);
}

/// 释放单个路径覆盖条目的全部切片。
fn freePathOverride(alloc: std.mem.Allocator, entry: PathOverride) void {
    if (entry.path_glob.len > 0) alloc.free(entry.path_glob);
    freeStringArray(alloc, entry.disable);
    freeStringArray(alloc, entry.enable);
    freeSetLevels(alloc, entry.sets);
    freeCategoryLevels(alloc, entry.categories);
    freeRuleLevels(alloc, entry.rules);
}

/// 释放 `Config` 中由 `parse` 分配的全部切片。
fn freeConfig(alloc: std.mem.Allocator, cfg: Config) void {
    freeStringArray(alloc, cfg.enable);
    freeStringArray(alloc, cfg.disable);
    freeSetLevels(alloc, cfg.sets);
    freeCategoryLevels(alloc, cfg.categories);
    freeRuleLevels(alloc, cfg.rules);
    if (cfg.overrides.len > 0) {
        for (cfg.overrides) |entry| freePathOverride(alloc, entry);
        alloc.free(cfg.overrides);
    }
    if (cfg.cli_overrides.len > 0) {
        for (cfg.cli_overrides) |entry| if (entry.target.len > 0) alloc.free(entry.target);
        alloc.free(cfg.cli_overrides);
    }
}

/// 集合级别表按名称排序的比较函数。
fn lessSetLevel(_: void, a: SetLevel, b: SetLevel) bool {
    return std.mem.lessThan(u8, a.name, b.name);
}

/// 类别级别表按类别标识排序的比较函数。
fn lessCategoryLevel(_: void, a: CategoryLevel, b: CategoryLevel) bool {
    return std.mem.lessThan(u8, a.category.name(), b.category.name());
}

/// 单规则级别表按规则标识排序的比较函数。
fn lessRuleLevel(_: void, a: RuleLevel, b: RuleLevel) bool {
    return std.mem.lessThan(u8, a.id, b.id);
}

/// 向指纹哈希器混入单个字节标记。
fn feedTag(hasher: *std.hash.Wyhash, tag: u8) void {
    hasher.update(&.{tag});
}

/// 向指纹哈希器混入布尔值。
fn feedBool(hasher: *std.hash.Wyhash, value: bool) void {
    feedTag(hasher, @intFromBool(value));
}

/// 向指纹哈希器混入带长度前缀的字符串。
fn feedString(hasher: *std.hash.Wyhash, text: []const u8) void {
    const len: u64 = text.len;
    hasher.update(std.mem.asBytes(&len));
    hasher.update(text);
}

/// 向指纹哈希器混入可选级别。
fn feedLevel(hasher: *std.hash.Wyhash, level: ?Level) void {
    if (level) |value| {
        feedTag(hasher, 1);
        feedTag(hasher, @backingInt(value));
    } else {
        feedTag(hasher, 0);
    }
}

/// 向指纹哈希器混入字符串数组。
fn feedStrings(hasher: *std.hash.Wyhash, items: []const []const u8) void {
    const len: u64 = items.len;
    hasher.update(std.mem.asBytes(&len));
    for (items) |item| feedString(hasher, item);
}

test "Config.parse 解析默认字段并按集合与类别键排序" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cfg = try Config.parse(arena.allocator(),
        \\{
        \\  "enabled": true,
        \\  "global_default": "warn",
        \\  "cap_lints": "err",
        \\  "enable": ["opencj::set_default"],
        \\  "disable": ["*"],
        \\  "sets": {
        \\    "opencj::set_default": "warning",
        \\    "opencj::set_dead_code": "off"
        \\  },
        \\  "categories": {
        \\    "opencj::style": "err",
        \\    "opencj::unused": "warning"
        \\  },
        \\  "rules": {},
        \\  "overrides": [
        \\    { "path_glob": "**/generated/**", "disable": ["opencj::set_dead_code"] }
        \\  ]
        \\}
    );
    try std.testing.expect(cfg.enabled);
    try std.testing.expectEqual(@as(?Level, .warning), cfg.global_default);
    try std.testing.expectEqual(@as(?Level, .err), cfg.cap_lints);
    try std.testing.expectEqual(@as(usize, 1), cfg.enable.len);
    try std.testing.expectEqual(@as(usize, 1), cfg.disable.len);
    try std.testing.expectEqual(@as(usize, 2), cfg.sets.len);
    try std.testing.expectEqualStrings("opencj::set_dead_code", cfg.sets[0].name);
    try std.testing.expectEqualStrings("opencj::set_default", cfg.sets[1].name);
    try std.testing.expectEqual(@as(usize, 2), cfg.categories.len);
    try std.testing.expectEqual(Category.style, cfg.categories[0].category);
    try std.testing.expectEqual(Category.unused, cfg.categories[1].category);
    try std.testing.expectEqual(@as(usize, 1), cfg.overrides.len);
    try std.testing.expectEqualStrings("**/generated/**", cfg.overrides[0].path_glob);
}

test "Config.deinit 释放 parse 分配的全部分组切片且支持空静态切片" {
    const gpa = std.testing.allocator;
    var cfg = try Config.parse(gpa,
        \\{
        \\  "enable": ["opencj::set_default"],
        \\  "disable": ["*"],
        \\  "sets": { "opencj::set_default": "warning" },
        \\  "categories": { "opencj::style": "err" },
        \\  "rules": { "opencj::unused_variable": "warn" },
        \\  "overrides": [
        \\    {
        \\      "path_glob": "**/generated/**",
        \\      "disable": ["opencj::set_dead_code"],
        \\      "enable": ["opencj::unused_variable"],
        \\      "sets": { "opencj::set_dead_code": "off" },
        \\      "categories": { "opencj::unused": "warn" },
        \\      "rules": { "opencj::unused_variable": "err" }
        \\    }
        \\  ]
        \\}
    );
    defer cfg.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 1), cfg.enable.len);
    try std.testing.expectEqual(@as(usize, 1), cfg.overrides.len);

    var empty = try Config.parse(gpa, "{}");
    defer empty.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), empty.enable.len);
    try std.testing.expectEqual(@as(usize, 0), empty.rules.len);
}

test "Config.parse 拒绝未知键、未知目标与非法级别" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    try std.testing.expectError(error.InvalidConfig, Config.parse(alloc, "{bad"));
    try std.testing.expectError(error.InvalidConfig, Config.parse(alloc, "{ \"unknown\": true }"));
    try std.testing.expectError(error.InvalidConfig, Config.parse(alloc, "{ \"global_default\": \"loud\" }"));
    try std.testing.expectError(error.InvalidConfig, Config.parse(alloc, "{ \"sets\": { \"opencj::set_nope\": \"warning\" } }"));
    try std.testing.expectError(error.InvalidConfig, Config.parse(alloc, "{ \"categories\": { \"opencj::nope\": \"warning\" } }"));
    try std.testing.expectError(error.InvalidConfig, Config.parse(alloc, "{ \"rules\": { \"opencj::missing_x\": \"warning\" } }"));
    try std.testing.expectError(error.InvalidConfig, Config.parse(std.testing.allocator, "{ \"enable\": [\"opencj::set_default\"], \"rules\": { \"opencj::missing_x\": \"warning\" } }"));
}

test "Config.effectiveLevel 按固定优先级合并并应用路径与 CLI 覆盖" {
    const meta = RuleMeta{
        .id = "opencj::unused_variable",
        .cjc_kind = "chir_dce_unused_variable",
        .cjc_warn_group = "unused",
        .category = .unused,
        .sets = &.{ registry_mod.SetName.default, registry_mod.SetName.dead_code },
        .min_phase = .flow,
    };
    const sets = [_]SetLevel{
        .{ .name = registry_mod.SetName.default, .level = .off },
        .{ .name = registry_mod.SetName.dead_code, .level = .warning },
    };
    const categories = [_]CategoryLevel{.{ .category = .unused, .level = .err }};
    const disable = [_][]const u8{registry_mod.SetName.dead_code};
    const enable = [_][]const u8{meta.id};
    const rules = [_]RuleLevel{.{ .id = meta.id, .level = .warning }};
    const overrides = [_]PathOverride{
        .{
            .path_glob = "**/generated/**",
            .rules = &.{.{ .id = meta.id, .level = .err }},
        },
        .{
            .path_glob = "!**/generated/**",
            .rules = &.{.{ .id = meta.id, .level = .off }},
        },
    };
    const cli = [_]CliOverride{.{ .target = meta.id, .level = .warning }};

    var cfg: Config = .{
        .global_default = .err,
        .sets = &sets,
        .categories = &categories,
        .disable = &disable,
        .enable = &enable,
        .rules = &rules,
    };
    try std.testing.expectEqual(@as(?Level, .warning), cfg.effectiveLevel(&meta, null));
    try std.testing.expectEqual(@as(?Level, .err), cfg.capLint(.err));

    cfg.overrides = &overrides;
    try std.testing.expectEqual(@as(?Level, .err), cfg.effectiveLevel(&meta, "/repo/generated/a.cj"));
    try std.testing.expectEqual(@as(?Level, null), cfg.effectiveLevel(&meta, "/repo/src/a.cj"));

    cfg.cli_overrides = &cli;
    try std.testing.expectEqual(@as(?Level, .warning), cfg.effectiveLevel(&meta, "/repo/src/a.cj"));
    cfg.cap_lints = .warning;
    try std.testing.expectEqual(@as(?Level, .warning), cfg.capLint(.err));
    try std.testing.expectEqual(@as(?Level, .warning), cfg.capLint(.warning));
    try std.testing.expectEqual(@as(?Level, null), cfg.capLint(null));
    cfg.cap_lints = .off;
    try std.testing.expectEqual(@as(?Level, null), cfg.capLint(.warning));

    cfg.enabled = false;
    try std.testing.expectEqual(@as(?Level, null), cfg.effectiveLevel(&meta, "/repo/generated/a.cj"));
}

test "matchTarget 与 matchPathGlob 匹配类别、集合、通配与反向路径" {
    const meta = RuleMeta{
        .id = "opencj::suspicious_ignore_open",
        .cjc_kind = "sema_ignore_open",
        .cjc_warn_group = "unused",
        .category = .suspicious,
        .sets = &.{ registry_mod.SetName.default, registry_mod.SetName.readability },
        .min_phase = .decl,
    };
    try std.testing.expect(matchTarget("*", &meta));
    try std.testing.expect(matchTarget(meta.id, &meta));
    try std.testing.expect(matchTarget("opencj::suspicious", &meta));
    try std.testing.expect(matchTarget(registry_mod.SetName.readability, &meta));
    try std.testing.expect(matchTarget("opencj::suspicious_*", &meta));
    try std.testing.expect(matchTarget("opencj::*", &meta));
    try std.testing.expect(!matchTarget("opencj::unused", &meta));
    try std.testing.expect(!matchTarget("opencj::unused_*", &meta));

    try std.testing.expect(matchPathGlob("**/generated/**", "/repo/generated/a.cj"));
    try std.testing.expect(!matchPathGlob("**/generated/**", "/repo/src/a.cj"));
    try std.testing.expect(matchPathGlob("src/*.cj", "src/a.cj"));
    try std.testing.expect(!matchPathGlob("src/*.cj", "src/sub/a.cj"));
    try std.testing.expect(matchPathGlob("src/?.cj", "src/a.cj"));
    try std.testing.expect(!matchPathGlob("src/?.cj", "src/ab.cj"));
    try std.testing.expect(matchPathGlob("!**/generated/**", "/repo/src/a.cj"));
}

test "matchPathGlob 处理多个 ** 组合、边界与超长回退输入" {
    try std.testing.expect(matchPathGlob("**", "a/b/c"));
    try std.testing.expect(matchPathGlob("**", ""));
    try std.testing.expect(matchPathGlob("a/**/b", "a/x/y/b"));
    try std.testing.expect(!matchPathGlob("a/**/b", "a/x/y/c"));
    try std.testing.expect(matchPathGlob("**/**/**/**/**/**/**/x", "a/b/c/d/e/f/g/h/i/j/k/x"));
    try std.testing.expect(!matchPathGlob("**/**/**/**/**/**/**/x", "a/b/c/d/e/f/g/h/i/j/k/y"));
    try std.testing.expect(matchPathGlob("a/**b", "a/x/y/b"));
    try std.testing.expect(!matchPathGlob("a/*b", "a/x/yb"));
    try std.testing.expect(matchPathGlob("***", "a/b"));
    try std.testing.expect(matchPathGlob("?", "a"));
    try std.testing.expect(!matchPathGlob("?", "/"));

    var long_pattern: [600]u8 = undefined;
    @memset(&long_pattern, 'a');
    try std.testing.expect(matchPathGlob(long_pattern[0..], long_pattern[0..]));
    var long_path: [3000]u8 = undefined;
    @memset(&long_path, 'a');
    try std.testing.expect(matchPathGlob("*", &long_path));
}

test "Config.parse 校验 enable/disable 目标并接受通配与 cjc 组名" {
    const gpa = std.testing.allocator;
    var cfg = try Config.parse(gpa, "{ \"enable\": [\"opencj::unused_*\", \"unused\"], \"disable\": [\"*\"] }");
    defer cfg.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 2), cfg.enable.len);
    try std.testing.expectEqual(@as(usize, 1), cfg.disable.len);
    try std.testing.expectError(error.InvalidConfig, Config.parse(gpa, "{ \"enable\": [\"unknown\"] }"));
    try std.testing.expectError(error.InvalidConfig, Config.parse(gpa, "{ \"disable\": [\"opencj::missing\"] }"));
    try std.testing.expectError(error.InvalidConfig, Config.parse(gpa, "{ \"overrides\": [{ \"path_glob\": \"**\", \"disable\": [\"bogus\"] }] }"));
}

test "parseStringArray 在 dupe 或 append 分配失败时释放已分配副本" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const value = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), "[\"*\", \"opencj::unused_variable\"]", .{});
    for (0..6) |fail_index| {
        var failing = std.testing.FailingAllocator.init(std.testing.allocator, .{ .fail_index = fail_index });
        const alloc = failing.allocator();
        const result = parseStringArray(alloc, value);
        if (result) |items| {
            for (items) |item| alloc.free(item);
            alloc.free(items);
        } else |err| {
            try std.testing.expectEqual(error.OutOfMemory, err);
        }
    }
}
