// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 增量按需语义分析数据库（`Database`）：单文件五内存池与全局池管理、两级增量失效编排、
//! 传递下游包失效、三色环路截断推导与对外聚合视图查询入口。

const std = @import("std");
const common = @import("common");
const frontend = @import("frontend");
const lint_bridge_mod = @import("../lint_bridge.zig");
const ids = @import("../ids.zig");
const string_interner_mod = @import("../interner/StringInterner.zig");
const type_interner_mod = @import("../interner/TypeInterner.zig");
const file_state_mod = @import("FileState.zig");
const compact_state = @import("CompactState.zig");
const expansion_store_mod = @import("ExpansionStore.zig");
const pkg_state_mod = @import("PackageState.zig");
const preload_mod = @import("PreloadIndex.zig");
const scope_mod = @import("../resolve/scope.zig");
const package_mod = @import("../resolve/package.zig");
const file_resolve_mod = @import("../resolve/file.zig");
const builtin_catalog_mod = @import("../builtin/Catalog.zig");
const checker_mod = @import("../typeck/checker.zig");
const syntax_node_mod = @import("../view/SyntaxNode.zig");
const symbol_view_mod = @import("../view/SymbolView.zig");
const scope_view_mod = @import("../view/ScopeView.zig");
const queries_mod = @import("../view/Queries.zig");
const fix_mod = @import("../fix/QuickFix.zig");
const when_config_mod = @import("../platform/WhenConfig.zig");
const when_mod = @import("../platform/When.zig");
const decl_check_mod = @import("../decl/Check.zig");
const macro_mod = @import("../macro/Provider.zig");
const expansion_mod = @import("../macro/Expansion.zig");

const CallableHeaderSig = pkg_state_mod.CallableHeaderSig;
const CallableRef = ids.CallableRef;
const CompletionCandidate = queries_mod.CompletionCandidate;
const DefEntry = pkg_state_mod.DefEntry;
const DefId = ids.DefId;
const ExpansionRecord = expansion_mod.ExpansionRecord;
const FileQueryState = file_state_mod.FileQueryState;
const FileStorageState = file_state_mod.FileStorageState;
const FileResolveData = scope_mod.FileResolveData;
const Residence = compact_state.Residence;
const GlobalItemId = ids.GlobalItemId;
const InternedId = ids.InternedId;
const ItemTypeckData = checker_mod.ItemTypeckData;
const Location = queries_mod.Location;
const NominalHeader = pkg_state_mod.NominalHeader;
const PackageId = ids.PackageId;
const PackageIndexProvider = preload_mod.PackageIndexProvider;
const PackageInterner = string_interner_mod.PackageInterner;
const PackageState = pkg_state_mod.PackageState;
pub const PlatformError = file_state_mod.PlatformError;
const ScopeView = scope_view_mod.ScopeView;
const StringInterner = string_interner_mod.StringInterner;
const SymbolRef = ids.SymbolRef;
const SymbolView = symbol_view_mod.SymbolView;
const SyntaxNode = syntax_node_mod.SyntaxNode;
const TargetConfig = type_interner_mod.TargetConfig;
const TypeAliasHeader = pkg_state_mod.TypeAliasHeader;
const TypeId = ids.TypeId;
const TypeInterner = type_interner_mod.TypeInterner;
const TypeView = symbol_view_mod.TypeView;

/// `std.core` 顶层类型名对应的 `KnownDefs` 字段选择器（字段名与 `KnownDefs` 保持一致以支持反射赋值）。
const KnownDefsField = enum {
    any_iface,
    ctype_iface,
    object_class,
    string_struct,
    array_struct,
    option_enum,
    range_struct,
    iterable_iface,
    iterator_iface,
    to_string_iface,
    equatable_iface,
    comparable_iface,
    countable_iface,
    collection_iface,
    resource_iface,
    exception_class,
    error_class,
    thread_context_iface,
    future_class,
};

/// `std.core` 顶层类型名到 `KnownDefs` 字段的绑定表（按类型名独立查找，不与其它标准库包混入同一条条件链）。
const std_core_known_field_by_name = std.StaticStringMap(KnownDefsField).initComptime(.{
    .{ "Any", .any_iface },
    .{ "CType", .ctype_iface },
    .{ "Object", .object_class },
    .{ "String", .string_struct },
    .{ "Array", .array_struct },
    .{ "Option", .option_enum },
    .{ "Range", .range_struct },
    .{ "Iterable", .iterable_iface },
    .{ "Iterator", .iterator_iface },
    .{ "ToString", .to_string_iface },
    .{ "Equatable", .equatable_iface },
    .{ "Comparable", .comparable_iface },
    .{ "Countable", .countable_iface },
    .{ "Collection", .collection_iface },
    .{ "Resource", .resource_iface },
    .{ "Exception", .exception_class },
    .{ "Error", .error_class },
    .{ "ThreadContext", .thread_context_iface },
    .{ "Future", .future_class },
});

/// 跨项按需推导三色状态机，截断未标注类型的直接递归与相互递归环路。
pub const InferState = union(enum) {
    uncomputed,
    computing,
    computed: TypeId,
};

/// 跨项省略类型依赖观测记录，供 `typeCheckItem` 执行按需依赖校验。
pub const InferredDep = struct {
    def: DefId,
    observed_ty: TypeId,
    kind: enum(u8) { return_ty, var_ty },
};

/// 产出形态；决定是否执行可执行入口 `main` 缺失检查。
pub const OutputKind = enum(u8) {
    exe,
    lib,
    macro_pkg,
};

/// 模块与包入口配置。
pub const ModuleSpec = struct {
    /// 模块名，用于校验同源集合中 `package` 头的根段一致。
    name: ?[]const u8 = null,
    /// 依赖包源码目录；只作配置载体，扫描与登记由工具层执行。
    import_paths: []const []const u8 = &.{},
    /// 目标包全名过滤；为 `null` 时检查登记的全部工作区包。
    package: ?[]const u8 = null,
    /// 本次产出形态；决定是否检查 `main` 缺失。
    output_kind: OutputKind = .exe,
    /// 是否执行可执行入口 `main` 缺失检查（CLI 工具开启；库调用默认关闭）。
    check_entry: bool = false,
    /// 入口检查限定的源码文件路径列表；为空时扫描全部工作区文件。
    entry_files: []const []const u8 = &.{},
};

/// `APILevel_syscap` 配置解析出的 syscap 交集与并集。
pub const SyscapConfig = struct {
    /// 是否启用 syscap 检查。
    enabled: bool = false,
    /// 各设备均支持的 syscap 交集。
    intersection: []const []const u8 = &.{},
    /// 任一设备支持的 syscap 并集。
    union_set: []const []const u8 = &.{},
};

/// `Database` 初始化配置。
pub const DatabaseConfig = struct {
    target: TargetConfig = .{},
    /// syscap 交集与并集配置。
    syscap: SyscapConfig = .{},
    /// `@When` 条件编译求值配置：默认取值与逐文件覆盖。
    when: when_config_mod.Config = .{},
    /// 模块与包产出配置。
    module: ModuleSpec = .{},
    /// 宏包编译模式（`--compile-macro`）：跳过宏调用展开与 `main` 入口检查。
    compile_macro: bool = false,
    /// 启用的 feature 总表；为 `null` 时使用 `common.features.default_set`。
    ///
    /// 非 `null` 时这份总表完全替代默认总表（默认的 `hw/rune_literal` 也不再生效）。
    features: ?common.features.FeatureSet = null,
    default_pkg_name: []const u8 = "default",
    /// 外部预编译标准库索引加载器；在 `Database.init` 阶段一次性挂载 `std.core` 并固定 `KnownDefs`。
    preload_provider: ?PackageIndexProvider = null,
    /// 单文件跨项重算超过该次数时自动重置该文件 `sema_arena` 以控制内存水位。
    sema_recheck_reset_threshold: u32 = 32,
    /// `TypeInterner` 驻留类型数超过该上限时自动在下次 `updateFile` 边界触发 `gcTypes` 回收历史世代类型。
    type_interner_gc_threshold: u32 = 131072,
    /// 宏展开提供方；为 `null` 时宏调用保持未展开并产生诊断。
    macro: ?macro_mod.Provider = null,
};

/// 预编译声明视图缓存条目。
pub const PreloadView = struct {
    /// 视图文件句柄。
    file: common.FileId,
    /// 声明名在视图文本中的字节区间。
    name_range: common.TextRange,
};

