# `analysis` 公共 API 说明

`analysis` 是面向仓颉语言的按需语义分析与增量查询数据库子包，纯内存无宿主磁盘 I/O 依赖，支持本地执行与 `wasm32-freestanding` 目标。

## 目录结构

- `analysis/build.zig` 与 `analysis/build.zig.zon`：子包构建脚本与依赖声明
- `analysis/src/root.zig`：模块入口与核心类型重导出
- `analysis/src/ids.zig`：全局驻留句柄、包/定义/作用域/类型句柄、可见性与访问域
- `analysis/src/interner/`
  - `StringInterner.zig`：字符串驻留池与包/模块树驻留池
  - `TypeInterner.zig`：全局去重类型池（含基础类型、`VArray`、`CPointer` 文档注释槽位）
- `analysis/src/lint_bridge.zig`：`analysis` 与上层 `lint` 之间的可选桥接接口 `Bridge`（解析钩子、单文件 lint 诊断查询、已校验快速修复转发、文件/包/全量缓存失效回调）及回调契约（禁止重入 `parse`/`allDiagnostics`、禁止重置调用方内存池、失效通知触发点）；`analysis` 库不依赖 `lint`，未挂载桥接时全部 lint 能力关闭，解析期 lint 诊断与普通解析诊断分离且随桥接上下文失效。
- `analysis/src/db/`
  - `FileState.zig`：`PlatformError`、`FileStorageState`、`FileDeclFingerprint`、文档注释提取与 `FileQueryState` 五个单文件内存池
  - `CompactState.zig`：`Residence`、`TextFingerprint`、`SymbolSnapshot`、`PublicSymbol`、`DefLocation` 与压缩元数据
  - `PackageState.zig`：`PackageState`、`DefOrigin`、`DefEntry`、`NominalHeader`、`TypeAliasHeader`、`CallableHeaderSig`
  - `PreloadIndex.zig`：`PackageIndexProvider` 预编译索引接入协议与内置 `std.core` 引导
  - `Database.zig`：`Database` 增量编排、两级失效、三色推导缓存、`lint_bridge` 桥接与通知方法、`refreshMacroDefId` 与聚合查询入口；展开编排的
    `ensureExpansions`/`destroyExpansions`/`mapToOrigin`/`mapToOriginExact` 只转发到 `ExpansionStore.zig`
  - `ExpansionStore.zig`：宏展开编排（根调用解析与提交、合成源登记与销毁、`mapToOrigin` 位置回溯）
- `analysis/src/builtin/`
  - `Catalog.zig`：不可变内置目录包 `$builtin`，为五个内置类型登记声明、固定 `DefId` 与 `KnownDefs` 句柄，在 `Database.init` 与 `gcTypes` 中安装/重装；`std.core` 由源码替换后重建 `CType` 父类型
  - `Annotations.zig`：内置注解描述表（位置、实参规则、重复策略、模块范围）与 `allows`/`acceptsArgCount`/`firstDuplicate` 查询
- `analysis/src/resolve/`
  - `access.zig`：包/成员/扩展访问权限检查与公开签名低可见性暴露检查
  - `scope.zig`：九级词法作用域树、`VisibleExtendIndex` 与 `FileResolveData`
  - `package.zig`：`buildPackageState`（包级声明汇聚、重导出、循环拦截与声明头构建）
  - `file.zig`：`resolveFile`（作用域树、显式类型消解与有序早绑定段级定位表）
- `analysis/src/platform/`
  - `WhenConfig.zig`：`@When` 条件配置（内置键取值集合、`cjc_version` 版本解析、自定义键可能取值与逐文件覆盖）
  - `When.zig`：`@When` 求值（声明、导入、语句与形参过滤，条件诊断与配置校验）
