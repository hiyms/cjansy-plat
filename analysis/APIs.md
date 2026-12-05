# `analysis` 公共 API 说明

`analysis` 是面向仓颉语言的按需语义分析与增量查询数据库子包，纯内存无宿主磁盘 I/O 依赖，支持本地执行与 `wasm32-freestanding` 目标。

## 目录结构

- `analysis/build.zig` 与 `analysis/build.zig.zon`：子包构建脚本与依赖声明
- `analysis/src/root.zig`：模块入口与核心类型重导出
- `analysis/src/ids.zig`：全局驻留句柄、包/定义/作用域/类型句柄、可见性与访问域
- `analysis/src/interner/`
  - `StringInterner.zig`：字符串驻留池与包/模块树驻留池
  - `TypeInterner.zig`：全局去重类型池（含基础类型、`VArray`、`CPointer` 文档注释槽位）
- `analysis/src/db/`
  - `FileState.zig`：`PlatformError`、`FileDeclFingerprint`、文档注释提取与 `FileQueryState` 三级内存池
  - `PackageState.zig`：`PackageState`、`DefOrigin`、`DefEntry`、`NominalHeader`、`TypeAliasHeader`、`CallableHeaderSig`
  - `PreloadIndex.zig`：`PackageIndexProvider` 预编译索引接入协议与内置 `std.core` 引导
  - `Database.zig`：`Database` 增量编排、两级失效、三色推导缓存与聚合查询入口；展开编排的
    `ensureExpansions`/`destroyExpansions`/`mapToOrigin` 只转发到 `ExpansionStore.zig`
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
- `analysis/src/tools/project_check.zig`：包级检查命令行（解析、消解、类型检查、宏展开与诊断汇总）
- `analysis/src/view/`
  - `SyntaxNode.zig`：只读语法树节点视图
  - `SymbolView.zig`：`SymbolView`、`TypeView`（含文档注释）、`ParamView`、`FnSigView`
  - `ScopeView.zig`：只读作用域视图与可见符号枚举
  - `Queries.zig`：`symbolAt`、`references`、`completionsAt`、`allDiagnostics`

## 内存所有权约定

1. 全局驻留池（`StringInterner`、`PackageInterner`、`TypeInterner`）中的字符串与类型数据仅在 `Database.deinit()` 或 `Database.gcTypes()` 时回收，外部只读切片在数据库有效期内稳定。
2. `PackageState` 内部所有声明头、导出表与文档注释句柄分配于 `PackageState.arena`，包结构发生变更或调用 `gcTypes()` 时整包销毁并递增 `DefId.pkg_gen`。
3. `FileQueryState` 持有三个独立单文件内存池：`ast_hir_arena`、`sema_arena`、`view_arena`。`Database.updateFile` 在源码实际变更时重置单文件内存池，消费端不得跨 `updateFile` 持有借用视图。
4. 显式传入 `alloc` 的聚合查询（`references`、`completionsAt`、`allDiagnostics`、`ScopeView.collectVisibleSymbols`）返回的外层切片由调用者使用传入的 `alloc` 释放，元素内部文本与诊断消息借用自对应阶段内存池。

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
| `Database.feature_set: common.features.FeatureSet` | 完整总表，`Database.parse` 交给 `Parser.newWithFeatures`，lowering 通过 `frontend.lowerFileWithFeatures` 使用。 |

`Database.parse` 用 `frontend.lexer.Lexer.newWithTable(text, self.lexer_features)` 做词法分析，随后用同一份总表构造 `frontend.parser.Parser.newWithFeatures(..., self.feature_set)`；首轮词法、字符串插值的二次词法分析与内置注解识别因此共用同一份启用表。`Database.lower` 调用 `frontend.lowerFileWithFeatures(..., self.feature_set)`，`HIR Annotation.builtin` 按同一张总表填充。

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

- `positionOf` / `offsetOf`：列以 UTF-8 字节计。
- `encodedPositionOf` / `offsetOfEncoded` / `encodedLineLength`：列以 `common.Encoding` 指定的单位计（`utf8` 或 `utf16`），供 LSP 边界使用。UTF-16 换算表在首次调用时按需构建，编辑之后下一次调用重建，纯 ASCII 文本不分配表条目。
