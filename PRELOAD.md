# 预编译包符号表索引

## 一、生成器

### 1.1 产物边界

预编译索引文件只承载包级符号表，不承载 CST、HIR、函数体、语句、表达式或源码文本。文件内容与 `PackageState` 的声明层一一对应：

- 包元信息：包完整路径、`pkg_vis`、`is_macro_pkg`、直接依赖包路径。
- 声明对象：`DefEntry` 全部字段（来源路径与来源文件固定为空）。
- 名义类型头：`NominalHeader` 的继承、泛型约束、`is_c_type`。
- 类型别名头：`TypeAliasHeader` 的泛型形参与展开目标。
- 可调用头：`CallableHeaderSig` 的形参、类型形参、`where` 约束、返回类型与构造器标志。
- 属性与变量类型表：`prop_types`、`explicit_var_types`。
- 导出表：`top_exports` 的全部 `ExportEntry`（含重导出）。
- 枚举构造器表：`enum_ctors`。
- 扩展表：`ExtendEntry` 全部字段。
- 文档注释：`DefEntry.doc`、`NominalHeader.doc`、`TypeAliasHeader.doc`、`ExtendEntry.doc`。

`DefEntry.flags.has_body` 是声明属性，不表示文件里保存了函数体；生成器原样保留该位。`DefEntry.origin`、`DefEntry.source_file`、`PackageState.files`、`PackageState.file_defs`、`PackageState.imported_enum_ctors`、`PackageState.diagnostics` 不进入文件，加载时固定为空。

一个文件承载 `1..N` 个包。推荐一个文件一个包；多包文件用于把强耦合的包集（例如同一版本的 `std.core` 与 `std.collection`）打成单文件，减少宿主分发的文件数。文件之间的唯一身份是包完整路径，同一包不得由两个文件提供。

兼容性判定只使用三项：`format_version`、`total_size`、`content_hash`。`cjc` 版本、目标三元组、`feature` 总表、`@When` 配置、`DatabaseConfig` 的其它字段都不参与兼容性判定。`@When` 在生成期求值，只有活跃声明进入文件；消费方的 `when`、`features`、`target` 只影响工作区源码，不重新求值索引内容。

`labels` 是宿主使用的键值表，加载器只校验边界，不解释键名与值。生成器只写入调用方通过 `--label` 显式给出的键值；编译器版本、目标平台与 feature 列表不进入文件，也不作为标签的固定内容。标签不参与加载决策。

### 1.2 字节序与读取原语

所有整数为 little-endian，宽度显式给出，不使用 `@sizeOf`、`@offsetOf` 或结构体内存布局直接读写。加载器与生成器共用 `analysis/src/preload/Format.zig` 中的游标：

```zig
/// 预编译索引格式常量、段标识、错误集合与显式宽度读写游标。
pub const Format = struct {
    pub const magic = [8]u8{ 'C', 'J', 'P', 'L', 'D', '1', 0, 0 };
    pub const format_version: u16 = 1;
    pub const header_size: u16 = 56;
    pub const max_packages: u16 = 0xFFFF;
    pub const max_bundle_bytes: u32 = 0xFFFFFFFF;
    pub const flags_little_endian: u32 = 1;

    /// 固定文件头。
    pub const Header = struct {
        flags: u32,
        total_size: u32,
        content_hash: [32]u8,
    };

    /// 段标识；未知值在完成边界校验后忽略。
    pub const SectionId = enum(u16) {
        strings = 0x0001,
        package_paths = 0x0002,
        packages = 0x0003,
        defs = 0x0004,
        nominal_headers = 0x0005,
        type_alias_headers = 0x0006,
        callable_headers = 0x0007,
        prop_types = 0x0008,
        explicit_var_types = 0x0009,
        type_pool = 0x000A,
        type_pool_offsets = 0x000B,
        top_exports = 0x000C,
        enum_ctors = 0x000D,
        extends = 0x000E,
        direct_deps = 0x000F,
        external_refs = 0x0010,
        labels = 0x0011,
    };

    /// 预编译索引格式错误集合；`PlatformError` 直接并入本集合。
    pub const Error = error{
        InvalidMagic,
        UnsupportedFormatVersion,
        TruncatedBundle,
        InvalidHeader,
        InvalidTotalSize,
        ChecksumMismatch,
        InvalidSectionTable,
        DuplicateSection,
        SectionOutOfBounds,
        MissingSection,
        InvalidStringId,
        InvalidPackagePath,
        DuplicatePackageInBundle,
        DuplicatePackageProvider,
        PackageAlreadyLoaded,
        PackageCycle,
        UnknownPackage,
        UnknownSymbol,
        MissingDependency,
        InvalidDefRecord,
        InvalidTypeRecord,
        TypeDependencyOrder,
        InvalidSymbolPath,
        InvalidAnnotationRecord,
        InvalidLabelRecord,
        InvalidPackageState,
        ViewUnavailable,
    };

    /// 需要分配器的格式操作统一使用本联合。
    pub const Result = Error || std.mem.Allocator.Error;

    /// 只读字节游标；所有读取先校验剩余长度。
    pub const Cursor = struct {
        bytes: []const u8,
        at: usize = 0,

        /// 读取 1 字节。
        pub fn readU8(self: *Cursor) Error!u8,
        /// 读取 2 字节 little-endian。
        pub fn readU16(self: *Cursor) Error!u16,
        /// 读取 4 字节 little-endian。
        pub fn readU32(self: *Cursor) Error!u32,
        /// 读取 8 字节 little-endian。
        pub fn readU64(self: *Cursor) Error!u64,
        /// 读取 `n` 字节切片，返回借用自 `bytes` 的只读视图。
        pub fn take(self: *Cursor, n: usize) Error![]const u8,
        /// 跳过 `n` 字节。
        pub fn skip(self: *Cursor, n: usize) Error!void,
    };

    /// 只写字节缓冲；生成器用它拼装段负载。
    pub const Writer = struct {
        alloc: std.mem.Allocator,
        bytes: std.ArrayListUnmanaged(u8) = .empty,

        /// 追加 1 字节。
        pub fn writeU8(self: *Writer, value: u8) !void,
        /// 追加 2 字节 little-endian。
        pub fn writeU16(self: *Writer, value: u16) !void,
        /// 追加 4 字节 little-endian。
        pub fn writeU32(self: *Writer, value: u32) !void,
        /// 追加 8 字节 little-endian。
        pub fn writeU64(self: *Writer, value: u64) !void,
        /// 追加原始字节。
        pub fn append(self: *Writer, value: []const u8) !void,
        /// 释放缓冲。
        pub fn deinit(self: *Writer) void,
    };

    /// 已编码的段负载；`bytes` 借用自调用方，`assemble` 只读。
    pub const EncodedSection = struct {
        id: SectionId,
        bytes: []const u8,
    };

    /// 组装完整文件：写文件头、段表，按 `bytes[header_size..total_size]` 计算 SHA-256。
    /// 返回字节由 `alloc` 分配，调用方负责释放。`sections` 的 `id` 必须唯一且升序。
    pub fn assemble(
        alloc: std.mem.Allocator,
        sections: []const EncodedSection,
    ) Result![]u8;
};
```

`Format.Error` 并入 `analysis/src/db/FileState.zig` 的 `PlatformError`：

```zig
const preload_format = @import("../preload/Format.zig");

pub const PlatformError =
    common.source.Error ||
    frontend.lexer.Lexer.Error ||
    preload_format.Error ||
    error{
        InvalidPackageId,
        InvalidDefId,
        InvalidScopeId,
        InvalidItemId,
        ExpansionNotPrepared,
        TypeCheckNotConverging,
    };
```

`Format.zig` 只依赖 `std`，不导入 `common`、`ids.zig` 或 `Database`，避免 `FileState -> Format -> Database -> FileState` 的导入环。

### 1.3 文件头

固定 56 字节：

| 位置 | 宽度 | 字段 | 取值 |
|---:|---:|---|---|
| 0 | 8 | `magic` | `CJPLD1\0\0` |
| 8 | 2 | `format_version` | 当前为 `1` |
| 10 | 2 | `header_size` | 固定 `56` |
| 12 | 4 | `flags` | bit0 置位表示 little-endian，其余位必须为 0 |
| 16 | 4 | `total_size` | 文件有效字节数，包含文件头 |
| 20 | 4 | 保留 | 生成器写 0；加载器不读取该字段（它在 `content_hash` 计算范围之外） |
| 24 | 32 | `content_hash` | SHA-256(`bytes[header_size..total_size]`) |

加载规则：

- `bytes.len >= 56`，否则 `TruncatedBundle`。
- `magic` 逐字节相等，否则 `InvalidMagic`。
- `format_version == 1`，否则 `UnsupportedFormatVersion`。不做旧版本兼容或降级。
- `header_size == 56`，否则 `InvalidHeader`。
- `flags & ~1 == 0`，否则 `InvalidHeader`。
- `total_size >= header_size + 4` 且 `total_size <= bytes.len`，否则 `InvalidTotalSize`。`bytes[total_size..]` 为尾部填充，加载器不读取、不参与哈希。
- 加载器以 4 字节小端 `u32` 读取 `total_size`（`Bundle.total_size` 为 `u32`），无需额外收窄；`bytes.len < total_size` 时返回 `InvalidTotalSize`。
- 对 `bytes[header_size..total_size]` 计算 SHA-256，与 `content_hash` 逐字节比较，否则 `ChecksumMismatch`。

头部字段不参与 `content_hash`；它们由上述结构校验逐项验证。

### 1.4 段表

`body` 从 `header_size` 开始：

| 位置 | 宽度 | 字段 |
|---:|---:|---|
| 0 | 4 | `section_count` |
| 4 | 20 × `section_count` | 段条目数组 |

段条目：

| 位置 | 宽度 | 字段 |
|---:|---:|---|
| 0 | 2 | `id` |
| 2 | 2 | `flags`，必须为 0 |
| 4 | 8 | `offset`，从文件起点计的绝对位置 |
| 12 | 8 | `size` |

校验：

- `section_count <= (total_size - header_size - 4) / 20`，否则 `InvalidSectionTable`。
- 每个 `offset >= header_size + 4 + section_count * 20`，`offset + size <= total_size`，加法不得溢出，否则 `SectionOutOfBounds`。
- 同 `id` 不得出现两次，否则 `DuplicateSection`。
- 段区间两两不重叠，否则 `InvalidSectionTable`。
- 未知 `id` 在完成边界校验后忽略，保留前向扩展空间。
- 除 `labels` 外，1.4.1 列出的全部段必须存在，否则 `MissingSection`。

#### 1.4.1 段标识

| id | 名称 | 必需 |
|---:|---|---|
| `0x0001` | `strings` | 是 |
| `0x0002` | `package_paths` | 是 |
| `0x0003` | `packages` | 是 |
| `0x0004` | `defs` | 是 |
| `0x0005` | `nominal_headers` | 是 |
| `0x0006` | `type_alias_headers` | 是 |
| `0x0007` | `callable_headers` | 是 |
| `0x0008` | `prop_types` | 是 |
| `0x0009` | `explicit_var_types` | 是 |
| `0x000A` | `type_pool` | 是 |
| `0x000B` | `type_pool_offsets` | 是 |
| `0x000C` | `top_exports` | 是 |
| `0x000D` | `enum_ctors` | 是 |
| `0x000E` | `extends` | 是 |
| `0x000F` | `direct_deps` | 是 |
| `0x0010` | `external_refs` | 是 |
| `0x0011` | `labels` | 否 |

空集合仍写出段，段负载只含计数字段 `0`。

### 1.5 字符串表

`strings` 段：

| 位置 | 宽度 | 字段 |
|---:|---:|---|
| 0 | 4 | `count` |
| 4 | 8 × `count` | `entries[count]` |
| 4 + 8 × `count` | 变长 | `blob` |

条目：

| 位置 | 宽度 | 字段 |
|---:|---:|---|
| 0 | 4 | `offset`，相对 `blob` 起点 |
| 4 | 4 | `len` |

规则：

- 字符串 id 为条目下标，`0xFFFFFFFF` 保留为 `null`，因此 `count <= 0xFFFFFFFE`。
- `offset + len <= blob.len`，否则 `InvalidStringId`。
- 字符串不要求 NUL 结尾，允许空串（`len == 0`，`offset` 可等于 `blob.len`）。
- 生成器按字节字典序排序去重后分配 id；同一文本只出现一次。
- 加载器在反序列化包时按需对引用到的字符串调用 `StringInterner.internStatic`，切片直接借用文件字节，不复制。

### 1.6 包路径与包表

