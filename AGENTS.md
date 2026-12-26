# 项目简介
本项目是一个面向仓颉语言的静态分析平台，并在此基础上提供格式化、LSP、静态检查解决方案。项目使用 Zig 开发（最低版本 `0.17.0`），采用 MPL-2.0 许可证。

# 项目目录组织

仓库根目录没有统一的 `build.zig`，各个子包分别维护自己的 `build.zig` 与 `build.zig.zon`：

- `common/`：公共基础库，包含 `Span`、`Token`、`SyntaxKind`、`GreenTree`、`HIR`、源码与行号索引（`Source`、`File`、`LineIndex`、`Edit`、`text_util` 文本工具）、导入删除编辑（`import_edit`）、快速修复方案容器、诊断与解析错误、`Event`、`features`、内置注解判定，以及仅供宿主命令行工具使用的独立 `common_io` 模块（`io.zig`，原子写出）。无仓库内依赖。
- `frontend/`：仓颉语言前端，包含 `lexer`、`parser`、`tree`（`GreenBuilder`）、`lower`（HIR 降级）与 lint 钩子接口（`lint_hook`），提供 `frontend` 库模块；启用 `-Dexec_lexer=true` 或 `-Dexec_parser=true` 时构建 `cjfrontend` 命令行工具，该工具经 `lint` 适配器输出词法/语法阶段 lint 诊断。库模块只依赖 `common`（及外部 `buffer` 依赖），不导入 `lint`、`analysis` 或 `cjo`；仅 `cjfrontend` 可执行目标装配 `lint`、`analysis`（后者间接触入 `cjo`）。
- `analysis/`：语义分析与按需查询数据库，包含符号解析（`resolve/`）、作用域与访问控制、声明校验（`decl/`）、名义类型与继承（`nominal/`）、常量求值（`const/`）、条件编译（`platform/`）、宏展开编排（`macro/`、`db/ExpansionStore.zig`）、类型检查与重载解析（`typeck/`）、内置类型与内置注解目录（`builtin/`）、预编译索引（`preload/`）、`cjo/`（`.cjo` 类型信息 Provider 接入）、诊断登记（`diag/`）、快速修复（`fix/`）、lint 可选桥接（`lint_bridge.zig`）以及查询视图（`view/`）。
  - 核心模块 `analysis` 支持 `wasm32-freestanding` 目标编译，不导入 `lint`；词法/语法 lint 钩子、lint 诊断查询与修复转发经 `Database.lint_bridge` 可选回调挂载，未挂载时全部关闭。
  - 非 freestanding 目标下额外构建 `analysis_macro`（接入 `macro-rt`）以及命令行工具 `gen_preload`（预编译索引生成）。
  - 依赖 `common`、`frontend`、`cjo`（非 freestanding 目标下同时依赖 `macro-rt`）；`analysis` 库不依赖 `lint`，仅工具目标按需装配 `lint`。
- `lint/`：静态检查子包，包含规则注册与元数据（`registry.zig`、`api.zig`）、配置与目标匹配（`config.zig`）、诊断发射与去重（`sink.zig`）、按阶段调度（`runner.zig`）、查询上下文与文件级缓存（`context.zig`）、包级会话与 `analysis` 桥接实现（`session.zig`）、前端钩子适配（`hook.zig`）、指令匹配器（`directive.zig`）、各阶段规则（`rules/`）、控制流分析（`flow/`）、快速修复方案（`fix/`）与包级检查命令行工具 `project_check`（`tools/project_check.zig`）。依赖 `common`、`frontend`、`analysis`，支持 `wasm32-freestanding` 编译检查；非 freestanding 目标下默认构建并安装 `project_check`。
  - 库模块依赖方向为 `common <- frontend <- analysis <- lint`；`frontend` 库不导入 `lint`/`analysis`/`cjo`，`analysis` 库不导入 `lint`。
  - `project_check`、`cjfrontend` 等上层可执行目标可同时使用 `analysis`、`frontend` 与 `lint`，并通过 `Session.attach()` 显式挂载 lint 会话。
- `lsp/`：LSP 基础能力库，包含 JSON-RPC 2.0 消息解析与序列化（内嵌 ZigJR 1.9.0 子集，见 `lsp/vendor/zigjr/PATCHES.md`）、Base Protocol 帧读写（`base_protocol`）以及基于 `std.Io.Reader`/`std.Io.Writer` 的消息通道（`connection`）。不包含 LSP 请求方法、通知方法与语言相关类型，支持 `wasm32-freestanding` 目标编译，无仓库内子包依赖。
- `mangle/`：仓颉符号编码与解码库，包含声明描述到 `_C...` 名字的编码（`mangler`）、类型编码（`ty`）、模态编码（`mode`）、作用域序号与私有文件标识（`number`）、`std` 包短名双向表（`std_pkg`）、名字压缩与解压缩（`compress`、`decompress`）以及符号解析与渲染（`demangler`）。编码规则与编译器 `BaseMangler`、`MangleUtils`、`Compression`、`CangjieDemangle` 一致，支持 `wasm32-freestanding` 目标编译，无仓库内子包依赖。
- `macro-rt/`：宏展开运行时。主进程通过 `Engine` 提交会话，隔离的 `macro-rt-worker` 进程加载 CJ Runtime 与宏包并执行宏体。Linux 平台下主进程模块 `macro-rt` 不链接 libc，worker 进程链接 libc。依赖 `common`、`frontend`、`zfbs` 与 `macro-shim`（引用其 `ffi-abi` 模块）。
- `macro-shim/`：`libcangjie-std-astFFI.a` 转发归档与 `ffi-abi` 模块（`std.ast` C ABI 钩子表布局与 `CJ_*` 函数签名的唯一定义来源）。按 PIC 编译、不链接 libc、无外部依赖。
- `zfbs/`：内置修改版 `zig-flatbuffers`（基于 `v0.4.0`），提供 `flatbuffers` 运行时、`parse` 与 `generate` 模块及 `zfbs-parse` / `zfbs-generate` 工具，供 `macro-rt` 生成与解码 FlatBuffers AST 绑定。补丁说明见 `zfbs/PATCHES.md`。
- `cjo/`：`.cjo` 类型信息读取与解码库，包含 FlatBuffers 格式解码（`Format`）、属性（`Attrs`）、包路径（`PackagePath`）、单文件声明表（`File`）、多文件集合与跨包声明引用解析（`Set`），以及 `cjo_info` 查看工具；`gen-cjo` / `gen-check` 由 `schema/CjoFormat.fbs` 生成或比对绑定。支持 `wasm32-freestanding` 目标编译，依赖 `zfbs`。
- `docs/`：专题文档。
- `scratch/`：临时与实验性中间产物目录（已加入 `.gitignore`）。

