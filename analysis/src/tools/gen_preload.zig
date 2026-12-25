// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 预编译索引生成器：按 manifest 或单包参数登记源码、强制构建包状态、冻结类型并写出索引文件。

const std = @import("std");
const common = @import("common");
const analysis = @import("analysis");
const native = @import("analysis_macro");
const tool_io = @import("common_io");

const Io = std.Io;
const Format = analysis.preload.Format;
const Bundle = analysis.preload.Bundle;
const Chain = analysis.preload.Chain;
const Database = analysis.Database;
const DefEntry = analysis.package_state.DefEntry;
const DefId = analysis.DefId;
const ExtendEntry = analysis.package_state.ExtendEntry;
const InternedId = analysis.InternedId;
const NominalHeader = analysis.package_state.NominalHeader;
const PackageId = analysis.PackageId;
const PackageState = analysis.package_state.PackageState;
const PlatformError = analysis.file_state.PlatformError;
const PrimKind = analysis.PrimKind;
const SymbolKind = analysis.SymbolKind;
const TypeAliasHeader = analysis.package_state.TypeAliasHeader;
const TypeId = analysis.TypeId;
const Visibility = analysis.Visibility;

const null_string_id: u32 = 0xFFFFFFFF;

const usage =
    \\用法: gen_preload --manifest <path> [选项]
    \\       gen_preload --package <path> --root <dir> --output <file> [选项]
    \\
    \\  --manifest <path>           manifest ZON，批量生成
    \\  --package <path>            单包模式：包完整路径，如 std.core
    \\  --root <dir>                单包模式：源码目录，可重复
    \\  --external <dir>            依赖源码目录，可重复
    \\  --precompiled <file>        依赖预编译索引文件，可重复
    \\  --output <file>             输出文件
    \\  --features <list>           启用 feature，逗号分隔，整份列表替代默认表
    \\  --when <key=value>          @When 默认取值，可重复
    \\  --label <key=value>         写入 labels，可重复
    \\  --macro-lib <名称=路径>     宏包动态库，可重复
    \\  --runtime-lib <路径>        CJ Runtime 动态库
    \\  --worker <路径>             macro-rt worker 可执行文件
    \\  --deny-warnings             存在 warning 时失败
    \\  --allow-source-diagnostics  源码诊断不阻止生成，仅校验冻结类型
    \\  --allow-unexpanded-macros   允许非内置宏未展开
    \\  --verify                    生成后在新的 Database 中加载并比对符号表
    \\  --verify-only               只校验已有文件，不写输出
    \\
;

const Options = struct {
    manifest: ?[]const u8 = null,
    package_path: ?[]const u8 = null,
    roots: std.ArrayListUnmanaged([]const u8) = .empty,
    externals: std.ArrayListUnmanaged([]const u8) = .empty,
    precompiled: std.ArrayListUnmanaged([]const u8) = .empty,
    output: ?[]const u8 = null,
    features: ?[]const u8 = null,
    when_pairs: std.ArrayListUnmanaged([]const u8) = .empty,
    labels: std.ArrayListUnmanaged(LabelSpec) = .empty,
    macro_libs: std.ArrayListUnmanaged(native.MacroLibEntry) = .empty,
    runtime_lib: ?[]const u8 = null,
    worker: ?[]const u8 = null,
    deny_warnings: bool = false,
    allow_source_diagnostics: bool = false,
    allow_unexpanded_macros: bool = false,
    verify: bool = false,
    verify_only: bool = false,
    help: bool = false,
};

/// 单个标签的键值。
const LabelSpec = struct {
    key: []const u8,
    value: []const u8,
};

/// manifest 文件结构。
const Manifest = struct {
    version: u32 = 1,
    target: ?TargetSpec = null,
    features: ?[]const []const u8 = null,
    when: ?WhenSpec = null,
    bundles: []const BundleSpec = &.{},
    macro_libs: []const []const u8 = &.{},
    runtime_lib: ?[]const u8 = null,
    worker: ?[]const u8 = null,
    allow_unexpanded_macros: bool = false,
    allow_source_diagnostics: bool = false,
    deny_warnings: bool = false,
};

/// manifest 中的目标平台配置。
const TargetSpec = struct {
    pointer_width: u8 = 64,
    os: []const u8 = "linux",
    arch: []const u8 = "x86_64",
    env: []const u8 = "empty",
    backend: []const u8 = "cjnative",
    implicit_prelude: bool = true,
};

/// manifest 中的 `@When` 配置。
const WhenSpec = struct {
    default: ?analysis.platform.Values = null,
    files: []const analysis.platform.FileValues = &.{},
};

/// manifest 中的单个输出文件。
const BundleSpec = struct {
    output: []const u8,
    labels: []const LabelSpec = &.{},
    packages: []const PackageSpec = &.{},
};

/// manifest 中的单个包。
const PackageSpec = struct {
    path: []const u8,
    sources: []const []const u8 = &.{},
    externals: []const []const u8 = &.{},
    precompiled: []const []const u8 = &.{},
};

/// 单个生成任务。
const Task = struct {
    output: []const u8,
    labels: []const LabelSpec,
    packages: []const PackageSpec,
    precompiled: []const []const u8,
};

/// 运行期错误分类，用于区分退出码。
const RunError = error{
    ConfigError,
    OutputError,
};

/// 把可能相对的路径按 `base` 解析成绝对路径。
fn resolvePath(gpa: std.mem.Allocator, io: Io, base: ?[]const u8, path: []const u8) ![]const u8 {
    if (std.fs.path.isAbsolute(path)) return gpa.dupe(u8, path);
    if (base) |b| return std.fs.path.resolveAlloc(gpa, &.{ b, path });
    var cwd_buf: [std.fs.max_path_bytes]u8 = undefined;
    const n = try Io.Dir.cwd().realPath(io, &cwd_buf);
    return std.fs.path.resolveAlloc(gpa, &.{ cwd_buf[0..n], path });
}

/// 收集目录或单个文件中的全部 `.cj` 源码绝对路径。
fn collectSources(gpa: std.mem.Allocator, io: Io, path: []const u8) ![]const []const u8 {
    const stat = Io.Dir.cwd().statFile(io, path, .{}) catch |err| switch (err) {
        error.FileNotFound => return error.ConfigError,
        else => return err,
    };
    if (stat.kind == .file) {
        const owned = try gpa.dupe([]const u8, &.{path});
        return owned;
    }
    var dir = try Io.Dir.cwd().openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    var walker = try dir.walk(gpa);
    defer walker.deinit();
    var out: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer out.deinit(gpa);
    while (try walker.next(io)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.basename, ".cj")) continue;
        const full = try std.fs.path.resolveAlloc(gpa, &.{ path, entry.path });
        try out.append(gpa, full);
    }
    std.mem.sort([]const u8, out.items, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);
    return out.toOwnedSlice(gpa);
}

/// 解析 `名称=路径`。
fn parsePair(gpa: std.mem.Allocator, spec: []const u8) !LabelSpec {
    const eq = std.mem.indexOfScalar(u8, spec, '=') orelse return error.ConfigError;
    if (eq == 0) return error.ConfigError;
    return .{ .key = try gpa.dupe(u8, spec[0..eq]), .value = try gpa.dupe(u8, spec[eq + 1 ..]) };
}

/// 解析命令行。
fn parseArgs(gpa: std.mem.Allocator, args: anytype) !Options {
    var opts: Options = .{};
    while (args.next()) |arg| {
        if (std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "-h")) {
            opts.help = true;
        } else if (std.mem.eql(u8, arg, "--manifest")) {
            opts.manifest = try gpa.dupe(u8, args.next() orelse return error.ConfigError);
        } else if (std.mem.eql(u8, arg, "--package")) {
            opts.package_path = try gpa.dupe(u8, args.next() orelse return error.ConfigError);
        } else if (std.mem.eql(u8, arg, "--root")) {
            try opts.roots.append(gpa, try gpa.dupe(u8, args.next() orelse return error.ConfigError));
        } else if (std.mem.eql(u8, arg, "--external")) {
            try opts.externals.append(gpa, try gpa.dupe(u8, args.next() orelse return error.ConfigError));
        } else if (std.mem.eql(u8, arg, "--precompiled")) {
            try opts.precompiled.append(gpa, try gpa.dupe(u8, args.next() orelse return error.ConfigError));
        } else if (std.mem.eql(u8, arg, "--output")) {
            opts.output = try gpa.dupe(u8, args.next() orelse return error.ConfigError);
        } else if (std.mem.eql(u8, arg, "--features")) {
            opts.features = try gpa.dupe(u8, args.next() orelse return error.ConfigError);
        } else if (std.mem.eql(u8, arg, "--when")) {
            try opts.when_pairs.append(gpa, try gpa.dupe(u8, args.next() orelse return error.ConfigError));
        } else if (std.mem.eql(u8, arg, "--label")) {
            const spec = try parsePair(gpa, args.next() orelse return error.ConfigError);
            try opts.labels.append(gpa, spec);
        } else if (std.mem.eql(u8, arg, "--macro-lib")) {
            const spec = try parsePair(gpa, args.next() orelse return error.ConfigError);
            try opts.macro_libs.append(gpa, .{ .package = spec.key, .path = spec.value });
        } else if (std.mem.eql(u8, arg, "--runtime-lib")) {
            opts.runtime_lib = try gpa.dupe(u8, args.next() orelse return error.ConfigError);
        } else if (std.mem.eql(u8, arg, "--worker")) {
            opts.worker = try gpa.dupe(u8, args.next() orelse return error.ConfigError);
        } else if (std.mem.eql(u8, arg, "--deny-warnings")) {
            opts.deny_warnings = true;
        } else if (std.mem.eql(u8, arg, "--allow-source-diagnostics")) {
            opts.allow_source_diagnostics = true;
        } else if (std.mem.eql(u8, arg, "--allow-unexpanded-macros")) {
            opts.allow_unexpanded_macros = true;
        } else if (std.mem.eql(u8, arg, "--verify")) {
            opts.verify = true;
        } else if (std.mem.eql(u8, arg, "--verify-only")) {
            opts.verify = true;
            opts.verify_only = true;
        } else {
            std.debug.print("未知参数: {s}\n{s}", .{ arg, usage });
            return error.ConfigError;
        }
    }
    return opts;
}

/// 把 `--when` 键值写入默认取值。
fn applyWhenPair(gpa: std.mem.Allocator, values: *analysis.platform.Values, spec: []const u8) !void {
    const pair = try parsePair(gpa, spec);
    std.debug.assert(pair.key.len > 0);
    if (std.mem.eql(u8, pair.key, "os")) {
        values.os = pair.value;
    } else if (std.mem.eql(u8, pair.key, "arch")) {
        values.arch = pair.value;
    } else if (std.mem.eql(u8, pair.key, "backend")) {
        values.backend = pair.value;
    } else if (std.mem.eql(u8, pair.key, "env")) {
        values.env = pair.value;
    } else if (std.mem.eql(u8, pair.key, "cjc_version")) {
        values.cjc_version = pair.value;
    } else if (std.mem.eql(u8, pair.key, "debug")) {
        values.debug = std.mem.eql(u8, pair.value, "true");
    } else if (std.mem.eql(u8, pair.key, "test")) {
        values.@"test" = std.mem.eql(u8, pair.value, "true");
    } else {
        const custom = try gpa.alloc(analysis.platform.CustomKey, values.custom.len + 1);
        @memcpy(custom[0..values.custom.len], values.custom);
        custom[values.custom.len] = .{ .name = pair.key, .value = pair.value };
        values.custom = custom;
    }
}

/// 把 manifest 目标平台配置映射为 `TargetConfig`。
fn toTargetConfig(spec: TargetSpec) !analysis.type_interner.TargetConfig {
    var target: analysis.type_interner.TargetConfig = .{};
    target.pointer_width = switch (spec.pointer_width) {
        32 => .bits32,
        64 => .bits64,
        else => return error.ConfigError,
    };
    target.os = std.meta.stringToEnum(analysis.type_interner.TargetOs, spec.os) orelse return error.ConfigError;
    target.arch = std.meta.stringToEnum(analysis.type_interner.TargetArch, spec.arch) orelse return error.ConfigError;
    target.env = std.meta.stringToEnum(analysis.type_interner.TargetEnv, spec.env) orelse return error.ConfigError;
    target.backend = std.meta.stringToEnum(analysis.type_interner.TargetBackend, spec.backend) orelse return error.ConfigError;
    target.implicit_prelude = spec.implicit_prelude;
    return target;
}

/// 生成期的单包槽位。
const Slot = struct {
    pkg: PackageId,
    ps: *const PackageState,
    ordinal: u16,
    def_start: u32,
};

/// 包路径表中的一项；切片借用自 `Database` 字符串池或 manifest。
const PathEntry = struct {
    org: ?[]const u8,
    segments: []const []const u8,
};

/// 输出中的 `DefRef` 三路表示。
const DefRefOut = union(enum) {
    local: u32,
    bundle: struct { ordinal: u16, local: u32 },
    external: u32,
};

/// 输出中的单个类型池记录。
const TypeOut = union(enum) {
    prim: PrimKind,
    nominal: struct { def: DefRefOut, args: []const u32 },
    cpointer: u32,
    raw_array: u32,
    varray: struct { elem: u32, len: u64 },
    tuple: []const u32,
    func: struct { params: []const u32, ret: u32, is_cfunc: bool },
    type_param: struct { owner_global: u32, index: u16 },
    class_this: DefRefOut,
};

/// 外部符号路径键；`name` 借用自字符串池。
const ExternalKey = struct {
    path_idx: u32,
    name: []const u8,
    kind: SymbolKind,
    ordinal: u16,
};