`package_paths` 段：

| 位置 | 宽度 | 字段 |
|---:|---:|---|
| 0 | 4 | `count` |
| 4 | 变长 | `paths[count]` |

单个路径：

| 宽度 | 字段 |
|---:|---|
| 4 | `org_string_id`，`0xFFFFFFFF` 表示无组织名 |
| 2 | `segment_count`，必须 `>= 1` |
| 2 | `reserved`，必须为 0 |
| 4 × `segment_count` | `segment_string_ids` |

包路径 id 为 `paths` 下标。包完整路径由 `(org, segments)` 唯一确定，与 `PackageInterner` 的驻留键一致。

`packages` 段：

| 位置 | 宽度 | 字段 |
|---:|---:|---|
| 0 | 4 | `count`，必须 `>= 1` |
| 4 | 变长 | `packages[count]` |

单个包记录：

| 宽度 | 字段 |
|---:|---|
| 4 | `path_index` |
| 4 | `def_start`，本包首个 `DefEntry` 在 `defs` 段中的全局下标 |
| 4 | `def_count` |
| 1 | `pkg_vis`，`Visibility` 的 backing 整数 |
| 1 | `is_macro_pkg`，取值 0 或 1 |
| 2 | `reserved`，必须为 0 |

规则：

- 包 ordinal 为 `packages` 下标，`defs` 段按包 ordinal 升序连续排列：第 `i` 个包的局部声明下标 `idx` 对应全局下标 `def_start + idx`。
- `packages.count <= 0xFFFF`，每个名称组 `entry_count <= 0xFFFF`，每个 `enum_ctors` 组 `def_count <= 0xFFFF`，每个外部路径 `ordinal <= 0xFFFF`；生成器超过上限时失败。
- `def_start + def_count <= defs.count`，否则 `InvalidDefRecord`。
- 同一文件内包路径不得重复，否则 `DuplicatePackageInBundle`。
- 包路径 `$builtin` 不得出现在文件中，否则 `InvalidPackagePath`；内置目录由 `builtin/Catalog.zig` 安装。

### 1.7 声明表

`defs` 段：

| 位置 | 宽度 | 字段 |
|---:|---:|---|
| 0 | 4 | `count`，等于全部包 `def_count` 之和 |
| 4 | 变长 | `defs[count]` |

单条声明：

| 宽度 | 字段 |
|---:|---|
| 1 | `kind`，`SymbolKind` 的 backing 整数 |
| 1 | `declared_vis` |
| 1 | `effective_vis` |
| 1 | `macro_params` |
| 2 | `flags`，`DefFlags` 的 `u16` backing 整数 |
| 2 | `type_param_count` |
| 4 | `name_string_id` |
| 4 | `owner_local_idx`，`0xFFFFFFFF` 表示无宿主 |
| 4 | `doc_string_id`，`0xFFFFFFFF` 表示无文档 |
| 4 | `member_count` |
| 4 × `type_param_count` | `type_param_string_ids` |
| 4 × `member_count` | `member_local_idxs` |
| 1 | `meta_flags`：bit0 `is_intrinsic`、bit1 `is_fast_native`、bit2 `is_frozen`、bit3 `is_const_safe`、bit4 `is_annotation_class` |
| 1 | `calling_conv`，`CallingConvention` backing 整数 |
| 1 | `overflow`，`OverflowStrategy` backing 整数 |
| 1 | `has_deprecated`，取值 0 或 1 |
| 2 | `annotation_targets` |
| 2 | `attr_count` |
| 变长 | 若 `has_deprecated != 0`：`u32 message_string_id`、`u32 since_string_id`、`u8 strict` |
| 4 × `attr_count` | `attr_string_ids` |

声明下标：`defs` 段是文件级表，全局下标从 `0` 递增，按包 ordinal 分段连续。`defs` 记录的 `owner_local_idx` 与 `member_local_idxs`、`nominal_headers`、`type_alias_headers`、`callable_headers`、`prop_types`、`explicit_var_types` 的 `def_local_idx` 与全部 `type_params.owner_local_idx`（包括类型池 `type_param`）都使用文件级全局下标；`DefRef` tag 0/1 的 `local_def_idx`、`enum_ctors.def_local_idxs`、`extends.def_local_idx`、`member_ifaces.member_local_idx` 使用所属包的包内下标。加载器用 `Bundle.defPackageOfIndex` 将全局下标映射到 `(包 ordinal, 包内下标)`，映射失败或不属于当前包时返回 `InvalidDefRecord`。`type_params.owner_local_idx` 可以是当前包内任意声明：类型形参属于声明自身，构造器与主构造器的签名可以沿用宿主类型（如 `class C<T>` 的 `init` 形参）的类型形参。

加载规则：

- `kind` 必须能转换为 `SymbolKind`，且不得为 `builtin_type`。
- `declared_vis`、`effective_vis` 必须能转换为 `Visibility`。
- `flags` 是 `DefFlags` 的 `u16` backing 整数，共 15 个布尔位（bit0..bit14，bit14 为 `is_entry_main`）与 1 个 `_pad` 位（bit15）；加载器只检查 `_pad` 位为 0（掩码由 `DefFlags` 位布局在 `comptime` 推导），bit0..bit14 全部按 `@bitCast` 写入 `DefFlags`，`is_entry_main` 随文件格式保留。
- `owner_local_idx` 必须是文件内同包声明的全局下标且不等于自身，否则 `InvalidDefRecord`。
- `member_local_idxs` 每项必须是文件内同包声明的全局下标，不得等于自身，不得重复，否则 `InvalidDefRecord`。
- `type_param_count` 与对应 `DefEntry.type_param_names.len` 一致；`macro_params` 原样写入。
- `has_deprecated != 0` 时，`message_string_id` 与 `since_string_id` 使用 `0xFFFFFFFF` 表示未给出。
- `origin`、`source_file`、`is_header_decl`、`builtin` 不由文件提供：加载器写 `null`、`null`、`true`、`null`。
- 生成器遇到 `DefEntry.builtin != null` 的包直接拒绝；内置类型不属于预编译包。

### 1.8 名义类型头

`nominal_headers` 段：

| 位置 | 宽度 | 字段 |
|---:|---:|---|
| 0 | 4 | `count` |
| 4 | 变长 | `headers[count]` |

单条：

| 宽度 | 字段 |
|---:|---|
| 4 | `def_local_idx` |
| 4 | `type_param_count` |
| 4 | `supertype_count` |
| 4 | `where_count` |
| 1 | `is_c_type`，取值 0 或 1 |
| 3 | `reserved`，必须为 0 |
| 8 × `type_param_count` | `type_params`，每项 `u32 owner_local_idx`、`u16 index`、`u16 reserved` |
| 4 × `supertype_count` | `supertype_type_idxs`，`type_pool` 下标 |
| 变长 | `where_bounds[where_count]`，每项 `u32 subject_type_idx`、`u32 upper_count`、`u32 upper_type_idxs[upper_count]` |

`doc` 不单独存储，加载器写 `nh.doc = defs[def_local_idx].doc`。`def_local_idx` 必须指向 `class_`、`struct_`、`enum_`、`interface_` 之一，否则 `InvalidDefRecord`。

### 1.9 类型别名头

`type_alias_headers` 段：

| 位置 | 宽度 | 字段 |
|---:|---:|---|
| 0 | 4 | `count` |
| 4 | 变长 | `headers[count]` |

单条：

| 宽度 | 字段 |
|---:|---|
| 4 | `def_local_idx` |
| 4 | `type_param_count` |
| 4 | `target_type_idx`，`type_pool` 下标 |
| 8 × `type_param_count` | `type_params`，每项同 1.8 |

`def_local_idx` 必须指向 `type_alias`。加载器写 `tah.doc = defs[idx].doc`、`tah.target = type_ids[target_type_idx]`。

### 1.10 可调用头

`callable_headers` 段：

| 位置 | 宽度 | 字段 |
|---:|---:|---|
| 0 | 4 | `count` |
| 4 | 变长 | `headers[count]` |

单条：

| 宽度 | 字段 |
|---:|---|
| 4 | `def_local_idx` |
| 4 | `type_param_count` |
| 4 | `where_count` |
| 4 | `param_count` |
| 4 | `explicit_ret_type_idx`，必须不是 `0xFFFFFFFF` |
| 1 | `is_variadic` |
| 1 | `is_ctor` |
| 1 | `is_enum_ctor` |
| 1 | `reserved`，必须为 0 |
| 8 × `type_param_count` | `type_params`，每项同 1.8 |
| 变长 | `where_bounds[where_count]` |
| 变长 | `params[param_count]`，每项 `u32 name_string_id`（`0xFFFFFFFF` 表示不具名）、`u32 ty_type_idx`、`u8 is_named`、`u8 has_default`、`u16 reserved`（生成器写 0，加载器要求为 0） |

`owner` 固定为 `.{ .def = DefId{包, 1, def_local_idx} }`。加载器不接受 `CallableRef.local`。`explicit_ret` 必须存在：生成器已在生成期冻结，加载器不再触发省略返回类型推导。`CallableParamSig.is_raw` 在当前文件格式中没有对应字段：生成器不写入该信息，加载器也不读取它，加载得到的形参 `is_raw` 始终为默认值 `false`（原始标识符形参名在跨预编译索引消费时按普通名称处理）。

### 1.11 属性与变量类型表

`prop_types` 与 `explicit_var_types` 段结构相同：

| 位置 | 宽度 | 字段 |
|---:|---:|---|
| 0 | 4 | `count` |
| 4 | 8 × `count` | `entries[count]` |

单条：

| 位置 | 宽度 | 字段 |
|---:|---:|---|
| 0 | 4 | `def_local_idx` |
| 4 | 4 | `type_idx`，`type_pool` 下标 |

`prop_types` 的键必须是 `prop` 声明；`explicit_var_types` 的键必须是 `field`、`variable`、`constant` 或 `enum_variant`（加载器不区分枚举构造器是否带载荷；生成器对带载荷的 `enum_variant` 写可调用头，对无载荷的写 `explicit_var_types`）。加载器不做类型推导，缺表项时 `Database.propTypeOf` / `varTypeOf` 会返回 `InvalidDefId`，因此生成器必须保证每个需要类型的声明都有表项。

### 1.12 类型池

类型池保存规范化类型 DAG，按“子类型先于父类型”的拓扑序排列。`type_pool` 段：

| 位置 | 宽度 | 字段 |
|---:|---:|---|
| 0 | 4 | `count` |
| 4 | 变长 | `records[count]` |

`type_pool_offsets` 段：

| 位置 | 宽度 | 字段 |
|---:|---:|---|
| 0 | 4 | `count`，必须等于 `type_pool.count` |
| 4 | 4 × (`count` + 1) | `offsets`，相对 `records` 起点 |

`offsets[0] == 0`，`offsets[count] == type_pool.size - 4`，且单调不减，否则 `InvalidTypeRecord`。第 `i` 条记录的 `type_pool` 下标为 `i`；记录内所有类型引用的下标必须 `< i`，否则 `TypeDependencyOrder`。

每条记录：

| 宽度 | 字段 |
|---:|---|
| 1 | `tag` |
| 1 | `aux`，必须为 0 |
| 2 | `reserved`，必须为 0 |

`tag` 与负载：

| tag | 名称 | 负载 |
|---:|---|---|
| 1 | `prim` | `u8 prim_kind`、`u8[3] reserved` |
| 2 | `nominal` | `DefRef def`、`u32 arg_count`、`u32 arg_type_idxs[arg_count]` |
| 3 | `cpointer` | `u32 elem_type_idx` |
| 4 | `raw_array` | `u32 elem_type_idx` |
| 5 | `varray` | `u32 elem_type_idx`、`u64 len` |
| 6 | `tuple` | `u32 elem_count`、`u32 elem_type_idxs[elem_count]` |
| 7 | `func` | `u8 is_cfunc`、`u8[3] reserved`、`u32 param_count`、`u32 param_type_idxs[param_count]`、`u32 ret_type_idx` |
| 8 | `type_param` | `u32 owner_local_idx`、`u16 index`、`u16 reserved` |
| 9 | `class_this` | `DefRef def` |

`tag` 不包含 `err`、`quest`、`ideal_int`、`ideal_float`。生成器遇到这些类型直接失败；加载器遇到未知 tag 返回 `InvalidTypeRecord`。

`type_param.owner_local_idx` 是文件级 `defs` 下标，必须指向文件内某个包的声明，且 `index < owner.type_param_names.len`；跨包类型形参不存在。生成器在编码前断言：`TypeParamRef.owner` 必须是 `.def`，且 `owner.def.pkg == 当前包`；否则返回生成错误。