/// 面向 LSP、格式化与静态检查平台的增量按需语义分析数据库。
pub const Database = struct {
    gpa: std.mem.Allocator,
    config: DatabaseConfig,
    source: common.Source,
    strings: StringInterner,
    pkg_interner: PackageInterner,
    types: TypeInterner,

    /// 词法分析使用的 lexer 部分表，由 `config.features` 派生；在实例生命周期内固定。
    lexer_features: common.features.PartTable,
    /// 语法分析使用的 parser 部分表，由 `config.features` 派生；在实例生命周期内固定。
    parser_features: common.features.PartTable,
    /// 语义分析使用的 sema 部分表，由 `config.features` 派生；在实例生命周期内固定。
    sema_features: common.features.PartTable,
    /// 完整的 feature 总表，供 parser 内置注解识别与 lowering 注解分类使用。
    feature_set: common.features.FeatureSet,

    file_states: std.AutoHashMapUnmanaged(common.FileId, *FileQueryState) = .empty,
    /// 合成源到其展开记录的索引；记录本身分配在调用点文件的 `expansion_arena`。
    expansion_index: std.AutoHashMapUnmanaged(common.FileId, *const ExpansionRecord) = .empty,
    packages: std.AutoHashMapUnmanaged(PackageId, *PackageState) = .empty,
    /// 记录各包的最新世代号（即使旧 `PackageState` 已销毁仍单调递增，避免重建复用旧世代号）。
    pkg_generations: std.AutoHashMapUnmanaged(PackageId, u32) = .empty,
    /// 反向依赖图：上游 `PackageId` -> 直接导入它的下游 `PackageId` 列表（结构变更执行传递闭包失效）。
    reverse_pkg_deps: std.AutoHashMapUnmanaged(PackageId, std.ArrayListUnmanaged(PackageId)) = .empty,
    /// 正在构建中的包集合与临时状态指针（用于检测跨包循环依赖并避免本包声明头消解重入 `buildPackageState`）。
    building_pkgs: std.AutoHashMapUnmanaged(PackageId, void) = .empty,
    building_pkg_states: std.AutoHashMapUnmanaged(PackageId, *PackageState) = .empty,
    /// 是否已有归属 `std.core` 的源文件（引导包存在时用于延迟切换为源码构建的包）。
    std_core_source_pending: bool = false,
    /// 宏体是否以退出码 0 主动结束执行进程（`Process.current.exit(0)`）：按编译器
    /// 进程内宏执行语义，整次编译随之成功结束，查询不再返回任何诊断。
    macro_terminated_cleanly: bool = false,
    /// 可选的 lint 桥接回调；为 `null` 表示未挂载 lint（不启用任何 lint 钩子、诊断与修复转发）。
    /// 挂载方（工具或测试）须保证回调实现的生命周期覆盖本数据库实例的存活期。
    lint_bridge: ?lint_bridge_mod.Bridge = null,

    /// 跨文件省略返回类型与省略绑定类型的记忆化推导缓存（键含 `DefId.pkg_gen`）。
    inferred_ret_cache: std.AutoHashMapUnmanaged(DefId, InferState) = .empty,
    inferred_var_cache: std.AutoHashMapUnmanaged(DefId, InferState) = .empty,
    /// 当前活跃的按需推导调用链（同时涵盖省略返回类型函数与省略类型变量，用于精确切分实际参与环路的成员）。
    active_infer_chain: std.ArrayListUnmanaged(DefId) = .empty,
    /// 记录在省略返回类型或省略变量类型推导中参与递归环路的声明 `DefId`（供类型检查阶段发射循环推导诊断）。
    cyclic_inferred_defs: std.AutoHashMapUnmanaged(DefId, void) = .empty,
    /// 类型别名展开三色缓存（拦截循环 `type A = B; type B = A`）。
    type_alias_cache: std.AutoHashMapUnmanaged(DefId, InferState) = .empty,

    /// `DefId` 到声明视图的缓存。
    preload_views: std.AutoHashMapUnmanaged(DefId, PreloadView) = .empty,
    /// 视图文件到 `DefId` 的反向索引；未绑定 `DefId` 时为 `null`。
    preload_view_files: std.AutoHashMapUnmanaged(common.FileId, ?DefId) = .empty,

    /// 递增修订版本号，标记工作区发生过修改，避免同一查询周期内重复遍历 `inferred_deps`。
    revision: u64 = 0,

    // --- 生命周期管理 ---

    /// 初始化分析数据库与全局内存基础设施；挂载预编译或内置最小 `std.core`、绑定 `types.known`
    /// 并安装不可变内置目录。
    pub fn init(gpa: std.mem.Allocator, config: DatabaseConfig) PlatformError!Database {
        const feature_set = config.features orelse common.features.default_set;
        var db: Database = .{
            .gpa = gpa,
            .config = config,
            .source = common.Source.init(gpa),
            .strings = StringInterner.init(gpa),
            .pkg_interner = PackageInterner.init(gpa),
            .types = try TypeInterner.init(gpa, config.target),
            .lexer_features = feature_set.part(.lexer),
            .parser_features = feature_set.part(.parser),
            .sema_features = feature_set.part(.sema),
            .feature_set = feature_set,
        };
        errdefer db.deinit();

        try db.mountStdCore();
        try db.installBuiltinTypeDocs();
        _ = try builtin_catalog_mod.install(&db);
        return db;
    }

    /// 释放全部文件状态、包状态、驻留池与 `common.Source`。
    /// 挂载了 lint 桥接时先通知其失效全部 lint 缓存，再清空桥接字段。
    pub fn deinit(self: *Database) void {
        self.notifyLintInvalidateAll();
        self.lint_bridge = null;
        var fs_it = self.file_states.valueIterator();
        while (fs_it.next()) |fs| {
            fs.*.deinit();
            self.gpa.destroy(fs.*);
        }
        self.file_states.deinit(self.gpa);
        self.expansion_index.deinit(self.gpa);

        var pkg_it = self.packages.valueIterator();
        while (pkg_it.next()) |ps| {
            ps.*.deinit();
            self.gpa.destroy(ps.*);
        }
        self.packages.deinit(self.gpa);
        self.pkg_generations.deinit(self.gpa);

        var rev_it = self.reverse_pkg_deps.valueIterator();
        while (rev_it.next()) |list| list.deinit(self.gpa);
        self.reverse_pkg_deps.deinit(self.gpa);

        self.building_pkgs.deinit(self.gpa);
        self.building_pkg_states.deinit(self.gpa);
        self.inferred_ret_cache.deinit(self.gpa);
        self.inferred_var_cache.deinit(self.gpa);
        self.active_infer_chain.deinit(self.gpa);
        self.cyclic_inferred_defs.deinit(self.gpa);
        self.type_alias_cache.deinit(self.gpa);
        self.preload_views.deinit(self.gpa);
        self.preload_view_files.deinit(self.gpa);

        self.types.deinit();
        self.pkg_interner.deinit();
        self.strings.deinit();
        self.source.deinit();
        self.* = undefined;
    }

    /// 安装编译器内建基础类型的默认文档注释；与 `std.core` 来源无关。
    pub fn installBuiltinTypeDocs(self: *Database) PlatformError!void {
        const pairs = [_]struct { ids.PrimKind, []const u8 }{
            .{ .int8, "8 位有符号整数类型（范围 -128 至 127）。" },
            .{ .int16, "16 位有符号整数类型（范围 -32768 至 32767）。" },
            .{ .int32, "32 位有符号整数类型。" },
            .{ .int64, "64 位有符号整数类型，也是无后缀整数字面量的默认类型。" },
            .{ .int_native, "与目标平台指针位宽一致的有符号整数类型。" },
            .{ .uint8, "8 位无符号整数类型（范围 0 至 255）。" },
            .{ .uint16, "16 位无符号整数类型（范围 0 至 65535）。" },
            .{ .uint32, "32 位无符号整数类型。" },
            .{ .uint64, "64 位无符号整数类型。" },
            .{ .uint_native, "与目标平台指针位宽一致的无符号整数类型。" },
            .{ .float16, "IEEE 754 半精度（16 位）浮点类型。" },
            .{ .float32, "IEEE 754 单精度（32 位）浮点类型。" },
            .{ .float64, "IEEE 754 双精度（64 位）浮点类型，也是无后缀浮点字面量的默认类型。" },
            .{ .rune, "表示单个 Unicode 码点的字符类型。" },
            .{ .bool_, "布尔逻辑类型，取值为 true 或 false。" },
            .{ .unit, "仅包含唯一取值 () 的单元类型。" },
            .{ .nothing, "所有类型的底类型，表示不会正常返回的发散表达式。" },
            .{ .cstring, "C 互操作空终止字节字符串类型。" },
        };
        for (pairs) |pair| {
            self.types.setPrimDoc(pair[0], try self.strings.intern(pair[1]));
        }
    }

    /// 挂载 `std.core`（优先调用外部 `preload_provider`，否则使用内置最小引导包）。
    fn mountStdCore(self: *Database) PlatformError!void {
        if (self.config.preload_provider) |prov| {
            const s_std = try self.strings.intern("std");
            const s_core = try self.strings.intern("core");
            const core_pkg = try self.pkg_interner.internPackage(null, &.{ s_std, s_core });
            if (prov.vtable.hasPackage(prov.ptr, self, core_pkg)) {
                if (try prov.vtable.loadPackage(prov.ptr, self, core_pkg)) |ps| {
                    errdefer {
                        ps.deinit();
                        self.gpa.destroy(ps);
                    }
                    try self.pkg_generations.put(self.gpa, core_pkg, ps.generation);
                    try self.packages.put(self.gpa, core_pkg, ps);
                    self.bindKnownDefsFromPackage(ps);
                    return;
                }
            }
        }
        try preload_mod.bootstrapBuiltinCore(self);
    }

    /// 从已加载的标准库预编译包中按“包路径 + 类型名”独立绑定 `types.known` 句柄：
    /// `std.core` 顶层类型按名称表写入对应字段并展开 `Option` 构造器；`std.sync.Lock` 与 `std.ast.Tokens`
    /// 各自按包路径单独查找，仅在尚未绑定时写入。
    fn bindKnownDefsFromPackage(self: *Database, ps: *const PackageState) void {
        if (self.packagePathIs(ps.pkg_id, &.{ "std", "core" })) {
            self.types.known.std_core_pkg = ps.pkg_id;
            for (ps.defs) |de| {
                if (de.owner != null) continue;
                const field = std_core_known_field_by_name.get(self.strings.get(de.name)) orelse continue;
                self.setKnownField(field, de.id);
            }
            if (self.types.known.option_enum) |opt_def| {
                if (ps.getDef(opt_def.idx)) |oe| {
                    for (oe.members) |m| {
                        if (ps.getDef(m.idx)) |me| {
                            const nm = self.strings.get(me.name);
                            if (std.mem.eql(u8, nm, "Some")) self.types.known.option_some = m;
                            if (std.mem.eql(u8, nm, "None")) self.types.known.option_none = m;
                        }
                    }
                }
            }
            return;
        }
        if (self.packagePathIs(ps.pkg_id, &.{ "std", "sync" })) {
            self.bindFirstTopLevelDefNamed(ps, "Lock", &self.types.known.lock_iface);
        } else if (self.packagePathIs(ps.pkg_id, &.{ "std", "ast" })) {
            self.bindFirstTopLevelDefNamed(ps, "Tokens", &self.types.known.tokens_struct);
        }
    }

    /// 清空 `std.core` 来源的 `KnownDefs` 句柄，保留其它标准库预编译包（如 `std.sync`、`std.ast`）绑定。
    fn clearStdCoreKnownDefs(self: *Database) void {
        self.types.known.std_core_pkg = null;
        self.types.known.option_some = null;
        self.types.known.option_none = null;
        for (std_core_known_field_by_name.values()) |field| self.setKnownField(field, null);
    }

    /// 判断包路径是否与 `path` 从根到叶逐段完全一致。
    fn packagePathIs(self: *const Database, pkg: PackageId, path: []const []const u8) bool {
        const info = self.pkg_interner.getPackage(pkg);
        if (info.segments.len != path.len) return false;
        for (info.segments, path) |seg, expected| {
            if (!std.mem.eql(u8, self.strings.get(seg), expected)) return false;
        }
        return true;
    }

    /// 判定 `pkg` 是否为标准库核心包 `std.core`；内建嵌入 API 默认只在该包内可见。
    pub fn isStdCorePackage(self: *const Database, pkg: PackageId) bool {
        return self.packagePathIs(pkg, &.{ "std", "core" });
    }

    /// 判定 `pkg` 内是否可见内建 `RawArray`：启用 `opencj/global_embed_api` 后全局可见，否则仅 `std.core` 可见。
    pub fn rawArrayVisible(self: *const Database, pkg: PackageId) bool {
        return self.sema_features.contains(.opencj_global_embed_api) or self.isStdCorePackage(pkg);
    }

    /// 按内置类型源码名称查找内置目录声明的 `DefId`；非内置名称返回 `null`。
    pub fn builtinTypeDefByName(self: *Database, name: []const u8) ?DefId {
        return builtin_catalog_mod.typeDefByName(self, name);
    }

    /// 判定内置类型声明在 `pkg` 内是否可见；当前只有 `RawArray` 受 feature 门控。
    ///
    /// 句柄失效或包构建失败时返回错误，不把内部不一致降级为“不可见”。
    pub fn builtinTypeVisible(self: *Database, def: DefId, pkg: PackageId) PlatformError!bool {
        const entry = try self.getDef(def);
        const kind = entry.builtin orelse return false;
        return switch (kind) {
            .raw_array => self.rawArrayVisible(pkg),
            else => true,
        };
    }

    /// 按字段选择器写入 `KnownDefs` 中的标准库声明句柄（`null` 表示清空该句柄）。
    fn setKnownField(self: *Database, field: KnownDefsField, value: ?DefId) void {
        switch (field) {
            inline else => |f| @field(self.types.known, @tagName(f)) = value,
        }
    }

    /// 在包顶层非成员声明中查找首个指定名称并写入 `target`；`target` 已有句柄时不覆盖。
    fn bindFirstTopLevelDefNamed(self: *Database, ps: *const PackageState, name: []const u8, target: *?DefId) void {
        if (target.* != null) return;
        for (ps.defs) |de| {
            if (de.owner != null) continue;
            if (!std.mem.eql(u8, self.strings.get(de.name), name)) continue;
            target.* = de.id;
            return;
        }
    }

    /// 回收历史世代残留类型，依次执行五步清理：
    /// 1. 清空推导与别名缓存，销毁全部合成源并对全部活动文件失效语义层与视图层；
    /// 2. 销毁 `Database.packages` 中全部 `PackageState` 并对非预编译包递增 `pkg_generations`；
    /// 3. 调用 `types.resetKeepingBuiltins()` 并重置 `types.known`；
    /// 4. 重新挂载 `std.core` 并重新绑定核心 `types.known` 句柄，并以相同 `PackageId`、世代号与 `DefId` 下标重装内置目录；
    /// 5. 对全部非合成源逐个重建展开。
    pub fn gcTypes(self: *Database) PlatformError!void {
        // 1. 清空推导缓存、销毁全部合成源并失效全部文件语义层与视图层
        self.inferred_ret_cache.clearRetainingCapacity();
        self.inferred_var_cache.clearRetainingCapacity();
        self.active_infer_chain.clearRetainingCapacity();
        self.cyclic_inferred_defs.clearRetainingCapacity();
        self.type_alias_cache.clearRetainingCapacity();

        {
            var synthetic: std.ArrayListUnmanaged(common.FileId) = .empty;
            defer synthetic.deinit(self.gpa);
            var idx_it = self.source.iterator();
            while (idx_it.next()) |entry| {
                if (self.source.expansionOrigin(entry.id) == null) continue;
                try synthetic.append(self.gpa, entry.id);
            }
            for (synthetic.items) |fid| try expansion_store_mod.destroySyntheticFile(self, fid);
        }

        var fs_it = self.file_states.valueIterator();
        while (fs_it.next()) |fs| {
            if (fs.*.residence == .symbol_only) continue;
            fs.*.expansions = &.{};
            fs.*.macro_calls = &.{};
            fs.*.expanded_version = null;
            _ = fs.*.expansion_arena.reset(.retain_capacity);
            fs.*.invalidateSemaAndView();
        }
        // 全部包状态将被销毁、全部文件语义层已失效，同步清空 lint 交接的全部包与文件缓存。
        self.notifyLintInvalidateAll();

        // 2. 先预留并更新全部非预编译包的世代号，再无失败地销毁全部 PackageState 与反向依赖图
        var preloaded: std.ArrayListUnmanaged(PackageId) = .empty;
        defer preloaded.deinit(self.gpa);
        if (self.config.preload_provider) |prov| {
            var ensure_it = self.packages.iterator();
            while (ensure_it.next()) |kv| {
                if (!kv.value_ptr.*.is_preloaded) continue;
                if (!prov.vtable.hasPackage(prov.ptr, self, kv.key_ptr.*)) continue;
                try preloaded.append(self.gpa, kv.key_ptr.*);
            }
        }
        try self.pkg_generations.ensureUnusedCapacity(self.gpa, @intCast(self.packages.count()));
        var pkg_it = self.packages.iterator();
        while (pkg_it.next()) |kv| {
            const ps = kv.value_ptr.*;
            if (!ps.is_preloaded) {
                const next_gen = (self.pkg_generations.get(kv.key_ptr.*) orelse ps.generation) + 1;
                self.pkg_generations.putAssumeCapacity(kv.key_ptr.*, next_gen);
            }
        }
        var destroy_it = self.packages.valueIterator();
        while (destroy_it.next()) |ps_ptr| {
            ps_ptr.*.deinit();
            self.gpa.destroy(ps_ptr.*);
        }
        self.packages.clearRetainingCapacity();

        var rev_it = self.reverse_pkg_deps.valueIterator();
        while (rev_it.next()) |list| list.deinit(self.gpa);
        self.reverse_pkg_deps.clearRetainingCapacity();

        // 3. 重置 TypeInterner（仅保留固定基础类型槽位）并复位 KnownDefs
        try self.types.resetKeepingBuiltins();
        self.types.known = .{};

        // 4. 重新挂载 std.core、重新绑定核心 KnownDefs 并重装内置目录（内置目录随包销毁，按固定 DefId 重建）
        try self.mountStdCore();
        try self.installBuiltinTypeDocs();
        _ = try builtin_catalog_mod.install(self);

        // 重新挂载其余预编译包：按包路径段数升序减少递归深度；Provider 仍是权威版本。
        std.mem.sort(PackageId, preloaded.items, self, struct {
            fn lessThan(db: *Database, a: PackageId, b: PackageId) bool {
                return db.pkg_interner.getPackage(a).segments.len < db.pkg_interner.getPackage(b).segments.len;
            }
        }.lessThan);
        for (preloaded.items) |pkg| _ = try self.packageState(pkg);

        // 5. 基础类型已重建，逐个文件推展开（合成源已在第 1 步全部销毁）
        var prepare: std.ArrayListUnmanaged(common.FileId) = .empty;
        defer prepare.deinit(self.gpa);
        var prep_it = self.source.iterator();
        while (prep_it.next()) |entry| {
            if (self.source.expansionOrigin(entry.id) != null) continue;
            try prepare.append(self.gpa, entry.id);
        }
        for (prepare.items) |fid| try self.ensureExpansions(fid);

        self.revision +%= 1;
    }

    /// 注册反向包依赖边：`downstream` 直接依赖 `upstream`。
    pub fn registerReversePkgDep(self: *Database, upstream: PackageId, downstream: PackageId) std.mem.Allocator.Error!void {
        if (upstream == downstream) return;
        const gop = try self.reverse_pkg_deps.getOrPut(self.gpa, upstream);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        for (gop.value_ptr.items) |existing| {
            if (existing == downstream) return;
        }
        try gop.value_ptr.append(self.gpa, downstream);
    }

    // --- 文件同步 ---

    /// 注册可编辑工作区文件，返回带代次校验的 `FileId`。
    pub fn addWorkspaceFile(
        self: *Database,
        path: ?[]const u8,
        text: []const u8,
        extra: common.FileExtraInfo,
    ) PlatformError!common.FileId {
        const fid = try self.source.addWorkspace(path, text, extra);
        errdefer self.source.remove(fid) catch {};
        try self.attachNewFileState(fid);
        return fid;
    }

    /// 注册只读外部文件（如依赖包源码或 `.cj.d` 声明文件）。
    pub fn addExternalFile(
        self: *Database,
        path: []const u8,
        text: []const u8,
        extra: common.FileExtraInfo,
    ) PlatformError!common.FileId {
        const fid = try self.source.addExternal(path, text, extra);
        errdefer self.source.remove(fid) catch {};
        try self.attachNewFileState(fid);
        return fid;
    }

    /// 为新加入文件创建 `FileQueryState`，对其所属包及其下游执行结构失效，并推进本文件的展开。
    fn attachNewFileState(self: *Database, fid: common.FileId) PlatformError!void {
        const fs = try self.createFileState(fid);
        errdefer {
            _ = self.file_states.fetchRemove(fid);
            fs.deinit();
            self.gpa.destroy(fs);
        }

        const pkg = try self.packageOfFile(fid);
        fs.last_pkg = pkg;
        if (self.types.known.std_core_pkg) |core_pkg| {
            if (pkg == core_pkg) self.std_core_source_pending = true;
        }
        const st = try self.parse(fid);
        const lowered = try self.lower(fid);
        fs.last_decl_fp = file_state_mod.computeDeclFingerprint(st, lowered);

        try self.invalidatePackageDecls(pkg);
        // 写路径负责推进展开：读路径（`resolve`/`packageState`/`typeCheckItem`）只消费已准备好的结果。
        try self.ensureExpansions(fid);
        // 新文件声明了宏或自定义注解类：刷新同包与跨包含宏调用文件的解析结果（避免文件登记顺序影响解析）。
        if (try self.fileDeclaresMacro(fid) or try self.fileDeclaresAnnotationClass(fid)) {
            try self.refreshSamePackageExpansions(pkg, fid);
            try self.refreshCrossPackageMacroCallers(pkg);
        }
        self.revision +%= 1;
    }

    /// 判定文件是否声明 `@Annotation` 自定义注解类。
    fn fileDeclaresAnnotationClass(self: *Database, file: common.FileId) PlatformError!bool {
        const lowered = try self.lower(file);
        for (lowered.hir_file.items) |*item| {
            if (!try when_mod.isItemActive(.{ .db = self, .file = file, .arena = self.gpa }, item)) continue;
            const unwrapped = package_mod.unwrapMacroItem(item);
            if (unwrapped.* != .class) continue;
            for (unwrapped.class.annotations) |ann| {
                if (ann.builtin) |b| {
                    if (b == .annotation) return true;
                }
            }
        }
        return false;
    }

    /// 判定文件是否声明了顶层宏（`macro` 项）。
    ///
    /// 只用于判断宏声明的增减是否需要刷新同包其它文件的展开，因此与包级宏名校集的收集口径一致：
    /// 只看活跃（注解未被 `@When` 过滤）的顶层宏声明。
    fn fileDeclaresMacro(self: *Database, file: common.FileId) PlatformError!bool {
        const lowered = try self.lower(file);
        for (lowered.hir_file.items) |*item| {
            if (package_mod.macroDeclName(item) == null) continue;
            if (!try when_mod.isItemActive(.{ .db = self, .file = file, .arena = self.gpa }, item)) continue;
            return true;
        }
        return false;
    }

    /// 把包内其它文件的 `expanded_version` 置空后逐个重算展开。
    ///
    /// 宏声明的增减会改变「宏调用名是否命中本包宏名」的判定，而已登记的展开只由本文件版本号驱动，
    /// 因此必须显式失效同包其它文件。`invalidatePackageDecls` 不动 `expanded_version`，每轮刷新只推进
    /// 一层，不会递归扩散。
    ///
    /// 合成源不重算：它们不推展开，产物里的宏调用只报诊断。
    fn refreshSamePackageExpansions(self: *Database, pkg: PackageId, skip: common.FileId) PlatformError!void {
        var files: std.ArrayListUnmanaged(common.FileId) = .empty;
        defer files.deinit(self.gpa);
        // 先收集再推进：推进展开会新建合成源，使 `Source` 的迭代器失效。
        var it = self.source.iterator();
        while (it.next()) |entry| {
            if (self.source.expansionOrigin(entry.id) != null) continue;
            if (self.isPreloadViewFile(entry.id)) continue;
            if (common.FileId.eql(entry.id, skip)) continue;
            if (self.file_states.get(entry.id)) |fs| {
                if (fs.residence == .symbol_only) continue;
            }
            if ((try self.packageOfFile(entry.id)) != pkg) continue;
            try files.append(self.gpa, entry.id);
        }
        for (files.items) |fid| {
            const fs = self.file_states.get(fid) orelse continue;
            if (fs.residence == .symbol_only) continue;
            fs.expanded_version = null;
            try self.ensureExpansions(fid);
        }
    }

    /// 刷新其它包中存在未解析宏调用（或等待宏包登记）的源文件展开，消除多文件登记顺序敏感性。
    fn refreshCrossPackageMacroCallers(self: *Database, macro_pkg: PackageId) PlatformError!void {
        var files: std.ArrayListUnmanaged(common.FileId) = .empty;
        defer files.deinit(self.gpa);
        var it = self.source.iterator();
        while (it.next()) |entry| {
            if (self.source.expansionOrigin(entry.id) != null) continue;
            if (self.isPreloadViewFile(entry.id)) continue;
            if ((try self.packageOfFile(entry.id)) == macro_pkg) continue;
            const fs = self.file_states.get(entry.id) orelse continue;
            if (fs.residence == .symbol_only) continue;
            if (fs.macro_calls.len == 0) continue;
            try files.append(self.gpa, entry.id);
        }
        for (files.items) |fid| {
            const fs = self.file_states.get(fid) orelse continue;
            if (fs.residence == .symbol_only) continue;
            fs.expanded_version = null;
            try self.ensureExpansions(fid);
        }
    }

    /// 创建并登记文件状态，不触发包失效与展开推进。
    ///
    /// 供合成源登记使用：合成源不推展开（产物里残留的宏调用只报诊断），它的 `expanded_version`
    /// 始终为 `null`，`buildPackageState` 的展开前置校验跳过合成源。
    ///
    /// 内部接口：合成源登记位于 `db/ExpansionStore.zig`。
    pub fn createFileState(self: *Database, fid: common.FileId) PlatformError!*FileQueryState {
        const fs = try self.gpa.create(FileQueryState);
        errdefer self.gpa.destroy(fs);
        fs.* = FileQueryState.init(self.gpa, fid);
        errdefer fs.deinit();
        try self.file_states.put(self.gpa, fid, fs);
        return fs;
    }

    /// 销毁调用点文件的全部合成源，并作废它在本文件里的展开记录。
    ///
    /// 实现位于 `db/ExpansionStore.zig`。
    pub fn destroyExpansions(self: *Database, caller: common.FileId) PlatformError!void {
        return expansion_store_mod.destroyExpansions(self, caller);
    }

    /// 把文件内区间映射回调用点文件。
    ///
    /// 实现位于 `db/ExpansionStore.zig`。
    pub fn mapToOrigin(self: *Database, file: common.FileId, range: common.TextRange) ?expansion_mod.OriginLocation {
        return expansion_store_mod.mapToOrigin(self, file, range);
    }

    /// 严格把合成源区间映射回调用点；产物内部只能按原始 token 位置精确映射，无法表示时返回 `null`。
    pub fn mapToOriginExact(self: *Database, file: common.FileId, range: common.TextRange) ?expansion_mod.OriginLocation {
        return expansion_store_mod.mapToOriginExact(self, file, range);
    }

    /// 确保文件展开已完成：收集根调用、逐个提交 provider、按顶层项组装合成文本并登记合成源。
    ///
    /// 实现位于 `db/ExpansionStore.zig`。
    pub fn ensureExpansions(self: *Database, file: common.FileId) PlatformError!void {
        const fs = self.file_states.get(file) orelse return error.InvalidFileId;
        if (fs.residence == .symbol_only) return;
        return expansion_store_mod.ensureExpansions(self, file);
    }

    /// 把包路径拼成 `org::a.b.c`。
    ///
    /// 指针内存约定：返回值由 `alloc` 分配，调用方负责释放。
    pub fn packageFullName(self: *Database, alloc: std.mem.Allocator, pkg: PackageId) PlatformError![]const u8 {
        const info = self.pkg_interner.getPackage(pkg);
        var out: std.ArrayListUnmanaged(u8) = .empty;
        if (info.org) |org| {
            try out.appendSlice(alloc, self.strings.get(org));
            try out.appendSlice(alloc, "::");
        }
        for (info.segments, 0..) |segment, index| {
            if (index != 0) try out.append(alloc, '.');
            try out.appendSlice(alloc, self.strings.get(segment));
        }
        return out.toOwnedSlice(alloc);
    }

    /// 登记预编译声明视图文件：内容已由 `View` 生成，作为 `FileType.Header` 只读文件挂载。
    ///
    /// 不触发包级失效、不推进包归属、不改变 `std_core_source_pending`。
    pub fn addPreloadViewFile(self: *Database, text: []const u8) PlatformError!common.FileId {
        const fid = try self.source.addReadOnlyView(text, .{ .typ = .Header });
        errdefer self.source.remove(fid) catch {};

        const fs = try self.createFileState(fid);
        errdefer {
            _ = self.file_states.fetchRemove(fid);
            fs.deinit();
            self.gpa.destroy(fs);
        }
        fs.last_pkg = null;
        fs.last_decl_fp = null;
        try self.ensureExpansions(fid);
        errdefer self.destroyExpansions(fid) catch {};

        try self.preload_view_files.put(self.gpa, fid, null);
        return fid;
    }

    /// 查询 `def` 已登记的声明视图文件；未登记时返回 `null`。
    pub fn preloadViewFileId(self: *const Database, def: DefId) ?common.FileId {
        const view = self.preload_views.get(def) orelse return null;
        return view.file;
    }

    /// 判定文件是否为预编译声明视图。
    pub inline fn isPreloadViewFile(self: *const Database, file: common.FileId) bool {
        return self.preload_view_files.contains(file);
    }

    /// 移除文件，清理其推导缓存、文件状态并对受影响包及其传递下游包执行失效。
    ///
    /// 合成源走 `destroySyntheticFile`：它的文件状态、`expansion_index` 条目与源槽位必须一起移除，
    /// 否则索引会留下指向已删除文件的记录，把调用点一侧的诊断查询整个搞挂。删除合成源会作废
    /// 调用点文件的 `expanded_version`，因此紧接着由写路径重建该调用点的展开，否则下一次读路径
    /// 会以 `error.ExpansionNotPrepared` 失败。
    ///
    /// 被移除的工作区文件声明了宏时，同包其它文件的「宏定义与宏调用同包」判定发生变化，
    /// 与新增/编辑一侧一样刷新它们的展开。
    pub fn removeFile(self: *Database, file: common.FileId) PlatformError!void {
        const fs = self.file_states.get(file) orelse return error.InvalidFileId;
        if (self.preload_view_files.fetchRemove(file)) |kv| {
            if (kv.value) |def| _ = self.preload_views.remove(def);
        }
        const old_pkg = fs.last_pkg;
        if (old_pkg) |op| {
            self.purgeFileInferredCaches(op, file);
        }
        const origin = self.source.expansionOrigin(file);
        const had_macro = if (fs.residence == .symbol_only)
            (if (fs.snapshot) |snap| snap.has_macro_decl else return error.FileCompacted)
        else
            try self.fileDeclaresMacro(file);
        if (origin) |og| {
            try expansion_store_mod.destroySyntheticFile(self, file);
            // 调用点自身是合成源时不再推展开：产物里的宏调用只报诊断（见 `ensureExpansions`），
            // 且合成源不参与展开前置校验。
            if (self.source.expansionOrigin(og.file) == null) try self.ensureExpansions(og.file);
        } else {
            try self.destroyExpansions(file);
            _ = self.file_states.fetchRemove(file);
            fs.deinit();
            self.gpa.destroy(fs);
            try self.source.remove(file);
        }
        if (origin == null) self.notifyLintForgetFile(file);
        if (old_pkg) |op| {
            try self.invalidatePackageDecls(op);
            if (had_macro and origin == null) try self.refreshSamePackageExpansions(op, file);
        }
        self.revision +%= 1;
    }

    /// 应用一批按 `start` 升序且互不重叠的增量编辑并执行两级增量失效。
    pub fn updateFile(
        self: *Database,
        file: common.FileId,
        edits: []const common.Edit,
    ) PlatformError!void {
        const fs = self.file_states.get(file) orelse return error.InvalidFileId;
        const src_file = self.source.get(file) orelse return error.InvalidFileId;
        if (src_file.kind != .workspace) return error.ReadOnlyFile;
        if (edits.len == 0) return;
        const cur_text = try self.source.content(file);

        // 1. 前置原文等值短路
        var all_same = true;
        for (edits) |e| {
            if (e.range.start > e.range.end or e.range.end > cur_text.len) {
                all_same = false;
                break;
            }
            if (!std.mem.eql(u8, cur_text[e.range.start..e.range.end], e.new_text)) {
                all_same = false;
                break;
            }
        }
        if (all_same) return;

        // 2. 清理本文件在推导缓存中的旧条目；同时记录编辑前是否声明了宏，
        // 宏声明的增减会改变同包其它文件的「宏定义与宏调用同包」判定。
        const old_pkg = fs.last_pkg;
        const old_fp = fs.last_decl_fp;
        const had_macro = try self.fileDeclaresMacro(file);
        if (old_pkg) |op| {
            self.purgeFileInferredCaches(op, file);
        }

        // 3. 写入源码并重置本文件的解析/语义/视图内存池（保留 expansion_arena 与 diag_arena）。
        // 合成源先保留，由 `ensureExpansions` 根据新文本决定复用还是重建。
        try self.source.applyEdits(file, edits);
        fs.invalidateAll();
        self.notifyLintInvalidateFile(file);
        self.revision +%= 1;

        // 4. 触发类型池阈值回收（如超过配置上限）
        if (self.types.count() > self.config.type_interner_gc_threshold) {
            try self.gcTypes();
        }

        // 5. 比较新旧包归属与声明头摘要指纹，执行快速路径或结构变更路径
        const new_st = try self.parse(file);
        const new_lowered = try self.lower(file);
        const new_pkg = try self.packageOfFile(file);
        const new_fp = file_state_mod.computeDeclFingerprint(new_st, new_lowered);

        fs.last_pkg = new_pkg;
        fs.last_decl_fp = new_fp;
        if (self.types.known.std_core_pkg) |core_pkg| {
            if (new_pkg == core_pkg) self.std_core_source_pending = true;
        }

        const same_pkg = old_pkg != null and old_pkg.? == new_pkg;
        const same_fp = old_fp != null and old_fp.? == new_fp;

        if (!same_pkg or !same_fp) {
            if (old_pkg) |op| try self.invalidatePackageDecls(op);
            if (!same_pkg) try self.invalidatePackageDecls(new_pkg);
        } else if (old_pkg) |op| {
            // 快速路径：PackageState 与 DefId 保持有效，但清理本包及下游包的省略类型推导缓存，
            // 使跨文件引用被修改函数体的省略类型声明在下次查询时能观察到最新推导结果。
            try self.purgeTransitiveInferredCaches(op);
        }

        // 6. 重跑展开比较：产物文本未变则复用旧合成源，否则重建（内部自行失效包声明）。
        try self.ensureExpansions(file);

        // 7. 新旧任一侧声明了宏：同包其它文件需要重算展开（包归属可能同时变化，两侧都刷）。
        if (had_macro or try self.fileDeclaresMacro(file)) {
            if (old_pkg) |op| try self.refreshSamePackageExpansions(op, file);
            const new_pkg_differs = if (old_pkg) |op| op != new_pkg else true;
            if (new_pkg_differs) try self.refreshSamePackageExpansions(new_pkg, file);
        }
    }

    /// 清理指定包及沿 `reverse_pkg_deps` 传递可达下游包中全部声明在省略类型推导缓存中的条目
    /// （不销毁 `PackageState`、不失效 `FileResolveData`，供快速路径维持跨文件推导一致性）。
    fn purgeTransitiveInferredCaches(self: *Database, root_pkg: PackageId) std.mem.Allocator.Error!void {
        var affected: std.AutoHashMapUnmanaged(PackageId, void) = .empty;
        defer affected.deinit(self.gpa);
        var queue: std.ArrayListUnmanaged(PackageId) = .empty;
        defer queue.deinit(self.gpa);

        try affected.put(self.gpa, root_pkg, {});
        try queue.append(self.gpa, root_pkg);

        var head: usize = 0;
        while (head < queue.items.len) : (head += 1) {
            const cur = queue.items[head];
            if (self.reverse_pkg_deps.get(cur)) |downstream| {
                for (downstream.items) |dp| {
                    if (!affected.contains(dp)) {
                        try affected.put(self.gpa, dp, {});
                        try queue.append(self.gpa, dp);
                    }
                }
            }
        }

        var it = affected.keyIterator();
        while (it.next()) |pkg_ptr| {
            const pkg = pkg_ptr.*;
            if (self.packages.get(pkg)) |ps| {
                // 预编译包是权威版本，不销毁也不清理其声明缓存；与 `invalidatePackageDecls` 一致，
                // 同样不向 lint 会话发送包级失效通知。
                if (ps.is_preloaded) continue;
                for (ps.defs) |de| {
                    _ = self.inferred_ret_cache.fetchRemove(de.id);
                    _ = self.inferred_var_cache.fetchRemove(de.id);
                    _ = self.cyclic_inferred_defs.fetchRemove(de.id);
                }
                self.notifyLintInvalidatePackage(pkg);
            }
        }
        var fs_it = self.file_states.valueIterator();
        while (fs_it.next()) |fs_ptr| {
            const fs = fs_ptr.*;
            const last_pkg = fs.last_pkg orelse continue;
            if (!affected.contains(last_pkg)) continue;
            self.notifyLintInvalidateFile(fs.file);
        }
    }

    /// 清理指定文件在跨项推导缓存中的全部条目（按存活 `PackageState.file_defs` 精确删除）。
    fn purgeFileInferredCaches(self: *Database, pkg: PackageId, file: common.FileId) void {
        const ps = self.packages.get(pkg) orelse return;
        const defs = ps.file_defs.get(file) orelse return;
        for (defs) |def_id| {
            _ = self.inferred_ret_cache.fetchRemove(def_id);
            _ = self.inferred_var_cache.fetchRemove(def_id);
            _ = self.cyclic_inferred_defs.fetchRemove(def_id);
            _ = self.type_alias_cache.fetchRemove(def_id);
        }
    }

    /// 沿 `reverse_pkg_deps` 计算传递可达下游包集合，销毁其中全部非预编译 `PackageState`、
    /// 清理相关推导缓存并对其下所有文件调用 `invalidateSemaAndView()`。
    ///
    /// 语义只覆盖包声明层：不销毁任何合成源、也不清空 `expanded_version`。展开只依赖本文件文本
    /// 与宏包声明，跨包宏声明变更导致已登记产物的失效不在本设计的处理范围（需要时由调用方对调
    /// 用点文件显式重建展开）。
    ///
    /// 内部接口：供包括 `db/ExpansionStore.zig` 在内的写路径调用。
    pub fn invalidatePackageDecls(self: *Database, root_pkg: PackageId) std.mem.Allocator.Error!void {
        var affected: std.AutoHashMapUnmanaged(PackageId, void) = .empty;
        defer affected.deinit(self.gpa);
        var queue: std.ArrayListUnmanaged(PackageId) = .empty;
        defer queue.deinit(self.gpa);

        try affected.put(self.gpa, root_pkg, {});
        try queue.append(self.gpa, root_pkg);

        var head: usize = 0;
        while (head < queue.items.len) : (head += 1) {
            const cur = queue.items[head];
            if (self.reverse_pkg_deps.get(cur)) |downstream| {
                for (downstream.items) |dp| {
                    if (!affected.contains(dp)) {
                        try affected.put(self.gpa, dp, {});
                        try queue.append(self.gpa, dp);
                    }
                }
            }
        }

        // 销毁受影响非预编译包并清理对应推导缓存；同步失效 lint 会话中的包级缓存
        var aff_it = affected.keyIterator();
        while (aff_it.next()) |pkg_ptr| {
            const pkg = pkg_ptr.*;
            if (self.packages.get(pkg)) |ps| {
                if (ps.is_preloaded) continue;
                for (ps.defs) |de| {
                    _ = self.inferred_ret_cache.fetchRemove(de.id);
                    _ = self.inferred_var_cache.fetchRemove(de.id);
                    _ = self.cyclic_inferred_defs.fetchRemove(de.id);
                    _ = self.type_alias_cache.fetchRemove(de.id);
                }
                _ = self.packages.fetchRemove(pkg);
                ps.deinit();
                self.gpa.destroy(ps);
                self.notifyLintInvalidatePackage(pkg);
            }
        }

        // 对受影响包下的所有文件失效语义层与视图层；合成源与调用点文件一视同仁，
        // 但展开结果本身保留（见函数文档）。
        var affected_files: std.ArrayListUnmanaged(common.FileId) = .empty;
        defer affected_files.deinit(self.gpa);
        var fs_it = self.file_states.valueIterator();
        while (fs_it.next()) |fs_ptr| {
            const fs = fs_ptr.*;
            if (fs.last_pkg) |lp| {
                if (affected.contains(lp)) try affected_files.append(self.gpa, fs.file);
            }
        }
        for (affected_files.items) |fid| {
            const fs = self.file_states.get(fid) orelse continue;
            if (fs.residence == .symbol_only) continue;
            fs.invalidateSemaAndView();
            self.notifyLintInvalidateFile(fid);
        }
    }

    /// 在预提交阶段构建文件的符号态快照。
    ///
    /// 所有字符串与切片分配在快照自有 `arena` 中；失败时由 `errdefer` 释放该 arena。
    fn buildSymbolSnapshot(
        self: *Database,
        file: common.FileId,
        pkg: PackageId,
        ps: *const PackageState,
        rd: *const FileResolveData,
        lowered: *const frontend.LoweredFile,
    ) PlatformError!compact_state.SymbolSnapshot {
        var snap = compact_state.SymbolSnapshot.init(self.gpa, pkg);
        errdefer snap.deinit();
        const a = snap.arena.allocator();
        var tmp_state = std.heap.ArenaAllocator.init(self.gpa);
        defer tmp_state.deinit();
        const tmp = tmp_state.allocator();

        var macro_names: std.ArrayListUnmanaged([]const u8) = .empty;
        var annotation_names: std.ArrayListUnmanaged([]const u8) = .empty;
        var alias_targets: std.ArrayListUnmanaged(compact_state.AliasTarget) = .empty;
        for (lowered.hir_file.items) |*item| {
            if (!(try when_mod.isItemActive(.{ .db = self, .file = file, .arena = tmp }, item))) continue;
            if (package_mod.macroDeclName(item)) |name| {
                try macro_names.append(a, try a.dupe(u8, name.text));
            }
            const unwrapped = package_mod.unwrapMacroItem(item);
            switch (unwrapped.*) {
                .class => |cls| {
                    var is_annotation = false;
                    for (cls.annotations) |anno| {
                        if (anno.builtin == .annotation) {
                            is_annotation = true;
                            break;
                        }
                    }
                    if (is_annotation) try annotation_names.append(a, try a.dupe(u8, cls.name.text));
                },
                .type_alias => |ta| {
                    if (ta.target.* == .path and ta.target.path.segments.len != 0) {
                        const last = ta.target.path.segments[ta.target.path.segments.len - 1];
                        try alias_targets.append(a, .{
                            .name = try a.dupe(u8, ta.name.text),
                            .target = try a.dupe(u8, last.name.text),
                        });
                    }
                },
                else => {},
            }
        }
        snap.macro_names = try macro_names.toOwnedSlice(a);
        snap.has_macro_decl = snap.macro_names.len > 0;
        snap.annotation_names = try annotation_names.toOwnedSlice(a);
        snap.annotation_alias_targets = try alias_targets.toOwnedSlice(a);

        var locations: std.ArrayListUnmanaged(compact_state.DefLocation) = .empty;
        var info_it = rd.def_source_infos.iterator();
        while (info_it.next()) |kv| {
            const def = kv.key_ptr.*;
            const info = kv.value_ptr.*;
            const loc: ?compact_state.SnapshotLocation = blk: {
                if (self.mapToOrigin(info.file, info.name_range)) |mapped| {
                    break :blk .{ .file = mapped.file, .range = mapped.range };
                }
                if (common.FileId.eql(info.file, file)) {
                    break :blk .{ .file = info.file, .range = info.name_range };
                }
                break :blk null;
            };
            if (loc) |value| try locations.append(a, .{ .def = def, .loc = value });
        }
        snap.locations = try locations.toOwnedSlice(a);

        var public_defs: std.ArrayListUnmanaged(compact_state.PublicSymbol) = .empty;
        if (ps.file_defs.get(file)) |def_ids| {
            for (def_ids) |def_id| {
                const entry = ps.getDef(def_id.idx) orelse continue;
                if (entry.effective_vis != .public) continue;
                try public_defs.append(a, .{
                    .def = entry.id,
                    .name = try a.dupe(u8, self.strings.get(entry.name)),
                    .kind = entry.kind,
                    .declared_vis = entry.declared_vis,
                    .effective_vis = entry.effective_vis,
                    .owner = entry.owner,
                    .doc = if (entry.doc) |doc_id| try a.dupe(u8, self.strings.get(doc_id)) else null,
                    .flags = entry.flags,
                    .macro_params = entry.macro_params,
                    .loc = snapshotLocationOf(&snap, entry.id),
                });
            }
        }
        snap.public_defs = try public_defs.toOwnedSlice(a);
        return snap;
    }

    /// 在快照位置索引中查找声明定义名位置；未命中返回 `null`。
    fn snapshotLocationOf(snap: *const compact_state.SymbolSnapshot, def: DefId) ?compact_state.SnapshotLocation {
        for (snap.locations) |item| {
            if (DefId.eql(item.def, def)) return item.loc;
        }
        return null;
    }

    /// 把指定外部文件压缩为符号态：释放五个单文件内存池、文本与展开产物，只保留快照与指纹。
    ///
    /// 全部可失败步骤在提交阶段之前完成；提交阶段不分配。成功后文件满足 5.4 不变量。
    pub fn compactFile(self: *Database, file: common.FileId) PlatformError!void {
        const fs = self.file_states.get(file) orelse return error.InvalidFileId;
        const src = self.source.get(file) orelse return error.InvalidFileId;
        if (src.kind != .external) return error.InvalidFileKind;
        if (fs.residence == .symbol_only) return;
        if (fs.parse_in_progress or fs.diag_query_in_progress) return error.ReentrantQuery;
        if (!try self.source.isTextResident(file)) return error.ContentReleased;
        // `File` 位于 `Source.slots` 内，后续展开准备可能新建合成源使槽位数组重新分配，
        // 因此需要在任何可能新增文件的步骤之前复制出与指针无关的标记。
        const can_release = src.extra.reloadable and src.path != null;

        if (fs.expanded_version == null) try self.ensureExpansions(file);
        const pkg = try self.packageOfFile(file);
        const ps = try self.packageState(pkg);
        _ = try self.resolve(file);
        const lowered = try self.lower(file);
        const rd = fs.resolve_data orelse return error.InvalidFileId;

        var snap_opt: ?compact_state.SymbolSnapshot = try self.buildSymbolSnapshot(file, pkg, ps, rd, lowered);
        errdefer if (snap_opt) |*snap| snap.deinit();

        const text = try self.source.content(file);
        const fingerprint = compact_state.TextFingerprint.compute(text);
        const prepared = try expansion_store_mod.prepareDestroyExpansions(self, file);
        defer self.gpa.free(prepared);

        // 提交阶段：不分配、不改变可恢复状态
        expansion_store_mod.destroyPreparedExpansions(self, prepared);
        fs.syntax_tree = null;
        fs.lowered = null;
        fs.tokens = &.{};
        fs.green_to_hir = .empty;
        fs.parse_diagnostics = &.{};
        fs.lint_parse_diagnostics = &.{};
        fs.parse_lint_bridge_ctx = null;
        fs.decl_diagnostics = null;
        fs.resolve_data = null;
        fs.item_typeck = &.{};
        fs.expansions = &.{};
        fs.macro_calls = &.{};
        fs.expanded_version = null;
        fs.cached_version = null;
        fs.sema_recheck_count = 0;
        fs.sema_generation +%= 1;
        _ = fs.ast_hir_arena.reset(.free_all);
        _ = fs.sema_arena.reset(.free_all);
        _ = fs.view_arena.reset(.free_all);
        _ = fs.expansion_arena.reset(.free_all);
        _ = fs.diag_arena.reset(.free_all);
        if (can_release) self.source.releaseText(file) catch unreachable;
        fs.snapshot = snap_opt.?;
        snap_opt = null;
        fs.residence = .symbol_only;
        fs.text_fingerprint = fingerprint;
        self.notifyLintForgetFile(file);
    }

    /// 把符号态文件恢复为完整态；可重读文件需要传入压缩时的原文。
    ///
    /// 校验顺序与错误语义见设计文档 3.2 与 5.3。提交时先恢复文本，再翻转状态并重建展开。
    pub fn restoreFile(self: *Database, file: common.FileId, text: ?[]const u8) PlatformError!void {
        const fs = self.file_states.get(file) orelse return error.InvalidFileId;
        const src = self.source.get(file) orelse return error.InvalidFileId;
        if (src.kind != .external) return error.InvalidFileKind;

        if (fs.residence == .full) {
            var text_restored = false;
            if (!try self.source.isTextResident(file)) {
                const restored = text orelse return error.ContentReleased;
                try self.source.restoreText(file, restored);
                text_restored = true;
            } else if (text) |provided| {
                const current = try self.source.content(file);
                if (!std.mem.eql(u8, current, provided)) return error.ContentMismatch;
            }
            const needs_expand = fs.expanded_version == null;
            if (needs_expand or text_restored) {
                fs.cached_version = null;
                try self.ensureExpansions(file);
                self.notifyLintInvalidateFile(file);
            }
            return;
        }

        const resident = try self.source.isTextResident(file);
        const fp = fs.text_fingerprint orelse return error.ContentMismatch;
        if (resident) {
            if (text) |provided| {
                const current = try self.source.content(file);
                if (!std.mem.eql(u8, current, provided)) return error.ContentMismatch;
            }
        } else {
            const provided = text orelse return error.ContentReleased;
            if (!fp.matches(provided)) return error.ContentMismatch;
            try self.source.restoreText(file, provided);
        }

        if (fs.snapshot) |*snap| snap.deinit();
        fs.snapshot = null;
        fs.text_fingerprint = null;
        fs.residence = .full;
        fs.cached_version = null;
        _ = fs.view_arena.reset(.free_all);
        try self.ensureExpansions(file);
        self.notifyLintInvalidateFile(file);
    }

    /// 把外部文件转为可编辑工作区文件，不可转换。
    ///
    /// 文本驻留的符号态文件先内部恢复完整态并重建展开；文本已释放返回 `ContentReleased`。
    pub fn openForEdit(self: *Database, file: common.FileId) PlatformError!void {
        const fs = self.file_states.get(file) orelse return error.InvalidFileId;
        const src = self.source.get(file) orelse return error.InvalidFileId;
        if (src.kind == .view or src.kind == .expansion) return error.ReadOnlyFile;
        if (src.kind == .workspace) return;
        if (fs.residence == .symbol_only) {
            if (!try self.source.isTextResident(file)) return error.ContentReleased;
            try self.restoreFile(file, null);
        }
        try self.source.openForEdit(file);
        self.notifyLintInvalidateFile(file);
    }

    /// 查询文件存储态与文本驻留状态。
    pub fn fileStorageState(self: *Database, file: common.FileId) PlatformError!FileStorageState {
        const fs = self.file_states.get(file) orelse return error.InvalidFileId;
        return .{
            .residence = fs.residence,
            .text_resident = try self.source.isTextResident(file),
        };
    }

    /// 返回文件路径借用切片；`view`、`expansion` 与无路径工作区返回 `null`，移除文件前有效。
    pub fn filePath(self: *Database, file: common.FileId) PlatformError!?[]const u8 {
        _ = self.file_states.get(file) orelse return error.InvalidFileId;
        const src = self.source.get(file) orelse return error.InvalidFileId;
        return src.path;
    }

    // --- 源码与语法树只读透传 API ---

    /// 获取文件当前只读文本切片；借用自 `Database.source`，在下次 `updateFile`/`removeFile` 前有效，调用者不得释放。
    pub fn fileContent(self: *Database, file: common.FileId) PlatformError![]const u8 {
        _ = try self.requireFullFile(file);
        return self.source.content(file);
    }

    /// 校验文件存在且处于完整态；符号态返回 `error.FileCompacted`。
    fn requireFullFile(self: *Database, file: common.FileId) PlatformError!*FileQueryState {
        const fs = self.file_states.get(file) orelse return error.InvalidFileId;
        if (fs.residence == .symbol_only) return error.FileCompacted;
        return fs;
    }

    /// 获取文件根只读 `SyntaxNode` 视图；底层 `GreenNode` 借用自 `FileQueryState.ast_hir_arena`，调用者不得释放。
    pub fn syntaxRoot(self: *Database, file: common.FileId) PlatformError!SyntaxNode {
        const st = try self.parse(file);
        return .{
            .green = st.tree.root,
            .file = file,
            .version = st.version,
            .offset = 0,
        };
    }

    /// 字节位置转行列号（列号按 UTF-8 字节计数）。
    pub fn positionOf(self: *Database, file: common.FileId, offset: u32) PlatformError!common.Position {
        _ = try self.requireFullFile(file);
        return self.source.positionOf(file, offset);
    }

    /// 行列号转字节位置。
    pub fn offsetOf(self: *Database, file: common.FileId, pos: common.Position) PlatformError!u32 {
        _ = try self.requireFullFile(file);
        return self.source.offsetOf(file, pos);
    }

    /// 字节位置在指定编码下的行列。UTF-16 换算表在首次以 `utf16` 调用时按需构建。
    pub fn encodedPositionOf(self: *Database, file: common.FileId, encoding: common.Encoding, offset: u32) PlatformError!common.EncodedPosition {
        _ = try self.requireFullFile(file);
        return self.source.encodedPositionOf(file, encoding, offset);
    }

    /// 指定编码的行列对应的字节位置。列超过该行内容长度时返回 `error.InvalidPosition`。
    pub fn offsetOfEncoded(self: *Database, file: common.FileId, encoding: common.Encoding, pos: common.EncodedPosition) PlatformError!u32 {
        _ = try self.requireFullFile(file);
        return self.source.offsetOfEncoded(file, encoding, pos);
    }

    /// 指定行的列数，不含末尾换行符。行号越界返回 `error.InvalidLine`。
    pub fn encodedLineLength(self: *Database, file: common.FileId, encoding: common.Encoding, line: u32) PlatformError!u32 {
        _ = try self.requireFullFile(file);
        return self.source.encodedLineLength(file, encoding, line);
    }

    /// 获取指定行的半开字节区间（含末尾换行符）。
    pub fn lineRange(self: *Database, file: common.FileId, line: u32) PlatformError!common.TextRange {
        _ = try self.requireFullFile(file);
        return self.source.lineRange(file, line);
    }

    // --- 核心按需查询 API ---

    /// 解析单文件为无损 `SyntaxTree`；底层绿树借用自 `FileQueryState.ast_hir_arena`，在下次编辑或移除该文件前有效，调用者不得释放。
    ///
    /// 普通词法/语法错误与解析期 lint 诊断分别存入 `parse_diagnostics` 与
    /// `lint_parse_diagnostics`。缓存命中要求源码版本与挂载的 `lint_bridge` 上下文都未变化：
    /// 卸载桥接只清空 lint 解析诊断，挂载或更换桥接则重跑一次解析期 lint 钩子并更新
    /// `lint_parse_diagnostics`，不重建语法树或展开记录。解析期间再次进入本方法返回
    /// `error.ReentrantQuery`。
    pub fn parse(self: *Database, file: common.FileId) PlatformError!common.SyntaxTree {
        const fs = self.file_states.get(file) orelse return error.InvalidFileId;
        if (fs.residence == .symbol_only) return error.FileCompacted;
        if (fs.parse_in_progress) return error.ReentrantQuery;
        fs.parse_in_progress = true;
        defer fs.parse_in_progress = false;

        const src_file = self.source.get(file) orelse return error.InvalidFileId;
        const bridge_key: ?*anyopaque = if (self.lint_bridge) |bridge| bridge.ctx else null;
        if (fs.cached_version == src_file.version) {
            if (fs.syntax_tree) |st| {
                if (fs.parse_lint_bridge_ctx == bridge_key) return st;
                if (bridge_key == null) {
                    fs.lint_parse_diagnostics = &.{};
                    fs.parse_lint_bridge_ctx = null;
                    return st;
                }
                try self.refreshLintParseDiagnostics(fs, file, src_file.content());
                return st;
            }
        } else {
            fs.invalidateAll();
            self.notifyLintInvalidateFile(file);
        }

        const text = src_file.content();
        const a = fs.ast_hir_arena.allocator();

        // 回调分配与其临时状态放入独立临时池，诊断文本深拷贝进 `ast_hir_arena` 后再释放临时池。
        var lint_state = std.heap.ArenaAllocator.init(self.gpa);
        defer lint_state.deinit();
        const lint_alloc = lint_state.allocator();
        var lint_out: std.ArrayListUnmanaged(common.Diagnostic) = .empty;
        var lint_hook: ?frontend.LintHook = null;
        if (self.lint_bridge) |bridge| {
            lint_hook = try bridge.parseHook(bridge.ctx, self, file, lint_alloc, &lint_out);
        }

        var tokens: std.ArrayListUnmanaged(common.Token) = .empty;
        defer tokens.deinit(self.gpa);

        var lex = try frontend.lexer.Lexer.newWithTableAndLint(text, self.lexer_features, lint_hook, file);
        while (true) {
            const tok = try lex.gen();
            try tokens.append(self.gpa, tok);
            if (tok.tag == .end) break;
        }

        // 解析器与 lowering 共用同一份 feature 总表：内置注解识别、字符串插值二次词化与 HIR 注解分类一致。
        var parser = frontend.parser.Parser.newWithFeaturesAndLint(
            self.gpa,
            text,
            tokens.items,
            self.feature_set,
            lint_hook,
            file,
        );
        defer parser.deinit();
        try parser.parse();

        const green = try frontend.treeBuild(self.gpa, a, text, parser.events.items);
        const st: common.SyntaxTree = .{
            .file = file,
            .version = src_file.version,
            .tree = green,
        };

        var diags: std.ArrayListUnmanaged(common.Diagnostic) = .empty;
        for (lex.lexDiagnostics()) |ldiag| {
            const found_text: []const u8 = if (ldiag.found) |c|
                try std.fmt.allocPrint(a, "expected '#' or '\"' in raw string, found '{c}'", .{c})
            else
                "expected '#' or '\"' in raw string";
            try diags.append(a, .{
                .id = "lex_expected_quote_in_raw_string",
                .file = file,
                .range = .{ .start = ldiag.span.start, .end = ldiag.span.end },
                .severity = .err,
                .source = .lexer,
                .message = found_text,
            });
        }
        for (parser.errors.items) |perr| {
            try diags.append(a, try perr.toDiagnostic(a, file, text));
        }

        fs.cached_version = src_file.version;
        fs.syntax_tree = st;
        fs.parse_diagnostics = try diags.toOwnedSlice(a);
        fs.lint_parse_diagnostics = try cloneParseDiagnostics(a, lint_out.items);
        fs.parse_lint_bridge_ctx = bridge_key;
        fs.tokens = try a.dupe(common.Token, tokens.items);
        return st;
    }

    /// 在已缓存语法树的前提下按当前桥接重算解析期 lint 诊断，不重建语法树、语义层或展开记录。
    ///
    /// `bridge.parseHook` 的全部临时分配放在独立临时池；最终 lint 诊断文本深拷贝进
    /// `fs.ast_hir_arena` 后清空临时池。任一步失败时不更新 `parse_lint_bridge_ctx` 以外的缓存，
    /// 下一次解析继续尝试。
    ///
    /// 指针所有权：`fs.lint_parse_diagnostics` 由 `fs.ast_hir_arena` 分配，调用方不得释放。
    fn refreshLintParseDiagnostics(
        self: *Database,
        fs: *FileQueryState,
        file: common.FileId,
        text: []const u8,
    ) PlatformError!void {
        const bridge = self.lint_bridge orelse {
            fs.lint_parse_diagnostics = &.{};
            fs.parse_lint_bridge_ctx = null;
            return;
        };
        var lint_state = std.heap.ArenaAllocator.init(self.gpa);
        defer lint_state.deinit();
        const lint_alloc = lint_state.allocator();
        var lint_out: std.ArrayListUnmanaged(common.Diagnostic) = .empty;
        const lint_hook = try bridge.parseHook(bridge.ctx, self, file, lint_alloc, &lint_out);

        if (lint_hook) |hook| {
            var tokens: std.ArrayListUnmanaged(common.Token) = .empty;
            defer tokens.deinit(self.gpa);
            var lex = try frontend.lexer.Lexer.newWithTableAndLint(text, self.lexer_features, hook, file);
            while (true) {
                const tok = try lex.gen();
                try tokens.append(self.gpa, tok);
                if (tok.tag == .end) break;
            }
            var parser = frontend.parser.Parser.newWithFeaturesAndLint(
                self.gpa,
                text,
                tokens.items,
                self.feature_set,
                hook,
                file,
            );
            defer parser.deinit();
            try parser.parse();
        }

        const a = fs.ast_hir_arena.allocator();
        fs.lint_parse_diagnostics = try cloneParseDiagnostics(a, lint_out.items);
        fs.parse_lint_bridge_ctx = bridge.ctx;
    }

    /// 将单文件降低为 `LoweredFile` 并填充 `GreenToHirMap`；返回指针借用自 `FileQueryState.ast_hir_arena`，调用者不得释放。
    pub fn lower(self: *Database, file: common.FileId) PlatformError!*const frontend.LoweredFile {
        const st = try self.parse(file);
        const fs = self.file_states.get(file) orelse return error.InvalidFileId;
        if (fs.lowered) |*lf| return lf;

        const a = fs.ast_hir_arena.allocator();
        fs.green_to_hir = .empty;
        fs.lowered = try frontend.lowerFileWithFeatures(self.gpa, a, st, &fs.green_to_hir, self.feature_set);
        return &fs.lowered.?;
    }

    /// 获取单文件 `GreenToHirMap` 只读指针；借用自 `FileQueryState.ast_hir_arena`，调用者不得释放。
    pub fn greenToHir(self: *Database, file: common.FileId) PlatformError!*const common.GreenToHirMap {
        _ = try self.lower(file);
        const fs = self.file_states.get(file) orelse return error.InvalidFileId;
        return &fs.green_to_hir;
    }

    /// 查询文件所属 `PackageId`（无 `package` 头时归入 `config.default_pkg_name`）。
    ///
    /// 合成源归属调用点文件所属的包。符号态文件直接返回快照记录的包标识。
    pub fn packageOfFile(self: *Database, file: common.FileId) PlatformError!PackageId {
        if (self.source.get(file)) |f| {
            if (f.kind == .view) return error.InvalidFileId;
        }
        if (self.source.expansionOrigin(file)) |origin| return self.packageOfFile(origin.file);
        if (self.file_states.get(file)) |fs| {
            if (fs.residence == .symbol_only) {
                const snap = fs.snapshot orelse return error.FileCompacted;
                return snap.pkg;
            }
        }
        const lowered = try self.lower(file);
        if (lowered.hir_file.package) |ph| {
            const org_id: ?InternedId = if (ph.org) |o| try self.strings.intern(o.text) else null;
            const segs = try self.gpa.alloc(InternedId, ph.name.len);
            defer self.gpa.free(segs);
            for (ph.name, 0..) |seg, i| {
                segs[i] = try self.strings.intern(seg.text);
            }
            return self.pkg_interner.internPackage(org_id, segs);
        }
        const def_seg = try self.strings.intern(self.config.default_pkg_name);
        return self.pkg_interner.internPackage(null, &.{def_seg});
    }

    /// 构建或获取包级世代状态 `PackageState`（支持经 `preload_provider` 懒加载预编译包）；
    /// 内置引导 `std.core` 存在源码时切换为源码构建的包并重新绑定核心声明句柄。
    /// 返回指针借用自 `Database.packages`，在该包重建前有效，调用者不得释放。
    pub fn packageState(self: *Database, pkg: PackageId) PlatformError!*const PackageState {
        if (self.packages.get(pkg)) |ps| {
            if (ps.is_bootstrap and self.std_core_source_pending) return self.replaceBootstrapFromSource(pkg, ps);
            return ps;
        }
        if (self.building_pkg_states.get(pkg)) |ps| return ps;
        if (self.hasSymbolOnlyFileInPackage(pkg)) return error.FileCompacted;

        // 构建其他包前先完成引导 `std.core` 的源码替换，避免其释放的引导声明句柄残留在 types.known 中
        if (self.types.known.std_core_pkg) |core_pkg| {
            if (core_pkg != pkg) {
                if (self.packages.get(core_pkg)) |core_ps| {
                    if (core_ps.is_bootstrap and self.std_core_source_pending) _ = try self.packageState(core_pkg);
                }
            }
        }

        // 优先尝试从外部预编译索引懒加载
        if (self.config.preload_provider) |prov| {
            if (prov.vtable.hasPackage(prov.ptr, self, pkg)) {
                if (try prov.vtable.loadPackage(prov.ptr, self, pkg)) |ps| {
                    errdefer {
                        ps.deinit();
                        self.gpa.destroy(ps);
                    }
                    try self.pkg_generations.put(self.gpa, pkg, ps.generation);
                    try self.packages.put(self.gpa, pkg, ps);
                    self.bindKnownDefsFromPackage(ps);
                    return ps;
                }
            }
        }

        const ps = try package_mod.buildPackageState(self, pkg);
        errdefer {
            ps.deinit();
            self.gpa.destroy(ps);
        }
        self.bindKnownDefsFromPackage(ps);
        try self.packages.put(self.gpa, pkg, ps);
        return ps;
    }

    /// 判定包内是否存在符号态文件。
    fn hasSymbolOnlyFileInPackage(self: *Database, pkg: PackageId) bool {
        var it = self.file_states.valueIterator();
        while (it.next()) |fs_ptr| {
            const fs = fs_ptr.*;
            if (fs.residence != .symbol_only) continue;
            const snap = fs.snapshot orelse return true;
            if (snap.pkg == pkg) return true;
        }
        return false;
    }

    /// 用源码构建的包替换内置引导 `std.core`：失效下游包与文件语义层、释放引导状态、
    /// 在原类型池上从源码重建包并重新绑定核心声明句柄（不重置类型池，避免其它预编译包头部持有的 `TypeId` 失效）。
    fn replaceBootstrapFromSource(self: *Database, pkg: PackageId, bootstrap: *PackageState) PlatformError!*const PackageState {
        if (!try self.hasSourceFilesFor(pkg)) {
            self.std_core_source_pending = false;
            return bootstrap;
        }
        if (self.hasSymbolOnlyFileInPackage(pkg)) return error.FileCompacted;
        try self.invalidatePackageDecls(pkg);
        _ = self.packages.fetchRemove(pkg);
        bootstrap.deinit();
        self.gpa.destroy(bootstrap);

        // 仅清空 std.core 来源的已知声明句柄并沿用原类型池，其它预编译包绑定的句柄保持不变。
        self.clearStdCoreKnownDefs();

        const ps = try package_mod.buildPackageState(self, pkg);
        errdefer {
            ps.deinit();
            self.gpa.destroy(ps);
        }
        self.bindKnownDefsFromPackage(ps);
        // 内置目录头部缓存了旧包中 `CType` 的 `TypeId`，必须按新包句柄重建。
        try builtin_catalog_mod.refreshSupertypes(self);
        try self.packages.put(self.gpa, pkg, ps);
        self.revision +%= 1;
        return ps;
    }

    /// 判定是否有源文件归属指定包（引导包被源码替换的判定依据）。
    fn hasSourceFilesFor(self: *Database, pkg: PackageId) PlatformError!bool {
        var it = self.source.iterator();
        while (it.next()) |entry| {
            if (self.isPreloadViewFile(entry.id)) continue;
            if ((try self.packageOfFile(entry.id)) == pkg) return true;
        }
        return false;
    }

    /// `declCheck` 的 `@When` 活跃判定上下文：仅在同步回调期间有效。
    const DeclCheckWhenCtx = struct {
        db: *Database,
        file: common.FileId,
        alloc: std.mem.Allocator,
    };

    /// 供 `declCheck` 过滤非活跃 `@When` 项的静态回调。
    fn declItemActive(ctx: ?*anyopaque, item: *const common.HirItem) bool {
        const c: *DeclCheckWhenCtx = @ptrCast(@alignCast(ctx orelse return true));
        return when_mod.isItemActive(.{ .db = c.db, .file = c.file, .arena = c.alloc }, item) catch true;
    }

    /// 获取单文件声明级检查结果（修饰符、声明形态与内置注解校验）；返回切片借用自
    /// `FileQueryState.ast_hir_arena`，随文件版本失效，调用者不得释放。
    pub fn declCheck(self: *Database, file: common.FileId) PlatformError![]const common.Diagnostic {
        const lowered = try self.lower(file);
        const fs = self.file_states.get(file) orelse return error.InvalidFileId;
        if (fs.decl_diagnostics) |cached| return cached;
        var replaced: std.AutoHashMapUnmanaged(*const common.HirItem, void) = .empty;
        defer replaced.deinit(self.gpa);
        for (lowered.hir_file.items, 0..) |*item, idx| {
            if (idx >= fs.expansions.len) continue;
            const record = fs.expansions[idx] orelse continue;
            if (!record.replaces) continue;
            if (common.FileId.eql(record.product_file, common.FileId.invalid)) continue;
            if (record.substitutions.len == 0) continue;
            try replaced.put(self.gpa, item, {});
        }
        var when_ctx: DeclCheckWhenCtx = .{
            .db = self,
            .file = file,
            .alloc = fs.ast_hir_arena.allocator(),
        };
        const diags = try decl_check_mod.checkFile(
            fs.ast_hir_arena.allocator(),
            file,
            &lowered.hir_file,
            .{
                .features = self.config.features orelse common.features.default_set,
                .module_name = self.config.module.name,
                .is_macro_expansion = self.source.expansionOrigin(file) != null,
                .item_active = Database.declItemActive,
                .item_active_ctx = @ptrCast(&when_ctx),
                .macro_replaced = &replaced,
            },
        );
        fs.decl_diagnostics = diags;
        return diags;
    }

    /// 获取单文件词法早绑定产物 `FileResolveData`；返回指针借用自 `FileQueryState.sema_arena`，调用者不得释放。
    pub fn resolve(self: *Database, file: common.FileId) PlatformError!*const FileResolveData {
        _ = try self.lower(file);
        const fs = self.file_states.get(file) orelse return error.InvalidFileId;
        if (fs.resolve_data) |rd| return rd;
        const rd = try file_resolve_mod.resolveFile(self, file);
        fs.resolve_data = rd;
        return rd;
    }

    /// 查询名义类型的成员模型 `NominalModel`（只读查询，结果随所属 `PackageState` 缓存并销毁）。
    /// 返回指针借用自所属 `PackageState.arena`，调用者不得释放。
    pub fn nominalModel(self: *Database, def: DefId) PlatformError!?*const pkg_state_mod.NominalModel {
        const ps = try self.packageState(def.pkg);
        if (ps.generation != def.pkg_gen) return error.InvalidDefId;
        return ps.nominal_models.get(def.idx);
    }

    /// 把可能来自旧包世代的宏定义 `DefId` 校正到当前 `PackageState` 中名为 `expected_name` 的宏声明。
    ///
    /// 先确认旧下标当前仍指向同名宏声明（包世代未变时原样返回，重建后同下标仍同名则直接换世代）；
    /// 若旧下标已不再对应目标宏（声明顺序或数量变化），则按声明原名声扫描当前包声明表查找宏声明
    /// 并返回其当前世代 `DefId`。声明缺失、不再是宏声明或名字不匹配时返回 `null`；
    /// 同名宏重载无法仅凭名字区分时返回当前声明表中按 `defs` 顺序首个匹配项。
    ///
    /// 展开结果按包世代缓存 `DefId`；包状态重建后消费者通过本入口取得当前世代句柄，
    /// 避免注册顺序或包失效让旧世代句柄指向另一个宏声明。
    pub fn refreshMacroDefId(self: *Database, def: DefId, expected_name: []const u8) PlatformError!?DefId {
        const ps = try self.packageState(def.pkg);
        if (ps.getDef(def.idx)) |entry| {
            if (entry.kind == .macro_ and std.mem.eql(u8, self.strings.get(entry.name), expected_name)) {
                if (ps.generation == def.pkg_gen) return def;
                return .{ .pkg = def.pkg, .pkg_gen = ps.generation, .idx = def.idx };
            }
        }
        const name_id = self.strings.lookup(expected_name) orelse return null;
        for (ps.defs) |entry| {
            if (entry.kind != .macro_) continue;
            if (entry.name != name_id) continue;
            return entry.id;
        }
        return null;
    }

    /// 校验 `def.pkg_gen` 与 `def.idx` 后返回只读 `DefEntry`；借用自所属 `PackageState.arena`，调用者不得释放。
    /// 世代不符或索引越界返回 `error.InvalidDefId`。
    pub fn getDef(self: *Database, def: DefId) PlatformError!*const DefEntry {
        const ps = try self.packageState(def.pkg);
        if (ps.generation != def.pkg_gen) return error.InvalidDefId;
        return ps.getDef(def.idx) orelse error.InvalidDefId;
    }

    /// 把一组诊断的文件、id、message 与 related 文本深拷贝进 `a`。
    ///
    /// 指针所有权：返回切片及内部文本由 `a` 分配，调用者不得单独释放；空输入返回空切片。
    fn cloneParseDiagnostics(a: std.mem.Allocator, items: []const common.Diagnostic) std.mem.Allocator.Error![]const common.Diagnostic {
        if (items.len == 0) return &.{};
        const out = try a.alloc(common.Diagnostic, items.len);
        for (items, 0..) |item, i| {
            out[i] = item;
            if (item.id) |id| out[i].id = try a.dupe(u8, id);
            if (std.meta.activeTag(item.source) == .linter) {
                out[i].source = .{ .linter = try a.dupe(u8, item.source.linter) };
            }
            out[i].message = try a.dupe(u8, item.message);
            if (item.related.len == 0) {
                out[i].related = &.{};
                continue;
            }
            const related = try a.alloc(common.RelatedInfo, item.related.len);
            for (item.related, 0..) |rel, j| {
                related[j] = rel;
                related[j].message = try a.dupe(u8, rel.message);
            }
            out[i].related = related;
        }
        return out;
    }

    /// 若 `def` 为枚举声明或最终展开为枚举的类型别名，返回对应枚举声明 `DefId`；否则返回 `null`。
    pub fn enumDeclOf(self: *Database, def: DefId) PlatformError!?DefId {
        var cur = def;
        var depth: u8 = 0;
        while (depth < 8) : (depth += 1) {
            const entry = try self.getDef(cur);
            switch (entry.kind) {
                .enum_ => return cur,
                .type_alias => {
                    const target = try self.typeAliasTargetOf(cur);
                    if (self.types.get(target) != .nominal) return null;
                    cur = self.types.get(target).nominal.def;
                },
                else => return null,
            }
        }
        return null;
    }

    /// 获取名义类型的继承、泛型约束与文档注释头 `NominalHeader`；借用自所属 `PackageState.arena`，调用者不得释放。
    pub fn nominalHeaderOf(self: *Database, def: DefId) PlatformError!*const NominalHeader {
        const ps = try self.packageState(def.pkg);
        if (ps.generation != def.pkg_gen) return error.InvalidDefId;
        return ps.nominal_headers.get(def.idx) orelse error.InvalidDefId;
    }

    /// 获取类型别名的完整头信息 `TypeAliasHeader`（含展开目标与文档注释）；借用自所属 `PackageState.arena`，调用者不得释放。
    pub fn typeAliasHeaderOf(self: *Database, def: DefId) PlatformError!*const TypeAliasHeader {
        const ps = try self.packageState(def.pkg);
        if (ps.generation != def.pkg_gen) return error.InvalidDefId;
        return ps.type_alias_headers.get(def.idx) orelse error.InvalidDefId;
    }

    /// 获取包级或局部可调用声明的头部签名 `CallableHeaderSig`；
    /// 包级借用自 `PackageState.arena`，局部借用自 `FileQueryState.sema_arena`，调用者不得释放。
    pub fn callableHeaderSig(self: *Database, ref: CallableRef) PlatformError!*const CallableHeaderSig {
        switch (ref) {
            .def => |d| {
                const ps = try self.packageState(d.pkg);
                if (ps.generation != d.pkg_gen) return error.InvalidDefId;
                return ps.callable_headers.get(d.idx) orelse error.InvalidDefId;
            },
            .local => |l| {
                const rd = try self.resolve(l.global_item.file);
                const loc = rd.getLocal(l.idx) orelse return error.InvalidDefId;
                const sidx = loc.callable_sig_idx orelse return error.InvalidDefId;
                return rd.getLocalCallable(sidx) orelse error.InvalidDefId;
            },
        }
    }

    /// 获取属性声明 `prop` 的显式类型 `TypeId`。
    pub fn propTypeOf(self: *Database, def: DefId) PlatformError!TypeId {
        const ps = try self.packageState(def.pkg);
        if (ps.generation != def.pkg_gen) return error.InvalidDefId;
        return ps.prop_types.get(def.idx) orelse error.InvalidDefId;
    }

    /// 将 `active_infer_chain` 中自目标环路入口 `cycle_head` 起至当前末尾的全部成员登记到 `cyclic_inferred_defs`。
    pub fn markInferCycleFrom(self: *Database, cycle_head: DefId) std.mem.Allocator.Error!void {
        try self.cyclic_inferred_defs.put(self.gpa, cycle_head, {});
        for (self.active_infer_chain.items, 0..) |item, idx| {
            if (DefId.eql(item, cycle_head)) {
                for (self.active_infer_chain.items[idx..]) |member| {
                    try self.cyclic_inferred_defs.put(self.gpa, member, {});
                }
                return;
            }
        }
    }

    /// 按需获取函数、方法或构造器的返回类型：显式标注时 `O(1)` 返回；
    /// 省略返回类型时触发按需推导与三色环路截断。符号态文件的省略类型查询返回 `FileCompacted`。
    pub fn returnTypeOf(self: *Database, def: DefId) PlatformError!TypeId {
        const sig = try self.callableHeaderSig(.{ .def = def });
        if (sig.explicit_ret) |er| return er;
        const entry = try self.getDef(def);
        if (entry.source_file) |sf| {
            if (self.file_states.get(sf)) |sf_state| {
                if (sf_state.residence == .symbol_only) return error.FileCompacted;
            }
        }

        if (self.inferred_ret_cache.get(def)) |st| {
            return switch (st) {
                .computed => |ty| ty,
                .computing => blk: {
                    try self.markInferCycleFrom(def);
                    break :blk TypeInterner.err_ty;
                },
                .uncomputed => unreachable,
            };
        }

        try self.inferred_ret_cache.put(self.gpa, def, .computing);
        try self.active_infer_chain.append(self.gpa, def);
        defer _ = self.active_infer_chain.pop();
        const inferred = checker_mod.inferFuncReturnType(self, def) catch |err| {
            _ = self.inferred_ret_cache.fetchRemove(def);
            return err;
        };
        try self.inferred_ret_cache.put(self.gpa, def, .{ .computed = inferred });
        return inferred;
    }

    /// 按需获取顶层或成员 `let`/`var`/`const` 的类型：显式标注时 `O(1)` 返回；
    /// 省略类型时触发按需推导与环路截断。
    pub fn varTypeOf(self: *Database, def: DefId) PlatformError!TypeId {
        const ps = try self.packageState(def.pkg);
        if (ps.generation != def.pkg_gen) return error.InvalidDefId;
        if (ps.explicit_var_types.get(def.idx)) |et| return et;
        const entry = try self.getDef(def);
        if (entry.source_file) |sf| {
            if (self.file_states.get(sf)) |sf_state| {
                if (sf_state.residence == .symbol_only) return error.FileCompacted;
            }
        }

        if (self.inferred_var_cache.get(def)) |st| {
            return switch (st) {
                .computed => |ty| ty,
                .computing => blk: {
                    try self.markInferCycleFrom(def);
                    break :blk TypeInterner.err_ty;
                },
                .uncomputed => unreachable,
            };
        }

        try self.inferred_var_cache.put(self.gpa, def, .computing);
        try self.active_infer_chain.append(self.gpa, def);
        defer _ = self.active_infer_chain.pop();
        const inferred = checker_mod.inferVarType(self, def) catch |err| {
            _ = self.inferred_var_cache.fetchRemove(def);
            return err;
        };
        try self.inferred_var_cache.put(self.gpa, def, .{ .computed = inferred });
        return inferred;
    }

    /// 解析类型别名目标类型（先校验 `TypeAliasHeader`，再读取三色缓存或返回冻结目标）。
    pub fn typeAliasTargetOf(self: *Database, def: DefId) PlatformError!TypeId {
        const tah = try self.typeAliasHeaderOf(def);
        if (self.type_alias_cache.get(def)) |st| {
            return switch (st) {
                .computed => |ty| ty,
                .computing => TypeInterner.err_ty,
                .uncomputed => unreachable,
            };
        }
        return tah.target;
    }

    /// 查询语义类型 `ty` 对应的文档注释正文（名义类型与 `ClassThisTy` 读取 `NominalHeader.doc`，
    /// 基础类型、`VArray`、`CPointer` 与 `RawArray` 读取 `TypeInterner.builtinDocOf`）。
    /// 返回切片借用自 `StringInterner`，调用者不得释放；无文档注释返回 `null`。
    pub fn typeDocOf(self: *Database, ty: TypeId) PlatformError!?[]const u8 {
        switch (self.types.get(ty)) {
            .nominal => |n| {
                const nh = self.nominalHeaderOf(n.def) catch |err| switch (err) {
                    error.FileCompacted => return err,
                    else => return null,
                };
                const doc_id = nh.doc orelse return null;
                return self.strings.get(doc_id);
            },
            .class_this => |def| {
                const nh = self.nominalHeaderOf(def) catch |err| switch (err) {
                    error.FileCompacted => return err,
                    else => return null,
                };
                const doc_id = nh.doc orelse return null;
                return self.strings.get(doc_id);
            },
            else => {
                const doc_id = self.types.builtinDocOf(ty) orelse return null;
                return self.strings.get(doc_id);
            },
        }
    }

    /// 构造语义类型 `ty` 的只读展示视图 `TypeView`（包含格式化名称 `display`、`nominal_def`、`alias_def` 与文档注释 `doc`）。
    /// `display` 借用自 `file` 对应的 `view_arena`，`doc` 借用自 `StringInterner`，调用者不得释放。
    pub fn typeViewOf(self: *Database, file: common.FileId, ty: TypeId, alias_def: ?DefId) PlatformError!TypeView {
        return symbol_view_mod.buildTypeView(self, file, ty, alias_def);
    }

    /// 对单个顶层声明项执行双向类型检查与晚绑定（缓存命中前校验全部 `inferred_deps`）。
    /// 返回指针借用自所属 `FileQueryState.sema_arena`，调用者不得释放。
    ///
    /// 检查与推导过程中的包级失效会重置 `sema_arena`（`FileQueryState.sema_generation` 随之自增），
    /// 让本轮取得的缓存、`deps` 与结果悬垂。因此每轮先记录世代号，写缓存或返回前重新取状态比对；
    /// 世代变化就丢弃本轮结果重做，三轮仍未稳定返回 `error.TypeCheckNotConverging`。
    pub fn typeCheckItem(self: *Database, global_item: GlobalItemId) PlatformError!*const ItemTypeckData {
        const file = global_item.file;
        const idx = global_item.item.index();
        var attempt: usize = 0;
        while (attempt < 3) : (attempt += 1) {
            const lowered = try self.lower(file);
            if (idx >= lowered.lowered_items.len) return error.InvalidItemId;
            const item_count = lowered.lowered_items.len;
            const fs = self.file_states.get(file) orelse return error.InvalidFileId;
            const gen = fs.sema_generation;
            if (fs.item_typeck.len != item_count) fs.item_typeck = try blankTypeckSlots(fs, item_count);

            if (fs.item_typeck[idx]) |cached| {
                if (cached.verified_revision == self.revision) return cached;
                if (try self.verifyInferredDeps(cached.inferred_deps, fs, gen)) {
                    const fs_now = self.file_states.get(file) orelse return error.InvalidFileId;
                    if (fs_now.sema_generation != gen) continue;
                    @constCast(cached).verified_revision = self.revision;
                    return cached;
                }
                // 跨项省略类型发生变化，局部重算；若累计次数超过阈值则重置整文件 sema_arena 控制水位
                fs.sema_recheck_count += 1;
                if (fs.sema_recheck_count > self.config.sema_recheck_reset_threshold) {
                    fs.invalidateSemaAndView();
                    self.notifyLintInvalidateFile(file);
                    continue;
                }
            }

            const data = try checker_mod.typeCheckItem(self, global_item);
            const fs_after = self.file_states.get(file) orelse return error.InvalidFileId;
            if (fs_after.sema_generation != gen) continue;
            if (fs_after.item_typeck.len != item_count) fs_after.item_typeck = try blankTypeckSlots(fs_after, item_count);
            fs_after.item_typeck[idx] = data;
            return data;
        }
        return error.TypeCheckNotConverging;
    }

    /// 通过 lint 桥接获取单文件 lint 诊断（包括合成源）；未挂载桥接时返回空切片。
    ///
    /// 返回切片借用自 lint 会话缓存，调用方不得释放；需要跨失效点持有时由调用方自行复制。
    pub fn lintFileDiagnostics(self: *Database, file: common.FileId) PlatformError![]const common.Diagnostic {
        if (self.file_states.get(file)) |fs| {
            if (fs.residence == .symbol_only) return error.FileCompacted;
        }
        const bridge = self.lint_bridge orelse return &.{};
        return bridge.fileDiagnostics(bridge.ctx, self, file);
    }

    /// 通过 lint 桥接转发已通过 analysis 侧前置校验的 lint 规则快速修复请求；未挂载桥接时返回空切片。
    /// 返回切片由 `alloc` 分配，调用者按 `common.QuickFix` 约定释放。
    pub fn lintQuickFix(
        self: *Database,
        alloc: std.mem.Allocator,
        diagnostic: common.Diagnostic,
        source_text: []const u8,
    ) PlatformError![]common.QuickFix {
        const bridge = self.lint_bridge orelse return alloc.alloc(common.QuickFix, 0);
        return bridge.quickFix(bridge.ctx, self, alloc, diagnostic, source_text);
    }

    /// 通知 lint 桥接失效单个文件的 lint 缓存。
    fn notifyLintInvalidateFile(self: *Database, file: common.FileId) void {
        const bridge = self.lint_bridge orelse return;
        bridge.invalidateFile(bridge.ctx, file);
    }

    /// 通知 lint 桥接释放被移除文件的全部 lint 缓存。
    ///
    /// 供 `removeFile` 与 `db/ExpansionStore.zig` 销毁合成源等所有文件移除路径统一调用；
    /// 未挂载桥接时为空操作。
    pub fn notifyLintForgetFile(self: *Database, file: common.FileId) void {
        const bridge = self.lint_bridge orelse return;
        bridge.forgetFile(bridge.ctx, file);
    }

    /// 通知 lint 桥接失效指定包的 lint 缓存。
    fn notifyLintInvalidatePackage(self: *Database, pkg: PackageId) void {
        const bridge = self.lint_bridge orelse return;
        bridge.invalidatePackage(bridge.ctx, pkg);
    }

    /// 通知 lint 桥接失效全部 lint 缓存。
    fn notifyLintInvalidateAll(self: *Database) void {
        const bridge = self.lint_bridge orelse return;
        bridge.invalidateAll(bridge.ctx);
    }

    /// 在文件 `sema_arena` 中分配并清零长度等于顶层项数的类型检查槽位数组。
    fn blankTypeckSlots(fs: *FileQueryState, count: usize) std.mem.Allocator.Error![]?*const ItemTypeckData {
        const slots = try fs.sema_arena.allocator().alloc(?*const ItemTypeckData, count);
        @memset(slots, null);
        return slots;
    }

    /// 核验缓存声明项记录的全部 `inferred_deps` 是否仍与最新推导结果一致。
    ///
    /// 每次读取 `deps` 元素之前先比较 `fs.sema_generation == gen`：一次 `returnTypeOf`/`varTypeOf`
    /// 调用就可能重置 `sema_arena` 让 `deps` 本身悬垂，世代不一致立即返回 false。
    fn verifyInferredDeps(self: *Database, deps: []const InferredDep, fs: *const FileQueryState, gen: u32) PlatformError!bool {
        for (deps) |dep| {
            if (fs.sema_generation != gen) return false;
            const latest = switch (dep.kind) {
                .return_ty => self.returnTypeOf(dep.def) catch return false,
                .var_ty => self.varTypeOf(dep.def) catch return false,
            };
            if (latest != dep.observed_ty) return false;
        }
        return true;
    }

    // --- 面向消费端的聚合视图查询 API ---

    /// 定位单文件字节位置 `offset` 处的符号并返回只读 `SymbolView`。
    /// 返回值内部字符串与切片借用自 `StringInterner` 或当前文件 `view_arena`，调用者不得释放。
    pub fn symbolAt(self: *Database, file: common.FileId, offset: u32) PlatformError!?SymbolView {
        return queries_mod.symbolAt(self, file, offset);
    }

    /// 定位单文件字节位置 `offset` 处的最内层词法作用域视图 `ScopeView`。
    pub fn scopeAt(self: *Database, file: common.FileId, offset: u32) PlatformError!?ScopeView {
        if (self.isPreloadViewFile(file)) return null;
        _ = try self.requireFullFile(file);
        const rd = try self.resolve(file);
        const s = rd.scopeAt(offset) orelse return null;
        return .{
            .db = self,
            .scope_id = s.id,
            .kind = s.kind,
            .range = s.range,
        };
    }

    /// 按目标符号的 `AccessDomain` 精准限定候选文件范围，扫描对应引用并按 `(file, range.start, range.end)` 排序返回。
    /// 返回切片由调用者传入的 `alloc` 分配，结束后须由调用者通过 `alloc.free` 释放。
    pub fn references(
        self: *Database,
        alloc: std.mem.Allocator,
        target: SymbolRef,
        include_decl: bool,
    ) PlatformError![]Location {
        return queries_mod.references(self, alloc, target, include_decl);
    }

    /// 按目标符号的 `AccessDomain` 扫描引用并保留读写/调用性质，按定位坐标与性质排序去重后返回。
    /// 返回切片由调用者传入的 `alloc` 分配，结束后须由调用者通过 `alloc.free` 释放。
    pub fn referencesWithKind(
        self: *Database,
        alloc: std.mem.Allocator,
        target: SymbolRef,
        include_decl: bool,
    ) PlatformError![]queries_mod.ReferenceUse {
        return queries_mod.referencesWithKind(self, alloc, target, include_decl);
    }

    /// 收集指定位置的补全候选列表。
    /// 返回切片由调用者传入的 `alloc` 分配，结束后须由调用者释放；条目内文本切片借用自 `StringInterner` 与 `view_arena`。
    pub fn completionsAt(
        self: *Database,
        alloc: std.mem.Allocator,
        file: common.FileId,
        offset: u32,
    ) PlatformError![]CompletionCandidate {
        return queries_mod.completionsAt(self, alloc, file, offset);
    }

    /// 聚合单文件全部阶段诊断并按文件内位置优先稳定排序。
    ///
    /// 返回切片由调用者传入的 `alloc` 分配，结束后须由调用者释放。每条诊断的 `message` 与
    /// `related[].message` 已深拷贝进本文件的 `diag_arena`，在以下两个事件中最先发生的那一个之前有效：
    /// 再次对同一文件调用 `allDiagnostics`，或 `removeFile(file)`。跨这两个事件持有返回值
    /// 即为悬垂读取；需要更长寿命时由调用方自行复制文本。
    pub fn allDiagnostics(
        self: *Database,
        alloc: std.mem.Allocator,
        file: common.FileId,
    ) PlatformError![]common.Diagnostic {
        return queries_mod.allDiagnostics(self, alloc, file);
    }

    /// 按诊断生成可选修复方案集合。
    ///
    /// 外层切片是候选方案，每个 `common.QuickFix` 包含面向用户的 `description` 与一组可整批
    /// 应用的编辑；外层为空表示没有可用方案。返回的外层切片、每个 `description`、编辑切片
    /// 与每个 `new_text` 都由 `alloc` 分配，调用者按 `description`、`edit.new_text`、编辑切片、
    /// 外层切片的次序逐层释放。
    pub fn quickFix(
        self: *Database,
        alloc: std.mem.Allocator,
        diagnostic: common.Diagnostic,
    ) PlatformError![]common.QuickFix {
        return fix_mod.quickFix(self, alloc, diagnostic);
    }
};