- `analysis/src/typeck/`
  - `literal.zig`：数值字面量范围校验与具体类型优先级比较
  - `subtype.zig`：`isSubtype`、`isTypeEqual`、`Option` 自动装箱、`promote` 与 `downgrade`
  - `join_meet.zig`：`computeJoin`（LUB）与 `computeMeet`（GLB）
  - `solver.zig`：支持嵌套类型变量 `SolverTyId` 的局部约束求解器 `LocalSolver`
  - `lambda.zig`：Lambda 双向推导与 `unsolvedAsQuest`
  - `builtin_expr.zig`：数组字面量、`??`、`Range`、`for-in`、字符串插值、`try`、`spawn`、`synchronized`
  - `builtin_type.zig`：`CPointer` 元素 `CType` 校验、`CFunc` 签名校验、`VArray` 元素与长度校验
  - `overload.zig`：分级重载决议与无限定枚举构造器过滤
  - `checker.zig`：`ItemChecker` 与 `typeCheckItem` 项级双向检查与晚绑定
- `analysis/src/tools/gen_preload.zig`：预编译索引生成器（manifest 或单包模式、冻结类型、编码写出与校验）
- `analysis/src/preload/`
  - `Format.zig`：文件头、段标识、错误集合与显式宽度读写游标
  - `Bundle.zig`：单文件结构校验、字符串/包路径/包表解析与 `loadPackage` 反序列化
  - `Chain.zig`：多文件 Provider 组合、包索引、重入与循环检测、导出检索
  - `View.zig`：预编译声明的只读视图文本生成与缓存
- `analysis/src/view/`
  - `SyntaxNode.zig`：只读语法树节点视图
  - `SymbolView.zig`：`SymbolView`、`TypeView`（含文档注释）、`ParamView`、`FnSigView`
  - `ScopeView.zig`：只读作用域视图与可见符号枚举
  - `Queries.zig`：`symbolAt`、`references`、`referencesWithKind`（返回 `ReferenceUse`，两者共用同一引用收集实现，分别按 `(file,range)` 与 `(file,range,kind)` 去重）、`completionsAt`、`allDiagnostics`
- `analysis/src/fix/`
  - `QuickFix.zig`：`quickFix` 入口，按诊断 `id` 分派规则族并冻结 `common.QuickFix` 切片
  - `Text.zig`：行边界、行缩进、空白与标识符区间判定、码点编辑距离
  - `Imports.zig`：顶层导入语句定位、分组导入追加子项、单名与别名导入改写为分组、新语句插入
  - `ImportFixes.zig`：删除不成立的导入声明（顶层整行删除与分组子项删除）
  - `NameFixes.zig`：未定义名字的补导入（顶层符号与枚举类型）与就近更正
  - `ImplFixes.zig`：未实现成员的实现插入与签名类型依赖的具名导入
  - `Schemes.zig`：对 `common` 快速修复方案容器与冻结工具的别名模块

## 预编译索引

`analysis.preload` 提供预编译包符号表的读取与组合：

- `preload.Format`：`assemble` 按 `sections` 写出文件头、段表与 SHA-256；`Cursor`/`Writer` 的读写方法为 `readU8`/`writeU8` 等显式宽度原语。
- `preload.Bundle.parse` 只做结构校验（magic、版本、`total_size`、哈希、段表、字符串越界、包路径重复和 `$builtin` 路径）且不访问 `Database`；`Bundle.loadPackage` 才解析 `DefRef`、类型池与外部符号路径。
- `preload.Chain` 在多文件上建立包索引，同一包被两个文件提供时返回 `DuplicatePackageProvider`。`Chain.provider()` 返回可挂到 `DatabaseConfig.preload_provider` 的句柄；`Chain` 须先于 `Database` 构造、后于 `Database.deinit` 释放，地址不得移动。
- `Database.packageState` 在包缺失时调用 Provider；已挂载的预编译包始终是权威版本，工作区同名源码不会替换它。`gcTypes` 在重置类型池后按包路径段数升序重挂全部 Provider 包，并重新安装基础类型文档注释。
- `Chain.materializeHeaderSource` 基于 `preload.View` 生成 `FileType.Header` 只读视图文件。视图文件 `FileKind` 为 `view`，不参与包归属；`packageOfFile(view)` 返回 `error.InvalidFileId`，调用点须先用 `isPreloadViewFile` 跳过；包构建、同包与跨包展开刷新、`hasSourceFilesFor` 与 `references` 候选遍历同样跳过视图文件，`symbolAt`/`scopeAt`/`completionsAt`/`allDiagnostics` 对它们返回空结果。