`class_this.def` 必须解析为 `class_`、`struct_`、`enum_`、`interface_` 之一；本地目标读 `ps.getDef`，同文件其它包与跨文件目标读 `Chain.defKind`，不触发目标包加载。

#### 1.12.1 `DefRef`

`DefRef` 是三路 tagged union：

| 宽度 | 字段 |
|---:|---|
| 1 | `tag` |
| 变长 | 负载 |

| tag | 含义 | 负载 |
|---:|---|---|
| 0 | 同包声明 | `u32 local_def_idx` |
| 1 | 同文件其它包 | `u16 pkg_ordinal`、`u16 reserved`、`u32 local_def_idx` |
| 2 | 其它文件 | `u32 external_ref_idx`，`external_refs` 段下标 |

加载规则：

- tag 0：`local_def_idx` 必须 `< 本包 def_count`。
- tag 1：`pkg_ordinal` 必须 `< packages.count`，且对应包的 `def_count > local_def_idx`；加载器直接构造 `DefId{pkg, 1, local_def_idx}`，不要求该包已加载。
- tag 2：索引必须 `< external_refs.count`，按 1.14 解析。
- 其它 tag 返回 `InvalidSymbolPath`。

同文件引用一律使用 tag 0/1；生成器不得把同文件目标编码为 tag 2。这样加载单包时不会因为自身引用重新进入 `Database.packageState`。

### 1.13 导出表与枚举构造器表

`top_exports` 段：

| 位置 | 宽度 | 字段 |
|---:|---:|---|
| 0 | 4 | `name_count` |
| 4 | 变长 | `names[name_count]` |

单个名称组：

| 宽度 | 字段 |
|---:|---|
| 2 | `pkg_ordinal` |
| 2 | `entry_count` |
| 4 | `name_string_id` |
| 变长 | `entries[entry_count]` |

单条 `ExportEntry`：

| 宽度 | 字段 |
|---:|---|
| 变长 | `DefRef def` |
| 1 | `vis` |
| 1 | `is_reexport`，取值 0 或 1 |
| 2 | `reserved`，必须为 0 |

`ExportEntry.exported_name` 不单独存储，加载器写 `name_string_id`。生成器必须保证 `entry.exported_name == 名称组的 key`。`source_file` 固定为 `null`。

`is_reexport == 1` 时 `def` 必须解析到其它包的声明，否则 `InvalidDefRecord`。

`enum_ctors` 段：

| 位置 | 宽度 | 字段 |
|---:|---:|---|
| 0 | 4 | `name_count` |
| 4 | 变长 | `names[name_count]` |

单个名称组：

| 宽度 | 字段 |
|---:|---|
| 2 | `pkg_ordinal` |
| 2 | `def_count` |
| 4 | `name_string_id` |
| 4 × `def_count` | `def_local_idxs` |

每个 `def_local_idx` 必须指向 `enum_variant`，且其 `owner` 是本包 `enum_` 声明，否则 `InvalidDefRecord`。

`PackageState.imported_enum_ctors` 固定为空。其它包导入本包时，`resolve/package.zig` 会遍历本包 `enum_ctors` 自行填充自己的 `imported_enum_ctors`，因此预编译包不需要保存该表。

### 1.14 外部符号路径

`external_refs` 段：

| 位置 | 宽度 | 字段 |
|---:|---:|---|
| 0 | 4 | `count` |
| 4 | 变长 | `refs[count]` |

单条：

| 宽度 | 字段 |
|---:|---|
| 4 | `pkg_path_idx` |
| 4 | `name_string_id` |
| 1 | `kind`，`SymbolKind` backing 整数 |
| 1 | `reserved`，必须为 0 |
| 2 | `ordinal` |

语义：

- `pkg_path_idx` 是目标**定义包**的完整路径。
- `name_string_id` 是目标声明在定义包 `top_exports` 中的名称，即定义处的名字，不是重导出别名。
- `kind` 是目标的 `SymbolKind`。
- `ordinal` 是在目标包 `top_exports[name]` 切片中，按数组顺序过滤出 `kind` 相同的条目后，目标条目的 0 基位置。

解析算法：

```zig
/// 外部路径的只读视图；字符串借用自当前文件。
pub const ExternalRefView = struct {
    pkg_path_idx: u32,
    name_string_id: u32,
    kind: u8,
    ordinal: u16,
};

/// 把外部符号路径解析为目标 `DefId`。`self` 是当前文件的 Bundle，路径字符串借用自当前文件。
fn resolveSymbolPath(
    self: *const Bundle,
    db: *Database,
    chain: *Chain,
    ref: ExternalRefView,
) PlatformError!DefId {
    const pkg = try internPackagePath(db, self.path(ref.pkg_path_idx));
    if (!chain.owns(db, pkg)) {
        const loaded = db.packages.get(pkg) orelse return error.UnknownPackage;
        if (!loaded.is_bootstrap) return error.UnknownPackage;
    }

    const name = try db.strings.internStatic(self.string(ref.name_string_id));
    const kind = std.meta.intToEnum(SymbolKind, ref.kind) catch return error.InvalidSymbolPath;

    const ps = try db.packageState(pkg);
    var ordinal: u16 = 0;
    var found: ?DefId = null;
    for (ps.lookupTop(name)) |entry| {
        // 重导出条目的 def 可能属于其它包；读取原始 defs 段，不加载目标包。
        const entry_kind = try chain.defKind(db, entry.def);
        if (entry_kind != kind) continue;
        if (ordinal == ref.ordinal) {
            found = entry.def;
            break;
        }
        ordinal += 1;
    }
    return found orelse error.UnknownSymbol;
}
```

编码约束：

- 目标必须 `owner == null`。成员、枚举构造器、扩展块不作为跨文件路径目标；出现这类目标时生成器返回 `UnaddressableSymbol` 并终止。
- 目标 `effective_vis` 不得为 `private`。`private` 声明只能被同文件引用，不存在跨文件路径。
- 同一 `(包路径, 名字, 种类, ordinal)` 唯一确定目标。重载函数靠 `ordinal` 区分；同名函数与类型靠 `kind` 区分；类型别名与同名类靠 `kind == .type_alias` 与 `kind == .class_` 区分。
- 重导出不改变定义包：编码 `ExportEntry.def` 时使用 `def.pkg`、`DefEntry.name`、`DefEntry.kind`，不使用重导出包或别名。
- `ordinal` 由目标提供文件的 `top_exports[name]` 数组顺序决定。生成器与加载器都必须保持该数组顺序不变；生成器按名称组排序写出，但组内条目顺序原样保留。
- 每个外部路径的目标包必须由本次生成或 `precompiled` 依赖提供，或者是 `Database.init` 已挂载的内置引导 `std.core`；生成器在 `external_refs` 定稿前检查该集合，未覆盖时失败。引导 `std.core` 在所有消费方均存在（Provider 未提供时由 `bootstrapBuiltinCore` 安装），因此其声明可作为跨文件路径目标；加载器在 `Chain` 不拥有目标包时，仅在目标包已作为引导包加载且 `is_bootstrap` 为真时允许解析。

### 1.15 扩展表

`extends` 段：

| 位置 | 宽度 | 字段 |
|---:|---:|---|
| 0 | 4 | `count` |
| 4 | 变长 | `entries[count]` |

单条：

| 宽度 | 字段 |
|---:|---|
| 2 | `pkg_ordinal` |
| 2 | `reserved`，必须为 0 |
| 4 | `def_local_idx` |
| 1 | `target_kind_tag`：0 `nominal`、1 `prim`、2 `builtin` |
| 1 | `target_prim`，`target_kind_tag == 1` 时有效 |
| 1 | `target_builtin`，`target_kind_tag == 2` 时有效 |
| 1 | `export_vis` |
| 1 | `is_direct`，取值 0 或 1 |
| 1 | `is_exported`，取值 0 或 1 |
| 2 | `reserved2`，必须为 0 |
| 变长 | 若 `target_kind_tag == 0`：`DefRef target_def` |
| 4 | `target_type_idx` |
| 4 | `type_param_count` |
| 4 | `where_count` |
| 4 | `implemented_iface_count` |
| 4 | `member_iface_count` |
| 4 | `constraint_count` |
| 4 | `doc_string_id`，`0xFFFFFFFF` 表示无文档 |
| 8 × `type_param_count` | `type_params`，每项同 1.8 |
| 变长 | `where_bounds[where_count]` |
| 4 × `implemented_iface_count` | `implemented_iface_type_idxs` |
| 变长 | `member_ifaces[member_iface_count]`，每项 `u32 member_local_idx`、`u8 has_iface`、`u8[3] reserved`，`has_iface != 0` 时后接 `DefRef implemented_iface` |
| 变长 | `constraint_defs[constraint_count]`，每项 `DefRef` |

加载规则：

- `def_local_idx` 必须指向 `extend_`。
- `target_kind_tag == 0` 时 `target_def` 必须解析为 `class_`、`struct_`、`enum_` 或 `interface_`；种类读取方式同上，不加载目标包。
- `implemented_iface_type_idxs` 的每个类型必须是 `.nominal`，且目标声明种类为 `interface_`（本地读 `ps.getDef`，跨包读 `Chain.defKind`）。
- `member_local_idx` 必须是本包 `extend_` 的成员。
- `constraint_defs` 每项必须是 `.nominal` 类型声明。
- `target_type_idx` 必须是类型池下标。

`ExtendEntry.def` 是扩展块自身的 `DefId`，不进入 `top_exports`；扩展成员只在本包内被 `members` 与 `member_to_owners` 引用。

### 1.16 直接依赖

`direct_deps` 段：

| 位置 | 宽度 | 字段 |
|---:|---:|---|
| 0 | 4 | `pkg_count` |
| 4 | 变长 | `packages[pkg_count]` |

单个包：

| 宽度 | 字段 |
|---:|---|
| 2 | `pkg_ordinal` |
| 2 | `dep_count` |
| 4 × `dep_count` | `dep_path_idxs`，`package_paths` 下标 |

加载器把每个 `dep_path_idx` 驻留为 `PackageId` 写入 `direct_deps`，不加载依赖包。生成器保留源码 `ps.direct_deps` 的全部条目，包括生成配置启用 `implicit_prelude` 时的隐式 `std.core` 边（目标包为 `std.core` 时源码构建已排除自依赖）。`direct_deps` 只是声明层的来源信息；预编译包没有源文件，解析与类型检查不会因为某个依赖未挂载而读取它。加载是否成立由 `external_refs` 的符号路径解析决定。

### 1.17 标签

`labels` 段：

| 位置 | 宽度 | 字段 |
|---:|---:|---|
| 0 | 4 | `count` |
| 4 | 变长 | `entries[count]` |

单条：

| 宽度 | 字段 |
|---:|---|
| 4 | `key_string_id` |
| 4 | `value_len` |
| `value_len` | `value` 原始字节 |

键不得重复，否则 `InvalidLabelRecord`。加载器只建立只读视图；`Bundle.label(key)` 按字节比较键并返回借用值。

### 1.18 生成器流程

生成器位于 `analysis/src/tools/gen_preload.zig`，只在非 `freestanding` 目标编译。它直接使用 `analysis` 的公共 API，不复制符号构建逻辑。

#### 1.18.1 发现包

1. 按 manifest 的 `externals` 先登记依赖源码：`db.addExternalFile(path, text, .{})`。
2. 按 manifest 的 `sources` 登记目标源码：`db.addWorkspaceFile(path, text, .{})`。
3. 遍历 `db.source.iterator()`，跳过合成源（`expansionOrigin(fid) != null`）与 `FileKind.view`，对目标源码文件调用 `db.packageOfFile(fid)`，按 `PackageId` 分组。
4. 用 `db.packageFullName(alloc, pkg)` 与 manifest 的包路径逐字比较，得到每个待生成包的 `PackageId` 与文件集合。manifest 中不存在于源码的包直接失败。

包引用 `std.core` 类型时，生成期必须登记真实的 `std.core` 源码或 `std.core` 预编译文件作为解析依据；`bootstrapBuiltinCore` 只提供最小核心，缺少目标名字时生成器会在符号路径校验阶段失败。不引用 `std.core` 的包可以独立生成，消费方是否挂载 `std.core` 由该包的符号路径决定。

#### 1.18.2 强制构建包状态

生成器对每个待生成包直接调用 `db.packageState(pkg)`（没有独立的 `requirePackage` 包装函数）。`std.core` 的源码登记会置 `std_core_source_pending`，`packageState` 走 `replaceBootstrapFromSource`，返回源码构建的包。

