# LSP 能力支持状态

本文件逐项记录 LSP 3.17 的每一项能力在本平台的当前状态。判定分为两个侧面：

- **分析侧**：`common`、`frontend`、`analysis` 是否已经提供该能力所需的数据或查询接口。
- **协议侧**：`lsp` 子包与服务端程序是否已经实现该方法的接收、参数解析、结果构造与发送。

## 状态分级

| 标签 | 含义 |
| :--- | :--- |
| `分析侧具备` | `analysis` 已有对外查询接口，返回结果可直接转换为对应的 LSP 结构 |
| `分析侧部分` | 所需数据已在 `analysis` 内部存在，但没有对应聚合查询接口，或返回结构缺少 LSP 需要的字段 |
| `分析侧缺失` | `analysis` 没有任何对应数据或计算能力 |
| `不适用` | 该能力对仓颉语言没有语义 |

协议侧除 JSON-RPC 2.0 消息编解码与 `Content-Length` 帧读写之外，全部为未实现。`lsp/src` 只有 `root.zig`、`base_protocol.zig`、`jsonrpc.zig`、`connection.zig` 四个文件，`lsp/APIs.md` 明确说明库内“不包含任何 LSP 请求方法、通知方法或语言相关数据类型”；`lsp/build.zig` 只构建模块、测试与编译检查目标，没有可执行程序。因此下文的“协议侧”一列统一记为未实现，表格中只列分析侧状态与缺口。

## 一、生命周期与基础协议

| 方法 | 分析侧支撑 | 缺口 | 状态 |
| :--- | :--- | :--- | :--- |
| `initialize` | `DatabaseConfig` 可接收 `target`、`syscap`、`when`、`module`、`compile_macro`、`features`、`default_pkg_name`、`preload_provider`、`macro`、`sema_recheck_reset_threshold`、`type_interner_gc_threshold` | 没有读取工程清单的代码，配置项全部依赖宿主播；`features` 与 `when` 的切片在 `Database` 生命周期内固定；`positionEncoding` 协商未接；lint 配置需宿主另行构造 `lint.Session` 并 `attach()` | `分析侧部分` |
| `initialized` | 无 | 无 | `分析侧缺失` |
| `shutdown` | 无 | 无 | `分析侧缺失` |
| `exit` | 无 | 无 | `分析侧缺失` |
| `$/cancelRequest` | 无 | `Database` 的查询没有取消点，也没有取消令牌；只能在结果返回后丢弃并回送 `RequestCancelled` | `分析侧缺失` |
| `$/progress`、`window/workDoneProgress/create` | 无 | 无 | `分析侧缺失` |
| `$/setTrace`、`$/logTrace` | 无 | 没有日志体系 | `分析侧缺失` |
| `window/showMessage`、`showMessageRequest`、`logMessage`、`showDocument` | 无 | 没有与客户端通信的通道 | `分析侧缺失` |
| `telemetry/event` | 无 | 无 | `分析侧缺失` |
| `client/registerCapability`、`unregisterCapability` | 无 | 虚拟文档与文件监听的动态注册未实现 | `分析侧缺失` |
| `workspace/applyEdit` | `Database.updateFile` 接收按 `start` 升序且互不重叠的 `common.Edit`，并执行两级增量失效；`Source.openForEdit` 将外部文件单向转为工作区文件 | 服务端没有文档模型，无法先把编辑应用到已打开文档再回推 `didChange` | `分析侧具备` |

## 二、文本同步

| 方法 | 分析侧支撑 | 缺口 | 状态 |
| :--- | :--- | :--- | :--- |
| `textDocument/didOpen` | `Database.addWorkspaceFile(path, text, extra)` 完成登记、解析、lower、声明头指纹与展开推进 | URI 与 `common.FileId` 的映射无实现；`FileExtraInfo` 可携带 `requirePackageName`，但当前 `analysis` 侧未读取该字段 | `分析侧具备` |
| `textDocument/didChange`（全量） | `Source.applyEdits`、`Database.updateFile` | 无 | `分析侧具备` |
| `textDocument/didChange`（增量） | `Database.offsetOfEncoded`/`encodedLineLength`/`encodedPositionOf` 提供 UTF-16 列换算，`common.Edit` 表示字节区间替换 | 没有把 LSP `TextDocumentContentChangeEvent` 序列换算为 `common.Edit` 的适配层 | `分析侧具备` |
| `textDocument/willSave` | 无 | 保存不需要分析动作 | `不适用` |
| `textDocument/willSaveWaitUntil` | 无 | 需要格式化器 | `分析侧缺失` |
| `textDocument/didSave` | 无 | 无 | `不适用` |
| `textDocument/didClose` | `Database.removeFile` 移除文件并失效包；外部文件可经 `Database.compactFile`/`restoreFile` 控制文本驻留与符号态压缩 | 关闭后是移除还是保留内容需要策略；包级状态与诊断的清理规则未定 | `分析侧部分` |