const ExternalKeyContext = struct {
    pub fn hash(_: ExternalKeyContext, key: ExternalKey) u64 {
        var hasher = std.hash.Wyhash.init(0);
        hasher.update(std.mem.asBytes(&key.path_idx));
        hasher.update(std.mem.asBytes(&key.ordinal));
        hasher.update(&.{@backingInt(key.kind)});
        hasher.update(key.name);
        return hasher.final();
    }

    pub fn eql(_: ExternalKeyContext, a: ExternalKey, b: ExternalKey) bool {
        return a.path_idx == b.path_idx and a.ordinal == b.ordinal and a.kind == b.kind and
            std.mem.eql(u8, a.name, b.name);
    }
};

/// 通用字符串键上下文。
const StringContext = struct {
    pub fn hash(_: StringContext, key: []const u8) u64 {
        return std.hash.Wyhash.hash(0, key);
    }

    pub fn eql(_: StringContext, a: []const u8, b: []const u8) bool {
        return std.mem.eql(u8, a, b);
    }
};

/// 编码期的字符串表。
const StringTable = struct {
    map: std.StringHashMapUnmanaged(u32) = .empty,
    ordered: []const []const u8 = &.{},

    /// 释放映射；文本借用自 `Database` 字符串池。
    fn deinit(self: *StringTable, gpa: std.mem.Allocator) void {
        self.map.deinit(gpa);
    }

    /// 按文本取字符串 id；文本必须已登记。
    fn id(self: *const StringTable, text: []const u8) u32 {
        return self.map.get(text).?;
    }
};

/// 单次生成任务的编码器。
const Encoder = struct {
    gpa: std.mem.Allocator,
    db: *Database,
    chain: ?*Chain,
    slots: []Slot,
    slot_by_pkg: std.AutoHashMapUnmanaged(PackageId, u16) = .empty,

    paths: std.ArrayListUnmanaged(PathEntry) = .empty,
    path_map: std.StringHashMapUnmanaged(u32) = .empty,
    externals: std.ArrayListUnmanaged(ExternalKey) = .empty,
    external_map: std.HashMapUnmanaged(ExternalKey, u32, ExternalKeyContext, 80) = .empty,
    types: std.ArrayListUnmanaged(TypeOut) = .empty,
    type_map: std.AutoHashMapUnmanaged(TypeId, u32) = .empty,
    pkg_path_idx: std.AutoHashMapUnmanaged(PackageId, u32) = .empty,

    nominal_outs: std.ArrayListUnmanaged(NominalOut) = .empty,
    alias_outs: std.ArrayListUnmanaged(AliasOut) = .empty,
    callable_outs: std.ArrayListUnmanaged(CallableOut) = .empty,
    prop_outs: std.ArrayListUnmanaged(TypeTableOut) = .empty,
    var_outs: std.ArrayListUnmanaged(TypeTableOut) = .empty,
    export_groups: std.ArrayListUnmanaged(ExportGroupOut) = .empty,
    enum_groups: std.ArrayListUnmanaged(EnumGroupOut) = .empty,
    extend_outs: std.ArrayListUnmanaged(ExtendOut) = .empty,
    dep_outs: std.ArrayListUnmanaged(DepOut) = .empty,

    strings: StringTable = .{},

    /// 释放编码期临时结构。
    fn deinit(self: *Encoder) void {
        var path_it = self.path_map.keyIterator();
        while (path_it.next()) |key| self.gpa.free(key.*);
        self.path_map.deinit(self.gpa);
        self.paths.deinit(self.gpa);
        self.externals.deinit(self.gpa);
        self.external_map.deinit(self.gpa);
        self.types.deinit(self.gpa);
        self.type_map.deinit(self.gpa);
        self.pkg_path_idx.deinit(self.gpa);
        self.slot_by_pkg.deinit(self.gpa);
        self.nominal_outs.deinit(self.gpa);
        self.alias_outs.deinit(self.gpa);
        self.callable_outs.deinit(self.gpa);
        self.prop_outs.deinit(self.gpa);
        self.var_outs.deinit(self.gpa);
        self.export_groups.deinit(self.gpa);
        self.enum_groups.deinit(self.gpa);
        self.extend_outs.deinit(self.gpa);
        self.dep_outs.deinit(self.gpa);
        self.strings.deinit(self.gpa);
    }

    /// 登记包路径并返回路径下标。
    fn internPath(self: *Encoder, org: ?[]const u8, segments: []const []const u8) !u32 {
        var key: std.ArrayListUnmanaged(u8) = .empty;
        defer key.deinit(self.gpa);
        if (org) |text| {
            try key.appendSlice(self.gpa, text);
            try key.appendSlice(self.gpa, "::");
        }
        for (segments, 0..) |segment, i| {
            if (i != 0) try key.append(self.gpa, '.');
            try key.appendSlice(self.gpa, segment);
        }
        if (self.path_map.get(key.items)) |existing| return existing;

        const owned_key = try self.gpa.dupe(u8, key.items);
        errdefer self.gpa.free(owned_key);
        const owned_segments = try self.gpa.alloc([]const u8, segments.len);
        @memcpy(owned_segments, segments);
        const index: u32 = @intCast(self.paths.items.len);
        try self.paths.append(self.gpa, .{ .org = org, .segments = owned_segments });
        try self.path_map.put(self.gpa, owned_key, index);
        return index;
    }

    /// 登记 `PackageId` 的完整路径并返回下标。
    fn internPackagePath(self: *Encoder, pkg: PackageId) !u32 {
        const info = self.db.pkg_interner.getPackage(pkg);
        const org: ?[]const u8 = if (info.org) |org| self.db.strings.get(org) else null;
        const segments = try self.gpa.alloc([]const u8, info.segments.len);
        for (info.segments, 0..) |segment, i| segments[i] = self.db.strings.get(segment);
        return self.internPath(org, segments);
    }

    /// 查询声明所属包的槽位。
    fn slotOf(self: *const Encoder, pkg: PackageId) ?u16 {
        return self.slot_by_pkg.get(pkg);
    }

    /// 编码 `DefRef`。
    fn encodeDefRef(self: *Encoder, def: DefId, current: u16) !DefRefOut {
        return self.encodeDefRefMode(def, current, true);
    }

    /// 编码跨包共享类型池中的 `DefRef`；同文件目标一律使用显式包 ordinal，避免包内下标歧义。
    fn encodeDefRefShared(self: *Encoder, def: DefId, current: u16) !DefRefOut {
        return self.encodeDefRefMode(def, current, false);
    }

    /// 编码 `DefRef`；`allow_local` 为真时同包目标可编码为 tag 0。
    fn encodeDefRefMode(self: *Encoder, def: DefId, current: u16, allow_local: bool) !DefRefOut {
        if (self.slotOf(def.pkg)) |ordinal| {
            const slot = self.slots[ordinal];
            if (slot.pkg != def.pkg) return error.InvalidDefRecord;
            if (allow_local and ordinal == current) {
                return .{ .local = def.idx };
            }
            return .{ .bundle = .{ .ordinal = ordinal, .local = def.idx } };
        }
        const entry = try self.db.getDef(def);
        if (entry.owner != null) return error.UnaddressableSymbol;
        if (entry.effective_vis == .private) return error.UnaddressableSymbol;
        const chain_owns = if (self.chain) |value| value.owns(self.db, def.pkg) else false;
        if (!chain_owns) {
            const is_bootstrap = if (self.db.packages.get(def.pkg)) |ps| ps.is_bootstrap else false;
            if (!is_bootstrap) {
                const full = try self.db.packageFullName(self.gpa, def.pkg);
                std.debug.print("缺少依赖包: {s}\n", .{full});
                return error.MissingDependency;
            }
        }

        const ps = try self.db.packageState(def.pkg);
        var ordinal: u16 = 0;
        var found = false;
        for (ps.lookupTop(entry.name)) |exported| {
            const export_entry = try self.db.getDef(exported.def);
            if (export_entry.kind != entry.kind) continue;
            if (DefId.eql(exported.def, def)) {
                found = true;
                break;
            }
            ordinal += 1;
        }
        if (!found) return error.UnaddressableSymbol;

        const path_idx = try self.internPackagePath(def.pkg);
        const key = ExternalKey{
            .path_idx = path_idx,
            .name = self.db.strings.get(entry.name),
            .kind = entry.kind,
            .ordinal = ordinal,
        };
        if (self.external_map.get(key)) |existing| return .{ .external = existing };
        const index: u32 = @intCast(self.externals.items.len);
        try self.externals.append(self.gpa, key);
        try self.external_map.put(self.gpa, key, index);
        return .{ .external = index };
    }

    /// 递归编码类型并返回类型池下标。
    fn internType(self: *Encoder, ty: TypeId, current: u16, depth: usize) !u32 {
        if (self.type_map.get(ty)) |existing| return existing;
        if (depth > 512) return error.InvalidTypeRecord;
        const record: TypeOut = switch (self.db.types.get(ty)) {
            .err, .quest, .ideal_int, .ideal_float => return error.InvalidTypeRecord,
            .prim => |kind| .{ .prim = kind },
            .nominal => |n| blk: {
                const def = try self.encodeDefRefShared(n.def, current);
                const args = try self.gpa.alloc(u32, self.db.types.getList(n.args).len);
                for (self.db.types.getList(n.args), 0..) |arg, i| {
                    args[i] = try self.internType(arg, current, depth + 1);
                }
                break :blk .{ .nominal = .{ .def = def, .args = args } };
            },
            .cpointer => |elem| .{ .cpointer = try self.internType(elem, current, depth + 1) },
            .raw_array => |elem| .{ .raw_array = try self.internType(elem, current, depth + 1) },
            .varray => |v| .{ .varray = .{
                .elem = try self.internType(v.elem, current, depth + 1),
                .len = v.len,
            } },
            .tuple => |list| blk: {
                const elems = self.db.types.getList(list);
                const out = try self.gpa.alloc(u32, elems.len);
                for (elems, 0..) |elem, i| out[i] = try self.internType(elem, current, depth + 1);
                break :blk .{ .tuple = out };
            },
            .func => |f| blk: {
                const params = self.db.types.getList(f.params);
                const out = try self.gpa.alloc(u32, params.len);
                for (params, 0..) |param, i| out[i] = try self.internType(param, current, depth + 1);
                break :blk .{ .func = .{
                    .params = out,
                    .ret = try self.internType(f.ret, current, depth + 1),
                    .is_cfunc = f.is_cfunc,
                } };
            },
            .type_param => |tp| blk: {
                const owner = switch (tp.owner) {
                    .def => |def| def,
                    .local => return error.InvalidTypeRecord,
                };
                if (owner.pkg != self.slots[current].pkg) return error.InvalidTypeRecord;
                const owner_entry = try self.db.getDef(owner);
                if (tp.index >= owner_entry.type_param_names.len) return error.InvalidTypeRecord;
                break :blk .{ .type_param = .{
                    .owner_global = self.slots[current].def_start + owner.idx,
                    .index = tp.index,
                } };
            },
            .class_this => |def| blk: {
                const target = try self.db.getDef(def);
                if (!isNominalContainer(target.kind)) return error.InvalidTypeRecord;
                break :blk .{ .class_this = try self.encodeDefRefShared(def, current) };
            },
        };
        const index: u32 = @intCast(self.types.items.len);
        try self.types.append(self.gpa, record);
        try self.type_map.put(self.gpa, ty, index);
        return index;
    }

    /// 编码已冻结的泛型形参引用；所有者必须是当前包声明（构造器可沿用宿主类型形参）。
    fn typeParamsRefsOut(self: *Encoder, refs: []const analysis.TypeParamRef, current: u16) ![]const TypeParamOut {
        const slot = self.slots[current];
        const out = try self.gpa.alloc(TypeParamOut, refs.len);
        for (refs, 0..) |ref, i| {
            const owner = switch (ref.owner) {
                .def => |def| def,
                .local => return error.InvalidTypeRecord,
            };
            if (owner.pkg != slot.pkg) return error.InvalidTypeRecord;
            const owner_entry = try self.db.getDef(owner);
            if (ref.index >= owner_entry.type_param_names.len) return error.InvalidTypeRecord;
            out[i] = .{ .owner_global = slot.def_start + owner.idx, .index = ref.index };
        }
        return out;
    }

    /// 编码 `where` 约束列表。
    fn whereOut(self: *Encoder, bounds: []const analysis.package_state.GenericBoundSig, current: u16) ![]const WhereOut {
        const out = try self.gpa.alloc(WhereOut, bounds.len);
        for (bounds, 0..) |bound, i| {
            const uppers = try self.gpa.alloc(u32, bound.upper_bounds.len);
            for (bound.upper_bounds, 0..) |upper, j| {
                uppers[j] = try self.internType(upper, current, 0);
            }
            out[i] = .{
                .subject = try self.internType(bound.subject, current, 0),
                .uppers = uppers,
            };
        }
        return out;
    }

    /// 编码名义类型头。
    fn nominalOut(
        self: *Encoder,
        header: *const NominalHeader,
        global: u32,
        current: u16,
    ) !NominalOut {
        const supertypes = try self.gpa.alloc(u32, header.supertypes.len);
        for (header.supertypes, 0..) |super, i| {
            supertypes[i] = try self.internType(super, current, 0);
        }
        return .{
            .def_global = global,
            .type_params = try self.typeParamsRefsOut(header.type_params, current),
            .supertypes = supertypes,
            .where_bounds = try self.whereOut(header.where_bounds, current),
            .is_c_type = header.is_c_type,
        };
    }

    /// 编码可调用头。
    fn callableOut(
        self: *Encoder,
        entry: *const DefEntry,
        global: u32,
        ret: TypeId,
        current: u16,
    ) !CallableOut {
        const ps = self.slots[current].ps;
        const sig = ps.callable_headers.get(entry.id.idx) orelse return error.ConfigError;
        const params = try self.gpa.alloc(ParamOut, sig.params.len);
        for (sig.params, 0..) |param, i| {
            params[i] = .{
                .name = if (param.name) |name| self.db.strings.get(name) else null,
                .ty = try self.internType(param.ty, current, 0),
                .is_named = param.is_named,
                .has_default = param.has_default,
            };
        }
        return .{
            .def_global = global,
            .type_params = try self.typeParamsRefsOut(sig.type_params, current),
            .where_bounds = try self.whereOut(sig.where_bounds, current),
            .params = params,
            .is_variadic = sig.is_variadic,
            .is_ctor = sig.is_ctor,
            .is_enum_ctor = sig.is_enum_ctor,
            .ret = try self.internType(ret, current, 0),
        };
    }

    /// 编码扩展记录。
    fn extendOut(self: *Encoder, entry: *const DefEntry, ext: *const ExtendEntry, current: u16) !ExtendOut {
        const target_kind: ExtendTargetOut = switch (ext.target_kind) {
            .nominal => |def| .{ .nominal = try self.encodeDefRef(def, current) },
            .prim => |prim| .{ .prim = prim },
            .builtin => |builtin| .{ .builtin = builtin },
        };
        const implemented = try self.gpa.alloc(u32, ext.implemented_interfaces.len);
        for (ext.implemented_interfaces, 0..) |iface, i| {
            implemented[i] = try self.internType(iface, current, 0);
        }
        const member_ifaces = try self.gpa.alloc(MemberIfaceOut, ext.member_ifaces.len);
        for (ext.member_ifaces, 0..) |member_iface, i| {
            if (member_iface.member.pkg != entry.id.pkg) return error.ConfigError;
            const iface: ?DefRefOut = if (member_iface.implemented_iface) |iface_def|
                try self.encodeDefRef(iface_def, current)
            else
                null;
            member_ifaces[i] = .{ .member_local = member_iface.member.idx, .iface = iface };
        }
        const constraints = try self.gpa.alloc(DefRefOut, ext.constraint_types.len);
        for (ext.constraint_types, 0..) |constraint, i| {
            constraints[i] = try self.encodeDefRef(constraint, current);
        }
        return .{
            .ordinal = self.slots[current].ordinal,
            .def_local = entry.id.idx,
            .target_kind = target_kind,
            .target_ty = try self.internType(ext.target_ty, current, 0),
            .type_params = try self.typeParamsRefsOut(ext.type_params, current),
            .where_bounds = try self.whereOut(ext.where_bounds, current),
            .implemented = implemented,
            .member_ifaces = member_ifaces,
            .export_vis = ext.export_vis,
            .is_direct = ext.is_direct,
            .is_exported = ext.is_exported,
            .constraints = constraints,
            .doc = if (ext.doc) |doc| self.db.strings.get(doc) else null,
        };
    }

    /// 编码顶层导出名称组。
    fn exportOut(self: *Encoder, slot: Slot) !void {
        const names = try self.gpa.alloc(InternedId, slot.ps.top_exports.count());
        var index: usize = 0;
        var it = slot.ps.top_exports.keyIterator();
        while (it.next()) |name| : (index += 1) names[index] = name.*;
        std.mem.sort(InternedId, names, self.db, struct {
            fn lt(db: *Database, a: InternedId, b: InternedId) bool {
                return std.mem.lessThan(u8, db.strings.get(a), db.strings.get(b));
            }
        }.lt);
        for (names) |name| {
            const entries = slot.ps.lookupTop(name);
            const out = try self.gpa.alloc(ExportOut, entries.len);
            for (entries, 0..) |entry, i| {
                out[i] = .{
                    .def = try self.encodeDefRef(entry.def, slot.ordinal),
                    .vis = entry.vis,
                    .is_reexport = entry.is_reexport,
                };
            }
            try self.export_groups.append(self.gpa, .{
                .ordinal = slot.ordinal,
                .name = self.db.strings.get(name),
                .entries = out,
            });
        }
    }

    /// 编码枚举构造器名称组。
    fn enumOut(self: *Encoder, slot: Slot) !void {
        const names = try self.gpa.alloc(InternedId, slot.ps.enum_ctors.count());
        var index: usize = 0;
        var it = slot.ps.enum_ctors.keyIterator();
        while (it.next()) |name| : (index += 1) names[index] = name.*;
        std.mem.sort(InternedId, names, self.db, struct {
            fn lt(db: *Database, a: InternedId, b: InternedId) bool {
                return std.mem.lessThan(u8, db.strings.get(a), db.strings.get(b));
            }
        }.lt);
        for (names) |name| {
            const ctors = slot.ps.enum_ctors.get(name) orelse continue;
            const out = try self.gpa.alloc(u32, ctors.len);
            for (ctors, 0..) |ctor, i| {
                if (ctor.pkg != slot.pkg) return error.ConfigError;
                out[i] = ctor.idx;
            }
            try self.enum_groups.append(self.gpa, .{
                .ordinal = slot.ordinal,
                .name = self.db.strings.get(name),
                .defs = out,
            });
        }
    }

    /// 编码直接依赖组。
    fn depOut(self: *Encoder, slot: Slot) !void {
        const paths = try self.gpa.alloc(u32, slot.ps.direct_deps.len);
        for (slot.ps.direct_deps, 0..) |dep, i| {
            paths[i] = try self.internPackagePath(dep);
        }
        try self.dep_outs.append(self.gpa, .{ .ordinal = slot.ordinal, .paths = paths });
    }
};