#### 1.18.3 诊断门槛

- `checkDiagnostics` 只检查目标源文件集合 `target_files`：对每个目标文件调用 `analysis.queries.allDiagnostics(db, run, fid)`，`allDiagnostics` 中包含该文件的词法/语法/语义/包归属诊断；随后再检查目标文件所属包的 `ps.diagnostics`。存在 `.err` 时终止（`--allow-source-diagnostics` 或 manifest 字段 `allow_source_diagnostics` 为真时仅打印），警告默认允许，`--deny-warnings`（或 manifest 同名字段）为真时也终止。开启 `--allow-source-diagnostics` 后源码与包诊断仅打印，不阻止生成，仍校验冻结类型。
- `checkMacroAbsence` 检查目标包：`is_macro_pkg`、存在 `macro_` 声明且未开启 `--allow-unexpanded-macros`（manifest 字段 `allow_unexpanded_macros`）时终止；存在 `builtin_type` 声明时始终终止。
- 若未允许未展开且未提供宏运行时（`macro_libs` 为空），则遍历目标文件的 `fs.expansions`，存在诊断文本含「未接入宏展开提供方」的展开记录时终止。
- 只有 `macro_libs` 非空才尝试创建宏运行时：此时必须同时提供 `runtime_lib` 与 `worker`，否则 `ConfigError`；创建后经 `analysis_macro` 展开宏，未提供时保持未展开。
- 包声明 `is_macro_pkg == true` 或存在活跃 `macro_` 声明时默认终止；`--allow-unexpanded-macros` 为真时放行，`macro_` 声明条目仍写入声明表但不编码类型表，预编译索引不包含宏实现，消费方无法展开。

#### 1.18.4 冻结与哨兵类型拒绝

编码前对每个声明计算最终类型，不允许把 `null` 或推理哨兵写进文件。当前实现没有独立的 `requirePackage`/`frozenReturnType`/`frozenVarType`/`frozenAliasTarget`/`requireConcrete` 函数：冻结逻辑内联在 `buildIntermediate` 中，编码每个声明时按需读取 `explicit_ret` 或调用 `db.returnTypeOf`/`db.varTypeOf`，最终由 `Encoder.internType` 在递归编码类型时遇到 `err`、`quest`、`ideal_int`、`ideal_float` 直接返回 `error.InvalidTypeRecord`。

冻结清单：

| 声明种类 | 类型来源 | 缺失时行为 |
|---|---|---|
| `func_`、`method`、`constructor`、`primary_ctor`、`finalizer` | `sig.explicit_ret orelse db.returnTypeOf(entry.id)` | 省略返回类型时在生成期推导；`main` 无返回标注时推导为 `Unit`；`foreign` 成员同样走此分支，缺标注时推导结果为 `err_ty`，由 `internType` 拒绝 |
| `prop` | `ps.prop_types.get(local)` | 缺表项返回 `ConfigError`；属性声明必须能解析出类型 |
| `field`、`variable`、`constant`（含主构造器字段） | `ps.explicit_var_types.get(local) orelse db.varTypeOf(entry.id)` | 缺表项时按需推导；推导结果为 `err_ty` 时由 `internType` 拒绝 |
| `enum_variant`（有可调用头） | `sig.explicit_ret` | 缺返回类型或 `sig.explicit_ret == null` 返回 `ConfigError` |
| `enum_variant`（无可调用头） | `ps.explicit_var_types.get(local)` | 缺表项返回 `ConfigError` |
| `type_alias` | `header.target` | 缺失头或目标为哨兵类型时终止（`ConfigError`/`InvalidTypeRecord`） |
| `class_`、`struct_`、`enum_`、`interface_` | 名义头 `supertypes` / `where_bounds` | 缺失头返回 `ConfigError` |
| `extend_` | 无返回类型；目标与接口是类型引用 | 缺失扩展记录返回 `ConfigError`；类型引用经 `internType` 编码 |
| `macro_` | 不编码类型表（`buildIntermediate` 跳过） | `checkMacroAbsence` 默认终止；`allow_unexpanded_macros` 为真时放行 |
| `builtin_type` | 不编码 | `buildIntermediate` 与 `checkMacroAbsence` 均返回 `ConfigError` |
| 其它种类 | 无对应编码分支 | 返回 `ConfigError` |

`prop` 的 `prop.ty` 在 HIR 中是必填项，正常源码不会缺 `prop_types`；保护用于拦截损坏的包状态。

递归编码全部待编码类型（名义头 `supertypes` / `where_bounds`、别名 `target`、可调用 `params` / `explicit_ret` / `where_bounds`、属性与变量类型、扩展 `target_ty` / `implemented_interfaces` / `where_bounds` / `constraint_types`）时，`Encoder.internType` 对 `err`、`quest`、`ideal_int`、`ideal_float` 及其任意嵌套出现直接返回 `error.InvalidTypeRecord`，不再有独立的 `requireConcrete` 遍历。

#### 1.18.5 编码步骤

1. 建立 `PackageSlot` 数组：包 ordinal、`PackageId`、`*const PackageState`、`def_start`。
2. 收集字符串：包组织名与段、外部路径名、标签键、全部 `DefEntry.name` / `doc` / `type_param_names`、`DefEntry.annotation.deprecated` 的 `message`/`since`、`DefEntry.annotation.attrs`、可调用头的形参名与扩展文档。按字节排序去重后写 `strings` 段（`collectStrings` 实际收集字段以代码为准）。
3. 写 `package_paths` 与 `packages` 段，`defs` 段按包 ordinal、包内 `idx` 升序写出。
4. 建立 `DefRef` 映射：同包用 tag 0；同文件其它包用 tag 1；其余用 tag 2 并在 `external_refs` 中去重登记。
5. 递归编码类型到 `type_pool`：先编码子类型，再编码父类型；用 `TypeId -> u32` 映射去重。`TypeId` 在生成器内是规范化的，`TypeId` 相同即记录相同。
6. 写 `nominal_headers`、`type_alias_headers`、`callable_headers`、`prop_types`、`explicit_var_types`。
7. 写 `top_exports`：按名称字节序排序名称组；组内按 `ps.lookupTop(name)` 原顺序写条目。
8. 写 `enum_ctors`、`extends`、`direct_deps`。
9. 若存在标签则写 `labels`（调用方未给出标签时不写该段，加载器将其视为空标签表）。
10. 组装文件头、段表与 `content_hash`；先写临时文件再原子重命名。

生成器必须保证：同一 manifest、同一源码、同一配置下输出字节完全一致。不得把时间戳、绝对路径、随机数写入文件；需要记录时由调用方通过 `labels` 显式提供。

#### 1.18.6 外部符号路径计算

当前实现由 `Encoder.encodeDefRefMode`（`encodeDefRef`/`encodeDefRefShared` 共用）完成外部路径登记；除以下路径计算语义外，它在写入 `external_refs` 前还会拒绝非顶层、`private` 目标，并检查目标包是否由本批槽位或 `precompiled` Chain 提供（或为已挂载的引导 `std.core` 包），未覆盖时返回 `MissingDependency`。下方片段展示路径计算语义：

```zig
/// 为跨文件声明计算符号路径；目标必须是顶层声明且可见性不是 private。
fn symbolPathFor(ctx: *EncodeCtx, def: DefId) !SymbolPathView {
    const entry = try ctx.db.getDef(def);
    if (entry.owner != null) return error.UnaddressableSymbol;
    if (entry.effective_vis == .private) return error.UnaddressableSymbol;

    const ps = try ctx.db.packageState(def.pkg);
    var ordinal: u16 = 0;
    var found = false;
    for (ps.lookupTop(entry.name)) |exp| {
        const exp_entry = try ctx.db.getDef(exp.def);
        if (exp_entry.kind != entry.kind) continue;
        if (DefId.eql(exp.def, def)) {
            found = true;
            break;
        }
        ordinal += 1;
    }
    if (!found) return error.UnaddressableSymbol;
    return .{
        .pkg = try packagePathView(ctx.db, def.pkg),
        .name = ctx.db.strings.get(entry.name),
        .kind = entry.kind,
        .ordinal = ordinal,
    };
}
```

`owner` 链只用于确认目标是顶层声明；外层容器不参与路径拼装。生成器在编码外部 `DefRef` 时还会检查目标包是否由同一批导出的槽位或 `precompiled` Chain 提供（或目标为已挂载的引导 `std.core` 包），否则返回 `MissingDependency`。当前 `PackageState` 中跨文件 `DefId` 只出现在以下位置，全部是顶层声明：

- `TypeData.nominal.def`、`TypeData.class_this`。
- `NominalHeader.supertypes`、`GenericBoundSig.upper_bounds`、`CallableHeaderSig.params` / `explicit_ret`、`TypeAliasHeader.target`、`ExtendEntry.target_ty` / `implemented_interfaces` / `where_bounds`。
- `ExtendEntry.target_kind.nominal`、`ExtendEntry.member_ifaces[].implemented_iface`、`ExtendEntry.constraint_types`。
- `ExportEntry.def` 的重导出条目。

`TypeParamRef.owner` 与 `CallableHeaderSig.owner` 只能是本包 `DefId`，不进入外部路径。

### 1.19 生成器 CLI

```text
gen_preload --manifest <path> [选项]
gen_preload --package <path> --root <dir> --output <file> [选项]

  --manifest <path>           manifest ZON，批量生成
  --package <path>            单包模式：包完整路径，如 std.core
  --root <dir>                单包模式：源码目录，可重复
  --external <dir>            依赖源码目录，可重复
  --precompiled <file>        依赖预编译索引文件，可重复
  --output <file>             输出文件
  --features <list>           启用 feature，逗号分隔，整份列表替代默认表
  --when <key=value>          @When 默认取值，可重复
  --label <key=value>         写入 labels，可重复
  --macro-lib <名称=路径>     宏包动态库，可重复
  --runtime-lib <路径>        CJ Runtime 动态库
  --worker <路径>             macro-rt worker 可执行文件
  --deny-warnings             存在 warning 时失败
  --allow-source-diagnostics  源码诊断不阻止生成，仅校验冻结类型
  --allow-unexpanded-macros   允许非内置宏未展开
  --verify                    生成后在新的 Database 中加载并比对符号表
  --verify-only               只校验已有文件，不写输出
```

退出码：`0` 成功；`1` 其它错误（配置、校验失败、内部错误）；`2` 仅写出失败（`OutputError`）。

### 1.20 manifest

```zig
.{
    .version = 1,
    .target = .{
        .pointer_width = 64,
        .os = "linux",
        .arch = "x86_64",
        .env = "empty",
        .backend = "cjnative",
        .implicit_prelude = true,
    },
    .features = .{ "hw/rune_literal" },
    .when = .{
        .default = .{
            .cjc_version = "1.0.3",
            .debug = false,
            .test = false,
            .custom = .{
                .{ .name = "platform", .possible_values = .{ "linux", "ohos" }, .value = "linux" },
            },
        },
        .files = .{
            .{
                .path = "/work/stdlib/std/core/os_linux.cj",
                .values = .{ .os = "Linux" },
            },
        },
    },
    .bundles = .{
        .{
            .output = "dist/std.core.preload",
            .labels = .{
                .{ .key = "generator", .value = "gen_preload" },
            },
            .packages = .{
                .{
                    .path = "std.core",
                    .sources = .{ "stdlib/std/core" },
                    .externals = .{},
                    .precompiled = .{},
                },
            },
        },
        .{
            .output = "dist/std.collection.preload",
            .labels = .{
                .{ .key = "generator", .value = "gen_preload" },
            },
            .packages = .{
                .{
                    .path = "std.collection",
                    .sources = .{ "stdlib/std/collection" },
                    .externals = .{},
                    .precompiled = .{ "dist/std.core.preload" },
                },
            },
        },
    },
}
```

manifest 中的 `target`、`features`、`when` 与其中的编译器版本只是生成期求值输入，不写入文件，也不在加载时比对。生成器用 `std.zon` 解析 manifest；加载器不读 manifest。

示例中的 `std.collection` 只把 `std.core` 列为预编译依赖；它的符号引用若涉及 `std.sync`、`std.time`、`std.math`，生成器会在 `external_refs` 校验中列出缺失包，补齐 `precompiled` 或把依赖改为同一 bundle 内的包后再生成。

字段：