## 三、导航能力

| 方法 | 分析侧支撑 | 缺口 | 状态 |
| :--- | :--- | :--- | :--- |
| `textDocument/definition` | `Database.symbolAt` → `SymbolView.def_location`（`Location{file, range}`）；`resolveDefLocation` 对预编译索引符号按需生成视图文件 | 预编译符号的目标是 `FileKind.view` 只读视图，服务端需要以自定义 URI 提供虚拟文档 | `分析侧具备` |
| `textDocument/declaration` | 同上；`NominalModel.pairs` 记录派生成员与基成员的配对 | 与 definition 的区分策略未定 | `分析侧具备` |
| `textDocument/typeDefinition` | `TypeView.nominal_def`、`TypeView.alias_def`；`Database.nominalModel`、`typeAliasHeaderOf` | 无 | `分析侧具备` |
| `textDocument/implementation` | `NominalModel.base_class`、`interfaces`、`pairs`，`NominalHeader.supertypes`，`subtype.collectAllSupertypes` 提供正向链 | 反向的“实现者与子类型集合”没有查询接口，需要在 `db.packages` 各包 `defs` 的 `nominal_headers` 上扫描 | `分析侧部分` |
| `textDocument/references` | `Queries.references` 按 `AccessDomain` 收敛候选文件，合并早绑定与晚绑定记录并排序去重 | 跨文件扫描开销随工作区规模增长；预编译视图文件被跳过 | `分析侧具备` |
| `textDocument/documentHighlight` | `FileResolveData.early_occurrences` 与 `ItemTypeckData.late_occurrences` 的条目带 `ReferenceKind`（decl/read/write/read_write/call/type_ref/import_ref/named_arg） | 聚合查询 `references` 返回的 `Location` 不携带 `ReferenceKind`，需要新增同文件高亮查询 | `分析侧部分` |
| `textDocument/hover` | `SymbolView` 含 `qualified_name`、`visibility`、`is_mut`、`type_view`（`display` 与文档注释）、`signature_view`（完整签名）、`doc` | Markdown 渲染与签名高亮在服务端实现 | `分析侧具备` |
| `textDocument/moniker` | `SymbolView.qualified_name`、`Database.packageFullName` 可作为 moniker 来源 | 没有 scheme 与唯一标识规则 | `分析侧部分` |
| `textDocument/linkedEditingRange` | 同目标的段级记录可聚合 | 没有按位置的同组标识符查询 | `分析侧部分` |
| `callHierarchy/prepareCallHierarchy`、`incomingCalls`、`outgoingCalls` | `ItemTypeckData.outgoing_refs`（按目标 `DefId` 的出边）、`late_bindings`、`late_occurrences` 提供单点数据 | 没有调用者索引，入边需要遍历工作区全部项；没有按位置确定所属可调用体的查询 | `分析侧部分` |
| `typeHierarchy/prepareTypeHierarchy`、`supertypes` | `NominalHeader.supertypes`、`NominalModel.base_class`/`interfaces`、`collectAllSupertypes` | 无 | `分析侧部分` |
| `typeHierarchy/subtypes` | 同 `implementation` | 反向集合没有查询接口 | `分析侧部分` |
| `textDocument/selectionRange` | `ScopeView` 可逐级 `parent`，`SyntaxNode` 可遍历语法节点 | 没有把两条链合并成 `SelectionRange` 嵌套结构的查询 | `分析侧部分` |
| `textDocument/foldingRange` | `SyntaxNode`（`childAt`/`childIter`）与 HIR 区间可遍历 | 没有折叠区查询 | `分析侧部分` |
| `textDocument/documentLink`、`documentLink/resolve` | `FileResolveData.explicit_pkg_imports`、`explicit_imports`、`glob_import_pkgs`，`early_occurrences` 中 `import_ref` 记录导入标识符的目标 | 仓颉的导入是包路径，没有“包目录 URI”概念；需要定义链接目标 | `分析侧部分` |

## 四、补全与签名