生成器 `gen_preload` 支持 manifest 批量模式与 `--package/--root/--output` 单包模式。它先登记依赖源码与目标源码，再对目标包调用 `packageState`，检查目标源文件的聚合诊断（`allDiagnostics`）与所属包诊断、宏包与未展开宏，在 `buildIntermediate` 内联冻结省略的返回类型与变量类型（编码类型时 `Encoder.internType` 拒绝 `err`/`quest`/`ideal_int`/`ideal_float` 哨兵类型），最后通过 `common_io` 模块（`common/src/io.zig`）的 `writeAtomic` 原子写出文件。`--allow-source-diagnostics`（manifest 字段 `allow_source_diagnostics`）只打印源码诊断不阻止生成；`--verify` 在新 `Database` 与 `Chain` 中加载产物并比对声明表、头部表、导出表与扩展表；`--verify-only` 只加载已有文件、不写出。退出码：`0` 成功；`1` 其它错误（参数、配置、诊断门槛、校验失败、内部错误）；`2` 仅写出失败（`OutputError`，写入或重命名失败且临时文件已清理）。

## 诊断修复（quickfix）

`Database.quickFix(alloc, diagnostic) PlatformError![]common.QuickFix` 按诊断生成候选修复方案：

- 外层切片是候选方案，每个 `common.QuickFix` 包含面向用户的 `description`（如 ``rename `x` to `_` ``）与至少一条编辑；外层为空表示没有可用方案。一个方案内的编辑只作用于 `diagnostic.file`，以该文件当前文本为基准、按 `(range.start, range.end)` 升序排列且互不重叠，可以整体交给 `Database.updateFile`。
- 只接受 `FileKind.workspace` 文件上、区间落在文件内容内的诊断；诊断文件已压缩为符号态时返回 `error.FileCompacted`（先于诊断 `id` 与文件类型检查）；诊断 `id` 先由 `Specs.byName` 反查：命中 `Specs` 时由 `ImportFixes`、`NameFixes`、`ImplFixes` 生成方案，已登记但 `switch` 未覆盖的 `id` 与上述前置校验不通过时返回空外层切片；`Specs` 未登记的 `id` 经 `Database.lintQuickFix`（`lint_bridge` 的 `quickFix` 回调）转发到已通过 analysis 侧前置校验的 lint 入口 `lint.fix.quickFixValidated`，由 lint 规则登记与 `fixable` 标记决定是否产出方案。预编译视图文件、完整态外部文件、宏展开合成源及其 `related` 指向合成源的诊断返回空外层切片。
- 规则族与覆盖的 `Id`：`ImportFixes` 覆盖 `sema_package_import_self`、`sema_import_package_unresolved`、`sema_import_cycle`、`sema_import_package_inaccessible`；`NameFixes` 覆盖 `sema_undeclared_identifier`、`sema_undeclared_type_name`；`ImplFixes` 覆盖 `sema_interface_member_must_be_implemented`、`sema_class_need_abstract_modifier_or_func_need_impl`、`sema_need_member_implementation`。
- `NameFixes` 产出 0 到 2 个方案：恰好一个可导入包精确导出该名字时补具名导入（枚举构造器命中的是所属枚举类型名），可见符号里存在唯一最小码点编辑距离（1 到 2）时替换名字。判断标识符是否紧邻同一行的成员访问 `.` 或宏前缀 `@` 时只跳过水平空白，上一行注释末尾的点或 `@` 不影响下一行未定义标识符产出方案。
- `ImplFixes` 产出 0 或 1 个方案：在类型体右花括号前插入全部未实现成员的实现，并按签名里出现的类型依赖补具名导入；返回类型为 `Unit` 时成员体写 `{}`，否则写 `throw Exception()`。
- `Imports` 的合入规则：同包已有分组导入时追加子项，同包已有单名或别名导入时改写为分组，同包已通配符导入时视为完整，同包只有包名导入或没有导入时在导入语句区域插入新语句。