/// 名义头中间表示。
const NominalOut = struct {
    def_global: u32,
    type_params: []const TypeParamOut,
    supertypes: []const u32,
    where_bounds: []const WhereOut,
    is_c_type: bool,
};

/// 类型形参中间表示。
const TypeParamOut = struct {
    owner_global: u32,
    index: u16,
};

/// `where` 约束中间表示。
const WhereOut = struct {
    subject: u32,
    uppers: []const u32,
};

/// 类型别名头中间表示。
const AliasOut = struct {
    def_global: u32,
    type_params: []const TypeParamOut,
    target: u32,
};

/// 可调用头中间表示。
const CallableOut = struct {
    def_global: u32,
    type_params: []const TypeParamOut,
    where_bounds: []const WhereOut,
    params: []const ParamOut,
    is_variadic: bool,
    is_ctor: bool,
    is_enum_ctor: bool,
    ret: u32,
};

/// 形参中间表示。
const ParamOut = struct {
    name: ?[]const u8,
    ty: u32,
    is_named: bool,
    has_default: bool,
};

/// 属性或变量类型表项。
const TypeTableOut = struct {
    def_global: u32,
    ty: u32,
};

/// 顶层导出的名称组。
const ExportGroupOut = struct {
    ordinal: u16,
    name: []const u8,
    entries: []const ExportOut,
};

/// 单条导出条目。
const ExportOut = struct {
    def: DefRefOut,
    vis: Visibility,
    is_reexport: bool,
};

/// 枚举构造器名称组。
const EnumGroupOut = struct {
    ordinal: u16,
    name: []const u8,
    defs: []const u32,
};

/// 扩展目标中间表示。
const ExtendTargetOut = union(enum) {
    nominal: DefRefOut,
    prim: PrimKind,
    builtin: analysis.package_state.BuiltinExtendTarget,
};

/// 扩展记录中间表示。
const ExtendOut = struct {
    ordinal: u16,
    def_local: u32,
    target_kind: ExtendTargetOut,
    target_ty: u32,
    type_params: []const TypeParamOut,
    where_bounds: []const WhereOut,
    implemented: []const u32,
    member_ifaces: []const MemberIfaceOut,
    export_vis: Visibility,
    is_direct: bool,
    is_exported: bool,
    constraints: []const DefRefOut,
    doc: ?[]const u8,
};

/// 扩展成员接口中间表示。
const MemberIfaceOut = struct {
    member_local: u32,
    iface: ?DefRefOut,
};

/// 直接依赖中间表示。
const DepOut = struct {
    ordinal: u16,
    paths: []const u32,
};

/// 判定声明种类是否为名义容器。
fn isNominalContainer(kind: SymbolKind) bool {
    return switch (kind) {
        .class_, .struct_, .enum_, .interface_ => true,
        else => false,
    };
}

/// 判定声明种类是否携带可调用头。
fn isCallableKind(kind: SymbolKind) bool {
    return switch (kind) {
        .func_, .method, .constructor, .primary_ctor, .finalizer, .enum_variant => true,
        else => false,
    };
}

/// 生成单个 bundle：登记源码、构建包状态、编码并写出文件。
fn generateBundle(
    run: std.mem.Allocator,
    io: Io,
    task: Task,
    opts: *const Options,
    feature_set: ?common.features.FeatureSet,
    target: analysis.type_interner.TargetConfig,
    when_config: analysis.platform.Config,
) !void {
    // 预编译依赖文件字节必须存活到 Database 释放之后。
    var precompiled_bytes = try run.alloc([]const u8, task.precompiled.len);
    for (task.precompiled, 0..) |path, i| {
        precompiled_bytes[i] = try Io.Dir.cwd().readFileAlloc(io, path, run, .limited(Format.max_bundle_bytes));
    }
    var chain: ?*Chain = null;
    if (precompiled_bytes.len > 0) {
        const created = try run.create(Chain);
        created.* = try Chain.init(run, precompiled_bytes);
        chain = created;
    }
    defer if (chain) |value| value.deinit();

    var macro_native: ?*native.Native = null;
    var db_config: analysis.DatabaseConfig = .{};
    db_config.features = feature_set;
    db_config.target = target;
    db_config.when = when_config;
    if (opts.macro_libs.items.len > 0) {
        const runtime_lib = opts.runtime_lib orelse return error.ConfigError;
        const worker = opts.worker orelse return error.ConfigError;
        const created = try native.Native.init(run, .{
            .runtime_lib = runtime_lib,
            .worker_exe = worker,
            .macro_libs = opts.macro_libs.items,
            .features = feature_set,
        });
        macro_native = created;
        db_config.macro = created.asProvider();
    }
    defer if (macro_native) |value| value.deinit();

    if (chain) |value| db_config.preload_provider = value.provider();

    var db = try Database.init(run, db_config);
    defer db.deinit();

    // 依赖源码先登记；同一路径可能因多个包共享目录而重复出现，只登记一次。
    var registered_externals: std.StringHashMapUnmanaged(void) = .empty;
    defer registered_externals.deinit(run);
    for (task.packages) |pkg_spec| {
        for (pkg_spec.externals) |dir| {
            const paths = try collectSources(run, io, dir);
            for (paths) |path| {
                if (registered_externals.contains(path)) continue;
                const text = try Io.Dir.cwd().readFileAlloc(io, path, run, .limited(64 * 1024 * 1024));
                _ = try db.addExternalFile(path, text, .{});
                try registered_externals.put(run, path, {});
            }
        }
    }

    var target_files: std.ArrayListUnmanaged(common.FileId) = .empty;
    var registered_sources: std.StringHashMapUnmanaged(void) = .empty;
    defer registered_sources.deinit(run);
    for (task.packages) |pkg_spec| {
        for (pkg_spec.sources) |dir| {
            const paths = try collectSources(run, io, dir);
            for (paths) |path| {
                if (registered_sources.contains(path)) continue;
                const text = try Io.Dir.cwd().readFileAlloc(io, path, run, .limited(64 * 1024 * 1024));
                const fid = try db.addWorkspaceFile(path, text, .{});
                try registered_sources.put(run, path, {});
                try target_files.append(run, fid);
            }
        }
    }

    // 按包路径归组目标文件。
    var found_pkgs: std.ArrayListUnmanaged(PackageId) = .empty;
    for (task.packages) |pkg_spec| {
        var matched: ?PackageId = null;
        var it = db.source.iterator();
        while (it.next()) |entry| {
            if (db.source.expansionOrigin(entry.id) != null) continue;
            if (db.isPreloadViewFile(entry.id)) continue;
            const pkg = try db.packageOfFile(entry.id);
            const full = try db.packageFullName(run, pkg);
            if (!std.mem.eql(u8, full, pkg_spec.path)) continue;
            matched = pkg;
        }
        if (matched == null) return error.ConfigError;
        if (chain) |value| {
            if (value.owns(&db, matched.?)) return error.ConfigError;
        }
        try found_pkgs.append(run, matched.?);
    }

    var slots = try run.alloc(Slot, found_pkgs.items.len);
    var def_start: u32 = 0;
    for (found_pkgs.items, 0..) |pkg, i| {
        const ps = try db.packageState(pkg);
        slots[i] = .{
            .pkg = pkg,
            .ps = ps,
            .ordinal = @intCast(i),
            .def_start = def_start,
        };
        def_start += @intCast(ps.defs.len);
    }

    try checkDiagnostics(&db, run, target_files.items, opts.deny_warnings, opts.allow_source_diagnostics);
    try checkMacroAbsence(&db, run, target_files.items, slots, opts.allow_unexpanded_macros, opts.macro_libs.items.len > 0);
    try validateStdCore(&db, slots);

    var encoder = Encoder{
        .gpa = run,
        .db = &db,
        .chain = chain,
        .slots = slots,
    };
    defer encoder.deinit();
    for (slots, 0..) |slot, i| {
        try encoder.slot_by_pkg.put(run, slot.pkg, @intCast(i));
        try encoder.pkg_path_idx.put(run, slot.pkg, try encoder.internPackagePath(slot.pkg));
    }

    try buildIntermediate(&encoder);
    try collectStrings(&encoder, task.labels);
    const bytes = try writeBundle(&encoder, task.labels);

    if (!opts.verify_only) {
        tool_io.writeAtomic(io, task.output, bytes) catch |err| {
            std.debug.print("写出失败: {s}\n", .{@errorName(err)});
            return error.OutputError;
        };
    }
    if (opts.verify) {
        try verifyBundle(run, bytes, precompiled_bytes, slots, &db);
    }
}