| 方法 | 分析侧支撑 | 缺口 | 状态 |
| :--- | :--- | :--- | :--- |
| `textDocument/completion` | `Queries.completionsAt` 区分点分成员、包路径与无限定作用域补全；`CompletionCandidate` 含 `kind`、`label`、`detail`、`doc`、`is_extension_member`、`auto_import_pkg`；`appendBuiltinCatalogTypeCompletions` 补充内置目录类型 | 缺 `SymbolKind` → `CompletionItemKind` 映射表；`auto_import_pkg` 的自动插入编辑未生成 | `分析侧具备` |
| `completionItem/resolve` | 候选已随结果返回 `detail` 与 `doc` | 自动导入的 `additionalTextEdits` 需要 import 语句插入位置的语法查询 | `分析侧部分` |
| `textDocument/signatureHelp` | `FnSigView`（`type_params`、`params` 含 `is_named`/`has_default`、`ret`、`is_variadic`、`display`）；`CallableHeaderSig`；`ItemTypeckData.late_bindings` 与 `instantiated_type_args` 按调用点 `HirId` 可查 | 没有“按光标位置确定第几个实参与该调用点候选集”的查询 | `分析侧部分` |
| `textDocument/inlayHint`、`inlayHint/resolve` | `ItemTypeckData.node_types`（按项内 `HirId` 的 `O(1)` 类型查询）、`Database.typeViewOf`、`TypeView.display` | 没有按字节区间枚举可见绑定及其推导类型的窗口查询 | `分析侧部分` |
| `textDocument/inlineValue` | 同上 | 没有窗口查询，也没有调试值语义 | `分析侧缺失` |
| `textDocument/codeLens`、`codeLens/resolve` | `references` 可作为引用计数来源 | 没有聚合到声明的查询与命令体系 | `分析侧部分` |

## 五、语义标注与装饰

`codeLens/refresh`、`foldingRange/refresh`、`inlayHint/refresh`、`inlineValue/refresh`、`semanticTokens/refresh` 由服务端主动请求客户端重新拉取，数据源与对应的拉取方法相同，状态随对应行；`window/workDoneProgress/cancel` 需要客户端取消进度，与 `$/progress` 同属进度能力。

| 方法 | 分析侧支撑 | 缺口 | 状态 |
| :--- | :--- | :--- | :--- |
| `textDocument/semanticTokens/full` | `GreenNode` 叶子保存 `SyntaxKind`（`tokenText`）与覆盖长度，`GreenToHirMap` 连接语法节点与 HIR 节点，早绑定与晚绑定记录提供引用目标 | 没有 token 分类接口；`Token` 生命周期止于 lexer 与 parser 之间，需要从 CST 叶子重建分类，并补齐语义类别（类型、函数、方法与成员） | `分析侧部分` |
| `textDocument/semanticTokens/full/delta` | 同上 | 没有上一次结果缓存与增量差异计算 | `分析侧缺失` |
| `textDocument/semanticTokens/range` | 同上 | 没有区间查询 | `分析侧缺失` |
| `semanticTokens/refresh` | 无 | 无 | `分析侧缺失` |
| `textDocument/documentColor`、`colorPresentation` | 无 | 语言中没有颜色字面量语义 | `不适用` |
| `textDocument/documentSymbol` | `Database.syntaxRoot`（`SyntaxNode.childAt`/`childIter`）、`LoweredFile.lowered_items`、`SymbolKind`（22 个取值）、`DefSourceInfo.name_range`/`decl_range` | 没有层级符号树查询，没有 `SyntaxKind` → `SymbolKind` 映射表 | `分析侧部分` |
| `textDocument/diagnostic`（拉取） | `Queries.allDiagnostics` 汇总 parse、lower、逐项、声明校验、包级诊断；挂载 `lint.Session`（经 `Database.lint_bridge`）时另经 `Database.lintFileDiagnostics` 收集 `.decl` 至 `.flow` 的 lint 规则诊断，`common.Diagnostic` 含 `id`、`severity`、`source`、`message`、`related` | 没有 `previousResultId` 增量；包级诊断归属规则未定；未挂载 lint 会话时 lint 诊断视为空集 | `分析侧具备` |
| `textDocument/publishDiagnostics`（推送） | 同上 | 推送时机、去抖、文件移除后的清场均未实现 | `分析侧具备` |

## 六、编辑与重构