# 模块文档索引

修改对应模块前可查阅以下文档了解接口与设计约定：

- 接口文档：`common/APIs.md`、`frontend/APIs.md`、`analysis/APIs.md`、`lsp/APIs.md`、`mangle/APIs.md`、`macro-rt/APIs.md`
- 专题设计：`PRELOAD.md`、`analysis/BUILTIN.md`、`analysis/LINT.md`、`analysis/MACRO.md`、`analysis/PARALLEL.md`、`macro-rt/DESIGN.md`、`zfbs/PATCHES.md`、`lsp/vendor/zigjr/PATCHES.md`、`docs/macro-expansion-linux.md`

# 构建与测试

在对应子包目录中执行构建与测试命令：

- 单元测试：在修改涉及的子包及其下游依赖子包目录下分别运行 `zig build test`。
- 格式检查：修改后必须执行 `zig fmt --check <path>` 确认格式符合规范。
- `frontend` 跨目标编译检查：运行 `zig build check -Dtarget=wasm32-freestanding` 验证前端库模块未引入宿主环境依赖。
- `analysis` 跨目标编译检查：运行 `zig build check -Dtarget=wasm32-freestanding` 验证核心分析模块未引入宿主环境依赖；该库模块不进行 lint 检查，lint 由 `lint` 子包与挂载了 `lint.Session` 的上层工具执行。
- `lint` 附加步骤：
  - `zig build`：非 freestanding 目标下构建并安装包级检查工具 `project_check`。
  - `zig build test`：运行库单元测试、`tests/regression.zig` 回归测试、`tests/integration.zig` 集成测试与 `project_check` 工具测试。
  - `zig build check -Dtarget=wasm32-freestanding`：验证静态检查库未引入宿主环境依赖。
- `cjo` 附加步骤：
  - `zig build check -Dtarget=wasm32-freestanding`：验证 `.cjo` 读取库未引入宿主环境依赖。
  - `zig build gen-cjo` / `zig build gen-check`：按 `schema/CjoFormat.fbs` 生成或比对 FlatBuffers 绑定（`gen-check` 需要系统安装 `flatc`）。
- `lsp` 附加步骤：
  - `zig build check -Dtarget=wasm32-freestanding`：验证基础协议库未引入宿主环境依赖。
- `mangle` 附加步骤：
  - `zig build check -Dtarget=wasm32-freestanding`：验证符号编码库未引入宿主环境依赖。
- `macro-rt` 附加步骤：
  - `zig build check`：编译检查主模块、worker 与集成测试目标。
  - `zig build gen-ast` / `zig build gen-check`：由 `schema/StdAstFormat.fbs` 生成或比对 `src/ast/gen/` 下的 FlatBuffers 绑定（需要系统安装 `flatc`；默认 `zig build test` 不依赖 `flatc`）。
  - `zig build smoke -Druntime-lib=<CJ Runtime 动态库路径>`：运行 worker 端到端冒烟测试。
- `macro-shim` 附加步骤：
  - `zig build assert`：Linux 平台下校验归档导出符号集合且不含未定义符号（`zig build test` 已包含此步骤）。
  - `zig build relink -Dcangjie-sdk=<SDK 根目录>`：重建 `libcangjie-std-ast.so`。

# Zig 编码要求
- 新增 `.zig` 源文件顶部必须包含 MPL-2.0 许可证声明头。
- 当函数传入传出指针时，一般情况默认为调用者申请传参指针空间，结束后调用者需使用传入的 alloc 释放返回值指针。不符合上面描述的指针规则**必须**在函数文档注释中说明。
- 所有函数都必须提供文档注释。
- 合理使用 `inline` 减少程序开销。
- 合理复用现有 API。
- 修改涉及 `analysis` 核心模块时，必须保持 `wasm32-freestanding` 可编译；修改 `macro-rt` 主进程侧时，Linux 目标下保持不链接 libc；修改 `macro-shim` 时，保持 PIC 编译、不链接 libc 且不引入未定义外部符号。
- 修改后必须执行 `zig fmt --check`。

# Git 使用要求
- commit message 使用 Conventional Commits 规范。