/// 命令行入口。
pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const io = init.io;

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const run = arena.allocator();

    var args = try init.minimal.args.iterateAllocator(run);
    _ = args.next();
    const opts = parseArgs(run, &args) catch |err| {
        std.debug.print("参数错误: {s}\n{s}", .{ @errorName(err), usage });
        return 1;
    };
    if (opts.help) {
        try Io.File.stdout().writeStreamingAll(io, usage);
        return 0;
    }

    runTool(run, io, &opts) catch |err| {
        std.debug.print("error: {s}\n", .{@errorName(err)});
        return if (err == error.OutputError) 2 else 1;
    };
    return 0;
}

/// 按命令行或 manifest 组织生成任务并执行。
fn runTool(run: std.mem.Allocator, io: Io, opts: *const Options) !void {
    if (opts.manifest != null and opts.package_path != null) return error.ConfigError;
    if (opts.manifest == null and opts.package_path == null) return error.ConfigError;

    const manifest_path = if (opts.manifest) |path| try resolvePath(run, io, null, path) else null;
    const manifest_dir: ?[]const u8 = if (manifest_path) |path| std.fs.path.dirname(path) else null;
    var manifest: ?Manifest = null;
    if (manifest_path) |path| {
        const text = try Io.Dir.cwd().readFileAlloc(io, path, run, .limited(16 * 1024 * 1024));
        const text_z = try run.allocSentinel(u8, text.len, 0);
        @memcpy(text_z, text);
        var diagnostics: std.zon.parse.Diagnostics = undefined;
        manifest = std.zon.parse.fromSlice(Manifest, .{
            .gpa = run,
            .arena = run,
            .source = text_z,
            .diagnostics = &diagnostics,
        }) catch |err| switch (err) {
            error.OutOfMemory => return err,
            error.ParseZon => {
                diagnostics.log(path);
                return error.ConfigError;
            },
        };
        if (manifest.?.version != 1) return error.ConfigError;
    }

    const feature_list: ?[]const u8 = opts.features orelse if (manifest) |m| blk: {
        const list = m.features orelse break :blk null;
        break :blk try std.mem.join(run, ",", list);
    } else null;
    var feature_set: ?common.features.FeatureSet = null;
    if (feature_list) |list| {
        const outcome = common.features.resolveList(list);
        feature_set = switch (outcome) {
            .ok => |set| set,
            .invalid_ref, .failure => {
                var message: Io.Writer.Allocating = .init(run);
                try common.features.writeOutcomeMessage(outcome, &message.writer);
                std.debug.print("error: {s}\n", .{message.written()});
                return error.ConfigError;
            },
        };
    }

    const target = if (manifest) |m| if (m.target) |spec| try toTargetConfig(spec) else analysis.type_interner.TargetConfig{} else analysis.type_interner.TargetConfig{};

    var when_config: analysis.platform.Config = .{};
    if (manifest) |m| {
        if (m.when) |spec| {
            when_config.default = spec.default orelse .{};
            when_config.files = spec.files;
        }
    }
    for (opts.when_pairs.items) |pair| try applyWhenPair(run, &when_config.default, pair);

    // 宏配置：命令行优先，manifest 补充。
    var macro_libs: std.ArrayListUnmanaged(native.MacroLibEntry) = .empty;
    try macro_libs.appendSlice(run, opts.macro_libs.items);
    var runtime_lib = opts.runtime_lib;
    var worker = opts.worker;
    if (manifest) |m| {
        for (m.macro_libs) |spec| {
            if (opts.macro_libs.items.len != 0) break;
            const pair = try parsePair(run, spec);
            try macro_libs.append(run, .{ .package = pair.key, .path = pair.value });
        }
        if (runtime_lib == null) runtime_lib = m.runtime_lib;
        if (worker == null) worker = m.worker;
    }

    var tasks: std.ArrayListUnmanaged(Task) = .empty;
    if (manifest) |m| {
        if (m.bundles.len == 0) return error.ConfigError;
        for (m.bundles) |bundle| {
            if (bundle.packages.len == 0) return error.ConfigError;
            var packages = try run.alloc(PackageSpec, bundle.packages.len);
            var precompiled: std.ArrayListUnmanaged([]const u8) = .empty;
            var seen_precompiled: std.StringHashMapUnmanaged(void) = .empty;
            for (bundle.packages, 0..) |pkg_spec, i| {
                var sources = try run.alloc([]const u8, pkg_spec.sources.len);
                for (pkg_spec.sources, 0..) |dir, j| {
                    sources[j] = try resolvePath(run, io, manifest_dir, dir);
                }
                var externals = try run.alloc([]const u8, pkg_spec.externals.len);
                for (pkg_spec.externals, 0..) |dir, j| {
                    externals[j] = try resolvePath(run, io, manifest_dir, dir);
                }
                for (pkg_spec.precompiled) |file| {
                    const resolved = try resolvePath(run, io, manifest_dir, file);
                    if (seen_precompiled.contains(resolved)) continue;
                    try seen_precompiled.put(run, resolved, {});
                    try precompiled.append(run, resolved);
                }
                packages[i] = .{
                    .path = pkg_spec.path,
                    .sources = sources,
                    .externals = externals,
                    .precompiled = &.{},
                };
            }
            try tasks.append(run, .{
                .output = try resolvePath(run, io, manifest_dir, bundle.output),
                .labels = bundle.labels,
                .packages = packages,
                .precompiled = precompiled.items,
            });
        }
    } else {
        if (opts.roots.items.len == 0) return error.ConfigError;
        const output = try resolvePath(run, io, null, opts.output orelse return error.ConfigError);
        var sources = try run.alloc([]const u8, opts.roots.items.len);
        for (opts.roots.items, 0..) |dir, i| sources[i] = try resolvePath(run, io, null, dir);
        var externals = try run.alloc([]const u8, opts.externals.items.len);
        for (opts.externals.items, 0..) |dir, i| externals[i] = try resolvePath(run, io, null, dir);
        var precompiled = try run.alloc([]const u8, opts.precompiled.items.len);
        for (opts.precompiled.items, 0..) |file, i| precompiled[i] = try resolvePath(run, io, null, file);
        var packages = try run.alloc(PackageSpec, 1);
        packages[0] = .{
            .path = opts.package_path.?,
            .sources = sources,
            .externals = externals,
            .precompiled = &.{},
        };
        try tasks.append(run, .{
            .output = output,
            .labels = opts.labels.items,
            .packages = packages,
            .precompiled = precompiled,
        });
    }

    // 同一包不得由多个输出文件提供。
    var seen_packages: std.StringHashMapUnmanaged(void) = .empty;
    for (tasks.items) |task| {
        for (task.packages) |pkg_spec| {
            const gop = try seen_packages.getOrPut(run, pkg_spec.path);
            if (gop.found_existing) return error.ConfigError;
        }
    }

    const deny_warnings = opts.deny_warnings or if (manifest) |m| m.deny_warnings else false;
    const allow_source_diagnostics = opts.allow_source_diagnostics or if (manifest) |m| m.allow_source_diagnostics else false;
    const allow_unexpanded = opts.allow_unexpanded_macros or if (manifest) |m| m.allow_unexpanded_macros else false;

    // 任务共享的命令行选项复制到单个 View。
    var effective = opts.*;
    effective.macro_libs = macro_libs;
    effective.runtime_lib = runtime_lib;
    effective.worker = worker;
    effective.deny_warnings = deny_warnings;
    effective.allow_source_diagnostics = allow_source_diagnostics;
    effective.allow_unexpanded_macros = allow_unexpanded;

    for (tasks.items) |task| {
        if (opts.verify_only) {
            const bytes = try Io.Dir.cwd().readFileAlloc(io, task.output, run, .limited(Format.max_bundle_bytes));
            var deps = try run.alloc([]const u8, task.precompiled.len);
            for (task.precompiled, 0..) |path, i| {
                deps[i] = try Io.Dir.cwd().readFileAlloc(io, path, run, .limited(Format.max_bundle_bytes));
            }
            try verifyOnlyFile(run, bytes, deps);
            continue;
        }
        try generateBundle(run, io, task, &effective, feature_set, target, when_config);
    }
}

/// 只校验已有索引文件：解析、挂载并强制加载全部包。
fn verifyOnlyFile(run: std.mem.Allocator, bytes: []const u8, deps: []const []const u8) !void {
    const bundles = try run.alloc([]const u8, deps.len + 1);
    bundles[0] = bytes;
    @memcpy(bundles[1..], deps);
    const chain = try run.create(Chain);
    chain.* = try Chain.init(run, bundles);
    defer chain.deinit();

    var config: analysis.DatabaseConfig = .{};
    config.preload_provider = chain.provider();
    var db = try Database.init(run, config);
    defer db.deinit();

    var it = chain.owners.iterator();
    while (it.next()) |kv| {
        const owner = kv.value_ptr.*;
        const path = chain.bundles[owner.bundle].packagePath(owner.package);
        const segments = try run.alloc(InternedId, path.segments.len);
        for (path.segments, 0..) |segment, i| segments[i] = try db.strings.internStatic(segment);
        const org: ?InternedId = if (path.org) |org| try db.strings.internStatic(org) else null;
        const pkg = try db.pkg_interner.internPackage(org, segments);
        _ = db.packageState(pkg) catch |err| {
            const full = try db.packageFullName(run, pkg);
            std.debug.print("verify-only 加载失败: {s} -> {s}\n", .{ full, @errorName(err) });
            return err;
        };
    }
}

/// 在临时上下文中编码单个源码文件组成的包，返回索引字节。
fn encodeTestBundle(run: std.mem.Allocator, path: []const u8, text: []const u8) ![]u8 {
    var db = try Database.init(run, .{});
    defer db.deinit();
    const fid = try db.addWorkspaceFile(path, text, .{});
    const pkg = try db.packageOfFile(fid);
    const ps = try db.packageState(pkg);
    const slots = try run.alloc(Slot, 1);
    slots[0] = .{ .pkg = pkg, .ps = ps, .ordinal = 0, .def_start = 0 };
    var encoder = Encoder{ .gpa = run, .db = &db, .chain = null, .slots = slots };
    defer encoder.deinit();
    try encoder.slot_by_pkg.put(run, pkg, 0);
    try encoder.pkg_path_idx.put(run, pkg, try encoder.internPackagePath(pkg));
    try buildIntermediate(&encoder);
    try collectStrings(&encoder, &.{});
    return writeBundle(&encoder, &.{});
}

const demo_source =
    \\package demo
    \\
    \\public class Point {
    \\    public let x: Int64
    \\    public init(x: Int64) {
    \\        this.x = x
    \\    }
    \\    public prop doubled: Int64 {
    \\        get() {
    \\            x * 2
    \\        }
    \\    }
    \\}
    \\
    \\public type Alias = Int64
    \\
    \\public enum Color {
    \\    Red | Green | Blue
    \\}
    \\
    \\public func add(a: Int64, b: Int64): Int64 {
    \\    a + b
    \\}
    \\
    \\public var counter: Int64 = 0
;

/// 按名称查找顶层声明。
fn topDefByName(db: *Database, ps: *const PackageState, name: []const u8) ?*const DefEntry {
    for (ps.defs) |*entry| {
        if (entry.owner != null) continue;
        if (std.mem.eql(u8, db.strings.get(entry.name), name)) return entry;
    }
    return null;
}

/// 从 Chain 文件路径驻留包。
fn internChainPackage(db: *Database, chain: *Chain, ordinal: u16) !PackageId {
    const path = chain.bundles[0].packagePath(ordinal);
    const segments = try db.gpa.alloc(InternedId, path.segments.len);
    defer db.gpa.free(segments);
    for (path.segments, 0..) |segment, i| segments[i] = try db.strings.internStatic(segment);
    const org: ?InternedId = if (path.org) |org| try db.strings.internStatic(org) else null;
    return db.pkg_interner.internPackage(org, segments);
}

test "生成并加载声明索引" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const run = arena.allocator();

    const bytes = try encodeTestBundle(run, "/virtual/demo.cj", demo_source);

    var chain = try Chain.init(run, &.{bytes});
    defer chain.deinit();
    var config: analysis.DatabaseConfig = .{};
    config.preload_provider = chain.provider();
    var db = try Database.init(run, config);
    defer db.deinit();

    const pkg = try internChainPackage(&db, &chain, 0);
    const ps = try db.packageState(pkg);

    const point = topDefByName(&db, ps, "Point") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(SymbolKind.class_, point.kind);
    const order = topDefByName(&db, ps, "add") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(SymbolKind.func_, order.kind);
    const counter = topDefByName(&db, ps, "counter") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(SymbolKind.variable, counter.kind);
    const alias = topDefByName(&db, ps, "Alias") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(SymbolKind.type_alias, alias.kind);
    const color = topDefByName(&db, ps, "Color") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(SymbolKind.enum_, color.kind);

    const sig = ps.callable_headers.get(order.id.idx) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 2), sig.params.len);
    try std.testing.expect(sig.explicit_ret != null);
    try std.testing.expectEqual(false, sig.is_variadic);

    const point_header = ps.nominal_headers.get(point.id.idx) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 0), point_header.type_params.len);

    try std.testing.expect(ps.prop_types.count() > 0);
    try std.testing.expect(ps.explicit_var_types.count() > 0);
    try std.testing.expect(ps.enum_ctors.count() > 0);
    try std.testing.expect(ps.lookupTop(order.name).len > 0);

    const location = (try chain.materializeHeaderSource(&db, order.id)) orelse return error.TestUnexpectedResult;
    const text = try db.fileContent(location.file);
    try std.testing.expect(std.mem.indexOf(u8, text, "func add") != null);
    try std.testing.expectEqual(null, try db.symbolAt(location.file, location.range.start));
    try std.testing.expectEqual(null, try db.scopeAt(location.file, location.range.start));
    const view_diags = try db.allDiagnostics(run, location.file);
    try std.testing.expectEqual(@as(usize, 0), view_diags.len);
    const view_completions = try db.completionsAt(run, location.file, location.range.start);
    try std.testing.expectEqual(@as(usize, 0), view_completions.len);

    const stable_def = order.id;
    try db.gcTypes();
    const reloaded = try db.packageState(pkg);
    const reloaded_add = topDefByName(&db, reloaded, "add") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(stable_def.idx, reloaded_add.id.idx);
    try std.testing.expectEqual(@as(u32, 1), reloaded_add.id.pkg_gen);

    const view_file = db.preloadViewFileId(stable_def) orelse return error.TestUnexpectedResult;
    try db.removeFile(view_file);
    try std.testing.expect(db.preloadViewFileId(stable_def) == null);
}