| 方法 | 分析侧支撑 | 缺口 | 状态 |
| :--- | :--- | :--- | :--- |
| `textDocument/rename`、`prepareRename` | `references` 给出全部引用位置；`access.effectiveDomain` 给出可见域；`Source.openForEdit` 与 `ReadOnlyFile` 判定可编辑性 | 没有 `WorkspaceEdit` 生成；没有可重命名判定（预编译视图文件、`$builtin` 内建类型、external 文件应拒绝）；没有成组重命名的一致性检查 | `分析侧部分` |
| `textDocument/codeAction`、`codeAction/resolve` | `Database.quickFix` 按诊断返回候选修复方案（`[]common.QuickFix`，含 `description` 与 `edits`），覆盖导入删除、未定义名字补导入与就近更正、未实现成员插入与 lint 规则修复；`allDiagnostics` 提供触发来源，`Specs` 未登记的 lint 诊断经 `Database.lintQuickFix`（`lint_bridge` 回调）转发到 `lint.fix.quickFixValidated` 重新推导 | 无可用机械修复的 lint 规则与非 `fixable` 规则返回空方案；服务端需把方案的 `description` 用作 `CodeAction.title` 并转换为 `WorkspaceEdit` | `分析侧具备` |
| `textDocument/formatting` | 无 | 全仓库没有格式化实现（`common`、`frontend`、`analysis` 中均无 formatter） | `分析侧缺失` |
| `textDocument/rangeFormatting` | 无 | 同上 | `分析侧缺失` |
| `textDocument/onTypeFormatting` | 无 | 同上，另需按键触发的格式规则 | `分析侧缺失` |

## 七、工作区与文件操作

| 方法 | 分析侧支撑 | 缺口 | 状态 |
| :--- | :--- | :--- | :--- |
| `workspace/symbol`、`workspaceSymbol/resolve` | `PackageState.defs`、`top_exports`、`enum_ctors`，`Database.packages` 可枚举 | 没有全局符号索引与模糊匹配排序 | `分析侧部分` |
| `workspace/didChangeConfiguration` | 无 | `DatabaseConfig` 在 `Database.init` 时固定，`features` 与 `when` 的切片借用调用方内存；改配置需要重建 `Database` | `分析侧缺失` |
| `workspace/configuration` | 无 | 无 | `分析侧缺失` |
| `workspace/didChangeWorkspaceFolders` | 多包可登记，`packageOfFile` 由文件内 `package` 声明决定归属 | 没有根目录管理与多根边界；移除根目录时包级状态回收未定义 | `分析侧部分` |
| `workspace/didChangeWatchedFiles` | `addExternalFile`、`updateFile`、`removeFile`；`Source.find(path)` 按路径查找 | 没有目录扫描（`project_check` 自带 `Io.Dir.cwd().openDir(...).walk`）、没有依赖包整体重载、没有文件监听 | `分析侧部分` |
| `workspace/didCreateFiles`、`didRenameFiles`、`didDeleteFiles` | 同上一行，`Source` 按路径索引 | 重命名需要保留 `FileId` 还是重建；包归属变化的传播由 `updateFile` 的声明头指纹路径承担 | `分析侧部分` |
| `workspace/willCreateFiles`、`willRenameFiles`、`willDeleteFiles` | 无 | 没有编辑提案能力 | `分析侧缺失` |
| `workspace/executeCommand` | 无 | 没有命令集合，也没有与 `project_check`、`gen_preload` 打通的入口 | `分析侧缺失` |
| `notebookDocument/*` | 无 | 不适用 | `不适用` |

## 八、跨能力阻塞点

以下问题对所有能力生效，未解决时任何单项都无法端到端工作。