| 字段 | 类型 | 说明 |
|---|---|---|
| `version` | `u32` | manifest 版本，当前 `1` |
| `target` | struct | 映射到 `DatabaseConfig.target`；省略时用默认值 |
| `features` | `[]string` | 映射到 `common.features.resolveList`；省略时用默认总表 |
| `when.default` | struct | 映射到 `WhenConfig.Values` |
| `when.files[].path` | string | 必须与登记文件时的规范化绝对路径一致 |
| `bundles[].output` | string | 输出路径；相对路径相对 manifest 所在目录 |
| `bundles[].labels` | `[]{ key, value }` | 写入 `labels` 段，键值均为字符串 |
| `bundles[].packages[].path` | string | 包完整路径，`org::a.b.c` 或 `a.b.c` |
| `bundles[].packages[].sources` | `[]string` | 源码目录或文件；目录递归收集 `.cj` |
| `bundles[].packages[].externals` | `[]string` | 依赖源码目录或文件，登记为 `addExternalFile` |
| `bundles[].packages[].precompiled` | `[]string` | 依赖预编译索引文件，生成期作为只读 Provider 挂载 |
| `macro_libs` | `[]string` | `名称=路径` 形式的宏包动态库，映射到 `analysis_macro` 配置 |
| `runtime_lib` | string | CJ Runtime 动态库路径 |
| `worker` | string | macro-rt worker 可执行文件路径 |
| `allow_source_diagnostics` | bool | 全局允许源码诊断不阻止生成，仅校验冻结类型 |
| `allow_unexpanded_macros` | bool | 全局允许宏包与宏声明未展开（`macro_` 声明不编码类型表） |
| `deny_warnings` | bool | 全局把 warning 当失败 |

生成期约束：

- 待生成包不得同时出现在任一 `precompiled` 文件中。`Database.packageState` 优先返回已挂载的预编译包，源码登记不会替换非 bootstrap 的预编译包，生成器会编码旧状态。
- `precompiled` 中的每个文件必须能被 `Bundle.parse` 与 `Chain.init` 接受。
- 同一 bundle 内的包路径不得重复；不同 bundle 之间也不得重复。
- 每个输出包的全部 `external_refs` 目标包必须由本次生成或 `precompiled` 依赖中的某个包提供，或为生成期已挂载的引导 `std.core`；否则生成器在写出前失败。`direct_deps` 不参与该判定。

### 1.21 生成器测试清单

- 字节布局：文件头 56 字节、段表 20 字节条目、全部段位置与长度在边界内。
- 校验：错误 magic、错误版本、`total_size` 大于或小于实际字节、哈希不匹配、段重叠、重复段、缺必需段、字符串越界。
- 类型池：`prim`、`nominal`、`cpointer`、`raw_array`、`varray`、`tuple`、`func`、`type_param`、`class_this` 往返一致；子类型下标必须小于父类型。
- 冻结：省略返回类型的函数、`main`、省略类型的顶层变量、主构造器字段、无载荷枚举构造器、类型别名目标；`err` / `quest` / `ideal` 出现时生成失败。
- 拒绝：`private` 顶层目标作为外部路径、成员作为外部路径、宏包、`builtin != null`、`$builtin` 包路径。
- 导出：同名重载函数的 `ordinal` 稳定；同名类型与函数靠 `kind` 区分；重导出别名不改变定义包。
- 扩展：`target_kind` 三种取值、`implemented_ifaces`、`member_ifaces`、`constraint_types` 往返。
- 多包文件：同文件 tag 1 引用、跨文件 tag 2 引用、同包 tag 0 引用。
- 确定性：同一输入两次生成字节完全一致；字符串表按字节序。
- 诊断：`ps.diagnostics` 有 error 时失败；`allDiagnostics` 有 error 时失败；`--deny-warnings` 生效。
- `--verify`：生成后在新 `Database` + `Chain` 中加载，逐包比较 `defs`、`nominal_headers`、`type_alias_headers`、`callable_headers`、`prop_types`、`explicit_var_types`、`top_exports`、`enum_ctors`、`extends`。

## 二、读取与 Database 集成

### 2.1 模块布局

```text
analysis/src/preload/Format.zig    格式常量、错误集合、游标与写入器
analysis/src/preload/Bundle.zig    单文件解析、校验、PackageState 反序列化
analysis/src/preload/Chain.zig     多文件 Provider 组合、包索引、重入与循环检测
analysis/src/preload/View.zig      声明视图文本生成与按 DefId 缓存
analysis/src/tools/gen_preload.zig 生成器 CLI
```

`analysis/src/root.zig` 增加：

```zig
pub const preload = struct {
    pub const Format = @import("preload/Format.zig").Format;
    pub const Bundle = @import("preload/Bundle.zig").Bundle;
    pub const Chain = @import("preload/Chain.zig").Chain;
    pub const View = @import("preload/View.zig");
};
```

`analysis/build.zig` 在非 `freestanding` 分支增加 `gen_preload` 可执行文件，导入 `analysis`、`analysis_macro`、`common`、`frontend`，与 `project_check` 相同的 `link_libc` 设置。

### 2.2 `Bundle`

```zig
/// 单个预编译索引文件。`bytes` 借用自宿主，必须存活到 `Database.deinit`；
/// 解析期分配的包表、路径表、标签表由 `deinit` 释放。
pub const Bundle = struct {
    bytes: []const u8,
    total_size: u32,
    header: Format.Header,
    sections: []const SectionView,
    packages: []const PackageRecord,
    paths: []const PackagePathView,
    strings: StringTableView,
    labels: []const LabelView,
    /// 每条 `DefEntry` 记录起始位置，相对 `defs` 段 payload 起点；由 `parse` 顺序扫描填写。
    def_offsets: []const u32,
    /// 声明总数，即 `def_offsets.len`。
    def_count: u32,

    /// 解析并校验文件头、段表、字符串表、包路径表、包表、声明表与标签表；不访问 `Database`。
    pub fn parse(alloc: std.mem.Allocator, bytes: []const u8) Format.Result!Bundle,
    /// 释放解析期分配的表；不释放 `bytes`。
    pub fn deinit(self: *Bundle, alloc: std.mem.Allocator) void,
    /// 按字节比较读取标签值；不存在返回 `null`。返回值借用自 `bytes`。
    pub fn label(self: *const Bundle, key: []const u8) ?[]const u8,
    /// 返回包 ordinal 的完整路径视图；字符串借用自 `bytes`。
    pub fn packagePath(self: *const Bundle, ordinal: u16) PackagePathView,
    /// 把第 `ordinal` 个包反序列化为新 `*PackageState`；所有权移交 `Database`。
    pub fn loadPackage(
        self: *const Bundle,
        db: *Database,
        chain: *Chain,
        ordinal: u16,
    ) PlatformError!*PackageState,
};

/// 段原始切片；`payload` 借用自 `bytes`。
pub const SectionView = struct {
    id: u16,
    payload: []const u8,
};

/// 包表中单个包的静态记录。
pub const PackageRecord = struct {
    path_index: u32,
    def_start: u32,
    def_count: u32,
    pkg_vis: Visibility,
    is_macro_pkg: bool,
};

/// 包完整路径视图；`org` 与 `segments` 的元素借用自文件字符串表。
pub const PackagePathView = struct {
    org: ?[]const u8,
    segments: []const []const u8,
};

/// 字符串表视图；`entries[i]` 对应字符串 id `i`。
pub const StringTableView = struct {
    blob: []const u8,
    entries: []const struct { offset: u32, len: u32 },

    /// 按字符串 id 取只读切片；越界返回 `error.InvalidStringId`。
    pub fn get(self: *const StringTableView, id: u32) Format.Error![]const u8,
};

/// 标签视图；键与值借用自文件字节。
pub const LabelView = struct {
    key_string_id: u32,
    value: []const u8,
};
```

`PackageRecord` 至少包含 `path_index`、`def_start`、`def_count`、`pkg_vis`、`is_macro_pkg`。`PackagePathView` 包含 `org: ?[]const u8` 与 `segments: []const []const u8`。

`Bundle.parse` 完成结构校验（包括文件头、段表、字符串表、包路径、包表、声明记录与标签表）但不访问 `Database`；单包内部的语义解析（`DefRef`、类型池、符号路径、头表一致性等）由 `loadPackage` 完成。

`defs` 段与 `top_exports` 段中的 `kind` 字节按 `SymbolKind` backing 整数解释；加载器用 `std.meta.intToEnum` 转换，非法值返回 `InvalidDefRecord`。`Visibility`、`PrimKind`、`CallableHeaderSig` 标志位同理。

辅助函数：

```zig
/// 把包路径视图驻留为 `PackageId`；组织名与段名通过 `internStatic` 借用文件字节。
fn internPackagePath(db: *Database, path: PackagePathView) std.mem.Allocator.Error!PackageId;

/// 按字符串 id 取只读切片；`id == 0xFFFFFFFF` 返回 `null`。
pub fn stringOpt(self: *const Bundle, id: u32) Format.Error!?[]const u8;
```

### 2.3 `Chain`

```zig
/// 多文件 Provider 组合。`Chain` 必须在 `Database` 之前构造、在 `Database.deinit` 之后释放；
/// 同一个 `Chain` 只能服务一个 `Database`，不支持并发加载。
pub const Chain = struct {
    gpa: std.mem.Allocator,
    bundles: []Bundle,
    owners: std.StringHashMapUnmanaged(Owner),
    loading: std.AutoHashMapUnmanaged(PackageId, void) = .empty,

    pub const Owner = struct {
        bundle: u16,
        package: u16,
    };

    /// 解析全部文件并建立包索引；任一包被两个文件提供时返回 `DuplicatePackageProvider`。
    /// `direct_deps` 不要求同时挂载，缺失的依赖只在符号路径解析时按 `UnknownPackage` 报错。
    pub fn init(gpa: std.mem.Allocator, bundle_bytes: []const []const u8) Format.Result!Chain,
    /// 释放全部 Bundle 与包索引键；不释放宿主提供的 `bundle_bytes`。
    pub fn deinit(self: *Chain) void,
    /// 返回可挂载到 `DatabaseConfig.preload_provider` 的句柄；`Chain` 地址在 Database 生命周期内不得移动。
    pub fn provider(self: *Chain) PackageIndexProvider,
    /// 判定包是否由本 Chain 提供。
    pub fn owns(self: *const Chain, db: *Database, pkg: PackageId) bool,
    /// 读取 `def` 的声明种类；只读目标文件的 `defs` 段，不加载目标包。
    pub fn defKind(self: *const Chain, db: *Database, def: DefId) Format.Error!SymbolKind,
};
```

`owners` 的键是规范化包完整路径：`org::a.b.c` 或 `a.b.c`，与 `Database.packageFullName` 的文本一致。`Chain.init` 不访问 `Database`，直接由 `Bundle.packagePath` 的字符串拼接该键。`owns` 与 `defKind` 用固定 1024 字节缓冲数组拼出同一路径，不分配；超过缓冲长度的路径返回 `false` 或 `UnknownPackage`，生成器与加载器都把这种路径视为非法。

`Chain.defKind` 的实现只读包索引与目标文件的 `defs` 段：

1. 用 `owners.get(规范化路径)` 找到定义包所属 `Bundle` 与包 ordinal；未命中返回 `UnknownPackage`。
2. 取该包 `PackageRecord.def_start`，校验 `def.idx < def_count`，否则 `InvalidDefRecord`。
3. 用 `Bundle.def_offsets[def_start + def.idx]` 定位 `defs` 段记录，读第一个字节 `kind` 并转换为 `SymbolKind`；`def.pkg_gen != 1` 或 `def.idx >= def_count` 返回 `InvalidDefRecord`。

该函数不调用 `Database.packageState`，因此可以在加载当前包的过程中安全地校验跨包 `DefRef` 的声明种类。

`Chain` 的 vtable 实现：

```zig
fn hasPackage(ctx: *anyopaque, db: *Database, pkg: PackageId) bool;
fn loadPackage(ctx: *anyopaque, db: *Database, pkg: PackageId) PlatformError!?*PackageState;
fn listSubpackages(
    ctx: *anyopaque,
    db: *Database,
    parent: ?PackageId,
    alloc: std.mem.Allocator,
) PlatformError![]PackageId;
fn searchExportedSymbols(
    ctx: *anyopaque,
    db: *Database,
    prefix: []const u8,
    alloc: std.mem.Allocator,
) PlatformError![]PreloadSymbolMatch;
fn materializeHeaderSource(
    ctx: *anyopaque,
    db: *Database,
    def: DefId,
) PlatformError!?Location;
```

`loadPackage` 的流程：