## 内存所有权约定

1. 全局驻留池（`StringInterner`、`PackageInterner`、`TypeInterner`）中的字符串与类型数据仅在 `Database.deinit()` 或 `Database.gcTypes()` 时回收，外部只读切片在数据库有效期内稳定。
2. `PackageState` 内部所有声明头、导出表与文档注释句柄分配于 `PackageState.arena`，包结构发生变更或调用 `gcTypes()` 时整包销毁并递增 `DefId.pkg_gen`。
3. `FileQueryState` 持有五个独立单文件内存池：`ast_hir_arena`、`sema_arena`、`view_arena`、`expansion_arena` 与 `diag_arena`。`Database.updateFile` 在源码实际变更时调用 `invalidateAll`，五池中重置 `ast_hir_arena`、`sema_arena` 与 `view_arena` 三池并递增 `sema_generation`，清空 `expanded_version` 但保留 `expansion_arena` 与 `diag_arena` 两池及展开记录；`invalidateSemaAndView` 只重置 `sema_arena` 与 `view_arena`；`diag_arena` 在每次 `allDiagnostics` 开始时重置。
   `Database.compactFile(file)` 把外部文件压缩为符号态：五池执行 `reset(.free_all)` 使 `queryCapacity() == 0`，清空全部 CST/HIR/解析/语义/诊断/展开字段并递增 `sema_generation`，销毁该文件的全部合成源，可重读文本经 `Source.releaseText` 释放；符号态只保留值字段 `SymbolSnapshot`（自有 arena）与 `TextFingerprint`。`Database.restoreFile` 校验文本指纹后恢复文本、释放快照与指纹、清理 `view_arena` 并重建展开。`compactFile` 与 `restoreFile` 均使此前取得的 `syntaxRoot`/`lower`/`resolve`/`typeViewOf`/`allDiagnostics` 借用结果失效；`filePath` 借用的路径切片在移除文件前有效。
   `parse_diagnostics` 只保存普通词法/语法错误，解析期 lint 诊断单独保存于 `lint_parse_diagnostics`（两者均分配于 `ast_hir_arena`），缓存记录产生 lint 诊断时的 `Bridge.ctx`：未挂载桥接时返回空 lint 解析诊断，挂载/卸载/更换桥接后下一次 `parse` 仅重算或清空 `lint_parse_diagnostics`，不重建语法树、语义层或展开记录。lint 缓存已移出 `FileQueryState` 与 `PackageState`，由 `lint.Session` 的 `FileLintCache`/`PackageLintState` 持有（见 `analysis/LINT.md`）。消费端不得跨这些失效点持有借用视图。
