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

## 位置转换

`Database` 提供两套位置转换接口，直接转发到 `common.Source`：

- `positionOf` / `offsetOf`：列以 UTF-8 字节计。
- `encodedPositionOf` / `offsetOfEncoded` / `encodedLineLength`：列以 `common.Encoding` 指定的单位计（`utf8` 或 `utf16`），供 LSP 边界使用。UTF-16 换算表在首次调用时按需构建，编辑之后下一次调用重建，纯 ASCII 文本不分配表条目。