1. `owners` 查不到包时返回 `null`。
2. `db.packages.contains(pkg)` 为真时返回 `error.PackageAlreadyLoaded`：`Database.packageState` 只在包缺失时调用 Provider，出现该分支说明重入路径绕过了 `loading` 检查。
3. `loading.contains(pkg)` 为真时返回 `error.PackageCycle`。
4. 插入 `loading`，`defer` 移除。
5. 取 `Owner`，调用 `bundle.loadPackage(db, self, owner.package)`。
6. 校验 `ps.pkg_id == pkg`、`ps.generation == 1`、`ps.is_preloaded`、`!ps.is_bootstrap`，失败返回 `InvalidPackageState` 并释放 `ps`。
7. 返回 `ps`。

`Database.packageState` 在 `loadPackage` 返回后执行 `pkg_generations.put`、`packages.put`、`bindKnownDefsFromPackage`。因此步骤 2 到 4 之间绝不能插入包状态。

`listSubpackages` 遍历 `owners`，对每个包路径与 `parent` 的 `PackageInfo` 比较：同一 `org`、段前缀相等、段数恰好 `parent.segments.len + 1`。`parent == null` 时返回段数为 1 的根包。结果按包完整路径字节序排序。

`searchExportedSymbols` 直接读 `top_exports`、`defs` 段，不加载包：

- 只取 `vis == .public` 的条目。
- 名称前缀按 UTF-8 字节比较。
- `kind` 对同包/同文件 `DefRef` 读 `defs` 段；对外部 `DefRef` 直接取 `external_refs.kind`。
- `pkg` 取条目所在文件的包路径（重导出条目也报告重导出包），由 `internPackage` 驻留；`name` 由 `internStatic` 驻留。
- 按 `(包路径, 名称, kind)` 去重并排序。

`materializeHeaderSource` 先 `owns(db, def.pkg)`，再调用 `View.materialize`；非本 Chain 提供的声明返回 `null`。

### 2.4 多版本共存

同一 `Chain` 内不得出现两个同路径包，因此“同时支持不同版本标准库”以 `Database` 为隔离单位：宿主为每个项目或每个标准库版本组合构造一个 `Database` 与一个 `Chain`，按文档所属项目路由请求。文件本身不带版本字段，版本选择由宿主的分发清单决定。

```mermaid
flowchart LR
    Host[LSP 宿主] --> DB1[Database A + Chain A]
    Host --> DB2[Database B + Chain B]
    DB1 --> F1[std-1.0.core.preload]
    DB1 --> F2[std-1.0.collection.preload]
    DB2 --> F3[std-1.1.core.preload]
    DB2 --> F4[std-1.1.collection.preload]
```

### 2.5 `PackageState` 重建

加载器在 `Bundle.loadPackage` 中构造：

`PackageState` 的全部字段均为公开字段，`arena` 是公开的 `std.heap.ArenaAllocator`，`deinit` 是公开方法；外部模块不需要新增构造函数，也不需要访问私有状态。加载器直接写入字段并调用 `arena.allocator()`。

```zig
const state = try db.gpa.create(PackageState);
state.* = .{
    .pkg_id = pkg,
    .module_id = db.pkg_interner.getPackage(pkg).module_id,
    .pkg_vis = record.pkg_vis,
    .is_macro_pkg = record.is_macro_pkg,
    .is_preloaded = true,
    .is_bootstrap = false,
    .generation = 1,
    .arena = std.heap.ArenaAllocator.init(db.gpa),
    // 当前 PackageState 不含任何 lint 字段（lint 缓存已移至 lint.Session）；
    // files、file_defs、nominal_models、enum_ctors、imported_enum_ctors、diagnostics 等
    // 未在初始化器中列出的字段保持默认空值
};
errdefer {
    state.deinit();
    db.gpa.destroy(state);
}
const a = state.arena.allocator();
```

字段填充顺序：

1. `defs`：按 `def_count` 分配，`DefEntry.id = .{ .pkg = pkg, .pkg_gen = 1, .idx = local_idx }`，`origin = null`、`source_file = null`、`is_header_decl = true`、`builtin = null`。`name`、`doc`、`type_param_names`、`members` 分配于 arena。
2. `ps.defs = defs`，之后才允许通过 `ps.getDef(idx)` 查本地声明。
3. 类型池：先分配 `TypeId[]` 临时数组（`db.gpa`，解码后释放），逐条按拓扑序 intern 到 `db.types`。
4. `nominal_headers`、`type_alias_headers`、`callable_headers`、`prop_types`、`explicit_var_types`：键为 `local_idx`，值分配于 arena。
5. `top_exports`：每个名称组的 `[]const ExportEntry` 分配于 arena；`source_file = null`，`exported_name = 名称组 key`。
6. `enum_ctors`：每个名称组的 `[]const DefId` 分配于 arena。
7. `extends`：`[]const ExtendEntry` 分配于 arena；内部切片同样在 arena。
8. `direct_deps`：`[]const PackageId`，对每个 `dep_path_idx` 调用 `db.pkg_interner.internPackage`，不加载依赖包。
9. `member_to_owners`：由 `defs` 派生。

`member_to_owners` 的派生规则必须与源码构建一致，不能直接对所有 `DefEntry.members` 建索引。源码 `resolve/package.zig` 只在 `.func`、`.prop`、`.binding`（容器内即 `field`）与主构造器字段上调用 `addMemberOwner`；枚举构造器、`init`、`primary_ctor`、`finalizer` 不进入该表。加载器按以下过滤：

```zig
/// 由声明表派生成员名到宿主的反向索引；只收录源码构建会登记的成员种类。
fn buildMemberToOwners(ps: *PackageState, a: std.mem.Allocator) !void {
    var acc: std.AutoHashMapUnmanaged(InternedId, std.ArrayListUnmanaged(DefId)) = .empty;
    defer {
        var it = acc.valueIterator();
        while (it.next()) |list| list.deinit(a);
        acc.deinit(a);
    }
    for (ps.defs) |entry| {
        if (entry.owner == null) continue;
        switch (entry.kind) {
            .method, .prop, .field => {},
            else => continue,
        }
        const gop = try acc.getOrPut(a, entry.name);
        if (!gop.found_existing) gop.value_ptr.* = .empty;
        var known = false;
        for (gop.value_ptr.items) |existing| {
            if (DefId.eql(existing, entry.owner.?)) {
                known = true;
                break;
            }
        }
        if (!known) try gop.value_ptr.append(a, entry.owner.?);
    }
    var it = acc.iterator();
    while (it.next()) |kv| {
        try ps.member_to_owners.put(a, kv.key_ptr.*, try a.dupe(DefId, kv.value_ptr.items));
    }
}
```

`files`、`file_defs`、`nominal_models`、`imported_enum_ctors`、`diagnostics` 保持空切片/空表（`nominal_models` 在预编译包未预先构建，`Database.nominalModel`/`nominal/Model.zig` 对预编译包现场读取声明成员视图）。消费方查询 `ps.imported_enum_ctors` 时得到空结果；其它包导入本包时由 `resolve/package.zig` 遍历本包 `enum_ctors` 自行构建自己的 `imported_enum_ctors`。

### 2.6 加载流程与重入防护

`Database.init` 的挂载路径不变：

1. `Database.init` 调用 `mountStdCore`。
2. `mountStdCore` 用 `pkg_interner.internPackage(null, &.{ "std", "core" })` 得到 `core_pkg`，调用 `prov.hasPackage`。
3. 命中时调用 `prov.loadPackage(ctx, db, core_pkg)`；返回的 `*PackageState` 由 Database 托管，`pkg_generations.put`、`packages.put`、`bindKnownDefsFromPackage`。
4. 未命中时退回 `bootstrapBuiltinCore`。

`Database.packageState` 的懒加载路径同样：先查 `packages`，再查 `building_pkg_states`（源码构建重入），再问 Provider，最后 `buildPackageState`。

重入链：

1. 加载包 A，`Chain.loading = {A}`。
2. A 的外部符号路径引用包 B，`resolveSymbolPath` 调用 `db.packageState(B)`。
3. `packages`、`building_pkg_states` 均无 B，Provider 命中，`Chain.loadPackage(B)`；`loading = {A, B}`。
4. B 引用 C 时继续；B 引用 A 时 `loading.contains(A)`，返回 `error.PackageCycle`。
5. A 引用同文件其它包 C 时，tag 1 直接构造 `DefId`，不触发 `packageState`，不修改 `loading`。

`resolveSymbolPath` 必须先检查 `chain.owns(db, pkg)`（不在 Chain 中时只允许目标包已作为引导包加载且 `is_bootstrap` 为真），不得直接调用 `db.packageState(pkg)`：

```zig
if (!chain.owns(db, pkg)) {
    const loaded = db.packages.get(pkg) orelse return error.UnknownPackage;
    if (!loaded.is_bootstrap) return error.UnknownPackage;
}
const ps = try db.packageState(pkg);
```

否则预编译包可以引用工作区源码包，`packageState` 会走 `buildPackageState`，把可编辑包混入不可变索引。严格拒绝即可保证预编译包的跨包引用全部指向预编译包（或已挂载的引导 `std.core`）。

`Chain.init` 只检查同一包不被两个文件提供；`direct_deps` 不要求同时挂载，`std.core` 也不强制由 Chain 提供。只挂载一个不引用 `std.core` 的第三方包时，`Database.init` 会为预导入退回 `bootstrapBuiltinCore`，这是允许的组合。真正引用 `std.core` 声明的符号路径在解析时通过 `chain.owns` 判定；目标不在任何文件中时返回 `UnknownPackage`，由生成器的 `external_refs` 校验提前拦截。

### 2.7 `gcTypes` 与世代号

`gcTypes` 当前行为（与 `Database.gcTypes` 源码一致）：

1. 清空推导缓存、别名缓存与环路集合，销毁全部合成源；对全部文件重置 `expansion_arena` 并清空 `expansions`/`macro_calls`/`expanded_version`，调用 `invalidateSemaAndView()`。
2. 经 `notifyLintInvalidateAll()` 通知已挂载的 lint 会话清空包级与文件级缓存。
3. 在销毁前记录全部由 `config.preload_provider` 提供且 `hasPackage` 命中的预编译包；对非 `is_preloaded` 包递增 `pkg_generations`，随后销毁全部 `PackageState` 并清空反向依赖图。
4. `types.resetKeepingBuiltins()`、`types.known = .{}`。
5. `mountStdCore()`、`installBuiltinTypeDocs()`、`builtin_catalog.install()`；随后把记录的全部 Provider 包按包路径段数升序逐个 `packageState(pkg)` 重挂。
6. 对全部非合成源重新 `ensureExpansions`。

对预编译索引的影响与当前实现：

- 加载器固定 `generation = 1`，`gcTypes` 不递增预编译包世代。`PackageId` 由 `PackageInterner` 驻留，跨 `gcTypes` 稳定，因此预编译 `DefId` 跨 `gcTypes` 稳定。
- `gcTypes` 第 3 步销毁全部预编译包，第 5 步先 `mountStdCore()` 与 `builtin_catalog.install()`，再按包路径段数升序重新加载全部 Provider 包（`preloaded`），使 `std.sync.Lock`、`std.ast.Tokens` 等 `types.known` 句柄重新绑定；`packageState` 内部会递归加载依赖，排序只是减少递归深度。
- 类型池重置后，预编译头里的旧 `TypeId` 全部失效。`Bundle.loadPackage` 每次重新从文件字节 intern 类型；`Chain`、`Bundle`、`Database` 的任何缓存都不得保存 `TypeId`。
- 预编译声明视图文件只保存文本与 `FileId`，不保存 `TypeId`；`gcTypes` 保留这些文件并重新 `ensureExpansions`。
- `Database.deinit` 释放 `packages` 时，预编译包与源码包走同一 `PackageState.deinit`；若挂载了 lint 桥接，`Database.deinit` 先调用 `notifyLintInvalidateAll` 再置空 `lint_bridge`（调用方须保证 `lint.Session` 先于或随后安全解除）。

Provider 提供的 `std.core` 的 `is_bootstrap` 为 `false`，`replaceBootstrapFromSource` 不会替换它。工作区里登记归属 `std.core` 的源文件会把 `std_core_source_pending` 置真，但 `packageState` 对非 bootstrap 预编译包不再检查该标志（`hasSourceFilesFor` 跳过 `.view`），源文件的声明不会进入包状态。预编译包始终是权威版本；需要源码语义时，宿主必须为该版本构造不带 Provider 的 `Database`。同样的规则适用于任何 `is_preloaded` 包。

当前 `Database.gcTypes` 中与预编译包重挂相关的实现片段：