4. 显式传入 `alloc` 的聚合查询（`references`、`referencesWithKind`、`completionsAt`、`allDiagnostics`、`ScopeView.collectVisibleSymbols`）返回的外层切片由调用者使用传入的 `alloc` 释放，元素内部文本与诊断消息借用自对应阶段内存池。`references` 与 `referencesWithKind` 经同一遍历实现产出结果，前者按 `(file, range)` 去重、后者按 `(file, range, kind)` 去重并保留引用性质。`allDiagnostics` 在挂载 lint 桥接时经 `Database.lintFileDiagnostics(file)` 触发单文件 lint 诊断查询（必要时由 `lint.Session` 运行包内全部工作区文件与合成源的 `.decl` 至 `.flow` lint 阶段），返回结果包含 `.linter` 来源诊断并按 `(id, message, file, range, origin)` 去重：`id` 与 `message` 存为内容切片并用 `std.mem.eql` 比较（不因哈希碰撞误删），调用点 lint 诊断与合成源映射出的 lint 诊断归入同一 `.lint_call_site` 来源组参与去重；合成源 lint 诊断经 `mapToOriginExact` 严格映射回调用点，无法精确映射时丢弃，非 lint 合成源诊断映射失败时退回展开记录的根源调用区间。
   `Database.lint_bridge` 为可选桥接字段（`?lint_bridge.Bridge`），由挂载方（`lint.Session.attach()` 或测试）写入，`Database.deinit` 与 `lint.Session.detach()` 清除；`Database.parse` 在挂载时经 `bridge.parseHook` 获取 `frontend.LintHook`（回调分配使用独立临时池，结果深拷贝进 `ast_hir_arena`），`lintFileDiagnostics`/`lintQuickFix` 转发查询与修复。缓存失效通知统一经 `notifyLintInvalidateFile`/`notifyLintForgetFile`/`notifyLintInvalidatePackage`/`notifyLintInvalidateAll`：`notifyLintInvalidateFile` 除写路径与 `gcTypes` 外也会在 `Database.parse`（源码版本变化）与 `typeCheckItem`（`sema_arena` 阈值重置）中触发；`notifyLintForgetFile` 由 `removeFile` 与 `ExpansionStore` 合成源销毁统一调用；`notifyLintInvalidatePackage` 跳过预编译包（与 `invalidatePackageDecls` 一致）；`notifyLintInvalidateAll` 用于 `gcTypes` 与 `deinit`。回调禁止重入同一文件的 `parse`/`allDiagnostics`（重入守卫返回 `error.ReentrantQuery`）或重置调用方 `diag_arena`。
5. `Database.quickFix` 返回的外层切片、每个方案的 `description`、编辑切片与每个 `new_text` 都由调用方传入的 `alloc` 分配，调用者按 `description`、`edit.new_text`、编辑切片、外层切片的次序逐层释放；修复计算中间只借用驻留池与阶段内存池，不向 `view_arena` 追加。

## 条件编译配置

`DatabaseConfig.when`（`analysis.platform.Config`）控制 `@When` 求值：

- `default`：全局默认取值；`os`/`arch`/`backend`/`env` 未设置时沿用 `DatabaseConfig.target`，`cjc_version` 未设置时使用 `0.0.1`，`debug`/`test` 未设置时为 `false`。
- `files`：按文件规范化绝对路径覆盖默认取值；未在文件配置中出现的键继续沿用默认取值。
- `custom`：自定义条件键，每项包含 `name`、可选 `possible_values` 与实际 `value`。

配置中的路径、键名与取值切片借用自调用方，须在 `Database` 生命周期内保持有效。

内置键配置取值不在支持集合内、`cjc_version` 不是 `x.y.z`、自定义键名不是合法标识符或与内置键同名时，文件解析阶段产生 error 诊断；条件中使用的自定义键取值不在 `possible_values` 内时产生 warn 诊断。

`@When` 可修饰顶层声明、容器成员、枚举构造器、`import`、块内局部声明与函数/构造器形参；条件无法求值时被修饰内容按非活跃处理。

### feature 启用表

`DatabaseConfig.features`（`?common.features.FeatureSet`，默认 `null`）控制前端与语义分析对语言版本、实验性特性与语言方言的处理：

- `null` 使用内置默认总表 `common.features.default_set`。
- 非 `null` 时这份总表完全替代默认总表，默认的 `hw/rune_literal` 也不再生效。
- `Database.init` 由总表派生 `Database.lexer_features`、`Database.parser_features` 与 `Database.sema_features` 三张部分表并保存完整总表 `Database.feature_set`，启用表在实例生命周期内固定，缓存不需要按 feature 失效。
- 默认总表只启用 `hw/rune_literal`；`opencj/global_embed_api`、`cjmp/java:1.0`、`cjmp/objc:1.0` 与 `cjcj/cffi:1.0` 默认都不启用，需要调用方显式传入包含它们的总表。