/// 测试用预编译包索引加载器：仅提供根包 `dep`，用于验证源码替换引导 `std.core` 时其它预编译包的类型句柄稳定性。
const MockPreloadProvider = struct {
    /// 预编译加载器虚表。
    const vtable: PackageIndexProvider.VTable = .{
        .hasPackage = hasPackage,
        .loadPackage = loadPackage,
        .listSubpackages = listSubpackages,
        .searchExportedSymbols = searchExportedSymbols,
        .materializeHeaderSource = materializeHeaderSource,
    };

    /// 判定目标包是否为测试预编译包 `dep`。
    fn isMockPackage(db: *Database, pkg: PackageId) bool {
        const info = db.pkg_interner.getPackage(pkg);
        return info.segments.len == 1 and std.mem.eql(u8, db.strings.get(info.segments[0]), "dep");
    }

    /// 查询测试预编译包是否存在（仅 `dep` 为 true，`std.core` 退回内置引导包）。
    fn hasPackage(_: *anyopaque, db: *Database, pkg: PackageId) bool {
        return isMockPackage(db, pkg);
    }

    /// 反序列化测试预编译包 `dep`：建立 `Base` 与带 `Base` 父接口的 `Derived` 两个名义声明头。
    fn loadPackage(_: *anyopaque, db: *Database, pkg: PackageId) PlatformError!?*PackageState {
        if (!isMockPackage(db, pkg)) return null;

        const info = db.pkg_interner.getPackage(pkg);
        const state = try db.gpa.create(PackageState);
        errdefer db.gpa.destroy(state);
        state.* = .{
            .pkg_id = pkg,
            .module_id = info.module_id,
            .pkg_vis = .public,
            .is_preloaded = true,
            .generation = 1,
            .arena = .init(db.gpa),
        };
        errdefer state.deinit();
        const a = state.arena.allocator();

        const base_def: DefId = .{ .pkg = pkg, .pkg_gen = state.generation, .idx = 0 };
        const derived_def: DefId = .{ .pkg = pkg, .pkg_gen = state.generation, .idx = 1 };
        const base_name = try db.strings.intern("Base");
        const derived_name = try db.strings.intern("Derived");
        const defs = try a.alloc(DefEntry, 2);
        defs[0] = .{
            .id = base_def,
            .kind = .interface_,
            .name = base_name,
            .declared_vis = .public,
            .effective_vis = .public,
            .is_header_decl = true,
        };
        defs[1] = .{
            .id = derived_def,
            .kind = .struct_,
            .name = derived_name,
            .declared_vis = .public,
            .effective_vis = .public,
            .is_header_decl = true,
        };
        state.defs = defs;

        const base_ty = try db.types.intern(.{ .nominal = .{ .def = base_def, .args = ids.TypeListId.empty } });
        const base_header = try a.create(NominalHeader);
        base_header.* = .{
            .def = base_def,
            .type_params = &.{},
            .supertypes = &.{},
            .where_bounds = &.{},
        };
        try state.nominal_headers.put(a, base_def.idx, base_header);
        const derived_header = try a.create(NominalHeader);
        derived_header.* = .{
            .def = derived_def,
            .type_params = &.{},
            .supertypes = try a.dupe(TypeId, &.{base_ty}),
            .where_bounds = &.{},
        };
        try state.nominal_headers.put(a, derived_def.idx, derived_header);

        try state.top_exports.put(a, base_name, try a.dupe(pkg_state_mod.ExportEntry, &.{.{
            .def = base_def,
            .exported_name = base_name,
            .vis = .public,
            .is_reexport = false,
            .source_file = null,
        }}));
        try state.top_exports.put(a, derived_name, try a.dupe(pkg_state_mod.ExportEntry, &.{.{
            .def = derived_def,
            .exported_name = derived_name,
            .vis = .public,
            .is_reexport = false,
            .source_file = null,
        }}));
        return state;
    }

    /// 测试预编译包无子包，返回调用者分配的空切片。
    fn listSubpackages(_: *anyopaque, _: *Database, _: ?PackageId, alloc: std.mem.Allocator) PlatformError![]PackageId {
        return alloc.alloc(PackageId, 0);
    }

    /// 测试预编译包无符号检索结果，返回调用者分配的空切片。
    fn searchExportedSymbols(_: *anyopaque, _: *Database, _: []const u8, alloc: std.mem.Allocator) PlatformError![]preload_mod.PreloadSymbolMatch {
        return alloc.alloc(preload_mod.PreloadSymbolMatch, 0);
    }

    /// 测试预编译包不生成头文件跳转位置。
    fn materializeHeaderSource(_: *anyopaque, _: *Database, _: DefId) PlatformError!?Location {
        return null;
    }
};