```zig
// 销毁前记录由 Provider 提供的包
var preloaded: std.ArrayListUnmanaged(PackageId) = .empty;
defer preloaded.deinit(self.gpa);
if (self.config.preload_provider) |prov| {
    var it = self.packages.iterator();
    while (it.next()) |kv| {
        if (!kv.value_ptr.*.is_preloaded) continue;
        if (!prov.vtable.hasPackage(prov.ptr, self, kv.key_ptr.*)) continue;
        try preloaded.append(self.gpa, kv.key_ptr.*);
    }
}

// ... 原有销毁与重置步骤 ...

try self.mountStdCore();
try self.installBuiltinTypeDocs();
_ = try builtin_catalog_mod.install(self);
std.mem.sort(PackageId, preloaded.items, self, struct {
    fn lessThan(db: *Database, a: PackageId, b: PackageId) bool {
        return db.pkg_interner.getPackage(a).segments.len < db.pkg_interner.getPackage(b).segments.len;
    }
}.lessThan);
for (preloaded.items) |pkg| _ = try self.packageState(pkg);
```

### 2.8 内置类型文档与 `KnownDefs`

当前 `Database.init` 与 `Database.gcTypes` 都会无条件调用 `installBuiltinTypeDocs(db)`：它把 18 个基础类型（`Int8`..`CString`）的默认文档写入 `types.setPrimDoc`，与 `std.core` 由源码、Provider 或内置引导提供无关。`String`、`Array` 的文档来自各自名义类型头的 `doc`，由预编译文件或源码提供。

`bindKnownDefsFromPackage` 按名称遍历 `std.core` 包 `ps.defs` 的顶层声明，把命中 `std_core_known_field_by_name` 的声明写入 `types.known`，并展开 `Option` 构造器；缺失的名称只是不绑定，不使加载失败。

生成器的 `validateStdCore` 只对目标包中包路径恰为 `std.core`（段数 2、`std`/`core`）的槽位校验以下 7 个句柄：

- `known.any_iface`（`interface_`）、`known.object_class`（`class_`）、`known.string_struct`（`struct_`）、`known.array_struct`（`struct_`）、`known.option_enum`（`enum_`）；
- `known.option_some` 与 `known.option_none`（均为 `enum_variant`，且声明名分别为 `Some` 与 `None`）。

任一为 `null`、名称缺失或声明种类不符时返回 `error.ConfigError`。其余 `KnownDefs` 字段（如 `CType`、`Range`、`Iterable`、`std.sync.Lock`、`std.ast.Tokens` 等）不由 `validateStdCore` 强制校验；`std_core_known_field_by_name` 的完整名称表、同名重载与同顶层名多声明种类的检查也不在现有生成器实现中。

### 2.9 `StringInterner.internStatic`

```zig
/// 驻留借用切片并返回稳定句柄；不复制文本，`text` 必须存活到 `StringInterner.deinit`。
/// 同一文本已存在时返回既有句柄，不改变其所有权来源。
pub fn internStatic(self: *StringInterner, text: []const u8) std.mem.Allocator.Error!InternedId {
    if (self.map.get(text)) |existing| return existing;
    const id = InternedId.fromIndex(@intCast(self.strings.items.len));
    try self.strings.ensureUnusedCapacity(self.gpa, 1);
    try self.map.put(self.gpa, text, id);
    self.strings.appendAssumeCapacity(text);
    return id;
}
```

`StringInterner.deinit` 只释放 `map`、`strings` 数组与 `arena`，不逐项释放 `strings` 元素。借用切片不在 `arena` 中，因此不需要所有权标记；生命周期由调用方保证。约束：

- `text` 必须来自预编译文件字节，文件的宿主内存必须存活到 `Database.deinit`。
- 不得把固定缓冲数组、临时 `ArenaAllocator` 切片或会被编辑的 `Source` 文本传给 `internStatic`。
- `intern` 与 `internStatic` 共用同一 `map`，相同文本只驻留一次；先 `internStatic` 后 `intern` 命中同一句柄。

### 2.10 声明视图文件

`materializeHeaderSource` 需要返回一个可被 LSP 读取的 `Location`。`Location.file` 必须是 `Source` 中真实存在的文件，且该文件必须能完成 `parse` / `lower` / `ensureExpansions`，否则 `gcTypes` 第 6 步会对它调用 `ensureExpansions` 时失败。

#### 2.10.1 `common.Source` 新方法

`FileKind` 增加 `view`：

```zig
pub const FileKind = enum {
    /// 工作区文件，允许应用 Edit。
    workspace,
    /// 非工作区文件，内容在程序运行期间不变。
    external,
    /// 宏展开产物构成的合成源。
    expansion,
    /// 预编译声明视图：无磁盘路径、只读、不参与包归属。
    view,
};
```

```zig
/// 登记只读声明视图文件：无磁盘路径、内容复制一份、不可编辑、不可转为工作区。
/// 返回的 `FileId` 与普通文件一样可被 `content`/`parse`/`lower` 查询。
pub fn addReadOnlyView(self: *Source, text: []const u8, extra: FileExtraInfo) Error!FileId {
    return self.addInternal(.view, null, null, text, extra);
}
```

`openForEdit` 对 `.view` 返回 `error.ReadOnlyFile`；`FileKind.view` 的文本由 `File.text` 拥有，`File.deinit` 正常释放。

#### 2.10.2 避免包归属污染

视图文件不带 `package` 头，`packageOfFile` 对其返回 `error.InvalidFileId`：

```zig
pub fn packageOfFile(self: *Database, file: common.FileId) PlatformError!PackageId {
    if (self.source.get(file)) |f| {
        if (f.kind == .view) return error.InvalidFileId;
    }
    // ... 原有逻辑
}
```

以下位置在调用 `packageOfFile` 前跳过 `.view`，否则会得到 `InvalidFileId` 或把视图文件登记进默认包：

- `resolve/package.zig` 的 `buildPackageState` 中两处 `db.source.iterator()` 遍历（展开前置校验与 `pkg_files` 收集）。
- `resolve/package.zig` 的 `collectPackageMacroNames` 与 `collectPackageAnnotationNames`：当前均直接遍历 `db.source`，并跳过合成源（`expansionOrigin != null`）与 `.view` 文件。
- `Database.hasSourceFilesFor`。
- `Database.refreshSamePackageExpansions` 与 `Database.refreshCrossPackageMacroCallers`。
- `view/Queries.zig` 的 `references` 候选文件遍历。

`gcTypes` 第 2 步的合成源收集与第 6 步的 `ensureExpansions` 不需要跳过：视图文件的 `expansionOrigin` 为 `null`，第 6 步重跑展开对无宏文本无副作用。

#### 2.10.3 `Database` 视图接口

```zig
/// 预编译声明视图缓存条目。
pub const PreloadView = struct {
    file: common.FileId,
    name_range: common.TextRange,
};

/// 登记预编译声明视图文件：内容已由 `View` 生成，作为 `FileType.Header` 只读文件挂载。
/// 不触发包级失效、不推进包归属、不改变 `std_core_source_pending`。
pub fn addPreloadViewFile(self: *Database, text: []const u8) PlatformError!common.FileId;

/// 查询 `def` 已登记的声明视图文件；未登记时返回 `null`。
/// 渲染与登记由 `View.materialize` 完成，`Database` 不依赖视图打印器。
/// 返回值在 `Database` 生命周期内稳定；视图文本不变，`gcTypes` 不删除该文件。
pub fn preloadViewFileId(self: *const Database, def: DefId) ?common.FileId;

/// 判定文件是否为预编译声明视图。
pub inline fn isPreloadViewFile(self: *const Database, file: common.FileId) bool {
    return self.preload_view_files.contains(file);
}
```

`Database` 增加字段：

```zig
/// `DefId` 到声明视图的缓存。
preload_views: std.AutoHashMapUnmanaged(DefId, PreloadView) = .empty,
/// 视图文件到 `DefId` 的反向索引；未绑定 `DefId` 时为 `null`。
preload_view_files: std.AutoHashMapUnmanaged(common.FileId, ?DefId) = .empty,
```

`addPreloadViewFile` 的实现顺序：

1. `fid = try source.addReadOnlyView(text, .{ .typ = .Header })`。
2. `fs = try createFileState(fid)`，`fs.last_pkg = null`，`fs.last_decl_fp = null`。
3. `try ensureExpansions(fid)`：解析、lower、设置 `expanded_version`，满足 `gcTypes` 的展开前置校验。
4. `try preload_view_files.put(gpa, fid, null)`。
5. 任一步失败时移除 `file_states`、`Source` 槽位与缓存条目。

不调用 `attachNewFileState`，因为它会调用 `packageOfFile` 与 `invalidatePackageDecls`。

`removeFile` 增加缓存清理：

```zig
if (self.preload_view_files.fetchRemove(file)) |kv| {
    if (kv.value) |def| _ = self.preload_views.remove(def);
}
```

清理放在 `fs` 销毁与 `source.remove` 之前。

#### 2.10.4 查询入口守卫

视图文件只用于文本展示与跳转目标，不参与名字解析。以下入口在 `file` 为视图文件时直接返回空结果，避免 `resolve` 触发 `packageOfFile(InvalidFileId)`：

```zig
pub fn symbolAt(db: *Database, file: common.FileId, offset: u32) PlatformError!?SymbolView;
pub fn scopeAt(db: *Database, file: common.FileId, offset: u32) PlatformError!?ScopeView;
pub fn completionsAt(
    db: *Database,
    alloc: std.mem.Allocator,
    file: common.FileId,
    offset: u32,
) PlatformError![]CompletionCandidate;
pub fn allDiagnostics(
    db: *Database,
    alloc: std.mem.Allocator,
    file: common.FileId,
) PlatformError![]common.Diagnostic;
```

- `symbolAt` / `scopeAt`：`if (db.isPreloadViewFile(file)) return null;`
- `completionsAt`：返回长度为 0 的切片。
- `allDiagnostics`：返回长度为 0 的切片。
- `references`：由 `symbolAt` 返回 `null` 自然得到空结果；候选文件遍历显式跳过视图文件。

`fileContent`、`syntaxRoot`、`positionOf`、`offsetOf` 仍正常工作，LSP 可以读取视图文件文本并在其中定位。

### 2.11 声明视图生成

`View.zig`：

```zig
/// 渲染结果；`text` 由 `alloc` 分配，`name_range` 指向名字 token。
pub const Rendered = struct {
    text: []const u8,
    name_range: common.TextRange,
};

/// 按需生成 `def` 的只读声明视图并登记到 `Database`；不支持视图的声明返回 `null`。
pub fn materialize(db: *Database, def: DefId) PlatformError!?PreloadView;

/// 把声明渲染为可解析的 Cangjie 头文件文本；返回文本与声明名在文本中的字节区间。
pub fn render(
    db: *Database,
    alloc: std.mem.Allocator,
    def: DefId,
) PlatformError!?Rendered;
```

渲染规则：

| 声明 | 文本形态 | 名称区间 |
|---|---|---|
| `class_` / `struct_` / `enum_` / `interface_` | 可见性 + 关键字 + 名称 + 类型形参 + 父类型 + `{ }` | 类型名 |
| `func_` | 可见性 + `(operator )?func` + 名称 + 形参 + `: Ret` | 函数名；运算符声明带 `operator`；`main` 用 `main(...)` |
| `method` | 所属容器内同上 | 方法名 |
| `constructor` | 所属容器内 `init(...)` | `init` |
| `primary_ctor` | 所属容器内 `Owner(...)` | 构造器名 |
| `finalizer` | 所属容器内 `~init()` | `~init` |
| `prop` | 所属容器内 `prop name: Ty` | 属性名 |
| `field` | 所属容器内 `let name: Ty` 或 `var name: Ty` | 字段名 |
| `variable` / `constant` | 顶层 `let` / `var` / `const` + 名称 + `: Ty` | 变量名 |
| `enum_variant` | 所属 `enum` 内 `Name` 或 `Name(T1, T2)` | 构造器名 |
| `type_alias` | `type Alias<T> = Target` | 别名 |
| `extend_` | `extend<T> Target <: Iface { }` | `extend` 关键字 |
| `primary_ctor_field` | 所属容器内 `let name: Ty` | 字段名 |
| `macro_` / `builtin_type` | 不生成 | — |

通用规则：