| 字段 | 说明 |
| :--- | :--- |
| `Database.lexer_features: common.features.PartTable` | lexer 部分表，`Database.parse` 的词法分析使用它。 |
| `Database.parser_features: common.features.PartTable` | parser 部分表，当前为声明性派生；内置注解识别读取完整总表 `Database.feature_set`。 |
| `Database.sema_features: common.features.PartTable` | sema 部分表，`Database.rawArrayVisible` 等语义分析侧的 feature 判定读取它。 |
| `Database.feature_set: common.features.FeatureSet` | 完整总表，`Database.parse` 交给 `Parser.newWithFeaturesAndLint`，lowering 通过 `frontend.lowerFileWithFeatures` 使用。 |

`Database.parse` 用 `frontend.lexer.Lexer.newWithTableAndLint(text, self.lexer_features, lint_hook, file)` 做词法分析，随后用同一份总表构造 `frontend.parser.Parser.newWithFeaturesAndLint(..., self.feature_set, lint_hook, file)`：`DatabaseConfig` 不再包含 `lint` 字段，挂载了 `Database.lint_bridge` 时由 `bridge.parseHook` 返回可选的 `frontend.LintHook` 与临时诊断列表，词法与语法阶段 lint 诊断追加进独立的 `lint_parse_diagnostics`（不写入 `parse_diagnostics`）；未挂载时 `lint_hook` 为 `null`。首轮词法、字符串插值的二次词法分析与内置注解识别因此共用同一份启用表。`Database.lower` 调用 `frontend.lowerFileWithFeatures(..., self.feature_set)`，`HIR Annotation.builtin` 按同一张总表填充。

`@When` 自定义条件键的合法标识符判定使用 `Database.lexer_features`（`analysis.platform.WhenConfig.isPlainIdentifierWithTable`）。启用 `hw/effect:1.0` 后 `perform`、`handle`、`resume`、`throwing` 按关键字做词法分析，不能再作为自定义条件键。

### 内建嵌入 API 与互操作注解的 feature 门控

`Database` 提供两个包级判定入口：

```zig
pub fn isStdCorePackage(self: *const Database, pkg: PackageId) bool;
pub fn rawArrayVisible(self: *const Database, pkg: PackageId) bool;
```

- `isStdCorePackage` 按包路径逐段比较 `std.core`。
- `rawArrayVisible` 在 `sema_features.contains(.opencj_global_embed_api)` 为真时对任意包返回 `true`，否则只在 `std.core` 包内返回 `true`。

`RawArray` 的可见性按 `rawArrayVisible` 判定：默认配置下普通包内写 `RawArray<Int64>` 不解析为内建类型，报告“未找到指定的类型名称”；`package std.core` 中的同名写法正常解析；启用 `opencj/global_embed_api` 后普通包同样可用。默认配置下同名用户声明（如 `class RawArray<T>`）按普通名称查找解析，不被内建类型遮蔽。

Java 与 Objective-C 互操作注解由 `feature_set` 通过 parser 与 lowering 门控：默认配置下 `@Java`、`@ObjC` 等不属于生效的内置注解，parser 按声明位置宏调用处理，lowering 的 `Annotation.builtin` 保持 `null`，包级检查因宏未定义产生 `name_res` 错误；启用 `cjmp/java:1.0` 或 `cjmp/objc:1.0` 后，对应组按注解节点解析并填充 `Annotation.builtin`，分析阶段不再把注解当作宏调用。`@ForeignName`、`@ForeignGetterName`、`@ForeignSetterName` 不受 feature 影响。

cjcj 方言的 `cjcj/cffi:1.0` 同样通过 `feature_set` 门控：启用后 `@C` 接受 `align` 与 `packed` 布局实参，`@NoHeapAlloc`、`@NoWriteBarrier`、`@NoWriteBarrierRec`、`@NoStackGrow`、`@SystemStack` 按内置注解解析；默认配置下这些名称不是内置注解，`@C` 不接收实参。

## 位置转换

`Database` 提供两套位置转换接口，直接转发到 `common.Source`：

- `positionOf` / `offsetOf`：列以 UTF-8 字节计；被查询文件处于符号态时返回 `error.FileCompacted`。
- `encodedPositionOf` / `offsetOfEncoded` / `encodedLineLength`：列以 `common.Encoding` 指定的单位计（`utf8` 或 `utf16`），供 LSP 边界使用。UTF-16 换算表在首次调用时按需构建，编辑之后下一次调用重建，纯 ASCII 文本不分配表条目；被查询文件处于符号态时返回 `error.FileCompacted`。