test "源码替换引导 std.core 不使其它预编译包的类型句柄失效" {
    const gpa = std.testing.allocator;
    var provider: MockPreloadProvider = .{};
    var db = try Database.init(gpa, .{
        .preload_provider = .{ .ptr = &provider, .vtable = &MockPreloadProvider.vtable },
    });
    defer db.deinit();

    // 1. 懒加载测试预编译包，记录 Derived 头部持有的父接口 TypeId
    const s_dep = try db.strings.intern("dep");
    const dep_pkg = try db.pkg_interner.internPackage(null, &.{s_dep});
    const dep_ps = try db.packageState(dep_pkg);
    try std.testing.expect(dep_ps.is_preloaded);
    try std.testing.expectEqual(@as(usize, 2), dep_ps.defs.len);
    const base_def = dep_ps.defs[0].id;
    const derived_def = dep_ps.defs[1].id;
    const base_ty = (try db.nominalHeaderOf(derived_def)).supertypes[0];
    try std.testing.expect(db.types.get(base_ty) == .nominal);
    try std.testing.expect(DefId.eql(db.types.get(base_ty).nominal.def, base_def));

    // 2. 加入 std.core 源文件并触发引导包替换（内部重建 std.core 的 PackageState）
    const core_src =
        \\package std.core
        \\
        \\public interface Any {}
    ;
    const f = try db.addWorkspaceFile("/std/core/core.cj", core_src, .{});
    const s_std = try db.strings.intern("std");
    const s_core = try db.strings.intern("core");
    const core_pkg = try db.pkg_interner.internPackage(null, &.{ s_std, s_core });
    try std.testing.expectEqual(core_pkg, try db.packageOfFile(f));
    const core_ps = try db.packageState(core_pkg);
    try std.testing.expect(!core_ps.is_bootstrap);

    // 3. 预编译包状态未被失效，其头部持有的 TypeId 仍解析为原名义类型
    const dep_ps_after = try db.packageState(dep_pkg);
    try std.testing.expect(dep_ps_after == dep_ps);
    const derived_header = try db.nominalHeaderOf(derived_def);
    const base_ty_after = derived_header.supertypes[0];
    try std.testing.expect(base_ty_after.index() < db.types.count());
    const base_data = db.types.get(base_ty_after);
    try std.testing.expect(base_data == .nominal);
    try std.testing.expect(DefId.eql(base_data.nominal.def, base_def));
}