test "预编译索引保留 main 入口标记" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const run = arena.allocator();

    const bytes = try encodeTestBundle(run, "/virtual/main.cj", "package demo\nmain() {}\n");

    var chain = try Chain.init(run, &.{bytes});
    defer chain.deinit();
    var config: analysis.DatabaseConfig = .{};
    config.preload_provider = chain.provider();
    var db = try Database.init(run, config);
    defer db.deinit();

    const pkg = try internChainPackage(&db, &chain, 0);
    const ps = try db.packageState(pkg);
    const entry = topDefByName(&db, ps, "main") orelse return error.TestUnexpectedResult;
    try std.testing.expect(entry.flags.is_entry_main);
}

/// 检查包状态与逐文件诊断。
fn checkDiagnostics(
    db: *Database,
    run: std.mem.Allocator,
    files: []const common.FileId,
    deny_warnings: bool,
    allow_source_diagnostics: bool,
) !void {
    var failed = false;
    for (files) |fid| {
        const diags = try analysis.queries.allDiagnostics(db, run, fid);
        for (diags) |diag| {
            if (diag.severity == .err or (deny_warnings and diag.severity == .warning)) {
                if (!allow_source_diagnostics) failed = true;
                const pos = db.positionOf(fid, diag.range.start) catch null;
                std.debug.print("诊断: {s}:{d}:{d}: {s}\n", .{
                    db.source.get(fid).?.path orelse "<view>",
                    if (pos) |p| p.line + 1 else 0,
                    if (pos) |p| p.column + 1 else 0,
                    diag.message,
                });
            }
        }
    }
    for (files) |fid| {
        const pkg = try db.packageOfFile(fid);
        const ps = try db.packageState(pkg);
        for (ps.diagnostics) |diag| {
            if (diag.severity == .err or (deny_warnings and diag.severity == .warning)) {
                if (!allow_source_diagnostics) failed = true;
                std.debug.print("包诊断: {s}\n", .{diag.message});
            }
        }
    }
    if (failed) return error.ConfigError;
}

/// 拒绝宏包、宏声明与未展开的非内置宏。
fn checkMacroAbsence(
    db: *Database,
    run: std.mem.Allocator,
    files: []const common.FileId,
    slots: []const Slot,
    allow_unexpanded: bool,
    has_provider: bool,
) !void {
    _ = run;
    for (slots) |slot| {
        if (slot.ps.is_macro_pkg and !allow_unexpanded) return error.ConfigError;
        for (slot.ps.defs) |entry| {
            if (entry.kind == .macro_ and !allow_unexpanded) return error.ConfigError;
            if (entry.builtin != null) return error.ConfigError;
        }
    }
    if (allow_unexpanded or has_provider) return;
    for (files) |fid| {
        const fs = db.file_states.get(fid) orelse return error.InvalidFileId;
        for (fs.expansions) |record| {
            const exp = record orelse continue;
            for (exp.diagnostics) |diag| {
                if (std.mem.indexOf(u8, diag.message, "未接入宏展开提供方") != null) {
                    return error.ConfigError;
                }
            }
        }
    }
}

/// 校验 `std.core` 的已知声明绑定。
fn validateStdCore(db: *Database, slots: []const Slot) !void {
    for (slots) |slot| {
        const info = db.pkg_interner.getPackage(slot.pkg);
        if (info.segments.len != 2) continue;
        if (!std.mem.eql(u8, db.strings.get(info.segments[0]), "std")) continue;
        if (!std.mem.eql(u8, db.strings.get(info.segments[1]), "core")) continue;

        const known = db.types.known;
        const checks = [_]struct { ?DefId, SymbolKind }{
            .{ known.any_iface, .interface_ },
            .{ known.object_class, .class_ },
            .{ known.string_struct, .struct_ },
            .{ known.array_struct, .struct_ },
            .{ known.option_enum, .enum_ },
            .{ known.option_some, .enum_variant },
            .{ known.option_none, .enum_variant },
        };
        for (checks) |check| {
            const def = check[0] orelse return error.ConfigError;
            const entry = try db.getDef(def);
            if (entry.kind != check[1]) return error.ConfigError;
        }
        if (known.option_some) |some| {
            const entry = try db.getDef(some);
            if (!std.mem.eql(u8, db.strings.get(entry.name), "Some")) return error.ConfigError;
        }
        if (known.option_none) |none| {
            const entry = try db.getDef(none);
            if (!std.mem.eql(u8, db.strings.get(entry.name), "None")) return error.ConfigError;
        }
    }
}

/// 构建全部中间表示并连带编码类型池与外部路径。
fn buildIntermediate(encoder: *Encoder) !void {
    for (encoder.slots, 0..) |slot, ordinal_usize| {
        const current: u16 = @intCast(ordinal_usize);
        const ps = slot.ps;

        for (ps.defs, 0..) |entry, local_idx| {
            const local: u32 = @intCast(local_idx);
            const global = slot.def_start + local;
            errdefer {
                const pkg_name = encoder.db.packageFullName(encoder.gpa, slot.pkg) catch "<unknown>";
                std.debug.print("编码失败: 包 {s} 声明 {s}\n", .{
                    pkg_name,
                    encoder.db.strings.get(entry.name),
                });
            }
            switch (entry.kind) {
                .macro_ => {},
                .builtin_type => return error.ConfigError,
                .prop => {
                    const ty = ps.prop_types.get(local) orelse return error.ConfigError;
                    try encoder.prop_outs.append(encoder.gpa, .{
                        .def_global = global,
                        .ty = try encoder.internType(ty, current, 0),
                    });
                },
                .field, .variable, .constant => {
                    const ty = ps.explicit_var_types.get(local) orelse try encoder.db.varTypeOf(entry.id);
                    try encoder.var_outs.append(encoder.gpa, .{
                        .def_global = global,
                        .ty = try encoder.internType(ty, current, 0),
                    });
                },
                .enum_variant => {
                    if (ps.callable_headers.get(local)) |sig| {
                        const ret = sig.explicit_ret orelse return error.ConfigError;
                        try encoder.callable_outs.append(encoder.gpa, try encoder.callableOut(
                            &entry,
                            global,
                            ret,
                            current,
                        ));
                    } else {
                        const ty = ps.explicit_var_types.get(local) orelse return error.ConfigError;
                        try encoder.var_outs.append(encoder.gpa, .{
                            .def_global = global,
                            .ty = try encoder.internType(ty, current, 0),
                        });
                    }
                },
                .func_, .method, .constructor, .primary_ctor, .finalizer => {
                    const sig = ps.callable_headers.get(local) orelse return error.ConfigError;
                    const ret = sig.explicit_ret orelse try encoder.db.returnTypeOf(entry.id);
                    try encoder.callable_outs.append(encoder.gpa, try encoder.callableOut(
                        &entry,
                        global,
                        ret,
                        current,
                    ));
                },
                .type_alias => {
                    const header = ps.type_alias_headers.get(local) orelse return error.ConfigError;
                    const type_params = try encoder.typeParamsRefsOut(header.type_params, current);
                    try encoder.alias_outs.append(encoder.gpa, .{
                        .def_global = global,
                        .type_params = type_params,
                        .target = try encoder.internType(header.target, current, 0),
                    });
                },
                .class_, .struct_, .enum_, .interface_ => {
                    const header = ps.nominal_headers.get(local) orelse return error.ConfigError;
                    try encoder.nominal_outs.append(encoder.gpa, try encoder.nominalOut(
                        header,
                        global,
                        current,
                    ));
                },
                .extend_ => {
                    const ext = ps.findExtend(entry.id) orelse return error.ConfigError;
                    try encoder.extend_outs.append(encoder.gpa, try encoder.extendOut(
                        &entry,
                        ext,
                        current,
                    ));
                },
                else => return error.ConfigError,
            }
        }

        try encoder.exportOut(slot);
        try encoder.enumOut(slot);
        try encoder.depOut(slot);
    }
}