| 阻塞点 | 现状 |
| :--- | :--- |
| LSP 协议类型与序列化 | 没有 `Position`、`Range`、`Location`、`CompletionItem`、`Hover`、`Diagnostic`、`DocumentSymbol`、`WorkspaceEdit`、`SemanticTokens`、`ServerCapabilities` 等任何结构；`connection.sendResult` 接收 `std.json.Value`；`project_check` 的 `--diagnostic-format json` 是手写字符串拼接 |
| 消息分发与生命周期 | 没有方法名到处理函数的注册表，没有初始化状态机，没有错误响应映射 |
| 服务器程序 | 没有可执行目标，没有标准输入输出读写循环，没有刷新与退出码，没有 stderr 日志 |
| 文档模型 | 没有 URI 与 `FileId` 的映射，没有版本号与打开状态 |
| 虚拟文档 | 预编译符号的 `def_location` 指向 `Chain.materializeHeaderSource` 生成的 `FileKind.view` 文件，`symbolAt`/`scopeAt`/`completionsAt`/`allDiagnostics` 对视图文件返回空结果；跳转到 std 库定义需要一个只读虚拟文档 URI 方案 |
| 位置换算 | `Database.encodedPositionOf`/`offsetOfEncoded`/`encodedLineLength` 已支持 UTF-16，`positionEncoding` 协商与 `TextDocumentContentChangeEvent` 换算未接 |
| 工作区装载 | 没有工程清单解析（全仓库无 `cjpm` 读取），`Chain` 与 `gen_preload` 产物需要宿主定位并加载，`macro` provider 需要的 `runtime_lib`、`worker`、`macro_libs` 目前只由 `project_check` / `gen_preload` 的命令行参数或 manifest 提供 |
| 并发与取消 | `Database` 是单线程可变查询库，`analysis/PARALLEL.md` 明确 LSP 交互查询走单线程；没有取消令牌，没有请求优先级，没有去抖 |
| 响应时间 | `references` 遍历收敛后的候选文件集合，`allDiagnostics` 强制本文件全部顶层项 `typeCheckItem`；`analysis/PARALLEL.md` 实测 `std` 库 330 个文件的类型检查在 Debug 下 17.3 s、ReleaseFast 下 0.86 s，服务器的构建模式直接决定交互体验 |
| 宏展开 | 经 `macro-rt` worker 进程，`ensureExpansions` 在 `addWorkspaceFile`、`updateFile`、`removeFile` 的写路径上同步执行，展开延迟进入输入处理临界区 |
| 诊断归属 | `Queries.allDiagnostics` 对已不在 `Source` 中的包级诊断挂在包内第一个已登记文件上，推送时需要决定归属 URI 与清理方式 |

## 九、分析侧需要新增的查询接口

按上表“分析侧部分”与“分析侧缺失”的条目归并，需要新增的查询接口如下。

| 目标能力 | 需要的查询 |
| :--- | :--- |
| `documentSymbol` | 由 `SyntaxNode` 与 `LoweredItem` 构建层级符号树，提供 `SyntaxKind` → `SymbolKind` 映射 |
| `signatureHelp` | 按光标偏移确定所在调用点、实参序号与候选可调用声明 |
| `inlayHint`、`inlineValue` | 按字节区间枚举可见绑定及其推导类型（`node_types` 的窗口化查询） |
| `semanticTokens` | 从 CST 叶子恢复 token 分类，叠加早绑定与晚绑定结果给出语义类别；提供区间查询与上一次结果缓存 |
| `implementation`、`typeHierarchy/subtypes` | 名义类型的子类型与实现者反向索引 |
| `workspace/symbol` | 跨包符号索引与模糊匹配排序 |
| `foldingRange`、`selectionRange` | 折叠区查询与嵌套选择范围查询 |
| `documentHighlight` | 同目标、带 `ReferenceKind` 的同文件引用查询 |
| `linkedEditingRange` | 按位置的同组标识符查询 |
| `callHierarchy` | 反向调用者索引与按位置确定所属可调用体 |
| `rename` | 可重命名判定（视图文件、内建类型、冻结文件）与成组编辑生成 |
| `documentLink` | 导入语句的目标包或目标符号查询，以及导入 URI 规则 |
| `completionItem/resolve` | import 语句插入位置查询，用于生成 `additionalTextEdits` |
| `formatting`、`rangeFormatting`、`onTypeFormatting`、`willSaveWaitUntil` | 格式化器本身 |
| `codeAction` | lint 规则与快速修复已实现：`lint/src/registry.zig` 中 `fixable = true` 的内置规则共 21 条，`lint/src/fix/schemes.zig` 的 `appendSchemes` 覆盖这 21 条可修复规则，其余规则无可用方案；非 lint 诊断与 lint 诊断的修复统一由 `Database.quickFix` 提供（后者经 `Database.lintQuickFix` 转发） |
| `workspace/executeCommand` | 命令集合与批处理入口（`project_check`、`gen_preload` 已有命令行实现） |

## 十、测试与验证状态

| 层次 | 现状 |
| :--- | :--- |
| 传输层单元测试 | `lsp/` 有 `base_protocol`、`jsonrpc`、`connection` 的单元测试，`zig build test` 与 `zig build check -Dtarget=wasm32-freestanding` 可用 |
| 分析侧查询测试 | `analysis/src/root.zig` 等有 `symbolAt`、`references`、补全、诊断的用例 |
| 位置换算测试 | `common` 有 UTF-16 换算用例 |
| 服务器端到端测试 | 无。没有初始化到关闭的流程回放，没有真实客户端接入，没有虚拟文档验证，没有诊断推送验证 |
| 性能回归 | 无交互场景的测量；`analysis/PARALLEL.md` 的批处理测量数据是当前唯一参考 |