test "合成源跟随来源归属包，销毁后从源与状态表移除" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const caller = try db.addWorkspaceFile("/m/caller.cj", "package m\npublic func f(): Int64 { 1 }\n", .{});
    const caller_pkg = try db.packageOfFile(caller);

    const synthetic = try db.source.addExpansion("public func g(): Int64 { 2 }\n", .{
        .file = caller,
        .call_range = .{ .start = 0, .end = 9 },
        .macro_name = "m.G",
        .expansion_id = 0,
    }, .{});
    const fs = try db.createFileState(synthetic);
    fs.last_pkg = caller_pkg;

    try std.testing.expectEqual(caller_pkg, try db.packageOfFile(synthetic));

    const origin = db.mapToOrigin(synthetic, .{ .start = 0, .end = 5 }) orelse return error.UnexpectedNull;
    try std.testing.expect(common.FileId.eql(caller, origin.file));
    try std.testing.expectEqual(@as(u32, 0), origin.range.start);
    try std.testing.expectEqual(@as(u32, 9), origin.range.end);

    const identity = db.mapToOrigin(caller, .{ .start = 3, .end = 6 }) orelse return error.UnexpectedNull;
    try std.testing.expect(common.FileId.eql(caller, identity.file));
    try std.testing.expectEqual(@as(u32, 3), identity.range.start);

    try db.destroyExpansions(caller);
    try std.testing.expect(db.source.get(synthetic) == null);
    try std.testing.expect(db.file_states.get(synthetic) == null);
}

test "产物整体替换调用点声明并归属调用点文件" {
    const gpa = std.testing.allocator;
    var provider_arena = std.heap.ArenaAllocator.init(gpa);
    defer provider_arena.deinit();
    var stub = StubMacroProvider{ .arena = &provider_arena, .emit_class = true };

    var db = try Database.init(gpa, .{ .macro = stub.provider() });
    defer db.deinit();

    _ = try db.addWorkspaceFile(
        "/macros/m.cj",
        "macro package demo.macros\n\npublic macro Derive(input: Tokens): Tokens {\n    input\n}\n",
        .{},
    );
    // 调用点声明自带成员 `original`，产物只带 `generated`：编译器先 `erase` 宏调用节点再
    // `insert` 产物声明（`src/Macro/MacroExpansion.cpp:232-249`），`original` 必须消失。
    const caller = try db.addWorkspaceFile(
        "/app/b.cj",
        "package app\n\nimport demo.macros.*\n\n@Derive\npublic class Base {\n    public func original(): Int64 { 2 }\n}\n",
        .{},
    );

    try db.ensureExpansions(caller);
    const ps = try db.packageState(try db.packageOfFile(caller));

    // 同名定义只有一条，且整条来自产物。
    const base_name = try db.strings.intern("Base");
    const base_entries = ps.lookupTop(base_name);
    try std.testing.expectEqual(@as(usize, 1), base_entries.len);
    const base_id = base_entries[0].def;
    const base_entry = ps.getDef(base_id.idx) orelse return error.MissingDef;
    try std.testing.expect(base_entry.source_file != null);
    try std.testing.expect(common.FileId.eql(base_entry.source_file.?, caller));

    const s_original = try db.strings.intern("original");
    const s_generated = try db.strings.intern("generated");
    var has_generated = false;
    var has_original = false;
    for (base_entry.members) |member| {
        const member_entry = ps.getDef(member.idx) orelse continue;
        if (member_entry.name == s_generated) has_generated = true;
        if (member_entry.name == s_original) has_original = true;
    }
    try std.testing.expect(has_generated);
    try std.testing.expect(!has_original);

    // 调用点文件的声明表只有一条 `Base`，来自产物。
    const file_defs = ps.file_defs.get(caller) orelse return error.MissingFileDefs;
    var base_count: usize = 0;
    for (file_defs) |id| {
        const entry = ps.getDef(id.idx) orelse continue;
        if (entry.name == base_name) base_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), base_count);
}

test "成员级宏调用的产物整体替换容器并保留成员" {
    const gpa = std.testing.allocator;
    var provider_arena = std.heap.ArenaAllocator.init(gpa);
    defer provider_arena.deinit();
    var stub = StubMacroProvider{ .arena = &provider_arena };

    var db = try Database.init(gpa, .{ .macro = stub.provider() });
    defer db.deinit();

    _ = try db.addWorkspaceFile("/macros/m.cj", test_macro_pkg_src, .{});
    const caller = try db.addWorkspaceFile(
        "/app/member.cj",
        "package app\n\nimport demo.macros.*\n\npublic class C {\n    @Derive\n    public func f(): Int64 { 1 }\n}\n",
        .{},
    );

    try std.testing.expect(syntheticOf(&db, caller) != null);
    const ps = try db.packageState(try db.packageOfFile(caller));

    // 产物落在容器声明内部：外层容器作为产物项整体登记，成员级调用点成员不再出现。
    const c_name = try db.strings.intern("C");
    const c_entries = ps.lookupTop(c_name);
    try std.testing.expectEqual(@as(usize, 1), c_entries.len);
    const c_entry = ps.getDef(c_entries[0].def.idx) orelse return error.MissingDef;

    const s_stubbed = try db.strings.intern("stubbed");
    const s_f = try db.strings.intern("f");
    var has_stubbed = false;
    var has_f = false;
    for (c_entry.members) |member| {
        const member_entry = ps.getDef(member.idx) orelse continue;
        if (member_entry.name == s_stubbed) has_stubbed = true;
        if (member_entry.name == s_f) has_f = true;
    }
    try std.testing.expect(has_stubbed);
    try std.testing.expect(!has_f);
}

test "同一顶层项的两个成员级根一次批量提交且两个产物都进入包状态" {
    const gpa = std.testing.allocator;
    var provider_arena = std.heap.ArenaAllocator.init(gpa);
    defer provider_arena.deinit();
    var stub = StubMacroProvider{ .arena = &provider_arena, .emit_member_from_name = true };

    var db = try Database.init(gpa, .{ .macro = stub.provider() });
    defer db.deinit();

    _ = try db.addWorkspaceFile("/macros/m.cj", test_macro_pkg_src, .{});
    const caller = try db.addWorkspaceFile(
        "/app/batch_members.cj",
        "package app\n\nimport demo.macros.*\n\npublic class C {\n    @Derive\n    public func f(): Int64 { 1 }\n\n    @Other\n    public func g(): Int64 { 2 }\n}\n",
        .{},
    );

    // 两个成员级调用同属一个顶层项、互不包含：两个最外层根作为一批请求提交一次。
    try std.testing.expectEqual(@as(usize, 1), stub.batch_calls);
    try std.testing.expectEqual(@as(usize, 2), stub.calls);

    // 两个产物都进了包状态：成员名由各自的根宏名派生。
    const ps = try db.packageState(try db.packageOfFile(caller));
    const c_entries = ps.lookupTop(try db.strings.intern("C"));
    try std.testing.expectEqual(@as(usize, 1), c_entries.len);
    const class_c = try db.getDef(c_entries[0].def);
    const s_derive_gen = try db.strings.intern("Derive_gen");
    const s_other_gen = try db.strings.intern("Other_gen");
    var has_derive = false;
    var has_other = false;
    for (class_c.members) |member| {
        const entry = ps.getDef(member.idx) orelse continue;
        if (entry.name == s_derive_gen) has_derive = true;
        if (entry.name == s_other_gen) has_other = true;
    }
    try std.testing.expect(has_derive);
    try std.testing.expect(has_other);
}

test "批量提交时一个根的失败不吞掉兄弟根的产物与诊断" {
    const gpa = std.testing.allocator;
    var provider_arena = std.heap.ArenaAllocator.init(gpa);
    defer provider_arena.deinit();
    const caller_src = "package app\n\nimport demo.macros.*\n\npublic class C {\n    @Derive\n    public func f(): Int64 { 1 }\n\n    @Other\n    public func g(): Int64 { 2 }\n}\n";
    // `@Other` 的会话级失败只占它自己的槽位；`@Derive` 照常产出并上报宏体诊断。
    var stub = StubMacroProvider{
        .arena = &provider_arena,
        .fail_names = &.{"Other"},
        .diagnostic = .{
            .severity = .warning,
            // `Derive` 在第 6 行第 6 列开始，到第 12 列结束（1 基）。
            .begin = .{ .line = 6, .column = 6 },
            .end = .{ .line = 6, .column = 12 },
            .message = "宏体诊断",
            .file_id = 1,
        },
    };

    var db = try Database.init(gpa, .{ .macro = stub.provider() });
    defer db.deinit();

    _ = try db.addWorkspaceFile("/macros/m.cj", test_macro_pkg_src, .{});
    const caller = try db.addWorkspaceFile("/app/batch_partial.cj", caller_src, .{});

    try std.testing.expectEqual(@as(usize, 1), stub.batch_calls);

    // 成功根（`@Derive`）的产物照常进入包状态，失败根（`@Other`）保留调用点成员。
    const ps = try db.packageState(try db.packageOfFile(caller));
    const c_entries = ps.lookupTop(try db.strings.intern("C"));
    try std.testing.expectEqual(@as(usize, 1), c_entries.len);
    const class_c = try db.getDef(c_entries[0].def);
    const s_stubbed = try db.strings.intern("stubbed");
    const s_g = try db.strings.intern("g");
    var has_stubbed = false;
    var has_g = false;
    for (class_c.members) |member| {
        const entry = ps.getDef(member.idx) orelse continue;
        if (entry.name == s_stubbed) has_stubbed = true;
        if (entry.name == s_g) has_g = true;
    }
    try std.testing.expect(has_stubbed);
    try std.testing.expect(has_g);

    // 兄弟根的诊断不会被失败根盖掉：既有 `@Other` 的失败，也有 `@Derive` 的宏体诊断。
    const diags = try db.allDiagnostics(gpa, caller);
    defer gpa.free(diags);
    var failure = false;
    var body = false;
    for (diags) |d| {
        if (std.mem.indexOf(u8, d.message, "宏展开失败：stub failure") != null) failure = true;
        if (std.mem.eql(u8, d.message, "宏体诊断")) body = true;
    }
    try std.testing.expect(failure);
    try std.testing.expect(body);
}

test "批量入口整体失败时为每个根各记一条含错误名的诊断" {
    const gpa = std.testing.allocator;
    var provider_arena = std.heap.ArenaAllocator.init(gpa);
    defer provider_arena.deinit();
    var stub = StubMacroProvider{
        .arena = &provider_arena,
        .emit_member_from_name = true,
        .batch_error = error.WorkerUnavailable,
    };

    var db = try Database.init(gpa, .{ .macro = stub.provider() });
    defer db.deinit();

    _ = try db.addWorkspaceFile("/macros/m.cj", test_macro_pkg_src, .{});
    const caller = try db.addWorkspaceFile(
        "/app/batch_failed.cj",
        "package app\n\nimport demo.macros.*\n\npublic class C {\n    @Derive\n    public func f(): Int64 { 1 }\n\n    @Other\n    public func g(): Int64 { 2 }\n}\n",
        .{},
    );

    // 整批不可用不退回逐根重跑：`expand` 一次都没有被调用。
    try std.testing.expectEqual(@as(usize, 1), stub.batch_calls);
    try std.testing.expectEqual(@as(usize, 0), stub.calls);

    // 两个根各一条 error 诊断，消息带错误名。
    const diags = try db.allDiagnostics(gpa, caller);
    defer gpa.free(diags);
    var failures: usize = 0;
    for (diags) |d| {
        if (std.mem.indexOf(u8, d.message, "宏展开失败：WorkerUnavailable") == null) continue;
        try std.testing.expectEqual(common.Severity.err, d.severity);
        failures += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), failures);
}

test "提供方未实现批量入口时同一项的多个根逐根提交" {
    const gpa = std.testing.allocator;
    var provider_arena = std.heap.ArenaAllocator.init(gpa);
    defer provider_arena.deinit();
    var stub = StubMacroProvider{ .arena = &provider_arena, .emit_member_from_name = true, .supports_batch = false };

    var db = try Database.init(gpa, .{ .macro = stub.provider() });
    defer db.deinit();

    _ = try db.addWorkspaceFile("/macros/m.cj", test_macro_pkg_src, .{});
    const caller = try db.addWorkspaceFile(
        "/app/serial_members.cj",
        "package app\n\nimport demo.macros.*\n\npublic class C {\n    @Derive\n    public func f(): Int64 { 1 }\n\n    @Other\n    public func g(): Int64 { 2 }\n}\n",
        .{},
    );

    // 没有批量入口：两个根各提交一次，产物顺序与根顺序一致。
    try std.testing.expectEqual(@as(usize, 0), stub.batch_calls);
    try std.testing.expectEqual(@as(usize, 2), stub.calls);

    const ps = try db.packageState(try db.packageOfFile(caller));
    const c_entries = ps.lookupTop(try db.strings.intern("C"));
    try std.testing.expectEqual(@as(usize, 1), c_entries.len);
    const class_c = try db.getDef(c_entries[0].def);
    const s_derive_gen = try db.strings.intern("Derive_gen");
    const s_other_gen = try db.strings.intern("Other_gen");
    var has_derive = false;
    var has_other = false;
    for (class_c.members) |member| {
        const entry = ps.getDef(member.idx) orelse continue;
        if (entry.name == s_derive_gen) has_derive = true;
        if (entry.name == s_other_gen) has_other = true;
    }
    try std.testing.expect(has_derive);
    try std.testing.expect(has_other);
}