/// 收集并排序全部字符串。
fn collectStrings(encoder: *Encoder, labels: []const LabelSpec) !void {
    var unique: std.StringHashMapUnmanaged(void) = .empty;
    defer unique.deinit(encoder.gpa);

    for (encoder.paths.items) |path| {
        if (path.org) |org| try unique.put(encoder.gpa, org, {});
        for (path.segments) |segment| try unique.put(encoder.gpa, segment, {});
    }
    for (encoder.externals.items) |ref| try unique.put(encoder.gpa, ref.name, {});
    for (labels) |label| try unique.put(encoder.gpa, label.key, {});
    for (encoder.slots) |slot| {
        for (slot.ps.defs) |entry| {
            try unique.put(encoder.gpa, encoder.db.strings.get(entry.name), {});
            if (entry.doc) |doc| try unique.put(encoder.gpa, encoder.db.strings.get(doc), {});
            for (entry.type_param_names) |name| try unique.put(encoder.gpa, encoder.db.strings.get(name), {});
            if (entry.annotation.deprecated) |deprecated| {
                if (deprecated.message) |message| try unique.put(encoder.gpa, encoder.db.strings.get(message), {});
                if (deprecated.since) |since| try unique.put(encoder.gpa, encoder.db.strings.get(since), {});
            }
            for (entry.annotation.attrs) |attr| try unique.put(encoder.gpa, encoder.db.strings.get(attr), {});
        }
        var sig_it = slot.ps.callable_headers.valueIterator();
        while (sig_it.next()) |sig_ptr| {
            const sig = sig_ptr.*;
            for (sig.params) |param| {
                if (param.name) |name| try unique.put(encoder.gpa, encoder.db.strings.get(name), {});
            }
        }
        for (slot.ps.extends) |ext| {
            if (ext.doc) |doc| try unique.put(encoder.gpa, encoder.db.strings.get(doc), {});
        }
    }

    const ordered = try encoder.gpa.alloc([]const u8, unique.count());
    var index: usize = 0;
    var it = unique.keyIterator();
    while (it.next()) |key| : (index += 1) ordered[index] = key.*;
    std.mem.sort([]const u8, ordered, {}, struct {
        fn lt(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.lt);
    for (ordered, 0..) |text, id| {
        try encoder.strings.map.put(encoder.gpa, text, @intCast(id));
    }
    encoder.strings.ordered = ordered;
}

/// 写出索引文件字节。
fn writeBundle(encoder: *Encoder, labels: []const LabelSpec) ![]u8 {
    var sections: std.ArrayListUnmanaged(Format.EncodedSection) = .empty;
    defer sections.deinit(encoder.gpa);
    var payloads: std.ArrayListUnmanaged([]u8) = .empty;
    defer {
        for (payloads.items) |payload| encoder.gpa.free(payload);
        payloads.deinit(encoder.gpa);
    }

    try appendSection(encoder, &sections, &payloads, .strings, try writeStrings(encoder));
    try appendSection(encoder, &sections, &payloads, .package_paths, try writePaths(encoder));
    try appendSection(encoder, &sections, &payloads, .packages, try writePackages(encoder));
    try appendSection(encoder, &sections, &payloads, .defs, try writeDefs(encoder));
    try appendSection(encoder, &sections, &payloads, .nominal_headers, try writeNominalHeaders(encoder));
    try appendSection(encoder, &sections, &payloads, .type_alias_headers, try writeAliasHeaders(encoder));
    try appendSection(encoder, &sections, &payloads, .callable_headers, try writeCallableHeaders(encoder));
    try appendSection(encoder, &sections, &payloads, .prop_types, try writeTypeTable(encoder, encoder.prop_outs.items));
    try appendSection(encoder, &sections, &payloads, .explicit_var_types, try writeTypeTable(encoder, encoder.var_outs.items));
    try appendSection(encoder, &sections, &payloads, .type_pool, try writeTypePool(encoder));
    try appendSection(encoder, &sections, &payloads, .type_pool_offsets, try writeTypePoolOffsets(encoder));
    try appendSection(encoder, &sections, &payloads, .top_exports, try writeExports(encoder));
    try appendSection(encoder, &sections, &payloads, .enum_ctors, try writeEnumGroups(encoder));
    try appendSection(encoder, &sections, &payloads, .extends, try writeExtends(encoder));
    try appendSection(encoder, &sections, &payloads, .direct_deps, try writeDirectDeps(encoder));
    try appendSection(encoder, &sections, &payloads, .external_refs, try writeExternalRefs(encoder));
    if (labels.len != 0) {
        try appendSection(encoder, &sections, &payloads, .labels, try writeLabels(encoder, labels));
    }

    std.mem.sort(Format.EncodedSection, sections.items, {}, struct {
        fn lt(_: void, a: Format.EncodedSection, b: Format.EncodedSection) bool {
            return @backingInt(a.id) < @backingInt(b.id);
        }
    }.lt);
    return try Format.assemble(encoder.gpa, sections.items);
}

/// 追加一个段负载。
fn appendSection(
    encoder: *Encoder,
    sections: *std.ArrayListUnmanaged(Format.EncodedSection),
    payloads: *std.ArrayListUnmanaged([]u8),
    id: Format.SectionId,
    payload: []u8,
) !void {
    try payloads.append(encoder.gpa, payload);
    try sections.append(encoder.gpa, .{ .id = id, .bytes = payload });
}

/// 写字符串段。
fn writeStrings(encoder: *Encoder) ![]u8 {
    var writer = Format.Writer{ .alloc = encoder.gpa };
    try writer.writeU32(@intCast(encoder.strings.ordered.len));
    var offset: u32 = 0;
    for (encoder.strings.ordered) |text| {
        try writer.writeU32(offset);
        try writer.writeU32(@intCast(text.len));
        offset += @intCast(text.len);
    }
    for (encoder.strings.ordered) |text| try writer.append(text);
    return writer.bytes.toOwnedSlice(encoder.gpa);
}

/// 写包路径段。
fn writePaths(encoder: *Encoder) ![]u8 {
    var writer = Format.Writer{ .alloc = encoder.gpa };
    try writer.writeU32(@intCast(encoder.paths.items.len));
    for (encoder.paths.items) |path| {
        const org_id: u32 = if (path.org) |org| encoder.strings.id(org) else null_string_id;
        try writer.writeU32(org_id);
        try writer.writeU16(@intCast(path.segments.len));
        try writer.writeU16(0);
        for (path.segments) |segment| try writer.writeU32(encoder.strings.id(segment));
    }
    return writer.bytes.toOwnedSlice(encoder.gpa);
}

/// 写包表段。
fn writePackages(encoder: *Encoder) ![]u8 {
    var writer = Format.Writer{ .alloc = encoder.gpa };
    try writer.writeU32(@intCast(encoder.slots.len));
    for (encoder.slots) |slot| {
        const path_idx = encoder.pkg_path_idx.get(slot.pkg) orelse return error.ConfigError;
        try writer.writeU32(path_idx);
        try writer.writeU32(slot.def_start);
        try writer.writeU32(@intCast(slot.ps.defs.len));
        try writer.writeU8(@backingInt(slot.ps.pkg_vis));
        try writer.writeU8(if (slot.ps.is_macro_pkg) 1 else 0);
        try writer.writeU16(0);
    }
    return writer.bytes.toOwnedSlice(encoder.gpa);
}

/// 写声明表段。
fn writeDefs(encoder: *Encoder) ![]u8 {
    var writer = Format.Writer{ .alloc = encoder.gpa };
    const count: u32 = if (encoder.slots.len == 0) 0 else blk: {
        const last = encoder.slots[encoder.slots.len - 1];
        break :blk last.def_start + @as(u32, @intCast(last.ps.defs.len));
    };
    try writer.writeU32(count);
    for (encoder.slots) |slot| {
        for (slot.ps.defs) |entry| {
            try writeDef(encoder, &writer, slot, &entry);
        }
    }
    return writer.bytes.toOwnedSlice(encoder.gpa);
}

/// 写单条声明记录。
fn writeDef(encoder: *Encoder, writer: *Format.Writer, slot: Slot, entry: *const DefEntry) !void {
    try writer.writeU8(@backingInt(entry.kind));
    try writer.writeU8(@backingInt(entry.declared_vis));
    try writer.writeU8(@backingInt(entry.effective_vis));
    try writer.writeU8(entry.macro_params);
    try writer.writeU16(@bitCast(entry.flags));
    try writer.writeU16(@intCast(entry.type_param_names.len));
    try writer.writeU32(encoder.strings.id(encoder.db.strings.get(entry.name)));
    const owner_global: u32 = if (entry.owner) |owner| blk: {
        if (owner.pkg != slot.pkg) return error.ConfigError;
        break :blk slot.def_start + owner.idx;
    } else null_string_id;
    try writer.writeU32(owner_global);
    try writer.writeU32(if (entry.doc) |doc| encoder.strings.id(encoder.db.strings.get(doc)) else null_string_id);
    try writer.writeU32(@intCast(entry.members.len));
    for (entry.type_param_names) |name| try writer.writeU32(encoder.strings.id(encoder.db.strings.get(name)));
    for (entry.members) |member| {
        if (member.pkg != slot.pkg) return error.ConfigError;
        try writer.writeU32(slot.def_start + member.idx);
    }

    var meta: u8 = 0;
    if (entry.annotation.is_intrinsic) meta |= 0x01;
    if (entry.annotation.is_fast_native) meta |= 0x02;
    if (entry.annotation.is_frozen) meta |= 0x04;
    if (entry.annotation.is_const_safe) meta |= 0x08;
    if (entry.annotation.is_annotation_class) meta |= 0x10;
    try writer.writeU8(meta);
    try writer.writeU8(@backingInt(entry.annotation.calling_conv));
    try writer.writeU8(@backingInt(entry.annotation.overflow));
    try writer.writeU8(if (entry.annotation.deprecated != null) 1 else 0);
    try writer.writeU16(entry.annotation.annotation_targets);
    try writer.writeU16(@intCast(entry.annotation.attrs.len));
    if (entry.annotation.deprecated) |deprecated| {
        try writer.writeU32(if (deprecated.message) |message| encoder.strings.id(encoder.db.strings.get(message)) else null_string_id);
        try writer.writeU32(if (deprecated.since) |since| encoder.strings.id(encoder.db.strings.get(since)) else null_string_id);
        try writer.writeU8(if (deprecated.strict) 1 else 0);
    }
    for (entry.annotation.attrs) |attr| try writer.writeU32(encoder.strings.id(encoder.db.strings.get(attr)));
}

/// 写名义头段。
fn writeNominalHeaders(encoder: *Encoder) ![]u8 {
    var writer = Format.Writer{ .alloc = encoder.gpa };
    try writer.writeU32(@intCast(encoder.nominal_outs.items.len));
    for (encoder.nominal_outs.items) |out| {
        try writer.writeU32(out.def_global);
        try writer.writeU32(@intCast(out.type_params.len));
        try writer.writeU32(@intCast(out.supertypes.len));
        try writer.writeU32(@intCast(out.where_bounds.len));
        try writer.writeU8(if (out.is_c_type) 1 else 0);
        try writer.append(&.{ 0, 0, 0 });
        try writeTypeParams(&writer, out.type_params);
        for (out.supertypes) |ty| try writer.writeU32(ty);
        try writeWhereBounds(&writer, out.where_bounds);
    }
    return writer.bytes.toOwnedSlice(encoder.gpa);
}

/// 写类型别名头段。
fn writeAliasHeaders(encoder: *Encoder) ![]u8 {
    var writer = Format.Writer{ .alloc = encoder.gpa };
    try writer.writeU32(@intCast(encoder.alias_outs.items.len));
    for (encoder.alias_outs.items) |out| {
        try writer.writeU32(out.def_global);
        try writer.writeU32(@intCast(out.type_params.len));
        try writer.writeU32(out.target);
        try writeTypeParams(&writer, out.type_params);
    }
    return writer.bytes.toOwnedSlice(encoder.gpa);
}

/// 写可调用头段。
fn writeCallableHeaders(encoder: *Encoder) ![]u8 {
    var writer = Format.Writer{ .alloc = encoder.gpa };
    try writer.writeU32(@intCast(encoder.callable_outs.items.len));
    for (encoder.callable_outs.items) |out| {
        try writer.writeU32(out.def_global);
        try writer.writeU32(@intCast(out.type_params.len));
        try writer.writeU32(@intCast(out.where_bounds.len));
        try writer.writeU32(@intCast(out.params.len));
        try writer.writeU32(out.ret);
        try writer.writeU8(if (out.is_variadic) 1 else 0);
        try writer.writeU8(if (out.is_ctor) 1 else 0);
        try writer.writeU8(if (out.is_enum_ctor) 1 else 0);
        try writer.writeU8(0);
        try writeTypeParams(&writer, out.type_params);
        try writeWhereBounds(&writer, out.where_bounds);
        for (out.params) |param| {
            try writer.writeU32(if (param.name) |name| encoder.strings.id(name) else null_string_id);
            try writer.writeU32(param.ty);
            try writer.writeU8(if (param.is_named) 1 else 0);
            try writer.writeU8(if (param.has_default) 1 else 0);
            try writer.writeU16(0);
        }
    }
    return writer.bytes.toOwnedSlice(encoder.gpa);
}

/// 写属性或变量类型表段。
fn writeTypeTable(encoder: *Encoder, items: []const TypeTableOut) ![]u8 {
    var writer = Format.Writer{ .alloc = encoder.gpa };
    try writer.writeU32(@intCast(items.len));
    for (items) |item| {
        try writer.writeU32(item.def_global);
        try writer.writeU32(item.ty);
    }
    return writer.bytes.toOwnedSlice(encoder.gpa);
}

/// 写类型池段。
fn writeTypePool(encoder: *Encoder) ![]u8 {
    var writer = Format.Writer{ .alloc = encoder.gpa };
    try writer.writeU32(@intCast(encoder.types.items.len));
    for (encoder.types.items) |record| try writeTypeRecord(encoder, &writer, record);
    return writer.bytes.toOwnedSlice(encoder.gpa);
}

/// 写单条类型池记录。
fn writeTypeRecord(encoder: *Encoder, writer: *Format.Writer, record: TypeOut) !void {
    switch (record) {
        .prim => |kind| {
            try writer.writeU8(1);
            try writer.writeU8(0);
            try writer.writeU16(0);
            try writer.writeU8(@backingInt(kind));
            try writer.append(&.{ 0, 0, 0 });
        },
        .nominal => |nominal| {
            try writer.writeU8(2);
            try writer.writeU8(0);
            try writer.writeU16(0);
            try writeDefRef(encoder, writer, nominal.def);
            try writer.writeU32(@intCast(nominal.args.len));
            for (nominal.args) |arg| try writer.writeU32(arg);
        },
        .cpointer => |elem| {
            try writer.writeU8(3);
            try writer.writeU8(0);
            try writer.writeU16(0);
            try writer.writeU32(elem);
        },
        .raw_array => |elem| {
            try writer.writeU8(4);
            try writer.writeU8(0);
            try writer.writeU16(0);
            try writer.writeU32(elem);
        },
        .varray => |v| {
            try writer.writeU8(5);
            try writer.writeU8(0);
            try writer.writeU16(0);
            try writer.writeU32(v.elem);
            try writer.writeU64(v.len);
        },
        .tuple => |elems| {
            try writer.writeU8(6);
            try writer.writeU8(0);
            try writer.writeU16(0);
            try writer.writeU32(@intCast(elems.len));
            for (elems) |elem| try writer.writeU32(elem);
        },
        .func => |f| {
            try writer.writeU8(7);
            try writer.writeU8(0);
            try writer.writeU16(0);
            try writer.writeU8(if (f.is_cfunc) 1 else 0);
            try writer.append(&.{ 0, 0, 0 });
            try writer.writeU32(@intCast(f.params.len));
            for (f.params) |param| try writer.writeU32(param);
            try writer.writeU32(f.ret);
        },
        .type_param => |tp| {
            try writer.writeU8(8);
            try writer.writeU8(0);
            try writer.writeU16(0);
            try writer.writeU32(tp.owner_global);
            try writer.writeU16(tp.index);
            try writer.writeU16(0);
        },
        .class_this => |def| {
            try writer.writeU8(9);
            try writer.writeU8(0);
            try writer.writeU16(0);
            try writeDefRef(encoder, writer, def);
        },
    }
}

/// 写类型池偏移段。
fn writeTypePoolOffsets(encoder: *Encoder) ![]u8 {
    var writer = Format.Writer{ .alloc = encoder.gpa };
    try writer.writeU32(@intCast(encoder.types.items.len));
    var offset: u32 = 0;
    for (encoder.types.items) |record| {
        try writer.writeU32(offset);
        offset += typeRecordSize(record);
    }
    try writer.writeU32(offset);
    return writer.bytes.toOwnedSlice(encoder.gpa);
}

/// 返回单条类型池记录的编码长度。
fn typeRecordSize(record: TypeOut) u32 {
    return switch (record) {
        .prim => 8,
        .nominal => |nominal| 4 + defRefSize(nominal.def) + 4 + 4 * @as(u32, @intCast(nominal.args.len)),
        .cpointer, .raw_array => 8,
        .varray => 16,
        .tuple => |elems| 8 + 4 * @as(u32, @intCast(elems.len)),
        .func => |f| 16 + 4 * @as(u32, @intCast(f.params.len)),
        .type_param => 12,
        .class_this => |def| 4 + defRefSize(def),
    };
}

/// 返回 `DefRef` 编码长度。
fn defRefSize(def: DefRefOut) u32 {
    return switch (def) {
        .local => 5,
        .bundle => 9,
        .external => 5,
    };
}

/// 写 `DefRef`。
fn writeDefRef(encoder: *Encoder, writer: *Format.Writer, def: DefRefOut) !void {
    _ = encoder;
    switch (def) {
        .local => |idx| {
            try writer.writeU8(0);
            try writer.writeU32(idx);
        },
        .bundle => |b| {
            try writer.writeU8(1);
            try writer.writeU16(b.ordinal);
            try writer.writeU16(0);
            try writer.writeU32(b.local);
        },
        .external => |index| {
            try writer.writeU8(2);
            try writer.writeU32(index);
        },
    }
}

/// 写类型形参列表。
fn writeTypeParams(writer: *Format.Writer, params: []const TypeParamOut) !void {
    for (params) |param| {
        try writer.writeU32(param.owner_global);
        try writer.writeU16(param.index);
        try writer.writeU16(0);
    }
}

/// 写 `where` 约束列表。
fn writeWhereBounds(writer: *Format.Writer, bounds: []const WhereOut) !void {
    for (bounds) |bound| {
        try writer.writeU32(bound.subject);
        try writer.writeU32(@intCast(bound.uppers.len));
        for (bound.uppers) |upper| try writer.writeU32(upper);
    }
}

/// 写顶层导出段。
fn writeExports(encoder: *Encoder) ![]u8 {
    var writer = Format.Writer{ .alloc = encoder.gpa };
    try writer.writeU32(@intCast(encoder.export_groups.items.len));
    for (encoder.export_groups.items) |group| {
        try writer.writeU16(group.ordinal);
        try writer.writeU16(@intCast(group.entries.len));
        try writer.writeU32(encoder.strings.id(group.name));
        for (group.entries) |entry| {
            try writeDefRef(encoder, &writer, entry.def);
            try writer.writeU8(@backingInt(entry.vis));
            try writer.writeU8(if (entry.is_reexport) 1 else 0);
            try writer.writeU16(0);
        }
    }
    return writer.bytes.toOwnedSlice(encoder.gpa);
}

/// 写枚举构造器段。
fn writeEnumGroups(encoder: *Encoder) ![]u8 {
    var writer = Format.Writer{ .alloc = encoder.gpa };
    try writer.writeU32(@intCast(encoder.enum_groups.items.len));
    for (encoder.enum_groups.items) |group| {
        try writer.writeU16(group.ordinal);
        try writer.writeU16(@intCast(group.defs.len));
        try writer.writeU32(encoder.strings.id(group.name));
        for (group.defs) |def| try writer.writeU32(def);
    }
    return writer.bytes.toOwnedSlice(encoder.gpa);
}

/// 写扩展段。
fn writeExtends(encoder: *Encoder) ![]u8 {
    var writer = Format.Writer{ .alloc = encoder.gpa };
    try writer.writeU32(@intCast(encoder.extend_outs.items.len));
    for (encoder.extend_outs.items) |out| {
        try writer.writeU16(out.ordinal);
        try writer.writeU16(0);
        try writer.writeU32(out.def_local);
        const target_tag: u8 = switch (out.target_kind) {
            .nominal => 0,
            .prim => 1,
            .builtin => 2,
        };
        try writer.writeU8(target_tag);
        try writer.writeU8(switch (out.target_kind) {
            .prim => |prim| @backingInt(prim),
            else => 0,
        });
        try writer.writeU8(switch (out.target_kind) {
            .builtin => |builtin| @backingInt(builtin),
            else => 0,
        });
        try writer.writeU8(@backingInt(out.export_vis));
        try writer.writeU8(if (out.is_direct) 1 else 0);
        try writer.writeU8(if (out.is_exported) 1 else 0);
        try writer.writeU16(0);
        switch (out.target_kind) {
            .nominal => |def| try writeDefRef(encoder, &writer, def),
            else => {},
        }
        try writer.writeU32(out.target_ty);
        try writer.writeU32(@intCast(out.type_params.len));
        try writer.writeU32(@intCast(out.where_bounds.len));
        try writer.writeU32(@intCast(out.implemented.len));
        try writer.writeU32(@intCast(out.member_ifaces.len));
        try writer.writeU32(@intCast(out.constraints.len));
        try writer.writeU32(if (out.doc) |doc| encoder.strings.id(doc) else null_string_id);
        try writeTypeParams(&writer, out.type_params);
        try writeWhereBounds(&writer, out.where_bounds);
        for (out.implemented) |iface| try writer.writeU32(iface);
        for (out.member_ifaces) |member_iface| {
            try writer.writeU32(member_iface.member_local);
            try writer.writeU8(if (member_iface.iface != null) 1 else 0);
            try writer.append(&.{ 0, 0, 0 });
            if (member_iface.iface) |iface| try writeDefRef(encoder, &writer, iface);
        }
        for (out.constraints) |constraint| try writeDefRef(encoder, &writer, constraint);
    }
    return writer.bytes.toOwnedSlice(encoder.gpa);
}

/// 写直接依赖段。
fn writeDirectDeps(encoder: *Encoder) ![]u8 {
    var writer = Format.Writer{ .alloc = encoder.gpa };
    try writer.writeU32(@intCast(encoder.dep_outs.items.len));
    for (encoder.dep_outs.items) |group| {
        try writer.writeU16(group.ordinal);
        try writer.writeU16(@intCast(group.paths.len));
        for (group.paths) |path| try writer.writeU32(path);
    }
    return writer.bytes.toOwnedSlice(encoder.gpa);
}

/// 写外部符号路径段。
fn writeExternalRefs(encoder: *Encoder) ![]u8 {
    var writer = Format.Writer{ .alloc = encoder.gpa };
    try writer.writeU32(@intCast(encoder.externals.items.len));
    for (encoder.externals.items) |ref| {
        try writer.writeU32(ref.path_idx);
        try writer.writeU32(encoder.strings.id(ref.name));
        try writer.writeU8(@backingInt(ref.kind));
        try writer.writeU8(0);
        try writer.writeU16(ref.ordinal);
    }
    return writer.bytes.toOwnedSlice(encoder.gpa);
}

/// 写标签段。
fn writeLabels(encoder: *Encoder, labels: []const LabelSpec) ![]u8 {
    var writer = Format.Writer{ .alloc = encoder.gpa };
    try writer.writeU32(@intCast(labels.len));
    for (labels) |label| {
        try writer.writeU32(encoder.strings.id(label.key));
        try writer.writeU32(@intCast(label.value.len));
        try writer.append(label.value);
    }
    return writer.bytes.toOwnedSlice(encoder.gpa);
}

/// 报告校验失败的具体字段。
fn printVerifyFailure(what: []const u8, slot: Slot, idx: u32) void {
    std.debug.print("校验失败: {s} def={d} idx={d}\n", .{ what, slot.pkg.index(), idx });
}

/// 在新 `Database` 中加载索引并比对符号表。
fn verifyBundle(
    run: std.mem.Allocator,
    bytes: []const u8,
    deps: []const []const u8,
    slots: []const Slot,
    source_db: *Database,
) !void {
    const bundles = try run.alloc([]const u8, deps.len + 1);
    bundles[0] = bytes;
    @memcpy(bundles[1..], deps);
    const chain = try run.create(Chain);
    chain.* = try Chain.init(run, bundles);
    defer chain.deinit();

    var config: analysis.DatabaseConfig = .{};
    config.preload_provider = chain.provider();
    var db = try Database.init(run, config);
    defer db.deinit();

    for (slots) |slot| {
        const info = source_db.pkg_interner.getPackage(slot.pkg);
        const segments = try run.alloc(InternedId, info.segments.len);
        for (info.segments, 0..) |segment, i| segments[i] = try db.strings.internStatic(source_db.strings.get(segment));
        const org: ?InternedId = if (info.org) |org_id| try db.strings.internStatic(source_db.strings.get(org_id)) else null;
        const pkg = try db.pkg_interner.internPackage(org, segments);
        const loaded = db.packageState(pkg) catch |err| {
            const full = try source_db.packageFullName(run, slot.pkg);
            std.debug.print("验证加载失败: {s} -> {s}\n", .{ full, @errorName(err) });
            return err;
        };
        if (!loaded.is_preloaded) {
            printVerifyFailure("is_preloaded", slot, 0);
            return error.VerifyFailed;
        }
        if (loaded.defs.len != slot.ps.defs.len) {
            printVerifyFailure("defs.len", slot, 0);
            return error.VerifyFailed;
        }
        if (loaded.top_exports.count() != slot.ps.top_exports.count()) {
            printVerifyFailure("top_exports.count", slot, 0);
            return error.VerifyFailed;
        }
        if (loaded.enum_ctors.count() != slot.ps.enum_ctors.count()) {
            printVerifyFailure("enum_ctors.count", slot, 0);
            return error.VerifyFailed;
        }
        if (loaded.extends.len != slot.ps.extends.len) {
            printVerifyFailure("extends.len", slot, 0);
            return error.VerifyFailed;
        }
        for (slot.ps.defs, 0..) |expected, idx| {
            const actual = loaded.defs[idx];
            if (expected.kind != actual.kind) {
                printVerifyFailure("kind", slot, @intCast(idx));
                return error.VerifyFailed;
            }
            if (expected.declared_vis != actual.declared_vis) {
                printVerifyFailure("declared_vis", slot, @intCast(idx));
                return error.VerifyFailed;
            }
            if (expected.effective_vis != actual.effective_vis) {
                printVerifyFailure("effective_vis", slot, @intCast(idx));
                return error.VerifyFailed;
            }
            if (!std.mem.eql(u8, source_db.strings.get(expected.name), db.strings.get(actual.name))) {
                printVerifyFailure("name", slot, @intCast(idx));
                return error.VerifyFailed;
            }
            if ((expected.owner == null) != (actual.owner == null)) {
                printVerifyFailure("owner presence", slot, @intCast(idx));
                return error.VerifyFailed;
            }
            if (expected.owner != null and expected.owner.?.idx != actual.owner.?.idx) {
                printVerifyFailure("owner idx", slot, @intCast(idx));
                return error.VerifyFailed;
            }
            if (@as(u16, @bitCast(expected.flags)) != @as(u16, @bitCast(actual.flags))) {
                printVerifyFailure("flags", slot, @intCast(idx));
                return error.VerifyFailed;
            }
            if (expected.members.len != actual.members.len) {
                printVerifyFailure("members.len", slot, @intCast(idx));
                return error.VerifyFailed;
            }
            for (expected.members, actual.members) |e, a| {
                if (e.idx != a.idx) {
                    printVerifyFailure("member idx", slot, @intCast(idx));
                    return error.VerifyFailed;
                }
            }
            if (expected.type_param_names.len != actual.type_param_names.len) {
                printVerifyFailure("type_param_names.len", slot, @intCast(idx));
                return error.VerifyFailed;
            }
        }

        var nh_it = slot.ps.nominal_headers.iterator();
        while (nh_it.next()) |kv| {
            const expected = kv.value_ptr.*;
            const actual = loaded.nominal_headers.get(kv.key_ptr.*) orelse {
                printVerifyFailure("nominal header missing", slot, kv.key_ptr.*);
                return error.VerifyFailed;
            };
            if (expected.is_c_type != actual.is_c_type or expected.type_params.len != actual.type_params.len or
                expected.supertypes.len != actual.supertypes.len or expected.where_bounds.len != actual.where_bounds.len)
            {
                printVerifyFailure("nominal header shape", slot, kv.key_ptr.*);
                return error.VerifyFailed;
            }
            for (expected.supertypes, actual.supertypes) |e, a| {
                if (!try typeTextEqual(source_db, &db, run, e, a)) {
                    printVerifyFailure("nominal supertype", slot, kv.key_ptr.*);
                    return error.VerifyFailed;
                }
            }
        }

        var alias_it = slot.ps.type_alias_headers.iterator();
        while (alias_it.next()) |kv| {
            const expected = kv.value_ptr.*;
            const actual = loaded.type_alias_headers.get(kv.key_ptr.*) orelse {
                printVerifyFailure("alias header missing", slot, kv.key_ptr.*);
                return error.VerifyFailed;
            };
            if (!try typeTextEqual(source_db, &db, run, expected.target, actual.target)) {
                printVerifyFailure("alias target", slot, kv.key_ptr.*);
                return error.VerifyFailed;
            }
        }

        var sig_it = slot.ps.callable_headers.iterator();
        while (sig_it.next()) |kv| {
            const expected = kv.value_ptr.*;
            const actual = loaded.callable_headers.get(kv.key_ptr.*) orelse {
                printVerifyFailure("callable header missing", slot, kv.key_ptr.*);
                return error.VerifyFailed;
            };
            if (expected.params.len != actual.params.len or expected.is_variadic != actual.is_variadic or
                expected.is_ctor != actual.is_ctor or expected.is_enum_ctor != actual.is_enum_ctor)
            {
                printVerifyFailure("callable header shape", slot, kv.key_ptr.*);
                return error.VerifyFailed;
            }
            const source_def = slot.ps.getDef(kv.key_ptr.*) orelse return error.VerifyFailed;
            const expected_ret = expected.explicit_ret orelse try source_db.returnTypeOf(source_def.id);
            const actual_ret = actual.explicit_ret orelse return error.VerifyFailed;
            if (!try typeTextEqual(source_db, &db, run, expected_ret, actual_ret)) {
                const e_text = try analysis.symbol_view.formatType(source_db, run, expected_ret);
                const a_text = try analysis.symbol_view.formatType(&db, run, actual_ret);
                std.debug.print("return mismatch: expected={s} actual={s}\n", .{ e_text, a_text });
                printVerifyFailure("callable return", slot, kv.key_ptr.*);
                return error.VerifyFailed;
            }
            for (expected.params, actual.params) |e, a| {
                if (!try typeTextEqual(source_db, &db, run, e.ty, a.ty)) {
                    printVerifyFailure("callable param", slot, kv.key_ptr.*);
                    return error.VerifyFailed;
                }
            }
        }

        var prop_it = slot.ps.prop_types.iterator();
        while (prop_it.next()) |kv| {
            const actual = loaded.prop_types.get(kv.key_ptr.*) orelse {
                printVerifyFailure("prop type missing", slot, kv.key_ptr.*);
                return error.VerifyFailed;
            };
            if (!try typeTextEqual(source_db, &db, run, kv.value_ptr.*, actual)) {
                printVerifyFailure("prop type", slot, kv.key_ptr.*);
                return error.VerifyFailed;
            }
        }
        var var_it = slot.ps.explicit_var_types.iterator();
        while (var_it.next()) |kv| {
            const actual = loaded.explicit_var_types.get(kv.key_ptr.*) orelse {
                printVerifyFailure("var type missing", slot, kv.key_ptr.*);
                return error.VerifyFailed;
            };
            if (!try typeTextEqual(source_db, &db, run, kv.value_ptr.*, actual)) {
                printVerifyFailure("var type", slot, kv.key_ptr.*);
                return error.VerifyFailed;
            }
        }

        var export_it = slot.ps.top_exports.iterator();
        while (export_it.next()) |kv| {
            const name = source_db.strings.get(kv.key_ptr.*);
            const actual_name = db.strings.lookup(name) orelse {
                printVerifyFailure("export name missing", slot, 0);
                return error.VerifyFailed;
            };
            const expected_entries = kv.value_ptr.*;
            const actual_entries = loaded.lookupTop(actual_name);
            if (expected_entries.len != actual_entries.len) {
                printVerifyFailure("export entry count", slot, 0);
                return error.VerifyFailed;
            }
            for (expected_entries, actual_entries) |e, a| {
                if (e.vis != a.vis or e.is_reexport != a.is_reexport) {
                    printVerifyFailure("export entry flags", slot, 0);
                    return error.VerifyFailed;
                }
                if (!try defTextEqual(source_db, &db, run, e.def, a.def)) {
                    printVerifyFailure("export def", slot, 0);
                    return error.VerifyFailed;
                }
            }
        }

        var enum_it = slot.ps.enum_ctors.iterator();
        while (enum_it.next()) |kv| {
            const name = source_db.strings.get(kv.key_ptr.*);
            const actual_name = db.strings.lookup(name) orelse {
                printVerifyFailure("enum group missing", slot, 0);
                return error.VerifyFailed;
            };
            const expected_defs = kv.value_ptr.*;
            const actual_defs = loaded.enum_ctors.get(actual_name) orelse {
                printVerifyFailure("enum group missing", slot, 0);
                return error.VerifyFailed;
            };
            if (expected_defs.len != actual_defs.len) {
                printVerifyFailure("enum group count", slot, 0);
                return error.VerifyFailed;
            }
            for (expected_defs, actual_defs) |e, a| {
                if (!try defTextEqual(source_db, &db, run, e, a)) {
                    printVerifyFailure("enum ctor def", slot, 0);
                    return error.VerifyFailed;
                }
            }
        }

        for (slot.ps.extends, loaded.extends) |expected, actual| {
            if (!try typeTextEqual(source_db, &db, run, expected.target_ty, actual.target_ty)) {
                printVerifyFailure("extend target", slot, expected.def.idx);
                return error.VerifyFailed;
            }
            if (expected.implemented_interfaces.len != actual.implemented_interfaces.len) {
                printVerifyFailure("extend interfaces count", slot, expected.def.idx);
                return error.VerifyFailed;
            }
            for (expected.implemented_interfaces, actual.implemented_interfaces) |e, a| {
                if (!try typeTextEqual(source_db, &db, run, e, a)) {
                    printVerifyFailure("extend interface", slot, expected.def.idx);
                    return error.VerifyFailed;
                }
            }
        }
    }
}

/// 比较两个来自不同 `Database` 的类型文本。
fn typeTextEqual(a_db: *Database, b_db: *Database, alloc: std.mem.Allocator, a: TypeId, b: TypeId) !bool {
    const a_text = try analysis.symbol_view.formatType(a_db, alloc, a);
    const b_text = try analysis.symbol_view.formatType(b_db, alloc, b);
    return std.mem.eql(u8, a_text, b_text);
}

/// 比较两个来自不同 `Database` 的声明的包路径、名字与种类。
fn defTextEqual(a_db: *Database, b_db: *Database, alloc: std.mem.Allocator, a: DefId, b: DefId) !bool {
    const a_entry = try a_db.getDef(a);
    const b_entry = try b_db.getDef(b);
    if (a_entry.kind != b_entry.kind) return false;
    if (!std.mem.eql(u8, a_db.strings.get(a_entry.name), b_db.strings.get(b_entry.name))) return false;
    const a_pkg = try a_db.packageFullName(alloc, a.pkg);
    const b_pkg = try b_db.packageFullName(alloc, b.pkg);
    return std.mem.eql(u8, a_pkg, b_pkg);
}

/// 断言声明的视图可解析、名称区间与声明名一致。
fn expectViewParses(db: *Database, chain: *Chain, def: DefId, expected_name: []const u8) !void {
    const location = (try chain.materializeHeaderSource(db, def)) orelse return error.TestUnexpectedResult;
    const text = try db.fileContent(location.file);
    const range = location.range;
    if (range.end > text.len or range.start > range.end) return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings(expected_name, text[range.start..range.end]);
    _ = try db.syntaxRoot(location.file);
    _ = try db.positionOf(location.file, range.start);
}

test "生成结果确定且视图可解析" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const run = arena.allocator();

    const first = try encodeTestBundle(run, "/virtual/demo.cj", demo_source);
    const second = try encodeTestBundle(run, "/virtual/demo.cj", demo_source);
    try std.testing.expectEqualSlices(u8, first, second);

    var chain = try Chain.init(run, &.{first});
    defer chain.deinit();
    var config: analysis.DatabaseConfig = .{};
    config.preload_provider = chain.provider();
    var db = try Database.init(run, config);
    defer db.deinit();

    const pkg = try internChainPackage(&db, &chain, 0);
    const ps = try db.packageState(pkg);

    const point = topDefByName(&db, ps, "Point") orelse return error.TestUnexpectedResult;
    try expectViewParses(&db, &chain, point.id, "Point");
    const alias = topDefByName(&db, ps, "Alias") orelse return error.TestUnexpectedResult;
    try expectViewParses(&db, &chain, alias.id, "Alias");
    const color = topDefByName(&db, ps, "Color") orelse return error.TestUnexpectedResult;
    try expectViewParses(&db, &chain, color.id, "Color");
    const order = topDefByName(&db, ps, "add") orelse return error.TestUnexpectedResult;
    try expectViewParses(&db, &chain, order.id, "add");

    for (ps.defs) |entry| {
        if (entry.owner == null) continue;
        switch (entry.kind) {
            .method, .constructor, .primary_ctor, .field, .prop, .enum_variant => {
                const name = db.strings.get(entry.name);
                const expected = if (entry.kind == .constructor) "init" else name;
                try expectViewParses(&db, &chain, entry.id, expected);
            },
            else => {},
        }
    }

    const provider = chain.provider();
    const subpackages = try provider.vtable.listSubpackages(provider.ptr, &db, null, run);
    var found_demo = false;
    for (subpackages) |sub| {
        const full = try db.packageFullName(run, sub);
        if (std.mem.eql(u8, full, "demo")) found_demo = true;
    }
    try std.testing.expect(found_demo);

    const matches = try provider.vtable.searchExportedSymbols(provider.ptr, &db, "ad", run);
    var found_add = false;
    for (matches) |item| {
        if (std.mem.eql(u8, db.strings.get(item.name), "add")) found_add = true;
    }
    try std.testing.expect(found_add);

    try std.testing.expectError(error.PackageAlreadyLoaded, provider.vtable.loadPackage(provider.ptr, &db, pkg));
    const saved = db.packages.fetchRemove(pkg) orelse return error.TestUnexpectedResult;
    defer db.packages.put(db.gpa, pkg, saved.value) catch unreachable;
    try chain.loading.put(chain.gpa, pkg, {});
    defer _ = chain.loading.remove(pkg);
    try std.testing.expectError(error.PackageCycle, provider.vtable.loadPackage(provider.ptr, &db, pkg));
}

test "有错误的源码拒绝生成" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const run = arena.allocator();

    var db = try Database.init(run, .{});
    defer db.deinit();
    const fid = try db.addWorkspaceFile(
        "/virtual/bad.cj",
        "package bad\n\npublic func broken(): Int64 {\n    missing_name\n}\n",
        .{},
    );
    const pkg = try db.packageOfFile(fid);
    _ = try db.packageState(pkg);
    try std.testing.expectError(error.ConfigError, checkDiagnostics(&db, run, &.{fid}, false, false));
}