- 顶层声明：输出前导文档注释、可见性与修饰符、声明头，无函数体。
- 成员声明：先输出所属名义类型/扩展块的头部与左花括号，再输出该成员，最后右花括号。成员声明依赖宿主类型形参，必须带容器。
- `main`：`main(): Ret { }` 或 `main() { }`；`main` 在部分解析路径上要求函数体，空块保证可解析，名称区间指向 `main` 关键字。
- `macro_`、`builtin_type`：返回 `null`；宏视图无法脱离宏实现独立成立。
- 函数体、访问器体、默认值一律省略；`FileType.Header` 允许无函数体声明。
- 不输出 `package` 头、不输出 `import`、不输出 `@When`、不输出宏调用。
- 类型文本统一调用 `symbol_view.formatType(db, alloc, ty)`；返回类型、形参类型、字段类型、父类型、扩展目标与接口都使用该函数。
- 名称区间精确指向声明的名字 token：类型/函数/属性/字段名、枚举构造器名、`main` 关键字、`extend` 关键字、`init` / `~init` 名字。
- 形参名、类型形参名、`where` 约束可以省略到只保留解析所需部分；省略不得改变名称 token 位置。
- 嵌套深度上限 32；超过时返回 `null`，避免恶意类型导致递归层级失控。

`render` 的结果分配于临时 `ArenaAllocator`，`addPreloadViewFile` 复制文本后临时池释放。`PreloadView` 只保存 `FileId` 与名称区间。

`materialize` 的缓存流程：

1. `db.preload_views.get(def)` 命中时直接返回。
2. `render` 得到文本与区间。
3. `fid = db.addPreloadViewFile(text)`。
4. `db.preload_views.put(def, .{ .file = fid, .name_range = range })`。
5. 更新 `db.preload_view_files.getPtr(fid).? = def`。

`Chain.materializeHeaderSource` 返回 `Location{ .file = view.file, .range = view.name_range }`。

视图文件不带包头，`resolve` / `typeCheckItem` 不可用于它；LSP 只读取文本与语法树。若宿主需要对视图文件做语义查询，必须先复制回工作区，不在本设计范围内。

### 2.12 wasm32-freestanding 约束

`analysis` 的 `check` 步骤以 `zig build check -Dtarget=wasm32-freestanding` 编译 `src/root.zig`。新增模块必须满足：

- `Format.zig`、`Bundle.zig`、`Chain.zig`、`View.zig` 不导入 `std.fs`、`std.Io`、`std.process`、`std.json`、`std.time`。
- 不读取文件、不打开目录、不创建进程、不写日志。`Bundle.parse` 只接收 `[]const u8`。
- 哈希使用 `std.crypto.hash.sha2.Sha256`，纯 Zig 实现，不依赖 libc。
- 所有分配通过传入的 `std.mem.Allocator`；加载器不持有 WASM 线性内存之外的指针。
- `total_size` 与所有段位置在加载时收窄为 `usize` 并检查 `<= std.math.maxInt(u32)`；`wasm32` 地址空间不能表示更大的文件。
- `Chain.init` 接收 `[]const []const u8`，由宿主把文件字节放入 WASM 线性内存。推荐宿主导出：

```text
wasm_alloc(len: u32) -> ptr: u32
wasm_free(ptr: u32, len: u32) -> void
lsp_init(
    bundles_ptr: u32,      // []const []const u8 的线性内存表示
    bundle_count: u32,
    db_config_ptr: u32,
    db_config_len: u32,
) -> i32
lsp_deinit() -> void
```

宿主约定：

- 每个 bundle 的字节读到 `wasm_alloc` 返回的缓冲区，按 8 字节对齐。
- `bundles_ptr` 指向 `bundle_count` 个 `{ ptr: u32, len: u32 }` 结构；结构体本身也由 `wasm_alloc` 分配。
- 调用 `lsp_init` 后，全部 bundle 字节必须保持有效，直到 `lsp_deinit` 返回。
- `lsp_deinit` 先 `db.deinit()`，再 `chain.deinit()`，最后 `wasm_free` 全部 bundle 字节。
- 生成器不编译进 wasm：`analysis/build.zig` 只在 `target.result.os.tag != .freestanding` 时创建 `gen_preload`。

`Bundle.parse` 在 wasm 上不做 mmap、不做流式读取；整文件已在内存中，哈希与解析各一次线性扫描。

### 2.13 错误处理

| 条件 | 错误 | 处理 |
|---|---|---|
| magic 不符 | `InvalidMagic` | 拒绝文件，不退回源码 |
| `format_version != 1` | `UnsupportedFormatVersion` | 拒绝文件，宿主提示升级生成器 |
| `total_size` 越界 | `InvalidTotalSize` | 拒绝文件 |
| 哈希不符 | `ChecksumMismatch` | 拒绝文件，视为损坏 |
| 段表越界/重叠/重复 | `InvalidSectionTable` / `SectionOutOfBounds` / `DuplicateSection` | 拒绝文件 |
| 缺必需段 | `MissingSection` | 拒绝文件 |
| 字符串 id 越界 | `InvalidStringId` | 拒绝文件 |
| 包路径重复 | `DuplicatePackageInBundle` / `DuplicatePackageProvider` | 拒绝 Chain 构造 |
| 包依赖不在 Chain | `MissingDependency` | 生成器在写出前拒绝；运行时只在符号路径解析时按 `UnknownPackage` 处理 |
| 加载中再次加载同包 | `PackageCycle` | 中止当前加载，释放半成品 |
| 已加载包被再次加载 | `PackageAlreadyLoaded` | 中止当前加载 |
| 符号路径找不到包 | `UnknownPackage` | 中止当前加载 |
| 符号路径找不到声明 | `UnknownSymbol` | 中止当前加载 |
| 类型池引用乱序/未知 tag | `InvalidTypeRecord` / `TypeDependencyOrder` | 拒绝文件 |
| 声明记录非法 | `InvalidDefRecord` | 拒绝文件 |
| 视图无法生成 | `ViewUnavailable` / `null` | `materializeHeaderSource` 返回 `null`，跳转失败 |

损坏文件不得部分挂载：`Bundle.loadPackage` 用 `errdefer` 释放 `PackageState`，`Chain.loadPackage` 用 `defer` 从 `loading` 移除；`Database.packageState` 只在 `loadPackage` 成功后写入 `packages`。

### 2.14 内存所有权

| 对象 | 所有者 | 生命周期 |
|---|---|---|
| 文件字节 `[]const u8` | 宿主 | 从 `Chain.init` 到 `Database.deinit` 返回 |
| `Bundle` 解析表 | `Chain` | `Chain.deinit` |
| `StringInterner` 中的借用字符串 | 文件字节 | 到 `Database.deinit` |
| `PackageState` 及 `arena` 内全部切片/哈希表 | `Database.packages` | 包卸载或 `Database.deinit` |
| `TypeId` | `TypeInterner` | 到 `gcTypes` 或 `Database.deinit` |
| 视图文本 | `common.Source` 的 `File.text` | 到 `removeFile` 或 `Database.deinit` |
| `PreloadView` 缓存 | `Database` | 到 `removeFile` 或 `Database.deinit` |

`Chain.deinit` 只释放解析表，不读取文件字节。宿主可以在 `Database.deinit` 返回后立即释放字节，再调用 `Chain.deinit`；`Database` 存活期间字节必须保持有效。

### 2.15 加载器测试清单

- `Bundle.parse`：合法最小文件（0 声明、1 包）、多包文件、空标签、未知段忽略、尾部填充忽略。
- 结构错误：1.21 的全部错误分支；每个错误后 `Bundle` 不泄漏。
- `Chain.init`：重复包、`$builtin` 路径、空 bundle 列表（允许，但 `mountStdCore` 退回 bootstrap）；未挂载 `direct_deps` 不构成失败。
- 加载：同包 tag 0 自引用、同文件 tag 1 前向引用未加载包、跨文件 tag 2 加载、菱形依赖、A↔B 循环。
- `PackageState`：`defs` 索引与 `id.idx` 一致、owner/members、`member_to_owners` 只含 `.method`/`.prop`/`.field`、`files`/`file_defs`/`imported_enum_ctors`/`diagnostics` 为空、`direct_deps` 已驻留。
- `top_exports`：同名重载 `ordinal` 命中正确条目、重导出 `source_file == null`、`exported_name` 与 key 一致。
- 类型池：全部 tag 往返、`type_param.owner` 本地校验、`class_this` 种类校验、`nominal` 跨包 `DefRef`。
- `KnownDefs`：含 `std.core` 的 Chain 绑定全部已知字段；缺 `Object`/`Any` 的包被生成器拒绝；`Option` 的 `Some`/`None` 正确绑定。
- `gcTypes`：加载两个预编译包、强制 `packageState`、执行 `gcTypes`、断言 `DefId` 不变、`known` 句柄重绑、非 core 包仍可查询、视图文件仍在。
- 重入：在 `loadPackage` 内解析外部路径触发嵌套加载、循环触发 `PackageCycle`、失败后 `loading` 为空且无半成品包。
- `StringInterner`：`internStatic` 同文本去重、`deinit` 不释放借用字节（用带哨兵的分配器验证）。
- 视图：类方法、扩展成员、枚举构造器、主构造器字段、类型别名、`main` 的视图可解析；名称区间指向正确 token；重复请求命中缓存；`removeFile` 清理缓存；`gcTypes` 后仍可读取；不设置 `std_core_source_pending`；`buildPackageState(default)` 不包含视图文件。
- 查询守卫：`symbolAt`/`scopeAt`/`completionsAt`/`allDiagnostics` 对视图文件返回空；`fileContent`/`syntaxRoot` 正常。
- wasm：`zig build check -Dtarget=wasm32-freestanding` 通过；加载器单测只使用字节数组。

### 2.16 现行实现对应的代码位置

- `common/src/source/File.zig`：`FileKind` 包含 `workspace`、`external`、`expansion`、`view`。
- `common/src/source.zig`：提供 `Source.addReadOnlyView` 与 `addExpansion`；`openForEdit` 对 `view` 与 `expansion` 返回 `error.ReadOnlyFile`，外部文件可单向转为工作区文件。
- `analysis/src/db/FileState.zig`：`PlatformError` 并入 `Format.Error`。
- `analysis/src/interner/StringInterner.zig`：提供 `internStatic`（借用切片去重驻留）。
- `analysis/src/db/PackageState.zig`：`PackageState` 不包含任何 lint 字段（不再有 `lint_package_cache`/`lint_cache_arena`）；`CallableParamSig` 带 `is_raw: bool = false`，但预编译文件格式不持久化该位（加载后恒为 `false`）。
- `analysis/src/db/Database.zig`：提供 `preload_views`、`preload_view_files` 字段与 `deinit`；提供 `addPreloadViewFile`、`preloadViewFileId`、`isPreloadViewFile`；`packageOfFile` 对 `view` 返回 `InvalidFileId`；`removeFile` 清理视图缓存；`gcTypes` 重挂全部 Provider 包；`Database.init`/`gcTypes` 调用 `installBuiltinTypeDocs`。
- `analysis/src/resolve/package.zig`：`buildPackageState`、`collectPackageMacroNames`、`collectPackageAnnotationNames` 跳过 `view` 文件（后两者还跳过合成源）。
- `analysis/src/db/Database.zig`：`hasSourceFilesFor`、`refreshSamePackageExpansions`、`refreshCrossPackageMacroCallers` 跳过 `view` 文件。
- `analysis/src/view/Queries.zig`：四个查询入口对 `view` 文件返回空；`references` 候选遍历跳过 `view`。
- `analysis/src/root.zig`：导出 `preload` 子模块。
- `analysis/build.zig`：非 freestanding 分支增加 `gen_preload`（导入 `analysis`、`analysis_macro`、`common`、`frontend`）与 `project_check`（额外装配 `lint`）。
- `analysis/src/preload/Format.zig`、`Bundle.zig`、`Chain.zig`、`View.zig` 与 `analysis/src/tools/gen_preload.zig` 已存在；其中 `Format.zig` 只依赖 `std`。

### 2.17 端到端验收

1. `gen_preload --manifest build/preload.zon --verify` 生成 `std.core` 与 `std.collection` 两个文件。
2. 新建 `Database`，`DatabaseConfig.preload_provider = Chain.provider()`，`Chain` 载入两个文件。
3. `Database.init` 成功，`std.core` 来源的 `types.known` 句柄全部非空，`std.core.String` 等查询返回预编译 `DefId`。
4. 工作区文件 `import std.collection.*`，`allDiagnostics` 无错误；`symbolAt` 对 `ArrayList` 返回签名与文档。
5. `definition` 跳转到声明视图文件，`fileContent` 可读，`positionOf` 定位到名字 token。
6. 调用 `gcTypes`，重复步骤 3 到 5，`DefId` 与 `known` 句柄保持可用。
7. `zig build check -Dtarget=wasm32-freestanding` 与 `zig build test` 通过；`zig fmt --check` 无输出。