test "成员级宏调用未展开时仍登记被修饰成员" {
    const gpa = std.testing.allocator;
    // 未接入 provider：成员级调用没有任何产物，外层容器从调用点源登记。
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const caller = try db.addWorkspaceFile(
        "/app/member_unsupported.cj",
        "package app\n\npublic class C {\n    @Derive\n    public func f(): Int64 { 1 }\n}\n",
        .{},
    );

    const ps = try db.packageState(try db.packageOfFile(caller));
    const c_entries = ps.lookupTop(try db.strings.intern("C"));
    try std.testing.expectEqual(@as(usize, 1), c_entries.len);
    const c_entry = ps.getDef(c_entries[0].def.idx) orelse return error.MissingDef;

    var has_f = false;
    for (c_entry.members) |member| {
        const member_entry = ps.getDef(member.idx) orelse continue;
        if (std.mem.eql(u8, db.strings.get(member_entry.name), "f")) has_f = true;
    }
    try std.testing.expect(has_f);
}

test "成员级嵌套宏只作为外层声明宏的根提交" {
    const gpa = std.testing.allocator;
    var provider_arena = std.heap.ArenaAllocator.init(gpa);
    defer provider_arena.deinit();
    var stub = StubMacroProvider{ .arena = &provider_arena, .echo_name = true };

    var db = try Database.init(gpa, .{ .macro = stub.provider() });
    defer db.deinit();

    _ = try db.addWorkspaceFile("/macros/m.cj", test_macro_pkg_src, .{});
    const caller = try db.addWorkspaceFile(
        "/app/nested_member.cj",
        "package app\n\nimport demo.macros.*\n\n@Derive\npublic class Base {\n    @Other\n    public func member(): Int64 { 1 }\n}\n",
        .{},
    );

    // 成员级调用落在 `@Derive` 的输入区间内，只提交外层根：`@Other` 由 worker 在父会话内展开。
    try std.testing.expectEqual(@as(usize, 1), stub.calls);

    // 产物来自外层宏（`echo_name` 让产物带上根宏名），输入声明已被整体替换。
    const ps = try db.packageState(try db.packageOfFile(caller));
    try std.testing.expectEqual(@as(usize, 1), ps.lookupTop(try db.strings.intern("DeriveGen")).len);
    try std.testing.expectEqual(@as(usize, 0), ps.lookupTop(try db.strings.intern("Base")).len);
}

test "括号输入中的嵌套宏只作为外层根提交" {
    const gpa = std.testing.allocator;
    var provider_arena = std.heap.ArenaAllocator.init(gpa);
    defer provider_arena.deinit();
    var stub = StubMacroProvider{ .arena = &provider_arena, .product_override = "42" };

    var db = try Database.init(gpa, .{ .macro = stub.provider() });
    defer db.deinit();

    _ = try db.addWorkspaceFile("/macros/m.cj", test_macro_pkg_src, .{});
    const caller = try db.addWorkspaceFile(
        "/app/nested_paren.cj",
        "package app\n\nimport demo.macros.*\n\npublic func paren(): Int64 {\n    @Derive(@Other(1))\n}\n",
        .{},
    );

    // `@Other(1)` 只作为 `@Derive` 的输入 token 交给 worker，不单独提交。
    try std.testing.expectEqual(@as(usize, 1), stub.calls);
    const synthetic = syntheticOf(&db, caller) orelse return error.MissingSynthetic;
    const product = try db.fileContent(synthetic);
    try std.testing.expect(std.mem.indexOf(u8, product, "42") != null);
}

test "无提供方时记录未接入状态且不创建合成源" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    // 写路径已完成展开：这里不再需要手动调 `ensureExpansions`。
    const caller = try db.addWorkspaceFile(
        "/expansion/unsupported.cj",
        "package exp\n\n@Derive\npublic class Base {}\n",
        .{},
    );

    const fs = db.file_states.get(caller) orelse return error.InvalidFileId;
    try std.testing.expect(fs.expanded_version != null);

    var has_synthetic = false;
    var it = db.source.iterator();
    while (it.next()) |entry| {
        if (db.source.expansionOrigin(entry.id) != null) has_synthetic = true;
    }
    try std.testing.expect(!has_synthetic);

    var records: usize = 0;
    var has_info = false;
    for (fs.expansions) |slot| {
        const record = slot orelse continue;
        records += 1;
        try std.testing.expect(common.FileId.eql(record.product_file, common.FileId.invalid));
        for (record.diagnostics) |d| {
            // 未接入 provider 是集成状态，不是源码缺陷，因此用 info 级诊断。
            try std.testing.expectEqual(common.Severity.info, d.severity);
            if (std.mem.eql(u8, d.message, "未接入宏展开提供方，宏调用保持未展开")) has_info = true;
        }
    }
    try std.testing.expectEqual(@as(usize, 1), records);
    try std.testing.expect(has_info);

    // 幂等：版本未变时直接返回，不重建记录。
    try db.ensureExpansions(caller);
    try std.testing.expect(common.FileId.eql(fs.expansions[0].?.product_file, common.FileId.invalid));
}

test "内置宏在调用点直接展开为字面量且不依赖提供方" {
    const gpa = std.testing.allocator;
    // 未接入 provider：内置宏仍然展开，只有非内置调用才报「未接入宏展开提供方」。
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const caller = try db.addWorkspaceFile(
        "/builtin/b.cj",
        "package demo.builtin\n" ++
            "\n" ++
            "public func pkgName(): String { @sourcePackage() }\n" ++
            "\n" ++
            "public func fileName(): String { @sourceFile() }\n" ++
            "\n" ++
            "public func lineNo(): Int64 { @sourceLine() }\n",
        .{},
    );

    // 三个根各自生成一个合成源，产物就是把调用点换成字面量后的顶层项文本。
    try std.testing.expectEqual(@as(usize, 3), syntheticCount(&db, caller));
    var has_package = false;
    var has_file = false;
    var has_line = false;
    var it = db.source.iterator();
    while (it.next()) |entry| {
        const origin = db.source.expansionOrigin(entry.id) orelse continue;
        if (!common.FileId.eql(origin.file, caller)) continue;
        const text = try db.fileContent(entry.id);
        if (std.mem.indexOf(u8, text, "\"demo.builtin\"") != null) has_package = true;
        if (std.mem.indexOf(u8, text, "\"/builtin/b.cj\"") != null) has_file = true;
        // `@sourceLine()` 在第 7 行。
        if (std.mem.indexOf(u8, text, "{ 7 }") != null) has_line = true;
    }
    try std.testing.expect(has_package);
    try std.testing.expect(has_file);
    try std.testing.expect(has_line);

    // 内置宏不进解析表：既无「找不到宏定义」，也无「未接入宏展开提供方」。
    const fs = db.file_states.get(caller) orelse return error.InvalidFileId;
    try std.testing.expectEqual(@as(usize, 0), fs.macro_calls.len);
    const diags = try db.allDiagnostics(gpa, caller);
    defer gpa.free(diags);
    try std.testing.expectEqual(@as(usize, 0), diags.len);
}

test "内置宏带属性参数或实参时各报一条 error 但仍然展开" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const caller = try db.addWorkspaceFile(
        "/builtin/noisy.cj",
        "package demo.builtin\n" ++
            "\n" ++
            "public func noisy(): Unit {\n" ++
            "    let a = @sourceLine[abc]()\n" ++
            "    let b = @sourceFile(1)\n" ++
            "}\n",
        .{},
    );

    var attr_errors: usize = 0;
    var param_errors: usize = 0;
    const diags = try db.allDiagnostics(gpa, caller);
    defer gpa.free(diags);
    for (diags) |d| {
        if (d.severity != .err) continue;
        if (std.mem.eql(u8, d.message, "内置宏不支持属性参数")) attr_errors += 1;
        if (std.mem.eql(u8, d.message, "内置宏不支持参数")) param_errors += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), attr_errors);
    try std.testing.expectEqual(@as(usize, 1), param_errors);

    // 与参考实现一致：报了错仍照常产出字面量（同一元内两个根共用一条合成源）。
    try std.testing.expectEqual(@as(usize, 1), syntheticCount(&db, caller));
    const synthetic = syntheticOf(&db, caller) orelse return error.MissingSynthetic;
    const product = try db.fileContent(synthetic);
    try std.testing.expect(std.mem.indexOf(u8, product, "let a = 4") != null);
    try std.testing.expect(std.mem.indexOf(u8, product, "let b = \"/builtin/noisy.cj\"") != null);
}

test "内置宏 @sourceFile 在调用点没有路径时产出空串" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const caller = try db.addWorkspaceFile(
        null,
        "package demo.noname\n\npublic func fileName(): String { @sourceFile() }\n",
        .{},
    );

    const synthetic = syntheticOf(&db, caller) orelse return error.MissingSynthetic;
    const product = try db.fileContent(synthetic);
    try std.testing.expect(std.mem.indexOf(u8, product, "String { \"\" }") != null);
}

test "属性里的内置宏在请求中替换成字面量词法单元" {
    const gpa = std.testing.allocator;
    var provider_arena = std.heap.ArenaAllocator.init(gpa);
    defer provider_arena.deinit();
    var stub = StubMacroProvider{ .arena = &provider_arena, .product_override = "public class Derived {}" };

    var db = try Database.init(gpa, .{ .macro = stub.provider() });
    defer db.deinit();

    // 带 `[...]` 属性的宏调用取两个形参的宏定义。
    _ = try db.addWorkspaceFile(
        "/macros/attr.cj",
        "macro package demo.macros\n\npublic macro Derive(attr: Tokens, input: Tokens): Tokens {\n    input\n}\n",
        .{},
    );
    _ = try db.addWorkspaceFile(
        "/app/attr.cj",
        "package app\n\nimport demo.macros.*\n\n@Derive[@sourceLine() @sourceFile() @sourcePackage()]\npublic class Base {}\n",
        .{},
    );

    // 三个内置宏调用各缩成一枚字面量，值分别取 `@` 行号、调用点路径与包全名。
    try std.testing.expectEqual(@as(usize, 1), stub.calls);
    try std.testing.expectEqual(@as(usize, 3), stub.attr_tokens.len);
    try std.testing.expectEqual(common.TokenTag.integer_literal, stub.attr_tokens[0].tag);
    try std.testing.expectEqualStrings("5", stub.attr_tokens[0].value);
    try std.testing.expectEqual(common.TokenTag.string_literal, stub.attr_tokens[1].tag);
    try std.testing.expectEqualStrings("/app/attr.cj", stub.attr_tokens[1].value);
    try std.testing.expectEqual(common.TokenTag.string_literal, stub.attr_tokens[2].tag);
    try std.testing.expectEqualStrings("app", stub.attr_tokens[2].value);
}

/// 测试用提供方：对任何根调用返回固定产物文本，并记录调用次数。
const StubMacroProvider = struct {
    arena: *std.heap.ArenaAllocator,
    /// 已处理的根请求数（`expand` 与 `expand_many` 合计）。
    calls: usize = 0,
    /// `expand_many` 被调用的次数。
    batch_calls: usize = 0,
    /// 是否在虚表里提供批量入口；`false` 时 `expand_many` 保持 `null`，调用方逐根提交。
    supports_batch: bool = true,
    /// 批量入口整体返回的错误，用于构造「整批不可用」的情形。
    batch_error: ?macro_mod.Error = null,
    /// 产物形态：顶层函数，或与调用点同名的类（含一个新增成员）。
    emit_class: bool = false,
    /// 产物文本带上宏名（`<name>Gen`），用于验证「改宏调用 → 产物变化 → 重建」。
    echo_name: bool = false,
    /// 产物是带上宏名的成员函数（`<name>_gen`），用于区分同一顶层项内的多个产物。
    emit_member_from_name: bool = false,
    /// 指定的产物文本（优先于其它形态），用于构造带残留宏调用或指定声明形状的产物。
    product_override: ?[]const u8 = null,
    /// 宏体上报的诊断位置区间；`null` 表示不上报诊断。
    diagnostic: ?macro_mod.MacroDiagnostic = null,
    /// 名字命中这些宏的调用返回失败，用于构造同一项内部分根失败的情形。
    fail_names: []const []const u8 = &.{},
    /// 最近一次请求根调用的属性词法单元，文本一并复制进本提供方的内存池供断言。
    attr_tokens: []const macro_mod.WireToken = &.{},
    /// 产物 token 的坐标信息；用于验证调用侧按 token 原始区间映射诊断。
    product_tokens: []const macro_mod.ProductTokenOrigin = &.{},

    /// 构造单个请求的产物。调用方负责先重置 `arena`：同一批请求共用一个重置点。
    fn productFor(self: *StubMacroProvider, a: std.mem.Allocator, request: macro_mod.Request) macro_mod.Error!macro_mod.Product {
        const captured = try a.alloc(macro_mod.WireToken, request.root.attr_tokens.len);
        for (request.root.attr_tokens, 0..) |token, i| {
            captured[i] = token;
            captured[i].value = try a.dupe(u8, token.value);
        }
        self.attr_tokens = captured;
        var failed = false;
        for (self.fail_names) |name| {
            if (std.mem.eql(u8, request.root.name, name)) failed = true;
        }
        const text = if (failed)
            ""
        else if (self.product_override) |override|
            try a.dupe(u8, override)
        else if (self.echo_name)
            try std.fmt.allocPrint(a, "public class {s}Gen {{ }}", .{request.root.name})
        else if (self.emit_member_from_name)
            try std.fmt.allocPrint(a, "public func {s}_gen(): Int64 {{ 1 }}", .{request.root.name})
        else
            try a.dupe(u8, if (self.emit_class)
                "public class Base {\n    public func generated(): Int64 { 1 }\n}"
            else
                "public func stubbed(): Int64 { 1 }");
        const calls = try a.alloc(macro_mod.CallOutcome, 1);
        calls[0] = .{
            .name = request.root.name,
            .range = request.root.range,
            .status = if (failed) .failed else .expanded,
            .reason = if (failed) "stub failure" else null,
        };
        const diagnostics = try a.alloc(macro_mod.MacroDiagnostic, if (self.diagnostic == null) 0 else 1);
        if (self.diagnostic) |diagnostic| diagnostics[0] = diagnostic;
        const product_tokens = try a.dupe(macro_mod.ProductTokenOrigin, self.product_tokens);
        return .{
            .product_text = text,
            .product_events = &.{},
            .product_tokens = product_tokens,
            .calls = calls,
            .diagnostics = diagnostics,
        };
    }

    fn expand(ptr: *anyopaque, db: *Database, request: macro_mod.Request) macro_mod.Error!macro_mod.Product {
        _ = db;
        const self: *StubMacroProvider = @ptrCast(@alignCast(ptr));
        _ = self.arena.reset(.retain_capacity);
        self.calls += 1;
        return self.productFor(self.arena.allocator(), request);
    }

    /// 批量入口：只重置一次 arena，按请求顺序把产物填满 `out`。
    fn expandMany(ptr: *anyopaque, db: *Database, requests: []const macro_mod.Request, out: []macro_mod.Product) macro_mod.Error!void {
        _ = db;
        const self: *StubMacroProvider = @ptrCast(@alignCast(ptr));
        std.debug.assert(out.len == requests.len);
        self.batch_calls += 1;
        if (self.batch_error) |err| return err;
        _ = self.arena.reset(.retain_capacity);
        self.calls += requests.len;
        const a = self.arena.allocator();
        for (requests, out) |request, *slot| slot.* = try self.productFor(a, request);
    }

    /// 两种虚表各一份常量：带批量入口与只带逐根入口。
    ///
    /// 按运行时条件构造的匿名结构体字面量会被分配在栈上，返回它的指针会在 `provider()`
    /// 返回后悬空，因此两种形态都声明为容器级常量。
    const vtable_with_batch: macro_mod.Provider.VTable = .{ .expand = expand, .expand_many = expandMany };
    const vtable_expand_only: macro_mod.Provider.VTable = .{ .expand = expand };

    fn provider(self: *StubMacroProvider) macro_mod.Provider {
        return .{
            .ptr = self,
            .vtable = if (self.supports_batch) &vtable_with_batch else &vtable_expand_only,
        };
    }
};

test "有提供方时生成合成源并登记展开记录" {
    const gpa = std.testing.allocator;
    var provider_arena = std.heap.ArenaAllocator.init(gpa);
    defer provider_arena.deinit();
    var stub = StubMacroProvider{ .arena = &provider_arena };

    var db = try Database.init(gpa, .{ .macro = stub.provider() });
    defer db.deinit();

    _ = try db.addWorkspaceFile(
        "/macros/m.cj",
        "macro package demo.macros\n\npublic macro Derive(input: Tokens): Tokens {\n    input\n}\n",
        .{},
    );
    const caller = try db.addWorkspaceFile(
        "/app/a.cj",
        "package app\n\nimport demo.macros.*\n\n@Derive\npublic class Base {}\n",
        .{},
    );

    try db.ensureExpansions(caller);
    const fs = db.file_states.get(caller) orelse return error.InvalidFileId;
    try std.testing.expect(fs.expanded_version != null);
    try std.testing.expectEqual(@as(usize, 1), stub.calls);

    var synthetic: ?common.FileId = null;
    var it = db.source.iterator();
    while (it.next()) |entry| {
        const origin = db.source.expansionOrigin(entry.id) orelse continue;
        if (common.FileId.eql(origin.file, caller)) synthetic = entry.id;
    }
    const sid = synthetic orelse return error.MissingSynthetic;
    const text = try db.source.content(sid);
    try std.testing.expect(std.mem.indexOf(u8, text, "stubbed") != null);

    var records: usize = 0;
    for (fs.expansions) |slot| {
        const record = slot orelse continue;
        records += 1;
        try std.testing.expect(common.FileId.eql(record.product_file, sid));
        try std.testing.expectEqual(@as(usize, 1), record.substitutions.len);
    }
    try std.testing.expectEqual(@as(usize, 1), records);

    // 幂等：文本未变时只更新版本，不重新提交展开。
    try db.ensureExpansions(caller);
    try std.testing.expectEqual(@as(usize, 1), stub.calls);
}

test "宏体诊断的 1 基行列区间换算成调用点字节区间" {
    const gpa = std.testing.allocator;
    const caller_src = "package app\n\nimport demo.macros.*\n\n@Derive\npublic class Base {}\n";

    var provider_arena = std.heap.ArenaAllocator.init(gpa);
    defer provider_arena.deinit();
    var stub = StubMacroProvider{
        .arena = &provider_arena,
        .diagnostic = .{
            .severity = .warning,
            .file_id = 1,
            // `Derive` 在第 5 行第 2 列开始，到第 8 列结束（1 基）。
            .begin = .{ .line = 5, .column = 2 },
            .end = .{ .line = 5, .column = 8 },
            .message = "宏体诊断",
            .hint = "提示",
        },
    };

    var db = try Database.init(gpa, .{ .macro = stub.provider() });
    defer db.deinit();

    _ = try db.addWorkspaceFile(
        "/macros/m.cj",
        "macro package demo.macros\n\npublic macro Derive(input: Tokens): Tokens {\n    input\n}\n",
        .{},
    );
    const caller = try db.addWorkspaceFile("/app/a.cj", caller_src, .{});

    try db.ensureExpansions(caller);

    const expected_start: u32 = @intCast(std.mem.indexOf(u8, caller_src, "Derive").?);
    const fs = db.file_states.get(caller) orelse return error.InvalidFileId;
    var found = false;
    for (fs.expansions) |slot| {
        const record = slot orelse continue;
        for (record.diagnostics) |d| {
            if (!std.mem.eql(u8, d.message, "宏体诊断（提示）")) continue;
            found = true;
            try std.testing.expectEqual(common.Severity.warning, d.severity);
            try std.testing.expectEqual(expected_start, d.range.start);
            try std.testing.expectEqual(expected_start + "Derive".len, d.range.end);
        }
    }
    try std.testing.expect(found);
}

test "宏体诊断位置无法换算时返回内部错误" {
    const gpa = std.testing.allocator;
    var provider_arena = std.heap.ArenaAllocator.init(gpa);
    defer provider_arena.deinit();
    var stub = StubMacroProvider{
        .arena = &provider_arena,
        .diagnostic = .{
            .severity = .err,
            // 行列从 1 起；0 行说明两侧对坐标的理解不一致。
            .begin = .{ .line = 0, .column = 0 },
            .end = .{ .line = 0, .column = 0 },
            .message = "越界诊断",
        },
    };

    var db = try Database.init(gpa, .{ .macro = stub.provider() });
    defer db.deinit();

    _ = try db.addWorkspaceFile(
        "/macros/m.cj",
        "macro package demo.macros\n\npublic macro Derive(input: Tokens): Tokens {\n    input\n}\n",
        .{},
    );
    // 展开由写路径推进，坐标不一致的错误从 `addWorkspaceFile` 向上返回。
    try std.testing.expectError(error.InvalidPosition, db.addWorkspaceFile(
        "/app/b.cj",
        "package app\n\nimport demo.macros.*\n\n@Derive\npublic class Base {}\n",
        .{},
    ));
}

test "合成源中的 @When 报告 error 且保留声明" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const caller = try db.addWorkspaceFile(
        "/expansion/when.cj",
        "package exp\n\npublic class Kept {}\n",
        .{},
    );
    const product_src =
        \\@When[os == "Windows"]
        \\public class Dropped {}
        \\
        \\public class Added {}
    ;
    const synthetic = try db.source.addExpansion(product_src, .{
        .file = caller,
        .call_range = .{ .start = 0, .end = 1 },
        .macro_name = "exp.M",
        .expansion_id = 0,
    }, .{});
    _ = try db.createFileState(synthetic);

    // 合成源按展开记录的 `product_items` 整体替换登记；手工给出覆盖全部产物项的记录。
    const caller_fs = db.file_states.get(caller) orelse return error.InvalidFileId;
    caller_fs.expanded_version = (db.source.get(caller) orelse return error.InvalidFileId).version;
    const rec_arena = caller_fs.expansion_arena.allocator();
    const lowered_syn = try db.lower(synthetic);
    const product_items = try rec_arena.alloc(common.ItemId, lowered_syn.hir_file.items.len);
    for (product_items, 0..) |*slot, index| slot.* = common.ItemId.fromIndex(@intCast(index));
    const record = try rec_arena.create(ExpansionRecord);
    record.* = .{
        .caller = caller,
        .caller_item = common.ItemId.fromIndex(0),
        .product_file = synthetic,
        .substitutions = &.{},
        .product_items = product_items,
        .diagnostics = &.{},
    };
    try db.expansion_index.put(gpa, synthetic, record);
    const slots = try rec_arena.alloc(?*const ExpansionRecord, 1);
    slots[0] = record;
    caller_fs.expansions = slots;

    const pkg = try db.packageOfFile(caller);
    const ps = try db.packageState(pkg);
    try std.testing.expectEqual(@as(usize, 1), ps.lookupTop(try db.strings.intern("Kept")).len);
    try std.testing.expectEqual(@as(usize, 1), ps.lookupTop(try db.strings.intern("Added")).len);
    // 产物里的 `@When` 不删除声明：编译器只报 `conditional_compilation_unexpected_after_macro`
    // （`src/Macro/MacroExpansion.cpp:116-128`），条件不参与过滤。
    try std.testing.expectEqual(@as(usize, 1), ps.lookupTop(try db.strings.intern("Dropped")).len);

    const rd = try db.resolve(synthetic);
    var when_errors: usize = 0;
    for (rd.diagnostics) |d| {
        if (!std.mem.eql(u8, d.message, "宏展开产物中的 @When 不会被求值")) continue;
        try std.testing.expectEqual(common.Severity.err, d.severity);
        when_errors += 1;
    }
    try std.testing.expectEqual(@as(usize, 1), when_errors);
}

test "展开记录诊断并入文件诊断，合成源不提供符号定位" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const caller = try db.addWorkspaceFile(
        "/expansion/diag.cj",
        "package exp\n\npublic class Base {}\n",
        .{},
    );

    // 写入一条展开记录：宏体诊断的位置已在调用点坐标系。先标记展开已完成，避免重新展开覆盖手工记录。
    const fs = db.file_states.get(caller) orelse return error.InvalidFileId;
    fs.expanded_version = (db.source.get(caller) orelse return error.InvalidFileId).version;
    const a = fs.expansion_arena.allocator();
    const record = try a.create(ExpansionRecord);
    record.* = .{
        .caller = caller,
        .caller_item = common.ItemId.fromIndex(0),
        .product_file = caller,
        .substitutions = &.{},
        .product_items = &.{},
        .diagnostics = try a.dupe(common.Diagnostic, &.{.{
            .file = caller,
            .range = .{ .start = 0, .end = 5 },
            .severity = .err,
            .source = .name_res,
            .message = "宏体报告的问题",
        }}),
    };
    const expansions = try a.alloc(?*const ExpansionRecord, 1);
    expansions[0] = record;
    fs.expansions = expansions;

    const diags = try db.allDiagnostics(gpa, caller);
    defer gpa.free(diags);
    var found = false;
    for (diags) |d| {
        if (std.mem.eql(u8, d.message, "宏体报告的问题")) found = true;
    }
    try std.testing.expect(found);

    // 合成源不提供符号定位。
    const synthetic = try db.source.addExpansion("public class Extra {}\n", .{
        .file = caller,
        .call_range = .{ .start = 0, .end = 1 },
        .macro_name = "exp.M",
        .expansion_id = 0,
    }, .{});
    _ = try db.createFileState(synthetic);
    try std.testing.expect(try db.symbolAt(synthetic, 0) == null);
}