test "多包同文件成员索引与跨包定义引用" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const run = arena.allocator();

    var db = try Database.init(run, .{});
    defer db.deinit();
    const file_a = try db.addWorkspaceFile(
        "/virtual/a.cj",
        "package a\n\npublic class A {\n    public let value: Int64\n\n    public init(value: Int64) {\n        this.value = value\n    }\n}\n",
        .{},
    );
    const file_b = try db.addWorkspaceFile(
        "/virtual/b.cj",
        "package b\n\nimport a.*\n\npublic class B {\n    public let other: A\n\n    public init(other: A) {\n        this.other = other\n    }\n}\n",
        .{},
    );
    const pkg_a = try db.packageOfFile(file_a);
    const pkg_b = try db.packageOfFile(file_b);
    const ps_a = try db.packageState(pkg_a);
    const ps_b = try db.packageState(pkg_b);

    const slots = try run.alloc(Slot, 2);
    slots[0] = .{ .pkg = pkg_a, .ps = ps_a, .ordinal = 0, .def_start = 0 };
    slots[1] = .{ .pkg = pkg_b, .ps = ps_b, .ordinal = 1, .def_start = @intCast(ps_a.defs.len) };

    var encoder = Encoder{ .gpa = run, .db = &db, .chain = null, .slots = slots };
    defer encoder.deinit();
    for (slots, 0..) |slot, i| {
        try encoder.slot_by_pkg.put(run, slot.pkg, @intCast(i));
        try encoder.pkg_path_idx.put(run, slot.pkg, try encoder.internPackagePath(slot.pkg));
    }
    try buildIntermediate(&encoder);
    try collectStrings(&encoder, &.{});
    const bytes = try writeBundle(&encoder, &.{});

    var chain = try Chain.init(run, &.{bytes});
    defer chain.deinit();
    var config: analysis.DatabaseConfig = .{};
    config.preload_provider = chain.provider();
    var loaded_db = try Database.init(run, config);
    defer loaded_db.deinit();

    const path_b = chain.bundles[0].packagePath(1);
    const segments = try run.alloc(InternedId, path_b.segments.len);
    for (path_b.segments, 0..) |segment, i| segments[i] = try loaded_db.strings.internStatic(segment);
    const loaded_b = try loaded_db.pkg_interner.internPackage(null, segments);
    const state_b = try loaded_db.packageState(loaded_b);

    const class_b = topDefByName(&loaded_db, state_b, "B") orelse return error.TestUnexpectedResult;
    var field: ?*const DefEntry = null;
    for (class_b.members) |member| {
        const entry = state_b.getDef(member.idx) orelse return error.TestUnexpectedResult;
        if (std.mem.eql(u8, loaded_db.strings.get(entry.name), "other")) field = entry;
    }
    const field_entry = field orelse return error.TestUnexpectedResult;
    const owner = field_entry.owner orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(class_b.id.idx, owner.idx);
    var found_member = false;
    for (class_b.members) |member| {
        if (member.idx == field_entry.id.idx) found_member = true;
    }
    try std.testing.expect(found_member);
    const owners = state_b.member_to_owners.get(field_entry.name) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 1), owners.len);
    try std.testing.expectEqual(class_b.id.idx, owners[0].idx);

    const field_ty = (try loaded_db.varTypeOf(field_entry.id));
    switch (loaded_db.types.get(field_ty)) {
        .nominal => |nominal| {
            const target = try loaded_db.getDef(nominal.def);
            try std.testing.expectEqualStrings("A", loaded_db.strings.get(target.name));
            const target_pkg = try loaded_db.packageFullName(run, nominal.def.pkg);
            try std.testing.expectEqualStrings("a", target_pkg);
        },
        else => return error.TestUnexpectedResult,
    }
}