## 文件存储态与符号压缩

外部文件（`FileKind.external`）可以经 `Database.compactFile(file)` 进入符号态（`Residence.symbol_only`）：

- `Database.compactFile(file) PlatformError!void`：要求文件类型为 external 且文本驻留；全部可失败步骤（展开准备、包状态与解析、快照、文本指纹、合成源后代预收集与槽位预留）在提交阶段之前完成，提交阶段不分配。成功返回时五池容量为 0、派生字段为空，`fileStorageState` 返回 `.symbol_only`；`extra.reloadable && path != null` 时文本被释放，否则保留驻留文本。已处于符号态时幂等成功；包状态已销毁且同包存在符号态文件时返回 `error.FileCompacted`；异常底层组合（`.full` 且文本已释放）返回 `error.ContentReleased`。
- `Database.restoreFile(file, text) PlatformError!void`：要求文件类型为 external。符号态且文本已释放时需传入匹配长度与 128 位双路 Wyhash 的原文，否则返回 `error.ContentReleased` 或 `error.ContentMismatch`；虚拟文件（文本驻留）可使用 `null` 恢复。恢复成功后释放快照与指纹、清理 `view_arena`、调用 `ensureExpansions` 重建展开；重建失败时保持 `.full` 且文本驻留，可通过再次 `restoreFile(file, null)` 重试。完整态重复恢复为幂等校验。
- `Database.openForEdit(file) PlatformError!void`：view/expansion 返回 `error.ReadOnlyFile`；workspace 幂等成功；external 文本驻留（含虚拟符号态，先内部恢复完整态）单向转为 workspace；文本已释放返回 `error.ContentReleased`；转换后不可再压缩。
- `Database.fileStorageState(file) PlatformError!FileStorageState`：返回 `{ residence, text_resident }`。`Database.filePath(file) PlatformError!?[]const u8`：返回借用路径切片，view/expansion/无路径工作区为 `null`。
- 文本释放与恢复的底层原语位于 `common.Source`：`releaseText`、`restoreText`、`isTextResident`；两者均递增 `File.version`。
- 符号态查询边界：`parse`/`lower`/`resolve`/`declCheck`/`typeCheckItem`/`syntaxRoot`/`greenToHir`/`fileContent`/六个位置与行号入口/`allDiagnostics`/`lintFileDiagnostics`/`quickFix`/`symbolAt`/`scopeAt`/`completionsAt` 对符号态文件返回 `error.FileCompacted`；`packageOfFile`、`fileStorageState`、`filePath` 走快照；存活 `PackageState` 的符号查询（`getDef`、`nominalHeaderOf`、`typeAliasHeaderOf`、`callableHeaderSig`、`propTypeOf`、`typeDocOf`、`nominalModel`、`refreshMacroDefId`、`resolveDefLocation`、`typeViewOf`）保持可用；`returnTypeOf`/`varTypeOf` 的省略类型推导在符号态返回 `error.FileCompacted`。包状态被销毁后，含符号态文件的包调用 `packageState` 返回 `error.FileCompacted`，下游包重建遇到该错误时向上传播。
- 快照 `SymbolSnapshot` 自有 `arena` 保存公开符号摘要、全部本文件声明的定义名位置、活跃顶层宏名、`@Annotation` 类名与注解别名目标；不保存 `TypeId`，不引用五池、文本或 `PackageState.arena`。同包宏名与注解类名收集器读取符号态文件的快照贡献，不触发 `lower`。
- 内存所有权的补充：`FileQueryState.snapshot` 为值字段，`FileQueryState.deinit` 调用其 `arena.deinit()`；`TextFingerprint` 为纯值；`SymbolSnapshot.locations` 在 `mapToOrigin` 失败且源文件不是本文件时跳过条目，避免保存指向已销毁合成源的 `FileId`。