test "合成源诊断映射回调用点区间并保留 related" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const caller = try db.addWorkspaceFile(
        "/expansion/syn.cj",
        "package exp\n\npublic class Kept {}\n",
        .{},
    );
    const product_src = "public class Broken { let }";
    const synthetic = try db.source.addExpansion(product_src, .{
        .file = caller,
        .call_range = .{ .start = 10, .end = 20 },
        .macro_name = "exp.M",
        .expansion_id = 0,
    }, .{});
    _ = try db.createFileState(synthetic);

    const fs = db.file_states.get(caller) orelse return error.InvalidFileId;
    fs.expanded_version = (db.source.get(caller) orelse return error.InvalidFileId).version;
    const a = fs.expansion_arena.allocator();
    const lowered_syn = try db.lower(synthetic);
    const product_items = try a.alloc(common.ItemId, lowered_syn.hir_file.items.len);
    for (product_items, 0..) |*slot, index| slot.* = common.ItemId.fromIndex(@intCast(index));
    const substitutions = try a.dupe(expansion_mod.Substitution, &.{.{
        .call_range = .{ .start = 10, .end = 20 },
        .product_range = .{ .start = 0, .end = @intCast(product_src.len) },
        .status = .expanded,
    }});
    const record = try a.create(ExpansionRecord);
    record.* = .{
        .caller = caller,
        .caller_item = common.ItemId.fromIndex(0),
        .product_file = synthetic,
        .substitutions = substitutions,
        .product_items = product_items,
        .diagnostics = &.{},
    };
    try db.expansion_index.put(gpa, synthetic, record);
    const slots = try a.alloc(?*const ExpansionRecord, 1);
    slots[0] = record;
    fs.expansions = slots;

    const diags = try db.allDiagnostics(gpa, caller);
    defer gpa.free(diags);
    var found = false;
    for (diags) |diag| {
        if (std.mem.indexOf(u8, diag.message, "宏 exp.M 的产物") == null) continue;
        try std.testing.expect(common.FileId.eql(diag.file, caller));
        try std.testing.expectEqual(@as(u32, 10), diag.range.start);
        try std.testing.expectEqual(@as(u32, 20), diag.range.end);
        try std.testing.expectEqual(@as(usize, 1), diag.related.len);
        const related_file = diag.related[0].file orelse return error.MissingRelatedFile;
        try std.testing.expect(common.FileId.eql(related_file, synthetic));
        found = true;
    }
    try std.testing.expect(found);
}

test "连续两次 allDiagnostics 不向展开内存池追加且消息一致" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const caller = try db.addWorkspaceFile(
        "/expansion/stable.cj",
        "package exp\n\npublic class Kept {}\n",
        .{},
    );
    const product_src = "public class Broken { let }";
    const synthetic = try db.source.addExpansion(product_src, .{
        .file = caller,
        .call_range = .{ .start = 10, .end = 20 },
        .macro_name = "exp.M",
        .expansion_id = 0,
    }, .{});
    _ = try db.createFileState(synthetic);

    const fs = db.file_states.get(caller) orelse return error.InvalidFileId;
    fs.expanded_version = (db.source.get(caller) orelse return error.InvalidFileId).version;
    const a = fs.expansion_arena.allocator();
    const lowered_syn = try db.lower(synthetic);
    const product_items = try a.alloc(common.ItemId, lowered_syn.hir_file.items.len);
    for (product_items, 0..) |*slot, index| slot.* = common.ItemId.fromIndex(@intCast(index));
    const substitutions = try a.dupe(expansion_mod.Substitution, &.{.{
        .call_range = .{ .start = 10, .end = 20 },
        .product_range = .{ .start = 0, .end = @intCast(product_src.len) },
        .status = .expanded,
    }});
    const record = try a.create(ExpansionRecord);
    record.* = .{
        .caller = caller,
        .caller_item = common.ItemId.fromIndex(0),
        .product_file = synthetic,
        .substitutions = substitutions,
        .product_items = product_items,
        .diagnostics = &.{},
    };
    try db.expansion_index.put(gpa, synthetic, record);
    const slots = try a.alloc(?*const ExpansionRecord, 1);
    slots[0] = record;
    fs.expansions = slots;

    // 第一次查询：合成源诊断要真的出现，否则本测试覆盖不到重映射路径。
    const first = try db.allDiagnostics(gpa, caller);
    defer gpa.free(first);
    var first_messages: std.ArrayListUnmanaged([]const u8) = .empty;
    defer {
        for (first_messages.items) |message| gpa.free(message);
        first_messages.deinit(gpa);
    }
    var remapped = false;
    for (first) |diag| {
        try first_messages.append(gpa, try gpa.dupe(u8, diag.message));
        if (std.mem.indexOf(u8, diag.message, "宏 exp.M 的产物") != null) remapped = true;
    }
    try std.testing.expect(remapped);
    const capacity_after_first = fs.expansion_arena.queryCapacity();

    // 第二次查询：诊断文本已迁到 `diag_arena`，展开内存池不得再增长。
    const second = try db.allDiagnostics(gpa, caller);
    defer gpa.free(second);
    try std.testing.expectEqual(capacity_after_first, fs.expansion_arena.queryCapacity());
    try std.testing.expectEqual(first_messages.items.len, second.len);
    for (second, first_messages.items) |diag, message| {
        try std.testing.expectEqualStrings(message, diag.message);
    }
}

test "包路径拼成宏包全名" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const org = try db.strings.intern("myorg");
    const first = try db.strings.intern("a");
    const second = try db.strings.intern("b");
    const pkg = try db.pkg_interner.internPackage(org, &.{ first, second });

    const name = try db.packageFullName(gpa, pkg);
    defer gpa.free(name);
    try std.testing.expectEqualStrings("myorg::a.b", name);
}

test "无 org 的包路径只有点号分隔段" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const first = try db.strings.intern("std");
    const second = try db.strings.intern("core");
    const pkg = try db.pkg_interner.internPackage(null, &.{ first, second });

    const name = try db.packageFullName(gpa, pkg);
    defer gpa.free(name);
    try std.testing.expectEqualStrings("std.core", name);
}

/// 调用点文件的合成源（预期至多一个）。
fn syntheticOf(db: *Database, caller: common.FileId) ?common.FileId {
    var it = db.source.iterator();
    while (it.next()) |entry| {
        const origin = db.source.expansionOrigin(entry.id) orelse continue;
        if (common.FileId.eql(origin.file, caller)) return entry.id;
    }
    return null;
}

/// 指定调用点文件名下的合成源个数。
fn syntheticCount(db: *Database, caller: common.FileId) usize {
    var count: usize = 0;
    var it = db.source.iterator();
    while (it.next()) |entry| {
        const origin = db.source.expansionOrigin(entry.id) orelse continue;
        if (common.FileId.eql(origin.file, caller)) count += 1;
    }
    return count;
}

/// 测试用宏包源码：声明 `Derive` 与 `Other` 两个单形参宏。
const test_macro_pkg_src =
    "macro package demo.macros\n\n" ++
    "public macro Derive(input: Tokens): Tokens {\n    input\n}\n\n" ++
    "public macro Other(input: Tokens): Tokens {\n    input\n}\n";

test "增量：非宏项的函数体编辑不重建合成源，宏输入变化重建，删除调用后移除" {
    const gpa = std.testing.allocator;
    var provider_arena = std.heap.ArenaAllocator.init(gpa);
    defer provider_arena.deinit();
    var stub = StubMacroProvider{ .arena = &provider_arena, .echo_name = true };

    var db = try Database.init(gpa, .{ .macro = stub.provider() });
    defer db.deinit();

    _ = try db.addWorkspaceFile(
        "/macros/m.cj",
        "macro package demo.macros\n\npublic macro Derive(input: Tokens): Tokens {\n    input\n}\n\npublic macro Other(input: Tokens): Tokens {\n    input\n}\n",
        .{},
    );
    const caller_src =
        "package app\n\nimport demo.macros.*\n\n@Derive\npublic class Kept {}\n\npublic func plain(): Int64 { 1 }\n";
    const caller = try db.addWorkspaceFile("/app/j4.cj", caller_src, .{});

    try db.ensureExpansions(caller);
    const first = syntheticOf(&db, caller) orelse return error.MissingSynthetic;

    // 1. 只改非宏项的函体：合成文本不变，复用同一 FileId。
    const body_at = std.mem.indexOf(u8, try db.fileContent(caller), "{ 1 }").? + 2;
    try db.updateFile(caller, &.{.{
        .range = .{ .start = @intCast(body_at), .end = @intCast(body_at + 1) },
        .new_text = "2",
    }});
    {
        const diags = try db.allDiagnostics(gpa, caller);
        gpa.free(diags);
    }
    const reused = syntheticOf(&db, caller) orelse return error.MissingSynthetic;
    try std.testing.expect(common.FileId.eql(first, reused));

    // 2. 改宏调用（换成另一个宏）：产物文本变化 → 重建合成源，旧源移除。
    const call_at = std.mem.indexOf(u8, try db.fileContent(caller), "@Derive").?;
    try db.updateFile(caller, &.{.{
        .range = .{ .start = @intCast(call_at), .end = @intCast(call_at + "@Derive".len) },
        .new_text = "@Other",
    }});
    {
        const diags = try db.allDiagnostics(gpa, caller);
        gpa.free(diags);
    }
    const rebuilt = syntheticOf(&db, caller) orelse return error.MissingSynthetic;
    try std.testing.expect(!common.FileId.eql(first, rebuilt));
    try std.testing.expect(db.source.get(first) == null);

    // 3. 删除宏调用：没有根调用 → 合成源消失。
    const call_at_2 = std.mem.indexOf(u8, try db.fileContent(caller), "@Other\n").?;
    try db.updateFile(caller, &.{.{
        .range = .{ .start = @intCast(call_at_2), .end = @intCast(call_at_2 + "@Other".len + 1) },
        .new_text = "",
    }});
    {
        const diags = try db.allDiagnostics(gpa, caller);
        gpa.free(diags);
    }
    try std.testing.expect(syntheticOf(&db, caller) == null);
}

test "同包两个文件各自展开，只查包状态时两个产物都在" {
    const gpa = std.testing.allocator;
    var provider_arena = std.heap.ArenaAllocator.init(gpa);
    defer provider_arena.deinit();
    var stub = StubMacroProvider{ .arena = &provider_arena, .echo_name = true };

    var db = try Database.init(gpa, .{ .macro = stub.provider() });
    defer db.deinit();

    _ = try db.addWorkspaceFile("/macros/m.cj", test_macro_pkg_src, .{});
    const qa = try db.addWorkspaceFile(
        "/app/qa.cj",
        "package app\n\nimport demo.macros.*\n\n@Derive\npublic class A {}\n",
        .{},
    );
    _ = try db.addWorkspaceFile("/app/qb.cj", "package app\n\nimport demo.macros.*\n\n@Other\npublic class B {}\n", .{});

    // 只查询包状态：写路径已为两个文件各自完成展开，包级失效不得删掉同包其它文件的产物。
    const ps = try db.packageState(try db.packageOfFile(qa));
    try std.testing.expectEqual(@as(usize, 1), ps.lookupTop(try db.strings.intern("DeriveGen")).len);
    try std.testing.expectEqual(@as(usize, 1), ps.lookupTop(try db.strings.intern("OtherGen")).len);

    // 两个调用点各自保有一个合成源，没有哪个被包级失效连带删掉。
    var synthetics: usize = 0;
    var it = db.source.iterator();
    while (it.next()) |entry| {
        if (db.source.expansionOrigin(entry.id) != null) synthetics += 1;
    }
    try std.testing.expectEqual(@as(usize, 2), synthetics);

    // 包级失效不重跑展开：每个文件只提交过一次 provider，产物靠 `expanded_version` 保留。
    try std.testing.expectEqual(@as(usize, 2), stub.calls);
}

test "读路径不推进展开：resolve/typeCheckItem/allDiagnostics 不改变产物" {
    const gpa = std.testing.allocator;
    var provider_arena = std.heap.ArenaAllocator.init(gpa);
    defer provider_arena.deinit();
    var stub = StubMacroProvider{ .arena = &provider_arena, .echo_name = true };

    var db = try Database.init(gpa, .{ .macro = stub.provider() });
    defer db.deinit();

    _ = try db.addWorkspaceFile("/macros/m.cj", test_macro_pkg_src, .{});
    const caller = try db.addWorkspaceFile(
        "/app/stable.cj",
        "package app\n\nimport demo.macros.*\n\n@Derive\npublic class A {}\n\npublic func plain(): Int64 { 1 }\n",
        .{},
    );

    const fs = db.file_states.get(caller) orelse return error.InvalidFileId;
    const version = fs.expanded_version orelse return error.MissingExpansion;
    try std.testing.expectEqual(@as(usize, 1), syntheticCount(&db, caller));
    const calls_before = stub.calls;

    for (0..3) |_| {
        _ = try db.resolve(caller);
        _ = try db.typeCheckItem(.{ .file = caller, .item = common.ItemId.fromIndex(0) });
        const diags = try db.allDiagnostics(gpa, caller);
        gpa.free(diags);
    }

    try std.testing.expectEqual(version, db.file_states.get(caller).?.expanded_version.?);
    try std.testing.expectEqual(@as(usize, 1), syntheticCount(&db, caller));
    try std.testing.expectEqual(calls_before, stub.calls);
}

test "产物残留宏调用报错且不再递归展开" {
    const gpa = std.testing.allocator;
    var provider_arena = std.heap.ArenaAllocator.init(gpa);
    defer provider_arena.deinit();
    var stub = StubMacroProvider{ .arena = &provider_arena, .product_override = "public class Base {\n    public func productOnly(): Int64 { 1 }\n}\n@Inner(x)" };

    var db = try Database.init(gpa, .{ .macro = stub.provider() });
    defer db.deinit();

    _ = try db.addWorkspaceFile("/macros/m.cj", test_macro_pkg_src, .{});
    const caller = try db.addWorkspaceFile(
        "/app/residual.cj",
        "package app\n\nimport demo.macros.*\n\n@Derive\npublic class Base {}\n",
        .{},
    );

    // 产物里的宏调用只报错、不再生成第二层合成源。
    try std.testing.expectEqual(@as(usize, 1), stub.calls);
    try std.testing.expectEqual(@as(usize, 1), syntheticCount(&db, caller));
    const synthetic = syntheticOf(&db, caller) orelse return error.MissingSynthetic;
    const product = try db.fileContent(synthetic);
    try std.testing.expect(std.mem.indexOf(u8, product, "@Inner(x)") != null);
    const caller_len: u32 = @intCast((try db.fileContent(caller)).len);

    const fs = db.file_states.get(caller) orelse return error.InvalidFileId;
    var found = false;
    for (fs.expansions) |slot| {
        const record = slot orelse continue;
        for (record.diagnostics) |d| {
            if (!std.mem.eql(u8, d.message, "宏展开产物中不允许出现宏调用")) continue;
            try std.testing.expectEqual(common.Severity.err, d.severity);
            try std.testing.expect(common.FileId.eql(d.file, caller));
            try std.testing.expect(d.range.end <= caller_len and d.range.start <= d.range.end);
            found = true;
        }
    }
    try std.testing.expect(found);

    // 编译器放弃替换：调用点声明保留，产物声明（含 productOnly 成员）不登记。
    const ps = try db.packageState(try db.packageOfFile(caller));
    const entries = ps.lookupTop(try db.strings.intern("Base"));
    try std.testing.expectEqual(@as(usize, 1), entries.len);
    const base = try db.getDef(entries[0].def);
    const base_origin = base.origin orelse return error.MissingOrigin;
    try std.testing.expect(base_origin == .top_item);
    try std.testing.expect(common.FileId.eql(base_origin.top_item.file, caller));
    for (base.members) |member| {
        const member_entry = ps.getDef(member.idx) orelse continue;
        try std.testing.expect(!std.mem.eql(u8, db.strings.get(member_entry.name), "productOnly"));
    }
}

test "非注解敏感产物残留诊断在快速路径缓存命中时保持" {
    const gpa = std.testing.allocator;
    var provider_arena = std.heap.ArenaAllocator.init(gpa);
    defer provider_arena.deinit();
    var stub = StubMacroProvider{ .arena = &provider_arena, .product_override = "public class Base {}\n@Inner(x)" };

    var db = try Database.init(gpa, .{ .macro = stub.provider() });
    defer db.deinit();

    _ = try db.addWorkspaceFile("/macros/m.cj", test_macro_pkg_src, .{});
    const caller_src =
        "package app\n\nimport demo.macros.*\n\n@Derive\npublic class Base {}\n\npublic func plain(): Int64 { 1 }\n";
    const caller = try db.addWorkspaceFile("/app/residual_cached.cj", caller_src, .{});
    const first = syntheticOf(&db, caller) orelse return error.MissingSynthetic;
    {
        const fs = db.file_states.get(caller) orelse return error.InvalidFileId;
        const record = fs.expansions[0] orelse return error.MissingRecord;
        try std.testing.expect(!record.annotation_sensitive);
        try std.testing.expect(!record.replaces);
        try std.testing.expectEqual(@as(usize, 1), record.product_calls.len);
        try std.testing.expectEqual(@as(usize, 1), record.diagnostics.len);
    }

    // 只改普通函数体：声明指纹不变，展开缓存走快速路径；不应重新 lowering 产物或丢失残留诊断。
    const body_at = std.mem.indexOf(u8, try db.fileContent(caller), "{ 1 }").? + 2;
    try db.updateFile(caller, &.{.{
        .range = .{ .start = @intCast(body_at), .end = @intCast(body_at + 1) },
        .new_text = "2",
    }});
    const reused = syntheticOf(&db, caller) orelse return error.MissingSynthetic;
    try std.testing.expect(common.FileId.eql(first, reused));
    const fs_after = db.file_states.get(caller) orelse return error.InvalidFileId;
    const record_after = fs_after.expansions[0] orelse return error.MissingRecord;
    try std.testing.expect(!record_after.annotation_sensitive);
    try std.testing.expect(!record_after.replaces);
    try std.testing.expectEqual(@as(usize, 1), record_after.diagnostics.len);
}

test "同一项内部分根失败时成功产物仍然登记且输入成员保留" {
    const gpa = std.testing.allocator;
    var provider_arena = std.heap.ArenaAllocator.init(gpa);
    defer provider_arena.deinit();
    var stub = StubMacroProvider{ .arena = &provider_arena, .fail_names = &.{"B"} };

    var db = try Database.init(gpa, .{ .macro = stub.provider() });
    defer db.deinit();

    _ = try db.addWorkspaceFile(
        "/macros/m.cj",
        "macro package demo.macros\n\npublic macro A(input: Tokens): Tokens {\n    input\n}\n\npublic macro B(input: Tokens): Tokens {\n    input\n}\n",
        .{},
    );
    const caller = try db.addWorkspaceFile(
        "/app/partial.cj",
        "package app\n\nimport demo.macros.*\n\nclass C {\n    @A func a(): Unit {}\n    @B func b(): Unit {}\n}\n",
        .{},
    );

    const ps = try db.packageState(try db.packageOfFile(caller));
    const entries = ps.lookupTop(try db.strings.intern("C"));
    try std.testing.expectEqual(@as(usize, 1), entries.len);
    const class_c = try db.getDef(entries[0].def);

    var has_stubbed = false;
    var has_b = false;
    for (class_c.members) |member| {
        const entry = ps.getDef(member.idx) orelse continue;
        const name = db.strings.get(entry.name);
        if (std.mem.eql(u8, name, "stubbed")) has_stubbed = true;
        if (std.mem.eql(u8, name, "b")) has_b = true;
    }
    try std.testing.expect(has_stubbed);
    try std.testing.expect(has_b);

    // 失败的兄弟根不是「产物残留宏调用」，只应有它自己的展开失败诊断。
    const diags = try db.allDiagnostics(gpa, caller);
    defer gpa.free(diags);
    var residual = false;
    var failure = false;
    for (diags) |d| {
        if (std.mem.eql(u8, d.message, "宏展开产物中不允许出现宏调用")) residual = true;
        if (std.mem.indexOf(u8, d.message, "宏展开失败") != null) failure = true;
    }
    try std.testing.expect(!residual);
    try std.testing.expect(failure);
}

test "对合成源调用 removeFile 后展开索引清理且调用点展开重建" {
    const gpa = std.testing.allocator;
    var provider_arena = std.heap.ArenaAllocator.init(gpa);
    defer provider_arena.deinit();
    var stub = StubMacroProvider{ .arena = &provider_arena };

    var db = try Database.init(gpa, .{ .macro = stub.provider() });
    defer db.deinit();

    _ = try db.addWorkspaceFile("/macros/m.cj", test_macro_pkg_src, .{});
    const caller = try db.addWorkspaceFile(
        "/app/remove_syn.cj",
        "package app\n\nimport demo.macros.*\n\n@Derive\npublic class Base {}\n",
        .{},
    );
    const synthetic = syntheticOf(&db, caller) orelse return error.MissingSynthetic;
    try std.testing.expect(db.expansion_index.get(synthetic) != null);

    try db.removeFile(synthetic);
    try std.testing.expect(db.expansion_index.get(synthetic) == null);
    try std.testing.expect(db.file_states.get(synthetic) == null);
    try std.testing.expect(db.source.get(synthetic) == null);

    // 合成源与展开记录是同一不变量：删除后由写路径立即重建调用点的展开，
    // `expanded_version` 不留在作废状态，读路径不会报 `ExpansionNotPrepared`。
    const fs = db.file_states.get(caller) orelse return error.InvalidFileId;
    try std.testing.expect(fs.expanded_version != null);
    try std.testing.expectEqual(@as(usize, 1), syntheticCount(&db, caller));

    const diags = try db.allDiagnostics(gpa, caller);
    gpa.free(diags);
    var index_it = db.expansion_index.keyIterator();
    while (index_it.next()) |sid| try std.testing.expect(!common.FileId.eql(sid.*, synthetic));
}

test "调用点是 .cj.d 头文件时产物声明标记为头文件声明" {
    const gpa = std.testing.allocator;
    var provider_arena = std.heap.ArenaAllocator.init(gpa);
    defer provider_arena.deinit();
    var stub = StubMacroProvider{ .arena = &provider_arena };

    var db = try Database.init(gpa, .{ .macro = stub.provider() });
    defer db.deinit();

    _ = try db.addWorkspaceFile("/macros/m.cj", test_macro_pkg_src, .{});
    const caller = try db.addExternalFile(
        "/app/base.cj.d",
        "package app\n\nimport demo.macros.*\n\n@Derive\npublic class Base {}\n",
        .{ .typ = .Header },
    );

    const ps = try db.packageState(try db.packageOfFile(caller));
    const stubbed = ps.lookupTop(try db.strings.intern("stubbed"));
    try std.testing.expectEqual(@as(usize, 1), stubbed.len);
    try std.testing.expect((try db.getDef(stubbed[0].def)).is_header_decl);

    // 合成源自身也复制了调用点的文件附加信息。
    const synthetic = syntheticOf(&db, caller) orelse return error.MissingSynthetic;
    const synthetic_file = db.source.get(synthetic) orelse return error.InvalidFileId;
    try std.testing.expectEqual(common.FileType.Header, synthetic_file.extra.typ);
}