test "生成的 std.core 预加载文件可供 example.cj 使用" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const run = arena.allocator();

    // 先由源码生成最小 std.core 索引，再用它充当宿主的预编译标准库。
    const core_bytes = try encodeTestBundle(
        run,
        "/virtual/std_core.cj",
        @embedFile("testdata/preload/std_core_min.cj"),
    );
    var chain = try Chain.init(run, &.{core_bytes});
    defer chain.deinit();

    var config: analysis.DatabaseConfig = .{};
    config.preload_provider = chain.provider();
    var db = try Database.init(run, config);
    defer db.deinit();

    const core_pkg = try internChainPackage(&db, &chain, 0);
    const core_ps = try db.packageState(core_pkg);
    try std.testing.expect(core_ps.is_preloaded);
    try std.testing.expect(!core_ps.is_bootstrap);

    const fid = try db.addWorkspaceFile(
        "/virtual/example.cj",
        @embedFile("testdata/preload/example.cj"),
        .{},
    );
    const diagnostics = try analysis.queries.allDiagnostics(&db, run, fid);
    for (diagnostics) |diag| {
        if (diag.severity == .err) {
            std.debug.print("example 诊断: {s}\n", .{diag.message});
            return error.TestUnexpectedResult;
        }
    }

    const text = try db.fileContent(fid);
    const string_offset: u32 = @intCast(std.mem.indexOf(u8, text, "String") orelse return error.TestUnexpectedResult);
    const symbol = (try db.symbolAt(fid, string_offset + 1)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("std.core.String", symbol.qualified_name);
    try std.testing.expectEqual(SymbolKind.struct_, symbol.kind);
    const location = symbol.def_location orelse return error.TestUnexpectedResult;
    const view_text = try db.fileContent(location.file);
    try std.testing.expect(std.mem.indexOf(u8, view_text, "String") != null);

    const option_offset: u32 = @intCast(std.mem.indexOf(u8, text, "Option") orelse return error.TestUnexpectedResult);
    const option_symbol = (try db.symbolAt(fid, option_offset + 1)) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("std.core.Option", option_symbol.qualified_name);
    try std.testing.expectEqual(SymbolKind.enum_, option_symbol.kind);
}