test "gcTypes 重建基础类型后写路径重建展开" {
    const gpa = std.testing.allocator;
    var provider_arena = std.heap.ArenaAllocator.init(gpa);
    defer provider_arena.deinit();
    var stub = StubMacroProvider{ .arena = &provider_arena, .echo_name = true };

    var db = try Database.init(gpa, .{ .macro = stub.provider() });
    defer db.deinit();

    _ = try db.addWorkspaceFile("/macros/m.cj", test_macro_pkg_src, .{});
    const caller = try db.addWorkspaceFile(
        "/app/gc.cj",
        "package app\n\nimport demo.macros.*\n\n@Derive\npublic class A {}\n",
        .{},
    );
    const first = syntheticOf(&db, caller) orelse return error.MissingSynthetic;

    try db.gcTypes();

    // 旧合成源已随之销毁，写路径已用新产物重建：
    // `expanded_version` 重新就绪，新合成源存在，包状态可正常构建。
    try std.testing.expect(db.source.get(first) == null);
    try std.testing.expect(db.file_states.get(caller).?.expanded_version != null);
    try std.testing.expectEqual(@as(usize, 1), syntheticCount(&db, caller));
    const ps = try db.packageState(try db.packageOfFile(caller));
    try std.testing.expectEqual(@as(usize, 1), ps.lookupTop(try db.strings.intern("DeriveGen")).len);
}

/// 用内置注册表解析外部启用表文本，返回总表；列表非法或校验失败时终止测试。
fn expectFeatureSet(text: []const u8) !common.features.FeatureSet {
    return common.features.resolveListOrError(text) catch error.UnexpectedFeatureOutcome;
}

test "启用 hw/effect:1.0 时含代数效应语法的源码解析无诊断，默认表下有诊断" {
    const gpa = std.testing.allocator;
    const src = "func f(): Unit { perform Ask(1) }\n";

    var effect_db = try Database.init(gpa, .{ .features = try expectFeatureSet("hw/effect:1.0") });
    defer effect_db.deinit();
    const effect_fid = try effect_db.addWorkspaceFile("/app/effect.cj", src, .{});
    _ = try effect_db.parse(effect_fid);
    try std.testing.expectEqual(@as(usize, 0), effect_db.file_states.get(effect_fid).?.parse_diagnostics.len);

    var default_db = try Database.init(gpa, .{});
    defer default_db.deinit();
    const default_fid = try default_db.addWorkspaceFile("/app/effect.cj", src, .{});
    _ = try default_db.parse(default_fid);
    try std.testing.expect(default_db.file_states.get(default_fid).?.parse_diagnostics.len > 0);
}

test "启用 hw/effect:1.0 时字符串插值的二次词法分析沿用同一张表" {
    const gpa = std.testing.allocator;
    const src =
        \\func f() {
        \\    let s = "${perform Cmd()}"
        \\}
        \\
    ;

    var effect_db = try Database.init(gpa, .{ .features = try expectFeatureSet("hw/effect:1.0") });
    defer effect_db.deinit();
    const effect_fid = try effect_db.addWorkspaceFile("/app/interp.cj", src, .{});
    _ = try effect_db.parse(effect_fid);
    try std.testing.expectEqual(@as(usize, 0), effect_db.file_states.get(effect_fid).?.parse_diagnostics.len);

    var default_db = try Database.init(gpa, .{});
    defer default_db.deinit();
    const default_fid = try default_db.addWorkspaceFile("/app/interp.cj", src, .{});
    _ = try default_db.parse(default_fid);
    try std.testing.expect(default_db.file_states.get(default_fid).?.parse_diagnostics.len > 0);
}

test "Database 部分表由总表派生并按部分过滤 Meta 与单部分 feature" {
    const gpa = std.testing.allocator;

    var default_db = try Database.init(gpa, .{});
    defer default_db.deinit();
    try std.testing.expectEqual(common.features.Part.lexer, default_db.lexer_features.part);
    try std.testing.expectEqual(common.features.Part.parser, default_db.parser_features.part);
    try std.testing.expectEqual(common.features.Part.sema, default_db.sema_features.part);
    try std.testing.expect(default_db.lexer_features.contains(.rune_literal));
    try std.testing.expect(!default_db.lexer_features.contains(.effect_1_0));
    // 新增 feature 默认全部禁用。
    try std.testing.expect(!default_db.sema_features.contains(.opencj_global_embed_api));
    try std.testing.expect(!default_db.sema_features.contains(.cjmp_java_1_0));
    try std.testing.expect(!default_db.sema_features.contains(.cjmp_objc_1_0));

    var effect_db = try Database.init(gpa, .{ .features = try expectFeatureSet("hw/effect:1.0") });
    defer effect_db.deinit();
    try std.testing.expectEqual(common.features.Part.lexer, effect_db.lexer_features.part);
    try std.testing.expectEqual(common.features.Part.parser, effect_db.parser_features.part);
    // 外部总表完全替代默认表：effect 启用时 rune 不再生效，Meta 与单部分 feature 按部分过滤。
    try std.testing.expect(effect_db.lexer_features.contains(.effect_1_0));
    try std.testing.expect(!effect_db.lexer_features.contains(.rune_literal));
    try std.testing.expect(effect_db.parser_features.contains(.effect_1_0));
    try std.testing.expect(!effect_db.parser_features.contains(.rune_literal));
    try std.testing.expect(!effect_db.parser_features.contains(.release_1_2));
    // hw/effect:1.0 不声明影响 sema。
    try std.testing.expect(!effect_db.sema_features.contains(.effect_1_0));

    var cjmp_db = try Database.init(gpa, .{ .features = try expectFeatureSet("cjmp/java:1.0") });
    defer cjmp_db.deinit();
    // cjmp/java:1.0 声明影响 parser 与 sema，不进入 lexer 部分表。
    try std.testing.expect(!cjmp_db.lexer_features.contains(.cjmp_java_1_0));
    try std.testing.expect(cjmp_db.parser_features.contains(.cjmp_java_1_0));
    try std.testing.expect(cjmp_db.sema_features.contains(.cjmp_java_1_0));
    try std.testing.expect(!cjmp_db.sema_features.contains(.cjmp_objc_1_0));
    try std.testing.expect(cjmp_db.feature_set.contains(.cjmp_java_1_0));
}

test "cjmp/java:1.0 同时影响内置注解识别与 Annotation.builtin 填充" {
    const gpa = std.testing.allocator;
    const src =
        \\@Java[Pack: "p"]
        \\class A {}
        \\
    ;

    var java_db = try Database.init(gpa, .{ .features = try expectFeatureSet("cjmp/java:1.0") });
    defer java_db.deinit();
    const java_fid = try java_db.addWorkspaceFile("/app/java.cj", src, .{});
    const java_lowered = try java_db.lower(java_fid);
    try std.testing.expectEqual(@as(usize, 0), java_lowered.diagnostics.len);
    const java_anno = java_lowered.hir_file.items[0].class.annotations[0];
    try std.testing.expectEqual(common.annotation.BuiltinAnnotation.java, java_anno.builtin.?);

    var default_db = try Database.init(gpa, .{});
    defer default_db.deinit();
    const default_fid = try default_db.addWorkspaceFile("/app/java.cj", src, .{});
    const default_lowered = try default_db.lower(default_fid);
    // 默认总表下 @Java 不是内置注解，退化为声明位置宏调用，不产生注解节点。
    try std.testing.expectEqual(std.meta.Tag(common.HirItem).macro_expand, std.meta.activeTag(default_lowered.hir_file.items[0]));
}

test "RawArray 默认限于 std.core，启用 opencj/global_embed_api 后全局可见" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const core_pkg = db.types.known.std_core_pkg orelse return error.TestUnexpectedResult;
    try std.testing.expect(db.isStdCorePackage(core_pkg));
    try std.testing.expect(db.rawArrayVisible(core_pkg));

    const src = "func f(): Unit {}\n";
    const fid = try db.addWorkspaceFile("/rawarray/visibility.cj", src, .{});
    const other_pkg = try db.packageOfFile(fid);
    try std.testing.expect(!db.isStdCorePackage(other_pkg));
    try std.testing.expect(!db.rawArrayVisible(other_pkg));

    var embed_db = try Database.init(gpa, .{ .features = try expectFeatureSet("opencj/global_embed_api") });
    defer embed_db.deinit();
    const embed_fid = try embed_db.addWorkspaceFile("/rawarray/visibility.cj", src, .{});
    const embed_pkg = try embed_db.packageOfFile(embed_fid);
    try std.testing.expect(embed_db.rawArrayVisible(embed_pkg));
}

/// 返回内置目录保留包身份 `$builtin` 对应的 `PackageId`。
fn builtinCatalogPackage(db: *Database) PlatformError!PackageId {
    const s_builtin = try db.strings.intern(builtin_catalog_mod.package_segment);
    return try db.pkg_interner.internPackage(null, &.{s_builtin});
}

test "Database.init 安装内置目录：固定 DefId、元数据与 KnownDefs 句柄" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const builtin_pkg = try builtinCatalogPackage(&db);
    const state = db.packages.get(builtin_pkg) orelse return error.TestUnexpectedResult;
    try std.testing.expect(state.is_preloaded);
    try std.testing.expect(!state.is_bootstrap);
    try std.testing.expectEqual(@as(u32, 1), state.generation);
    try std.testing.expectEqual(ids.Visibility.public, state.pkg_vis);
    try std.testing.expectEqual(@as(usize, 0), state.files.len);
    try std.testing.expectEqual(@as(usize, 5), state.defs.len);

    const expectations = [_]struct {
        name: []const u8,
        kind: pkg_state_mod.BuiltinType,
        handle: ?DefId,
        type_params: usize,
        has_ctype: bool,
    }{
        .{ .name = "RawArray", .kind = .raw_array, .handle = db.types.known.raw_array_type, .type_params = 1, .has_ctype = false },
        .{ .name = "VArray", .kind = .varray, .handle = db.types.known.varray_type, .type_params = 1, .has_ctype = false },
        .{ .name = "CPointer", .kind = .cpointer, .handle = db.types.known.cpointer_type, .type_params = 1, .has_ctype = true },
        .{ .name = "CString", .kind = .cstring, .handle = db.types.known.cstring_type, .type_params = 0, .has_ctype = true },
        .{ .name = "CFunc", .kind = .cfunc, .handle = db.types.known.cfunc_type, .type_params = 1, .has_ctype = true },
    };
    for (expectations, 0..) |exp, i| {
        const def = exp.handle orelse return error.TestUnexpectedResult;
        try std.testing.expectEqual(builtin_pkg, def.pkg);
        try std.testing.expectEqual(@as(u32, 1), def.pkg_gen);
        try std.testing.expectEqual(@as(u32, @intCast(i)), def.idx);

        const entry = try db.getDef(def);
        try std.testing.expectEqual(ids.SymbolKind.builtin_type, entry.kind);
        try std.testing.expectEqual(exp.kind, entry.builtin.?);
        try std.testing.expect(entry.origin == null);
        try std.testing.expect(entry.source_file == null);
        try std.testing.expect(entry.is_header_decl);
        try std.testing.expectEqual(ids.Visibility.public, entry.declared_vis);
        try std.testing.expectEqual(ids.Visibility.public, entry.effective_vis);
        try std.testing.expectEqualStrings(exp.name, db.strings.get(entry.name));
        try std.testing.expect(entry.doc != null);
        try std.testing.expectEqual(exp.type_params, entry.type_param_names.len);
        // 内置目录只登记类型声明；构造判定在 `typeck/checker.zig`。
        try std.testing.expectEqual(@as(usize, 0), entry.members.len);

        // 顶层导出条目与声明同名同可见性
        const exports = state.lookupTop(entry.name);
        try std.testing.expectEqual(@as(usize, 1), exports.len);
        try std.testing.expect(DefId.eql(def, exports[0].def));
        try std.testing.expectEqual(ids.Visibility.public, exports[0].vis);
        try std.testing.expect(!exports[0].is_reexport);

        // 名义类型头部：类型形参归属该声明，C 互操作类型额外声明 `CType` 父类型
        const nh = try db.nominalHeaderOf(def);
        try std.testing.expect(DefId.eql(def, nh.def));
        try std.testing.expectEqual(exp.type_params, nh.type_params.len);
        if (exp.type_params > 0) {
            try std.testing.expectEqual(@as(u16, 0), nh.type_params[0].index);
            const param_owner = switch (nh.type_params[0].owner) {
                .def => |owner_def| owner_def,
                .local => return error.TestUnexpectedResult,
            };
            try std.testing.expect(DefId.eql(def, param_owner));
        }
        if (db.types.known.ctype_iface) |ctype_def| {
            try std.testing.expectEqual(if (exp.has_ctype) @as(usize, 1) else @as(usize, 0), nh.supertypes.len);
            if (exp.has_ctype) {
                try std.testing.expectEqual(ctype_def, db.types.get(nh.supertypes[0]).nominal.def);
            }
        } else {
            try std.testing.expectEqual(@as(usize, 0), nh.supertypes.len);
        }
    }
}

test "内置目录安装幂等且 gcTypes 后 DefId 与世代号保持不变" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const builtin_pkg = try builtinCatalogPackage(&db);
    const installed = try builtin_catalog_mod.install(&db);
    const installed_again = try builtin_catalog_mod.install(&db);
    try std.testing.expectEqual(installed, installed_again);
    try std.testing.expectEqual(installed, db.packages.get(builtin_pkg).?);

    const before = [_]DefId{
        db.types.known.raw_array_type.?,
        db.types.known.varray_type.?,
        db.types.known.cpointer_type.?,
        db.types.known.cstring_type.?,
        db.types.known.cfunc_type.?,
    };

    try db.gcTypes();

    const rebuilt = db.packages.get(builtin_pkg) orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(u32, 1), rebuilt.generation);
    try std.testing.expectEqual(@as(usize, 5), rebuilt.defs.len);
    const after = [_]DefId{
        db.types.known.raw_array_type.?,
        db.types.known.varray_type.?,
        db.types.known.cpointer_type.?,
        db.types.known.cstring_type.?,
        db.types.known.cfunc_type.?,
    };
    for (before, after) |old, new| {
        try std.testing.expect(DefId.eql(old, new));
        const entry = try db.getDef(new);
        try std.testing.expectEqual(ids.SymbolKind.builtin_type, entry.kind);
    }
    const after_reinstall: *const PackageState = try builtin_catalog_mod.install(&db);
    try std.testing.expectEqual(@as(*const PackageState, rebuilt), after_reinstall);
}

test "源码 std.core 替换引导包后内置目录与句柄保持不变" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const builtin_pkg = try builtinCatalogPackage(&db);
    const before_raw_array = db.types.known.raw_array_type.?;
    const before_cpointer = db.types.known.cpointer_type.?;

    const src =
        \\package std.core
        \\
        \\public interface Any {}
        \\
        \\public open class Object <: Any {}
    ;
    const f = try db.addWorkspaceFile("/std/core/core.cj", src, .{});
    const core_pkg = try db.packageOfFile(f);
    const core_state = try db.packageState(core_pkg);
    try std.testing.expect(!core_state.is_bootstrap);

    const builtin_state = db.packages.get(builtin_pkg) orelse return error.TestUnexpectedResult;
    try std.testing.expect(builtin_state.is_preloaded);
    try std.testing.expectEqual(@as(u32, 1), builtin_state.generation);
    try std.testing.expectEqual(@as(usize, 5), builtin_state.defs.len);
    try std.testing.expect(DefId.eql(before_raw_array, db.types.known.raw_array_type.?));
    try std.testing.expect(DefId.eql(before_cpointer, db.types.known.cpointer_type.?));
    try std.testing.expectEqual(@as(u32, 1), db.types.known.raw_array_type.?.pkg_gen);
    // 源码 `std.core` 替换后，内置类型的 `CType` 父类型必须重新指向新包中的声明。
    if (db.types.known.ctype_iface) |ctype_def| {
        const nh = try db.nominalHeaderOf(before_cpointer);
        try std.testing.expectEqual(@as(usize, 1), nh.supertypes.len);
        try std.testing.expectEqual(ctype_def, db.types.get(nh.supertypes[0]).nominal.def);
    }
}

test "包状态重建后校正旧世代宏定义句柄" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();
    const def = try db.addWorkspaceFile(
        "/macros/deprecated_macro.cj",
        "macro package x\n\n@Deprecated[\"DONTUSE\", since: \"1990\", strict: false]\npublic macro Macro(input: Tokens): Tokens {\n    input\n}\n",
        .{},
    );
    const caller = try db.addWorkspaceFile("/app/deprecated_usage.cj", "import x.Macro\n\n@Macro\nfunc foo() {}\n", .{});
    const def_pkg = try db.packageOfFile(def);
    const caller_pkg = try db.packageOfFile(caller);
    const fs = db.file_states.get(caller) orelse return error.InvalidFileId;
    try std.testing.expectEqual(@as(usize, 1), fs.macro_calls.len);
    const old_def = switch (fs.macro_calls[0].result) {
        .found => |found| found,
        else => return error.TestUnexpectedResult,
    };
    const old_entry = try db.getDef(old_def);
    try std.testing.expectEqual(ids.SymbolKind.macro_, old_entry.kind);
    try std.testing.expect(old_entry.annotation.deprecated != null);

    // 模拟工具层在全部源码登记后重建包状态：宏调用解析表保留旧世代 DefId。
    try db.invalidatePackageDecls(def_pkg);
    try db.invalidatePackageDecls(caller_pkg);
    _ = try db.packageState(def_pkg);
    try std.testing.expectError(error.InvalidDefId, db.getDef(old_def));
    const refreshed = (try db.refreshMacroDefId(old_def, "Macro")) orelse return error.MissingRefreshedDef;
    try std.testing.expect(!DefId.eql(old_def, refreshed));
    try std.testing.expectEqual(ids.SymbolKind.macro_, (try db.getDef(refreshed)).kind);
}

test "宏定义声明顺序变化后 refreshMacroDefId 按名字重定位新下标" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const original =
        "macro package reorder\n\n" ++
        "public macro A(input: Tokens): Tokens {\n    input\n}\n\n" ++
        "public macro B(input: Tokens): Tokens {\n    input\n}\n";
    const def = try db.addWorkspaceFile("/macros/reorder.cj", original, .{});
    const caller = try db.addWorkspaceFile("/app/reorder_usage.cj", "import reorder.B\n\n@B\nfunc f() {}\n", .{});
    const def_pkg = try db.packageOfFile(def);
    _ = try db.packageState(def_pkg);
    const fs = db.file_states.get(caller) orelse return error.InvalidFileId;
    try std.testing.expectEqual(@as(usize, 1), fs.macro_calls.len);
    const old_def = switch (fs.macro_calls[0].result) {
        .found => |found| found,
        else => return error.TestUnexpectedResult,
    };
    const old_entry = try db.getDef(old_def);
    try std.testing.expectEqualStrings("B", db.strings.get(old_entry.name));

    // 交换 A、B 声明顺序：B 的下标变化，旧下标位置已被同名检查排除的另一个宏占据。
    const reordered =
        "macro package reorder\n\n" ++
        "public macro B(input: Tokens): Tokens {\n    input\n}\n\n" ++
        "public macro A(input: Tokens): Tokens {\n    input\n}\n";
    try db.updateFile(def, &.{.{
        .range = .{ .start = 0, .end = @intCast(original.len) },
        .new_text = reordered,
    }});
    _ = try db.packageState(def_pkg);
    try std.testing.expectError(error.InvalidDefId, db.getDef(old_def));

    const relocated = (try db.refreshMacroDefId(old_def, "B")) orelse return error.MissingRelocatedDef;
    const relocated_entry = try db.getDef(relocated);
    try std.testing.expectEqual(ids.SymbolKind.macro_, relocated_entry.kind);
    try std.testing.expectEqualStrings("B", db.strings.get(relocated_entry.name));
    try std.testing.expect(relocated.idx != old_def.idx);
    // 名字不匹配时返回 null，不把旧下标位置上的其它宏声明误认为目标。
    try std.testing.expect((try db.refreshMacroDefId(old_def, "MissingMacro")) == null);
}

test "同包新增或移除 @Annotation 类后残留诊断与 replaces 随缓存失效更新" {
    const gpa = std.testing.allocator;
    var provider_arena = std.heap.ArenaAllocator.init(gpa);
    defer provider_arena.deinit();
    // 产物含单段无括号宏调用 `@A`：`A` 是自定义注解类时不是残留，移除后变为残留。
    var stub = StubMacroProvider{
        .arena = &provider_arena,
        .product_override = "@A\npublic class Derived {}",
    };
    var db = try Database.init(gpa, .{ .macro = stub.provider() });
    defer db.deinit();

    _ = try db.addWorkspaceFile(
        "/macros/m.cj",
        "macro package demo.macros\n\npublic macro Derive(input: Tokens): Tokens {\n    input\n}\n",
        .{},
    );
    const base_src = "package app\n\nimport demo.macros.*\n\n@Derive\npublic class Base {}\n";
    const anno_section = "\n@Annotation\npublic class A {}\n";
    const caller = try db.addWorkspaceFile("/app/anno_cache.cj", base_src ++ anno_section, .{});

    const Expect = struct {
        /// 检查当前展开记录的替换标志与残留诊断。
        fn check(db_in: *Database, caller_in: common.FileId, replaces: bool, diag_count: usize) !void {
            const fs = db_in.file_states.get(caller_in) orelse return error.InvalidFileId;
            const record = fs.expansions[0] orelse return error.MissingRecord;
            try std.testing.expectEqual(replaces, record.replaces);
            try std.testing.expectEqual(diag_count, record.diagnostics.len);
            if (diag_count > 0) {
                try std.testing.expectEqualStrings("宏展开产物中不允许出现宏调用", record.diagnostics[0].message);
            }
            try std.testing.expect(record.annotation_sensitive);
        }
    };
    const fs0 = db.file_states.get(caller) orelse return error.InvalidFileId;
    try std.testing.expect(fs0.expansions[0].?.annotation_names_fingerprint != 0);
    try Expect.check(&db, caller, true, 0);

    // 移除自定义注解类：`@A` 变为残留宏调用，缓存不得误命中旧记录。
    try db.updateFile(caller, &.{.{
        .range = .{ .start = @intCast(base_src.len), .end = @intCast(base_src.len + anno_section.len) },
        .new_text = "",
    }});
    try Expect.check(&db, caller, false, 1);

    // 重新加入自定义注解类：残留诊断消失，替换标志恢复为 true。
    try db.updateFile(caller, &.{.{
        .range = .{ .start = @intCast(base_src.len), .end = @intCast(base_src.len) },
        .new_text = anno_section,
    }});
    try Expect.check(&db, caller, true, 0);
}

test "产物 token 映射只接受无来源或调用点文件标识的 token" {
    const gpa = std.testing.allocator;
    const macro_src = "macro package demo.macros\n\npublic macro Derive(input: Tokens): Tokens {\n    input\n}\n";
    const caller_src = "package app\n\nimport demo.macros.*\n\n@Derive\npublic class Base {}\n";
    const base_start: u32 = @intCast(std.mem.indexOf(u8, caller_src, "public class Base") orelse return error.TestUnexpectedResult);
    const token_base = base_start + "public class ".len;
    const cases = [_]struct { file_id: u32, expect_mapped: bool }{
        // 同文件 token（调用点文件 index = 1）与 file_id = 0 正常映射；其它文件 token 忽略。
        .{ .file_id = 1, .expect_mapped = true },
        .{ .file_id = 0, .expect_mapped = true },
        .{ .file_id = 999, .expect_mapped = false },
    };
    for (cases) |case| {
        var provider_arena = std.heap.ArenaAllocator.init(gpa);
        defer provider_arena.deinit();
        const tokens = [_]macro_mod.ProductTokenOrigin{.{
            .product_range = .{ .start = 13, .end = 17 },
            .tag = .identifier,
            .line = 6,
            .column = 14,
            .file_id = case.file_id,
        }};
        var stub = StubMacroProvider{
            .arena = &provider_arena,
            .product_override = "public class Base {}",
            .product_tokens = &tokens,
        };
        var db = try Database.init(gpa, .{ .macro = stub.provider() });
        defer db.deinit();
        _ = try db.addWorkspaceFile("/macros/m.cj", macro_src, .{});
        const caller = try db.addWorkspaceFile("/app/token_origin.cj", caller_src, .{});
        try std.testing.expectEqual(@as(u32, 1), caller.index);
        const fs = db.file_states.get(caller) orelse return error.InvalidFileId;
        const record = fs.expansions[0] orelse return error.MissingRecord;
        const origins = record.substitutions[0].token_origins;
        if (case.expect_mapped) {
            try std.testing.expectEqual(@as(usize, 1), origins.len);
            try std.testing.expectEqual(token_base, origins[0].origin_range.start);
            try std.testing.expectEqual(token_base + "Base".len, origins[0].origin_range.end);
        } else {
            try std.testing.expectEqual(@as(usize, 0), origins.len);
        }
    }
}
