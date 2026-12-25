# `macro-rt` API 说明

入口模块为 `macro-rt`（`macro-rt/src/root.zig`），导出宏展开引擎、会话协议类型与结果释放函数。库模块在 Linux 上不链接 libc；`macro-rt-worker` 是独立可执行文件，链接 libc 以加载 CJ Runtime 与宏包。

主进程提交展开会话，worker 进程执行宏体、完成宏相关的词法与语法分析，并把产物编码为 `ASTFormat.Node`。线格式、AST 编码、片段解析与会话驱动位于内部模块 `macro-rt-core`（`src/core.zig`），库与 worker 共用同一份实现。

## 模块导出

| 模块 | 入口 | 内容 |
| :--- | :--- | :--- |
| `macro-rt` | `src/root.zig` | 对外库模块：`Engine`、`freeResult`、`layoutText`、`Layout` 与会话协议类型 |
| `macro-rt-core` | `src/core.zig` | 库与 worker 共用的内部实现，供 `src/root.zig` 与 `src/worker/main.zig` 导入 |
| `ffi-abi` | `../macro-shim/src/ffi_abi.zig` | `std.ast` 的 C ABI 定义：`ParseRes`、`Hooks`、`CJ_*` 签名、钩子表版本 |
| `flatbuffers` | `../zfbs/src/flatbuffers.zig` | flatbuffers 运行时与 `Builder`，供编码器与生成的绑定使用 |

`macro-rt` 未重导出 `MacroBinding` 与 `SourcePosition`：构造 `SessionRequest.bindings` 时用匿名结构体字面量给出 `name`、`package`、`lib_path`、`symbol_name`、`parameter_count`，`CallSite.begin` / `end` 同样按字段名写字面量。

## 目录结构

- `build.zig`、`build.zig.zon`：模块、worker、工具、测试步骤与依赖声明
- `schema/StdAstFormat.fbs`：`ASTFormat.Node` 的 flatbuffers schema 快照
- `src/root.zig`：对外库模块入口
- `src/core.zig`：内部模块入口，重导出下列实现文件
- `src/types.zig`：会话协议类型、配置、结果与错误集合
- `src/token_kind.zig`：`common.TokenTag` 与 `std.ast.TokenKind` 线格式数值的双向映射
- `src/wire.zig`：帧编解码、会话请求与结果消息
- `src/ast/`：CST 到 `ASTFormat.Node` 的编码
  - `ctx.zig`：编码上下文 `Ctx`、节点 `Sig`、位置映射与子节点查询
  - `schema.zig`：schema 中未生成成枚举的常量与 CST 标签到 `ast_kind` 的映射
  - `token.zig`：`Token`、`Reference`、`TokenPart` 编码
  - `type.zig`、`pattern.zig`、`expr.zig`、`decl.zig`、`file.zig`：各节点类别的编码
  - `encode.zig`：根类别判定、根节点组装与带长度头的输出
  - `gen/`：`zig build gen-ast` 生成的绑定、schema dump 与摘要
- `src/fragment.zig`：token 文本拼接、片段词法分析与语法分析
- `src/hooks.zig`：worker 侧的 16 个 `CJ_*` 实现与调用上下文
- `src/cj_runtime.zig`：CJ Runtime 动态库绑定、`InitCJRuntime` 参数与任务等待
- `src/session.zig`：会话驱动（post-order 展开、宏包加载、产物解码）
- `src/process.zig`：worker 进程创建、通道读写与回收
- `src/engine.zig`：worker 池、票据、会话调度、崩溃重试与结果交付
- `src/sync.zig`：引擎使用的互斥量、条件变量与单调时钟
- `src/std_pkg.zig`：`std` 包名到 mangle 短名的映射
- `src/worker/main.zig`：`macro-rt-worker` 的握手与请求循环
- `src/tools/`：`ast-dump`、`expand-probe`、`runtime-probe`、`engine-smoke`、`fixture-worker`
- `src/tests/engine_integration.zig`：引擎集成检查
- `tests/`：编码产物校验脚本、golden 用例与探针宏包

## 对外 API

### `Error`

```zig
pub const Error = error{
    SpawnFailed,
    HandshakeFailed,
    ProtocolError,
    WorkerCrashed,
    /// 宏体主动以退出码 0 结束 worker 进程（`Process.current.exit(0)`）。
    WorkerExitedCleanly,
    MacroLibMissing,
    ShimAbiMismatch,
    Timeout,
    Cancelled,
    UnknownTicket,
    OutOfMemory,
};
```

`Engine` 的错误集合。进程层错误里 `SpawnFailed`、`Timeout`、`ProtocolError`、`OutOfMemory` 原样映射为同名错误，`ChannelClosed` 在 `mapProcessError` 中映射为 `WorkerCrashed`；worker 以退出码 0 结束时 `completeCleanExit` 把会话完成为 `error.WorkerExitedCleanly`（不重试、不生成失败结果），由 `wait`/`expandBlocking` 返回。

在引擎的调用路径上，宏包缺失、钩子表版本不一致、握手阶段的装配错误与宏体报告失败不以 `Error` 返回，由 `SessionResult` 交付失败结果（见「失败结果」）；`WorkerExitedCleanly` 例外，它作为会话级错误由 `wait` 返回。`Session` 自己的错误集合见后文「`session`」。

### `ExpandMode`

```zig
pub const ExpandMode = enum { serial, parallel };
```

`serial` 固定一个 worker；`parallel` 的 worker 数取 `max_workers`，为 0 时按 `cpu_count / 2` 计算且至少为 1。

### `MacroLibEntry`

```zig
pub const MacroLibEntry = struct {
    package: []const u8,
    path: []const u8,
};
```

宏包全名（`org::a.b.c`）到动态库路径的映射项。`package` 与 `path` 借用自调用方，须在 `Engine` 生命周期内保持有效。

### `Config`

```zig
pub const Config = struct {
    runtime_lib: []const u8,
    worker_exe: []const u8,
    macro_libs: []const MacroLibEntry,
    expand_mode: ExpandMode,
    toolchain_version: []const u8,
    max_workers: u32 = 0,
    idle_timeout_ms: u32 = 60_000,
    call_timeout_ms: u32 = 10_000,
    session_timeout_ms: u32 = 60_000,
    shutdown_timeout_ms: u32 = 2_000,
    max_message_bytes: u32 = 64 * 1024 * 1024,
    features: ?common.features.FeatureSet = null,
};
```

| 字段 | 说明 |
| :--- | :--- |
| `runtime_lib` | CJ Runtime 动态库路径，worker 启动时加载 |
| `worker_exe` | `macro-rt-worker` 可执行文件路径 |
| `macro_libs` | 宏包名到动态库路径的映射；worker 在请求未给出 `lib_path` 时按它查找 |
| `expand_mode` | worker 池模式 |
| `toolchain_version` | 随握手帧上报的工具链标识 |
| `max_workers` | worker 数上限；0 表示按 `cpu_count / 2` 计算 |
| `idle_timeout_ms` | worker 连续空闲超过该值后退出，池保留一个进程作为下限；0 表示不回收 |
| `call_timeout_ms` | 单次宏体调用的等待超时，同时用作握手帧的读取超时 |
| `session_timeout_ms` | 会话请求帧写入与结果帧读取的超时 |
| `shutdown_timeout_ms` | `Engine.deinit` 与崩溃回收时等待 worker 退出的超时 |
| `max_message_bytes` | 单帧字节上限（含 4 字节长度字段） |
| `features` | 启用的 feature 总表；`null` 表示 worker 使用内置默认总表，非 `null` 时该总表的规范文本通过 `--features` 下发给 worker，空总表下发空值 |

`runtime_lib`、`worker_exe`、`macro_libs`、`expand_mode`、`toolchain_version` 为必填项。配置中的切片借用自调用方，`Engine.init` 不复制。

### `CallPosition` 与 `CallScope`

```zig
pub const CallPosition = enum(u8) { expr, decl, param, annotation, variant };

pub const CallScope = enum(u8) {
    top_level,
    class_body,
    struct_body,
    interface_body,
    extend_body,
    enum_body,
    func_body,
    prop_member,
    primary_ctor,
    unknown,
};
```

`CallPosition` 表示宏调用在源码中的位置类别；`CallScope` 表示调用所在的声明作用域。两者随会话请求下发，worker 据此选择片段解析入口；宏函数符号由 `CallSite.has_attr` 选择。声明位置再按 `CallScope` 细分：`top_level` 解析整份文件，`prop_member` 与 `primary_ctor` 走对应入口，其余按普通声明解析。带括号的宏调用由调用方按编译器规则填 `.unknown`。

### `SourcePosition`

```zig
pub const SourcePosition = struct {
    line: i32,
    column: i32,
};
```

行列均从 1 起，列按字节计，与仓颉 `Position` 一致。`CallSite.begin` 与 `CallSite.end` 的缺省值 `{0, 0}` 表示未提供位置。

### `WireToken`

```zig
pub const WireToken = struct {
    tag: common.TokenTag,
    value: []const u8,
    file_id: u32 = 0,
    line: i32 = 0,
    column: i32 = 0,
    is_single_quote: bool = false,
    delimiter_num: u16 = 1,
};
```

自带文本的词法单元。`value` 按 `common.token.value` 的规则保存：字符串类字面量（含多行与原始字符串）与字符字面量去掉定界符，字节字面量保留完整文本，其余标签取原样文本；`is_single_quote` 与 `delimiter_num` 承载定界信息。`file_id` 为 0 表示无来源；`line` 与 `column` 是起点在调用点坐标系中的 1 基位置，宏体新造的 token 可以留 `0`，片段解析会用片段自身坐标补齐。

### `CallSite`

```zig
pub const CallSite = struct {
    name: []const u8,
    package: []const u8,
    range: common.TextRange,
    ident_range: common.TextRange,
    has_bang: bool,
    has_paren_input: bool,
    has_attr: bool = false,
    attr_tokens: []const WireToken,
    input_tokens: []const WireToken,
    parents: []const []const u8,
    position: CallPosition,
    scope: CallScope,
    begin: SourcePosition = .{ .line = 0, .column = 0 },
    end: SourcePosition = .{ .line = 0, .column = 0 },
    lib_path: []const u8 = "",
    symbol_name: []const u8 = "",
    adaptive_product: bool = false,
};
```

| 字段 | 说明 |
| :--- | :--- |
| `name` | 宏全名（`a.b.Foo`） |
| `package` | 宏定义所属包全名（`org::a.b.c`） |
| `range` | 调用区间，覆盖 `@` 与输入 |
| `ident_range` | 宏名最后一段标识符的区间 |
| `has_bang` | 是否写成 `@!` |
| `has_paren_input` | 是否带括号输入 |
| `has_attr` | 是否写了 `[...]`，对应编译器的 `MacroInvocation::HasAttr()`，与 `attr_tokens.len` 无关 |
| `attr_tokens` | 方括号内的属性 token，已去掉首尾 `[` 与 `]` |
| `input_tokens` | 输入 token：带括号时是括号内的 token（已去掉首尾 `(` 与 `)`），无括号时是被修饰节点的 token |
| `parents` | 父宏调用全名链，由外到内 |
| `position` | 调用位置类别 |
| `scope` | 声明作用域 |
| `begin` | 调用起点（`@` 的位置），1 基行列 |
| `end` | 调用终点（调用区间的结束位置），1 基行列 |
| `lib_path` | 宏包动态库路径；空串表示由 worker 按 `Config.macro_libs` 查找 |
| `symbol_name` | 宏定义声明原名末段（别名调用时用于拼 `macroCall_*` 符号）；空串回退 `name` |
| `adaptive_product` | 产物按声明/表达式自适应重解析（语句位置表达式宏、输入内嵌套声明的子调用） |

`range` 与 `ident_range` 是调用点文件中的字节区间。`name`、`package`、`lib_path`、`symbol_name`、`parents` 的元素与 `attr_tokens` / `input_tokens` 的 `value` 借用自请求，`Engine.submit` / `submitWith` 会把它们复制到会话内存。

### `MacroBinding` 与 `SessionRequest`

```zig
pub const MacroBinding = struct {
    name: []const u8,
    package: []const u8,
    lib_path: []const u8 = "",
    symbol_name: []const u8 = "",
    parameter_count: u8 = 1,
};

pub const SessionRequest = struct {
    file_id: u32,
    source_package: []const u8 = "",
    source_file: []const u8 = "",
    root: CallSite,
    bindings: []const MacroBinding = &.{},
};
```

`bindings` 是同一顶层项内全部调用的「宏全名 → 宏包 → 动态库」绑定表，含 `symbol_name`（宏定义声明原名末段）与 `parameter_count`（1 普通宏、2 属性宏）；worker 按 `(name, parameter_count)` 查表确定嵌套调用的宏包与符号名。`file_id` 是调用点文件标识，由主进程维护它与 `common.FileId` 的对应关系；`source_package` 与 `source_file` 是调用点文件所属包全名与路径，供嵌套内置宏 `@sourcePackage` / `@sourceFile` 使用。

### `Stats`

```zig
pub const Stats = struct {
    workers_live: u32 = 0,
    workers_spawned: u64 = 0,
    sessions_done: u64 = 0,
    sessions_failed: u64 = 0,
    sessions_retried: u64 = 0,
};
```

`workers_live` 是当前存活的 worker 进程数；`workers_spawned` 是累计启动次数；`sessions_done` 与 `sessions_failed` 互斥，分别统计交付给调用方的成功结果与失败结果；`sessions_retried` 统计会话重试次数。

### `MacroDiagnostic`

```zig
pub const MacroDiagnostic = struct {
    severity: common.Severity,
    file_id: u32,
    begin: SourcePosition,
    end: SourcePosition,
    message: []const u8,
    hint: []const u8,
};
```

宏体通过 `diagReport` 上报的诊断，`begin` / `end` 是调用点坐标系中的 1 基行列区间，`analysis` 负责换算回字节区间。`hint` 为空串表示没有附加提示。引擎在重试后仍失败时把 worker 的 stderr 尾部写进 `hint`；宏体回报会话失败时 `hint` 是 worker 给出的失败原因。

### `CallOutcome`

```zig
pub const CallOutcome = struct {
    name: []const u8,
    range: common.TextRange,
    status: enum(u8) { expanded, failed, skipped },
    reason: ?[]const u8 = null,
};
```

会话内单个调用点的结果。`status == .expanded` 时 `reason` 为 `null`；`failed` 时 `reason` 给出失败原因。

### `SessionResult`

```zig
pub const SessionResult = struct {
    root_tokens: []const WireToken,
    product_text: []const u8,
    product_events: []const common.Event,
    calls: []const CallOutcome,
    diagnostics: []const MacroDiagnostic,
};
```

| 字段 | 说明 |
| :--- | :--- |
| `root_tokens` | 根调用的产物 token |
| `product_text` | 产物文本，`product_events` 中的区间相对该缓冲区计算 |
| `product_events` | 产物解析事件流，可直接交给 `frontend.treeBuild` |
| `calls` | 会话内每个调用点的结果 |
| `diagnostics` | 宏体上报的诊断与引擎补充的诊断 |

结果的全部内存由产出该结果的分配器持有，调用方用 `freeResult` 释放。

### `Ticket`

```zig
pub const Ticket = struct { id: u64 };
```

会话票据。票据只承载标识，会话状态保存在 `Engine` 内部；票据被取走、取消或引擎关闭之后不再有效。

### `Engine`

```zig
pub const Engine = struct {
    pub fn init(gpa: std.mem.Allocator, config: Config) Error!*Engine;
    pub fn deinit(self: *Engine) void;

    pub fn expandBlocking(self: *Engine, alloc: std.mem.Allocator, request: SessionRequest) Error!SessionResult;
    pub fn submit(self: *Engine, request: SessionRequest) Error!Ticket;
    pub fn submitWith(self: *Engine, alloc: std.mem.Allocator, request: SessionRequest) Error!Ticket;
    pub fn tryTake(self: *Engine, ticket: Ticket) ?SessionResult;
    pub fn wait(self: *Engine, ticket: Ticket) Error!SessionResult;
    pub fn cancel(self: *Engine, ticket: Ticket) void;
    pub fn stats(self: *Engine) Stats;
};
```

| 方法 | 说明 |
| :--- | :--- |
| `init` | 分配引擎、读取继承环境、构造 worker 命令行参数并启动驱动线程；worker 进程在首个会话派发时创建 |
| `deinit` | 置关闭标记、取消未完成会话、终止已派发的 worker、`join` 驱动线程、等待在途调用退出，最后释放票据表与引擎内存 |
| `expandBlocking` | 等价于 `submitWith(alloc, request)` 加 `wait`，整次调用只登记一次活跃调用 |
| `submit` | 用引擎分配器提交会话并立即返回票据 |
| `submitWith` | 用调用方给出的分配器提交会话；分配器须能承载来自多个线程的分配 |
| `tryTake` | 取走已完成的会话结果；未完成、已取消或会话级出错时返回 `null` |
| `wait` | 阻塞到会话完成、取消或会话级出错；返回结果的会话包括成功与宏体报告失败两种 |
| `cancel` | 标记取消；已入队未派发的会话直接完成，已派发的会话终止对应 worker 进程 |
| `stats` | 返回统计快照 |

`Engine.init` 只启动驱动线程，worker 进程按需创建。worker 数由 `ExpandMode` 与 `max_workers` 决定；空闲回收只在池中仍有其他存活 worker 时发生，因此池始终保留一个进程作为下限。

`tryTake` 在会话级出错时返回 `null` 且不移除票据，调用方应改用 `wait` 取得该错误。`wait` 对已派发的取消会话等到驱动线程移除票据之后返回 `error.Cancelled`。

### `freeResult`

```zig
pub fn freeResult(alloc: std.mem.Allocator, result: SessionResult) void;
```

释放 `SessionResult` 及其全部切片：`root_tokens` 中每个 token 的 `value`、`root_tokens` 本身、`product_text`、`product_events`、`calls` 中的 `name` 与 `reason`、`diagnostics` 中的 `message` 与 `hint`。`alloc` 必须是产出该结果时使用的分配器：`expandBlocking` 与 `submitWith` 用参数给出的分配器，`submit` 用引擎分配器。分配器是 arena 时，产物可以随 arena 重置整体回收，不必逐个调用 `freeResult`。

### 所有权与线程约定

1. `SessionRequest` 内的切片在 `submit` / `submitWith` 返回后即可释放，`Engine` 内部已复制。
2. `SessionResult` 的全部内存由产出结果的分配器分配，调用方用 `freeResult` 释放。
3. `submit`、`submitWith`、`tryTake`、`wait`、`cancel`、`stats` 可从任意线程调用；`Engine` 指针在 `init` 与 `deinit` 之间保持稳定。
4. `deinit` 可以与上述调用并发。每个入口在互斥量下登记一次活跃调用，`deinit` 等计数归零后才释放引擎内存；`deinit` 开始之后进入的调用属于使用错误，登记处直接断言。
5. `submitWith` 的分配器必须能承载来自多个线程的分配：会话被派发之后，驱动线程仍用它分配解码临时区与结果，会话 arena 也以它为父分配器。`std.heap.ArenaAllocator` 的分配接口本身线程安全，`reset` 与 `deinit` 不是，调用方只能在全部会话取完结果之后重置。
6. 批量并发的方式是连续 `submitWith` 再逐个 `wait`：每提交一个会话就唤醒一个空闲驱动线程，`wait` 只阻塞在已提交的那一个票据上，产物按提交顺序取回。

### 失败结果

会话级失败以 `SessionResult` 回报，`Engine.wait` 不返回错误：

- `calls` 长度为 1，根调用 `status == .failed`，`reason` 是失败原因。
- `diagnostics` 长度为 1，`severity` 为 `.err`，区间取 `CallSite.begin` 与 `CallSite.end`，`message` 是失败原因；`hint` 是附加信息：重试失败时是 worker 的 stderr 尾部，会话失败时是 worker 给出的原因，进程创建失败时为空串。
- 宏体主动以退出码 0 结束 worker（如 `Assert.pass()`）不属于失败结果：引擎把会话完成为 `error.WorkerExitedCleanly`，`wait`/`expandBlocking` 返回该错误，不产生 `SessionResult`，也不计入 `sessions_failed`。
- `root_tokens` 与 `product_events` 为空，`product_text` 为空串。

失败原因包括 `SessionFailed`（worker 回报会话失败，附加原因在 `hint`）、`ShimAbiMismatch` 与 `HandshakeFailed`（装配错误）、`SpawnFailed`（进程创建失败）、`ChannelClosed`、`Timeout`、`ProtocolError`（通道与帧错误），以及 `TooLarge`、`Truncated`、`InvalidLength`、`InvalidEnumValue`、`InvalidMessageKind`（编解码错误）。

进程创建失败直接交付失败结果。通道读写失败、帧非法、握手读失败与会话超时都重建 worker 并整体重跑一次，第二次失败则交付失败结果。钩子表版本不一致与 `TokenTag` 数量不一致属于装配错误，不重试。

`cancel` 与 `deinit` 不交付失败结果：已取消的会话由 `wait` 返回 `error.Cancelled`，无人取走的票据由 `deinit` 统一销毁。

## 内部模块 `macro-rt-core`

`src/core.zig` 的重导出：

```zig
pub const token_kind = @import("token_kind.zig");
pub const types = @import("types.zig");
pub const wire = @import("wire.zig");
pub const flatbuffers = @import("flatbuffers");
pub const ast_gen = @import("ast/gen/StdAstFormat.zig");
pub const ast = @import("ast/encode.zig");
pub const ast_ctx = @import("ast/ctx.zig");
pub const fragment = @import("fragment.zig");
pub const hooks = @import("hooks.zig");
pub const cj_runtime = @import("cj_runtime.zig");
pub const session = @import("session.zig");
pub const sync = @import("sync.zig");
pub const process = @import("process.zig");
pub const engine = @import("engine.zig");
pub const fixture_marker = @import("fixture_marker.zig");
```

`types` 的内容与「对外 API」中的类型一致，另含 `MacroBinding` 与 `SourcePosition`。`engine` 额外重导出 `Config`、`Error`、`ExpandMode`、`Ticket`、`Stats`、`SessionRequest`、`SessionResult`、`MacroBinding`、`MacroDiagnostic`、`CallOutcome`，并提供 `pub const shim_abi_version: u32 = 1`。

`ast/schema.zig`、`ast/token.zig`、`ast/type.zig`、`ast/pattern.zig`、`ast/expr.zig`、`ast/decl.zig`、`ast/file.zig`、`std_pkg.zig` 是内部实现文件，不被 `core.zig` 重导出；它们通过 `ast/encode.zig`、`fragment.zig`、`session.zig` 与单元测试导入。块段模块 `fragment.zig` 仅由 `root.zig` 重导出 `Layout` 与 `layoutText`，其余解析接口只在 `macro-rt-core` 内部使用。

### `token_kind`

`common.TokenTag` 与 `std.ast.TokenKind` 线格式数值的双向映射。数值取自 `token_kind.cj:1237` 的 `getTokenID`。

```zig
pub const CjKind = u16;
pub const rshift: CjKind = 27;
pub const multiline_raw_string: CjKind = 150;
pub const cj_kind_names: [165][]const u8;
pub inline fn toCj(tag: TokenTag) CjKind;
pub fn fromCj(id: CjKind) ?TokenTag;
pub fn cjKindName(id: CjKind) ?[]const u8;
```

`cj_kind_names` 的下标即线格式数值，末尾 `162` 对应 `ILLEGAL`，`165` 起没有定义。`fromCj` 对 `RSHIFT`、`RSHIFT_ASSIGN`、`GE` 返回 `greater`，对 `COALESCING` 返回 `quest`：这些组合标签在 `common.TokenTag` 中没有对应项，产物的文本由 `WireToken.value` 完整保留。

### `wire`

```zig
pub const MessageKind = enum(u16) {
    hello = 1,
    session = 2,
    shutdown = 3,
    session_done = 4,
};

pub const SessionStatus = enum(u8) { completed = 0, failed = 1 };

pub const WireError = error{
    Truncated,
    TooLarge,
    InvalidMessageKind,
    InvalidEnumValue,
    InvalidLength,
    OutOfMemory,
};

pub const Hello = struct {
    shim_abi_version: u32,
    token_tag_count: u16,
    build_id: []const u8,
    toolchain_version: []const u8,
};

pub const Frame = struct {
    kind: MessageKind,
    body: []const u8,
};
```

帧格式为 `u32 payload_len`（不含本字段）、`u16 message_kind`、`body[payload_len - 2]`，一律小端定长整数加长度前缀字节串。`frame_header_bytes = 6`。

| 函数 | 说明 |
| :--- | :--- |
| `frameTotalLength(bytes: []const u8) ?usize` | 由长度字段算整帧字节数；不足 4 字节返回 `null` |
| `parseFrame(bytes: []const u8, max_bytes: u32) WireError!Frame` | 解析从帧起点开始的完整帧，`body` 借用 `bytes` |
| `encodeHello(enc: *FrameEncoder, hello: Hello) WireError!void` | 写入握手帧 |
| `decodeHello(alloc: std.mem.Allocator, body: []const u8) WireError!Hello` | 解码握手帧，字符串复制到 `alloc` |
| `encodeSession(enc: *FrameEncoder, session_id: u64, request: SessionRequest) WireError!void` | 写入会话请求帧 |
| `decodeSession(alloc, body) WireError!struct { session_id: u64, request: SessionRequest }` | 解码会话请求 |
| `encodeShutdown(enc: *FrameEncoder) WireError!void` | 写入退出帧 |
| `encodeSessionDone(enc, session_id, status, failure_reason, result) WireError!void` | 写入会话结果帧 |
| `decodeSessionDone(alloc, body) WireError!struct { session_id: u64, status: SessionStatus, failure_reason: []const u8, result: SessionResult }` | 解码会话结果 |

`FrameEncoder` 先写帧头再追加消息体，`end` 回填长度并返回整帧切片：

```zig
pub const FrameEncoder = struct {
    pub fn init(gpa: std.mem.Allocator) FrameEncoder;
    pub fn deinit(self: *FrameEncoder) void;
    pub fn begin(self: *FrameEncoder, kind: MessageKind) WireError!void;
    pub fn end(self: *FrameEncoder) WireError![]const u8;
    pub fn reset(self: *FrameEncoder) void;
    pub fn putU8(self: *FrameEncoder, v: u8) WireError!void;
    pub fn putU16(self: *FrameEncoder, v: u16) WireError!void;
    pub fn putU32(self: *FrameEncoder, v: u32) WireError!void;
    pub fn putU64(self: *FrameEncoder, v: u64) WireError!void;
    pub fn putI32(self: *FrameEncoder, v: i32) WireError!void;
    pub fn putBool(self: *FrameEncoder, v: bool) WireError!void;
    pub fn putStr(self: *FrameEncoder, v: []const u8) WireError!void;
    pub fn putRange(self: *FrameEncoder, r: common.TextRange) WireError!void;
    pub fn putPosition(self: *FrameEncoder, pos: SourcePosition) WireError!void;
    pub fn putTokens(self: *FrameEncoder, toks: []const WireToken) WireError!void;
    pub fn putCallSite(self: *FrameEncoder, site: CallSite) WireError!void;
};
```

`Decoder` 从帧体读取并校验剩余字节：

```zig
pub const Decoder = struct {
    pub fn init(bytes: []const u8) Decoder;
    pub fn remaining(self: *const Decoder) usize;
    pub fn getU8(self: *Decoder) WireError!u8;
    pub fn getU16(self: *Decoder) WireError!u16;
    pub fn getU32(self: *Decoder) WireError!u32;
    pub fn getU64(self: *Decoder) WireError!u64;
    pub fn getI32(self: *Decoder) WireError!i32;
    pub fn getBool(self: *Decoder) WireError!bool;
    pub fn getStr(self: *Decoder, alloc: std.mem.Allocator) WireError![]const u8;
    pub fn getRange(self: *Decoder) WireError!common.TextRange;
    pub fn getPosition(self: *Decoder) WireError!SourcePosition;
    pub fn getTokens(self: *Decoder, alloc: std.mem.Allocator) WireError![]WireToken;
    pub fn getCallSite(self: *Decoder, alloc: std.mem.Allocator) WireError!CallSite;
    pub fn finish(self: *const Decoder) WireError!void;
};
```

`finish` 在仍有未读字节时返回 `error.InvalidLength`。`getTokens` 按条目最小编码长度校验条目计数，避免按伪造的数量申请超大内存。`putTokens` 对 `MULTILINE_RAW_STRING`（数值 150）额外写入 `delimiter_num`。

### `ast_gen`

`src/ast/gen/StdAstFormat.zig` 由 `schema/StdAstFormat.fbs` 生成，导出 `ASTFormat` 命名空间：`Position`、`NodeBase`、`Node`、`Token`、`Reference`、`TokenPart`、各类节点表与 `AnyNode` / `AnyExpr` / `AnyDecl` / `AnyPattern` / `AnyType` / `MacroParam` 联合。联合成员名直接采用 schema 的成员名（`FUNC_DECL`、`BINARY_EXPR`），联合字段只接受生成的联合值，裸表字段只接受裸表值。

同目录的其他生成物：

- `StdAstFormat.zon`：schema 的反射形式（`flatbuffers.types.Schema`），生成的绑定从它取字段编号。
- `schema.sha256`：`sha256sum -c src/ast/gen/schema.sha256` 的输入。
- `schema_digest.zig`：`pub const sha256 = "<hex>";`，供 `src/ast/schema.zig` 的单元测试与编译期摘要比对。

生成物入库，默认构建与测试不调用 `flatc`。生成命令为 `zig build gen-ast`，一致性检查为 `zig build gen-check`。

### `ast`（编码入口）

```zig
pub const Ctx = ctx_mod.Ctx;
pub const Sig = ctx_mod.Sig;
pub const Error = ctx_mod.Error;
pub const ast = ctx_mod.ast;

pub const RootKind = enum { expr, decl, type, pattern, file, annotation };

pub fn categoryOf(kind: common.SyntaxKind) ?RootKind;
pub fn isDeclKind(kind: common.SyntaxKind) bool;
pub fn encodeNodeOfSig(ctx: *Ctx, sig: Sig) Error!ast.Node;
pub fn encodeNodeBase(ctx: *Ctx, ast_kind: []const u8, start: u32, end: u32) Error!ast.NodeBase;
pub fn encodeNode(ctx: *Ctx, root_kind: RootKind, sig: Sig) Error!ast.Node;
pub fn emit(ctx: *Ctx, root_kind: RootKind, sig: Sig) Error![]u8;
```

`categoryOf` 按 CST 标签决定根类别；`encodeNode` 组装 `Node` 表与 `NodeBase`；`emit` 写入根节点并返回带 4 字节长度头的缓冲区，长度字段的值是头与主体的总长度，调用方用 `ctx.gpa` 释放。编码不做解码方向的任何校验，产物由 `tests/` 下的 `flatc`、官方 verifier 与 golden 对照验证。

`Ctx` 的内部实现见 `ast_ctx`。

### `ast_ctx`

```zig
pub const ast = generated.ASTFormat;
pub const Error = std.mem.Allocator.Error || error{
    InvalidOffset,
    InvalidPosition,
    MalformedNode,
    DivisionByZero,
    Empty,
    WriteFailed,
};

pub inline fn isTrivia(kind: common.SyntaxKind) bool;

pub const Mapping = struct {
    start: u32,
    end: u32,
    file_id: u32,
    line: i32,
    column: i32,
};
```

`isTrivia` 对 `whitespace`、`newline`、`line_comment`、`block_comment`、`doc_comment`、`eof` 返回 `true`。`Mapping` 把片段缓冲区内的区间映射到调用点坐标系的 1 基行列，按 `start` 升序排列。`ast/token`、`ast/type`、`ast/pattern`、`ast/expr`、`ast/decl`、`ast/file` 里签名写作 `ctx_mod.Error` 的类型都是对这个错误集合的引用。

```zig
pub const Ctx = struct {
    gpa: std.mem.Allocator,
    builder: *flatbuffers.Builder,
    text: []const u8,
    file_id: u32,
    line_index: common.LineIndex,
    source_map: []const Mapping,

    pub fn init(gpa: std.mem.Allocator, builder: *flatbuffers.Builder, text: []const u8, file_id: u32) Ctx;
    pub fn deinit(self: *Ctx) void;
    pub fn pos(self: *Ctx, offset: u32) Error!ast.Position;
    pub inline fn invalidPos(self: *Ctx) ast.Position;
    pub inline fn nodeRange(self: *Ctx, node: *const common.GreenNode, start: u32) common.TextRange;
    pub fn nodeText(self: *Ctx, node: *const common.GreenNode, start: u32) Error![]const u8;
    pub fn textSlice(self: *Ctx, start: u32, end: u32) Error![]const u8;
    pub fn childStart(self: *Ctx, parent: *const common.GreenNode, parent_start: u32, index: usize) u32;
    pub fn sigAt(self: *Ctx, parent: *const common.GreenNode, parent_start: u32, n: usize) ?Sig;
    pub fn sigCount(self: *Ctx, parent: *const common.GreenNode) usize;
    pub fn findSig(self: *Ctx, parent: *const common.GreenNode, parent_start: u32, kind: common.SyntaxKind) ?Sig;
    pub fn findSigNth(self: *Ctx, parent: *const common.GreenNode, parent_start: u32, kind: common.SyntaxKind, n: usize) ?Sig;
    pub fn sigChildren(self: *Ctx, gpa: std.mem.Allocator, parent: *const common.GreenNode, parent_start: u32) Error![]Sig;
    pub fn collectListItems(
        self: *Ctx,
        parent: *const common.GreenNode,
        parent_start: u32,
        filter: ItemFilter,
        after: ?common.SyntaxKind,
        out: *std.ArrayListUnmanaged(ListItem),
    ) Error!void;
};
```

`pos` 在有 `source_map` 时用映射项换算位置，否则用 `line_index` 按片段自身坐标换算；返回的 `ast.Position` 行列均从 1 起。映射以起点不晚于待查字节位置的最后一项为基准，因此节点终点位于 token 末尾时得到该 token 的末尾位置。`invalidPos` 返回 `{0, 0}` 的位置，仓颉侧据此判定位置缺失。

`sigAt`、`sigCount`、`findSig`、`findSigNth`、`sigChildren` 只统计非平凡子节点，`Sig.start` 是子节点在片段文本中的绝对起点；`sigChildren` 返回的切片用传入的 `gpa` 分配，调用方负责释放。`collectListItems` 收集直接子节点中满足 `filter` 的元素，并把紧随其后的逗号与 `&` 记在前一个元素上；`after` 非空时只从该标签之后开始收集，用于 `class A <: B & C` 这类列表。

```zig
pub const ItemFilter = *const fn (common.SyntaxKind) bool;

pub const ListItem = struct {
    sig: Sig,
    comma: ?ast.Position = null,
    bit_and: ?ast.Position = null,
};

pub fn firstSig(sig: Sig, filter: ItemFilter) ?Sig;

pub const Sig = struct {
    node: *const common.GreenNode,
    start: u32,
    index: usize,

    pub inline fn end(self: Sig) u32;
    pub inline fn range(self: Sig) common.TextRange;
};

pub fn takeList(ctx: *Ctx, comptime T: type, list: *std.ArrayListUnmanaged(T)) Error!?[]T;
```

`takeList` 把列表内容取成切片；空列表返回 `null`，对应字段不写入。返回内存由 `ctx.gpa` 分配，编码器在写表后自行释放。

### `ast/schema`

```zig
pub const TypeKind = enum(u16) {
    invalid = 0,
    unit = 1,
    int8 = 2,
    int16 = 3,
    int32 = 4,
    int64 = 5,
    int_native = 6,
    ideal_int = 7,
    uint8 = 8,
    uint16 = 9,
    uint32 = 10,
    uint64 = 11,
    uint_native = 12,
    float16 = 13,
    float32 = 14,
    float64 = 15,
    ideal_float = 16,
    rune = 17,
    nothing = 18,
    boolean = 19,
};

pub const LitConstKind = enum(u16) {
    integer = 0,
    rune_byte = 1,
    float = 2,
    rune = 3,
    string = 4,
    jstring = 5,
    boolean = 6,
    unit = 7,
    none = 8,
};

pub const StringKind = enum(u16) {
    normal = 0,
    jstring = 1,
    multiline = 2,
    multiline_raw = 3,
};

pub fn astKind(kind: common.SyntaxKind) ?[]const u8;
```

`TypeKind` 是仓颉 `TypeKind` 的数值快照，`LitConstKind` 与 `StringKind` 分别对应 `LitConstExpr` 的字面量类别与字符串类别。`astKind` 给出 CST 标签对应的 `ast_kind` 字符串；需要看节点内容才能决定的标签（`path_expr`、字面量、`enum_constructor`）由各编码器按结构分派。

模块的单元测试把 `@embedFile("StdAstFormat.fbs")` 的摘要与 `gen/schema_digest.zig` 的常量比对，schema 改动而生成物未更新时 `zig build test` 失败。

### `ast/token`

```zig
pub fn cjKind(kind: common.SyntaxKind) ctx_mod.Error!u16;
pub const illegal_kind: u16 = 162;
pub fn isTokenKind(kind: common.SyntaxKind) bool;
pub fn encodeToken(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Token;
pub fn isSingleQuote(kind: common.SyntaxKind, text: []const u8) bool;
pub fn delimiterCount(text: []const u8) u32;
pub fn literalContent(kind: common.SyntaxKind, text: []const u8) []const u8;
pub fn encodeTokenVector(ctx: *Ctx, sigs: []const Sig) ctx_mod.Error!?[]ast.Token;
pub fn encodeReference(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Reference;
pub fn encodeTokenPart(ctx: *Ctx, sigs: []const Sig) ctx_mod.Error!ast.TokenPart;
pub fn collectLeafSigs(ctx: *Ctx, sig: Sig, out: *std.ArrayListUnmanaged(Sig)) ctx_mod.Error!void;
```

`cjKind` 先把 CST 叶子标签还原成 `common.TokenTag`，再换算成线格式数值；`coalescing`、`rshift`、`rshift_assign`、`greater_equal` 直接取组合运算符的数值。`literalContent` 按仓颉 `Token.value` 的约定切出字面量正文，`isSingleQuote` 与 `delimiterCount` 提供定界信息。

### `ast/type`

```zig
pub const TypeName = struct { text: []const u8, colon: ?ast.Position = null };

pub const Options = struct {
    comma: ?ast.Position = null,
    bit_and: ?ast.Position = null,
    name: ?TypeName = null,
};

pub fn isTypeKind(kind: common.SyntaxKind) bool;
pub fn astKindOf(ctx: *Ctx, sig: Sig) ?[]const u8;
pub fn encodeType(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Type;
pub fn encodeTypeOpt(ctx: *Ctx, sig: Sig, options: Options) ctx_mod.Error!ast.Type;

pub const TypeArguments = struct {
    left: ?ast.Position = null,
    items: ?[]ast.Type = null,
    right: ?ast.Position = null,

    pub fn deinit(self: TypeArguments, ctx: *Ctx) void;
};
pub fn encodeTypeArgumentList(ctx: *Ctx, list: Sig) ctx_mod.Error!TypeArguments;
pub fn encodeRefType(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.RefType;
pub fn firstTypeSig(ctx: *Ctx, sig: Sig) ?Sig;
```

`Options.comma` 与 `bit_and` 是紧随该类型之后的分隔符位置，读端据此还原列表分隔；`name` 用于 `x: T` 形式的命名参数类型。`path_type` 按段数分派为 `ref_type` 或 `qualified_type`。`TypeArguments.items` 由 `ctx.gpa` 分配，调用方用 `TypeArguments.deinit` 释放。

### `ast/pattern`

```zig
pub fn isPatternKind(kind: common.SyntaxKind) bool;
pub fn astKindOf(ctx: *Ctx, sig: Sig) ?[]const u8;
pub fn encodePatternOf(ctx: *Ctx, sig: Sig, ast_kind: []const u8) ctx_mod.Error!ast.Pattern;
pub fn encodePattern(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Pattern;
```

### `ast/expr`

```zig
pub fn isExprKind(kind: common.SyntaxKind) bool;
pub fn astKindOf(ctx: *Ctx, sig: Sig) ?[]const u8;
pub fn encodeExpr(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Expr;
pub fn encodeFuncArg(ctx: *Ctx, sig: Sig, comma: ?ast.Position) ctx_mod.Error!ast.FuncArg;
pub fn encodeBlockTable(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Block;
pub fn encodeBlock(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Expr;
pub fn firstExprSig(ctx: *Ctx, sig: Sig) ?Sig;
```

`encodeBlockTable` 产出裸 `Block` 表，供 `FuncBody`、`IfExpr`、`WhileExpr` 等字段使用；`encodeBlock` 在它外面包一层 `Expr` 联合。`unsafe { … }` 编码为带 `unsafe_pos` 的 `Block`，`NodeBase.begin` 取 `unsafe` 关键字位置。零形参 lambda 仍写入一张没有括号位置的 `FuncParamList`。

### `ast/decl`

```zig
pub fn isDeclKind(kind: common.SyntaxKind) bool;
pub fn astKindOf(ctx: *Ctx, sig: Sig) ?[]const u8;
pub fn encodeDecl(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Decl;
pub fn encodeDeclBase(ctx: *Ctx, ast_kind: []const u8, sig: Sig) ctx_mod.Error!ast.DeclBase;

pub const IdentOverride = struct {
    sig: ?Sig = null,
    text: ?[]const u8 = null,
};
pub fn encodeDeclBaseWith(ctx: *Ctx, ast_kind: []const u8, sig: Sig, ident: IdentOverride) ctx_mod.Error!ast.DeclBase;

pub const VarDeclParts = struct {
    type_sig: ?Sig = null,
    colon: ?Sig = null,
    keyword: ?Sig = null,
    is_var: bool = false,
    empty_keyword: bool = true,
    initializer: ?Sig = null,
    assign: ?Sig = null,
};
pub fn encodeVarDeclTable(ctx: *Ctx, ident: Sig, parts: VarDeclParts) ctx_mod.Error!ast.VarDecl;
pub fn encodeResourceVarDecl(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.VarDecl;
pub fn encodePatternVarDecl(ctx: *Ctx, ident: Sig) ctx_mod.Error!ast.Decl;
pub fn encodeFuncBody(
    ctx: *Ctx,
    sig: Sig,
    params: ?Sig,
    arrow: ?Sig,
    ret_type: ?Sig,
    body: ?Sig,
    generic: ?Sig,
) ctx_mod.Error!ast.FuncBody;
pub fn encodeFuncParam(ctx: *Ctx, sig: Sig, comma: ?ast.Position) ctx_mod.Error!ast.FuncParam;
pub fn encodeAnnotation(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.Annotation;
pub fn encodeMacroInvocation(ctx: *Ctx, sig: Sig, at: Sig, path: MacroPath, input_decl: ?Sig) ctx_mod.Error!ast.MacroInvocation;

pub const MacroPath = struct {
    segments: []const Sig,
    dots: []const Sig,

    pub fn last(self: MacroPath) ?Sig;
    pub fn fullName(self: MacroPath, ctx: *Ctx) ctx_mod.Error![]u8;
    pub fn deinit(self: *MacroPath, gpa: std.mem.Allocator) void;
};
pub fn collectMacroPath(ctx: *Ctx, sig: Sig) ctx_mod.Error!MacroPath;
```

`IdentOverride` 用于标识符嵌在模式里的声明（`let x = …`）与运算符重载函数：`sig` 指定名字所在的叶子，`text` 写入由两个叶子拼成的名字（`[]`、`()`）。`VarDeclParts.empty_keyword` 对应编译器 `VarDecl` 的 `emptyKeyword`：资源声明、形参与主构造器成员参数都不写 `var` / `let` 关键字。`encodeMacroInvocation` 写入 `MacroInvocation` 表，宏名是 `@` / `@!` 之后直接排列的 `identifier` 与 `dot` 叶子，`decl` 字段承载注解式声明宏修饰的声明。`MacroPath.fullName` 返回的全名由 `ctx.gpa` 分配，`MacroPath.deinit` 释放各段切片。

### `ast/file`

```zig
pub fn encodeFile(ctx: *Ctx, sig: Sig) ctx_mod.Error!ast.File;
```

编码整份文件：`package_header`、`features_directive`、`import_spec` 与顶层声明。

### `layoutText` 与 `Layout`

`macro-rt` 重导出片段布局工具供宿主还原产物 token 的文本区间：

```zig
pub const Layout = struct {
    text: []u8,
    spans: []common.TextRange,

    /// 释放文本与区间。
    pub fn deinit(self: *Layout, gpa: std.mem.Allocator) void;
};

/// 把产物 token 序列拼接为片段文本与每个 token 的输出区间；返回的 `Layout` 由调用方执行 `deinit`。
pub fn layoutText(gpa: std.mem.Allocator, tokens: []const WireToken) Error!Layout;
```

`text` 与 `spans` 均按调用方传入的 `gpa` 分配，`Layout.deinit` 使用同一分配器释放。

### `fragment`

```zig
pub const Kind = enum {
    expr,
    decl,
    prop_member,
    primary_ctor,
    pattern,
    type,
    top_level,
    annotation_args,
};

pub const Error = std.mem.Allocator.Error || error{
    TextMismatch,
    TextTooLarge,
    ParseFailed,
    EmptyFragment,
    LexFailed,
    InvalidPosition,
};
```

`Kind` 对应参考实现的 `CJ_AST_Parse*` 系列与 `cangjieLex` 的消费方。`prop_member` 与 `primary_ctor` 都按类体作用域解析声明；`top_level` 解析整份文件。

```zig
pub const Layout = struct {
    text: []u8,
    spans: []common.TextRange,

    pub fn deinit(self: *Layout, gpa: std.mem.Allocator) void;
};

pub const Result = struct {
    root: *const common.GreenNode,
    root_start: u32,
    root_kind: ast.RootKind,
    processed_tokens: usize,
    source_map: []const ast_ctx.Mapping,
    events: []const common.Event,

    pub fn tokenRangeOf(self: *const Result, start: u32, end: u32) struct { start: usize, end: usize };
};

pub fn needsSpace(cur: common.TokenTag, next: common.TokenTag) bool;
pub fn appendTokenText(out: *std.ArrayListUnmanaged(u8), gpa: std.mem.Allocator, tok: wire.WireToken) std.mem.Allocator.Error!void;
pub fn layoutText(gpa: std.mem.Allocator, tokens: []const wire.WireToken) Error!Layout;
pub fn parse(
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    kind: Kind,
    text: []const u8,
    tokens: []const wire.WireToken,
    features: common.features.FeatureSet,
    file_id: u32,
    err_text: ?*[]const u8,
) Error!Result;
pub fn rootKindOf(kind: Kind) ast.RootKind;
```

`layoutText` 按 `needsSpace` 的判定在相邻 token 之间补空格，并记录每个 token 的输出区间。`parse` 要求 `text` 与 `layoutText(tokens)` 的输出完全一致，否则返回 `error.TextMismatch`；`arena` 持有语法树、事件流与位置映射，须比返回的 `Result` 活得更久。`features` 是调用方选定的 feature 总表，片段内字符串插值的二次词法分析与内置注解识别共用这份总表。语法诊断非空时返回 `error.ParseFailed`，渲染后的文本写入 `err_text`。`processed_tokens` 对应参考实现的 `tokenCounter`，尾部换行与分号在计数前剥离。

`Result.tokenRangeOf` 把片段字节区间换算成输入 token 的下标区间（左闭右开），端点位于 token 之间的空白里时向外取整到相邻 token。

`needsSpace` 供 `hooks.CJ_CheckAddSpace` 判定相邻 token 是否补空格；`appendTokenText` 按 `tokenToString` 的规则把 token 值还原成源码文本，`layoutText` 与 `CJ_AST_DiagReport` 的 token 终点计算使用它。

### `hooks`

`hooks.zig` 实现 `std.ast` 需要的 16 个 C 入口，并把 `macro-shim` 的钩子表绑定到这些实现。

```zig
pub const ParseRes = ffi_abi.ParseRes;
pub const shim_abi_version: u32 = ffi_abi.shim_abi_version;
pub const Hooks = ffi_abi.Hooks;

pub const ItemKind = enum(u8) { string = 1, int64 = 2, boolean = 3, tokens = 4 };

pub const Item = struct {
    key: [:0]const u8,
    kind: ItemKind,
    value: *const anyopaque,
};

pub const ChildMessages = struct {
    name: []const u8,
    items: []const Item,
    children: []const ChildMessages = &.{},
};

pub const Position = struct { file_id: u32, line: i32, column: i32 };

pub const Invocation = struct {
    func: *const anyopaque,
    is_attr: bool,
    attr_bytes: []const u8,
    input_bytes: []const u8,
    raw_product: ?[*]const u8 = null,
};
```

`Invocation.func` 是宏函数地址；`is_attr` 决定按 `AttrFuncPtrT` 还是 `CommonFuncPtrT` 调用。`attr_bytes` 与 `input_bytes` 是 `[count][tokens]` 形式的 token 流，`raw_product` 由 `invokeTask` 在宏体返回后填入。

```zig
pub const MacroContext = struct {
    arena: std.mem.Allocator,
    session_id: u64,
    package: []const u8,
    name: []const u8,
    file_id: u32,
    call_range: common.TextRange,
    ident_range: common.TextRange,
    begin: Position,
    end: Position,
    parents: []const []const u8,
    diagnostics: *std.ArrayListUnmanaged(wire.MacroDiagnostic),
    items: std.ArrayListUnmanaged(Item),
    children: std.ArrayListUnmanaged(ChildMessages),
    product: []const wire.WireToken,
    invocation: ?*Invocation,
    aborted: bool,

    pub fn deinit(self: *MacroContext) void;
};
```

`MacroContext` 由 `Session.createUnit` 分配在堆上，生命周期覆盖整次宏体调用。`aborted` 在等待超时后置位，带上下文的钩子入口首先检查它，置位后直接返回 `null` / `0` / `false`；`CJ_CheckAddSpace` 与 `CJ_AST_Float64ToCPointer` 没有上下文，不受该标记影响。`begin` 是 `@` 的位置，`end` 是调用区间结束位置，两者行列均从 1 起。宏体返回的产物 token 位置在 `session.zig` 中按 cjc `IsTokenInCurFile`/`RefreshNewTokensPos` 整次调用语义改写：仅当全部产物 token 的 `file_id` 都等于调用点文件标识且 `line > 0`、`column > 0` 时保留各自原位置；只要有一个 token 位置缺失或来自其它文件，本次调用的全部产物 token 都改写为 `begin`（混合原始与新生成 token 时不会只改写新 token）；`CJ_AST_Lex` 在宏上下文中产出的词法 token 仍统一改写为调用点起点。

```zig
pub fn invokeTask(args: ?*anyopaque) callconv(.c) ?*anyopaque;
pub fn bound() Hooks;
pub fn tokensByteLength(bytes: [*]const u8) ?usize;
pub fn setFeatures(set: common.features.FeatureSet) void;

pub const diag_report_ok: u8 = 0;
pub const diag_report_range_error: u8 = 1;
pub const diag_report_file_id_error: u8 = 2;
```

`invokeTask` 是 `RunCJTask` 的任务体：按 `MacroContext.invocation` 调用宏函数，把返回的缓冲区写进 `raw_product`。`bound()` 返回本模块 16 个入口的地址表，worker 在 `dlopen` 成功后把它写入宏包里的 `macro_shim_hooks`。`tokensByteLength` 计算纯 token 流 `[u32 count][token]*` 的总字节数，格式非法时返回 `null`。

`setFeatures` 设置进程级的 feature 总表并由它派生 lexer 部分表。钩子入口没有携带启用表的参数，因此 worker 在启动时解析 `--features` 后调用一次；`CJ_AST_Lex` 与片段解析入口共用该总表，`CJ_AST_ParseAnnotationArguments` 没有调用点上下文，同样使用它。

导出的 C 入口：

| 符号 | 行为 |
| :--- | :--- |
| `CJ_AST_Lex` | 字符串词法分析；`>>=` 紧跟 `>` 时切成 `>>` 与 `=>`；宏展开中把全部 token 的位置改写为调用点起点；返回带 4 字节长度头的 token 流，末尾包含 `END` |
| `CJ_AST_ParseExpr` | 表达式片段解析，回写 `token_counter` |
| `CJ_AST_ParseDecl` | 声明片段解析，作用域为未知 |
| `CJ_AST_ParsePropMemberDecl` | 属性成员声明解析，作用域为类体 |
| `CJ_AST_ParsePrimaryConstructor` | 主构造器解析，作用域为类体 |
| `CJ_AST_ParsePattern` | 模式片段解析，回写 `token_counter` |
| `CJ_AST_ParseType` | 类型片段解析，回写 `token_counter` |
| `CJ_AST_ParseTopLevel` | 整份文件解析 |
| `CJ_AST_ParseAnnotationArguments` | 注解实参解析，不需要上下文对象 |
| `CJ_CheckParentContext` | 按全名在父链中查找；`report` 为真时把失败记入诊断 |
| `CJ_SetItemInfo` | 记录子宏消息；接管并释放调用方传入的 `key` 与 `value` 缓冲 |
| `CJ_GetChildMessages` | 组装以空指针结尾的三层指针数组，返回值由调用方用 libc `free` 释放 |
| `CJ_CheckAddSpace` | 逐对写入是否补空格的标记，末项固定为 `false` |
| `CJ_AST_DiagReport` | 按 token 计算位置区间、校验后记录诊断，返回 `diag_report_*` 码 |
| `CJ_GetMacroPosition` | 回写调用点起点（`@` 的位置） |
| `CJ_AST_Float64ToCPointer` | 把 `Float64` 格式化为 NUL 结尾文本，由调用方用 libc `free` 释放 |

`CJ_SetItemInfo` 的所有返回路径都释放转交过来的缓冲；`tokens` 类型的值会补上 4 字节长度头，因为仓颉侧 `Tokens.toBytes()` 不带长度头而 `Tokens(buf)` 需要它。`CJ_AST_DiagReport` 的区间取 `tokens[0].Begin() .. tokens.back().End()`，末尾 `NL` 回退到它的起点；仅在 token 非空时校验起点严格大于调用点起点、终点不超过调用点终点。token 为空时退回调用点区间。

### `cj_runtime`

```zig
pub const CJThreadHandle = *anyopaque;
pub const TaskFunc = *const fn (?*anyopaque) callconv(.c) ?*anyopaque;

pub const HeapParam = extern struct {
    regionSize: usize,
    heapSize: usize,
    exemptionThreshold: f64,
    heapUtilization: f64,
    heapGrowth: f64,
    allocationRate: f64,
    allocationWaitTime: usize,
};

pub const GCParam = extern struct {
    gcThreshold: usize,
    garbageThreshold: f64,
    gcInterval: u64,
    backupGCInterval: u64,
    gcThreads: i32,
};

pub const LogParam = extern struct {
    logLevel: i32,
};

pub const ConcurrencyParam = extern struct {
    thStackSize: usize,
    coStackSize: usize,
    processorNum: u32,
};

pub const RuntimeParam = extern struct {
    heapParam: HeapParam,
    gcParam: GCParam,
    logParam: LogParam,
    coParam: ConcurrencyParam,
};

pub fn paramFromEnv(env: *const std.process.Environ.Map) RuntimeParam;
```

`RuntimeParam` 的字段与 `runtime/src/Cangjie.h` 的 `InitCJRuntime` 参数一一对应，默认值取编译器 `CallRuntime` 的常量。`paramFromEnv` 只允许 `cjHeapSize`（堆上限，单位 `kb` / `mb` / `gb`，须不小于 4 MB）与 `cjStackSize`（cjthread 的调用帧内存，范围 `[64KB, 1GB]`）覆盖默认值；非法值回退默认并在 stderr 打一行警告。

```zig
pub const Error = error{
    OpenFailed,
    MissingInitCJRuntime,
    MissingRunCJTask,
    MissingReleaseHandle,
    InitFailed,
    TaskSpawnFailed,
    Timeout,
    OutOfMemory,
};

pub const Runtime = struct {
    pub fn open(path: []const u8) Error!Runtime;
    pub fn deinit(self: *Runtime) void;
    pub fn initialize(self: *Runtime, params: *const RuntimeParam) Error!void;
    pub fn runTask(self: *Runtime, func: TaskFunc, args: ?*anyopaque) Error!CJThreadHandle;
    pub fn release(self: *Runtime, handle: CJThreadHandle) void;
};

pub fn runGlobalInit(runtime: *Runtime, func: TaskFunc, timeout_ms: i64) Error!void;

pub const Waiter = struct {
    pub fn run(runtime: *Runtime, func: TaskFunc, arg: ?*anyopaque, timeout_ms: i64) Error!?*anyopaque;
};
```

`Runtime.open` 只解析 `InitCJRuntime`、`RunCJTask`、`ReleaseHandle` 三个符号。`runGlobalInit` 执行宏包的 `global_init$_reset`：`func` 必须直接是编译器生成的 C 入口，不能包一层本地转发函数，因为运行时的帧分类只把 `libcangjie-runtime.so`、`cjc` 与解释器的地址范围当作 native 帧。等待通过 `ResetNotify` 回调唤醒条件变量，`timeout_ms <= 0` 表示无限等待。

`Waiter.run` 提交任务并等待结果，返回宏函数的原始返回值；超时返回 `error.Timeout`，等待器不释放，由随后退出的 worker 进程整体回收。

### `session`

```zig
pub const max_expansion_rounds: usize = 64;

pub const Error = error{
    Timeout,
    OutOfMemory,
    MacroLibMissing,
    MacroLibLoadFailed,
    ShimAbiMismatch,
    NotConverging,
};

pub const Options = struct {
    call_timeout_ms: i64 = 10_000,
    features: common.features.FeatureSet = common.features.default_set,
};
```

单次会话最多展开 `max_expansion_rounds` 轮，超过时返回 `error.NotConverging`，避免宏体不断产出新调用时无法结束。`call_timeout_ms <= 0` 表示无限等待。`features` 是片段解析入口采用的 feature 总表，与 worker 启动参数设定的总表一致。

```zig
pub const Session = struct {
    gpa: std.mem.Allocator,
    arena: std.mem.Allocator,
    arena_state: std.heap.ArenaAllocator,
    runtime: *cj_runtime.Runtime,
    macro_libs: []const types.MacroLibEntry,
    options: Options,
    packages: std.StringHashMapUnmanaged(*Package),
    bindings: []const wire.MacroBinding,
    diagnostics: std.ArrayListUnmanaged(wire.MacroDiagnostic),
    calls: std.ArrayListUnmanaged(wire.CallOutcome),
    session_id: u64,
    file_id: u32,

    pub fn init(
        gpa: std.mem.Allocator,
        runtime: *cj_runtime.Runtime,
        macro_libs: []const types.MacroLibEntry,
        options: Options,
    ) Session;
    pub fn deinit(self: *Session) void;
    pub fn run(self: *Session, session_id: u64, request: wire.SessionRequest) Error!wire.SessionResult;
};
```

一个 worker 常驻一个 `Session` 实例，跨会话复用已加载的宏包与钩子绑定。`init` 不加载任何宏包；`run` 开始时重置会话 arena、清空 `calls` 与 `diagnostics`，并把所有已加载宏包的 `initialized` 复位，使每个宏包的 `global_init$_reset` 每个会话执行一次。

`run` 的执行顺序：按调用位置选择片段入口解析输入，收集其中的宏调用并递归按 post-order 展开，替换回输入 token 流后重新词法与语法分析，直到输入中不再出现宏调用；随后调用宏体，得到产物，再对产物重复同一流程。子调用失败时父调用直接判定失败，父宏体不再执行。宏体返回恰好一个 `ILLEGAL` token 时判定本次调用失败。

`run` 的 `Error` 覆盖宏包缺失、加载失败、钩子表版本不一致、调用超时、展开轮数超限与内存耗尽。宏体报告的失败不返回错误，写进 `SessionResult.calls` 与 `SessionResult.diagnostics`。

`Session.deinit` 关闭全部宏包句柄并释放内部缓冲与 arena。

### `process`

```zig
pub const Error = error{
    SpawnFailed,
    ChannelClosed,
    Timeout,
    ProtocolError,
    OutOfMemory,
};

pub const channel_fd: std.posix.fd_t = 3;
pub const stderr_tail_capacity: usize = 8 * 1024;
```

`channel_fd` 是 worker 侧的通道描述符，子进程在 `execve` 前用 `dup2` 固定到该值。`stderr_tail_capacity` 是读取 worker stderr 尾部时保留的字节数。

```zig
pub const Child = struct {
    pid: std.posix.pid_t,
    channel: std.posix.fd_t,
    stderr_file: std.posix.fd_t,
    gpa: std.mem.Allocator,
    buffer: std.ArrayListUnmanaged(u8),
    reaped: bool,

    pub fn deinit(self: *Child) void;
    pub fn shutdown(self: *Child, timeout_ms: u32) void;
    pub fn terminate(self: *Child) void;
    pub fn reap(self: *Child, timeout_ms: u32) void;
    pub fn writeAll(self: *Child, bytes: []const u8, timeout_ms: u32) Error!void;
    pub fn readFrame(self: *Child, max_bytes: u32, timeout_ms: u32) Error!wire.Frame;
    pub fn stderrTail(self: *Child, out: []u8) []const u8;
};
```

`shutdown` 发送退出帧、关闭通道并在超时后强制终止；`terminate` 直接终止并回收；`reap` 在 `timeout_ms` 内等待退出，未退出则强制终止。`deinit` 释放缓冲与描述符，未回收的子进程须先调用 `reap` 或 `terminate`。`readFrame` 返回的 `Frame.body` 借用 `Child.buffer`，下一次读取前有效。`stderrTail` 用 `pread` 读取内存文件的尾部，须在 worker 退出之后调用。

```zig
pub const Environment = struct {
    gpa: std.mem.Allocator,
    bytes: []u8,
    pointers: []?[*:0]const u8,

    pub fn init(gpa: std.mem.Allocator) Error!Environment;
    pub fn deinit(self: *Environment) void;
    pub fn envp(self: *const Environment) [*:null]const ?[*:0]const u8;
};

pub const SpawnOptions = struct {
    exe: []const u8,
    args: []const []const u8 = &.{},
    env: *const Environment,
};

pub fn spawn(gpa: std.mem.Allocator, options: SpawnOptions) Error!Child;
pub fn kill(pid: std.posix.pid_t) void;
```

`Environment.init` 在 Linux 上从 `/proc/self/environ` 读取环境块，读不到时按空环境处理；`envp` 返回以 `null` 结尾的数组。`spawn` 创建 `socketpair`、`memfd` 与子进程：子进程的通道固定在 `channel_fd`，stdout 与 stderr 都 `dup2` 到同一个内存文件，父进程侧通道设为非阻塞，调用方在 worker 退出时 `reap` 回收。

`spawn` 只在 Linux 上实现；其他平台返回 `error.SpawnFailed`。

### `sync`

```zig
pub fn io() std.Io;
pub const Mutex = std.Io.Mutex;
pub const Condition = std.Io.Condition;
pub fn duration(milliseconds: i64) std.Io.Clock.Duration;
```

引擎使用单个静态初始化的 `std.Io.Threaded` 实例完成跨线程休眠与唤醒；该实例不创建线程、不安装信号处理函数。`duration` 把毫秒换算成 `awake` 时钟的相对时长。

### `std_pkg`

```zig
pub fn shortNameOf(package: []const u8) ?[]const u8;
```

取 `std` 包的 mangle 短名（`std.ast` → `ax`、`std.deriving` → `ad`），表内容与编译器 `include/cangjie/Mangle/StdPkg.inc` 逐条对应。非表内包返回 `null`。返回的短名由编译期常量持有，调用方不得释放。

宏包全局初始化符号 `_CGP<可选包名>irHv` 的包名部分按这条规则生成：`std` 包取两位短名，其余包取 `<包名长度><包名>`。

### `fixture_marker`

```zig
pub const directory = ".zig-cache";
pub const crash_stderr_text = "fixture-worker: injected crash";
pub fn path(buffer: []u8, name: []const u8) error{NameTooLong}![]const u8;
```

夹具进程与集成检查共用的崩溃标记文件路径约定：`path` 把会话名规范成文件名可用的字符序列，写入 `.zig-cache/fixture-crash-<name>`。`crash_stderr_text` 同时写在夹具的 stderr 上，集成检查据此确认 stderr 尾部已经进入诊断的 `hint`。

## worker 可执行文件

`macro-rt-worker` 的命令行参数由 `Engine` 构造：

| 参数 | 说明 |
| :--- | :--- |
| `--channel-fd N` | 通道描述符，必填 |
| `--runtime-lib PATH` | CJ Runtime 动态库路径，必填 |
| `--macro-lib NAME=PATH` | 宏包名到动态库路径的映射，可重复 |
| `--call-timeout-ms N` | 单次宏体调用的等待超时 |
| `--toolchain-version TEXT` | 随握手帧上报的工具链标识 |
| `--max-message-bytes N` | 单帧字节上限 |
| `--features LIST` | 逗号分隔的启用 feature 规范文本；缺省使用内置默认总表，空值表示全部关闭 |

启动顺序：解析参数 → 解析 `--features` 并设置进程级 lexer 部分表 → 加载并初始化 CJ Runtime → 校验钩子表版本与 `TokenKind` 表长度 → 发送 `hello` 帧 → 循环读取 `session` 与 `shutdown` 帧。握手帧携带 `shim_abi_version`、`common.TokenTag` 数量、`build_id`（`macro-rt-worker`）与工具链版本。

会话处理：解码请求 → `Session.run` → 成功时回报 `session_done` 与完整结果，失败时回报 `session_done` 与失败原因。宏体调用超时向上返回 `error.Timeout`，进程以退出码 71 退出，由主进程按崩溃处理。

退出码：

| 值 | 含义 |
| :--- | :--- |
| 70 | 协议错误、通道断开或版本不一致 |
| 71 | 宏体调用超时 |
| 72 | 会话驱动错误（宏包缺失、加载失败、内存耗尽、未收敛） |
| 73 | 启动配置错误（参数缺失、运行时库加载或初始化失败） |

worker 不设会话级计时器，超时统一由主进程的通道读写超时判定；宏体在执行中无法安全中断，超时后 worker 直接退出。

## 工具

| 可执行文件 | 用法 | 用途 |
| :--- | :--- | :--- |
| `ast-dump` | `ast-dump --kind <expr\|decl\|type\|pattern\|file\|annotation> --source FILE -o OUT [--file-id N]` | 把一段源码片段编码成 `ASTFormat.Node` 缓冲区，供 `flatc` 与 verifier 校验 |
| `expand-probe` | `expand-probe --worker EXE --runtime-lib PATH --macro-lib NAME=PATH --name M --package PKG [--attr TEXT] [--input TEXT] [--binding NAME=PKG ...] [--position expr\|decl\|param\|annotation\|variant]` | 对单个宏调用启动真实 worker 与真实宏包，打印产物文本与 token |
| `runtime-probe` | `runtime-probe --runtime-lib PATH --macro-lib PATH --init-symbol NAME` | 单独执行宏包的全局初始化，区分运行时调度问题与会话问题 |
| `engine-smoke` | `engine-smoke WORKER_EXE RUNTIME_LIB` | 用真实 worker 验证进程创建、握手校验、会话帧编解码与失败结果构造 |
| `fixture-worker` | `fixture-worker --channel-fd N <其余参数>` | 协议夹具进程：不加载 CJ Runtime，按会话名注入崩溃、延迟与失败，供引擎集成检查使用 |

`fixture-worker` 的行为由 `--toolchain-version` 与根调用名决定：会话名含 `CrashFirst` 时第一次请求崩溃，含 `CrashAlways` 时每次崩溃，含 `Slow` 时推迟应答；工具链版本取握手前退出的标记值时，进程在发送 `hello` 之前直接退出。

## 构建步骤

| 步骤 | 说明 |
| :--- | :--- |
| `zig build` | 构建并安装 `macro-rt-worker`、`ast-dump`、`expand-probe`、`runtime-probe` |
| `zig build test` | 运行 `macro-rt-core`、库模块与 worker 侧的单元测试；Linux 上另跑引擎集成检查 |
| `zig build check` | 编译检查库模块、工具、夹具与集成检查程序，并运行 `engine-smoke` 以编译进程创建与调度代码；不运行单元测试与引擎集成检查 |
| `zig build smoke -Druntime-lib=PATH` | 用真实 `macro-rt-worker` 跑冒烟测试 |
| `zig build gen-ast` | 由 schema 重新生成绑定并写回 `src/ast/gen/`（需要 `flatc`） |
| `zig build gen-check` | 重新生成到构建缓存并与入库文件逐字节比较，不改写源码（需要 `flatc`） |

模块组成：

- `macro-rt-core` 导入 `common`、`frontend`、`flatbuffers`、`ffi-abi`，并以匿名导入挂载 `StdAstFormat.fbs`。
- `macro-rt` 导入 `macro-rt-core`、`common`、`frontend`；Linux 上 `link_libc = false`，其他平台不设这一限制。
- worker、`expand-probe`、`runtime-probe`、`engine-smoke`、引擎集成检查、`macro-rt-core` 的测试目标与 worker 的测试目标链接 libc：`CJ_*` 的返回值由 libc `malloc` 分配，`dlopen` 也需要 libc。`macro-rt` 库模块本身的测试目标沿用模块的链接设置。
- `ast-dump` 与库模块使用同一份 `macro-rt-core`。

生成链路：`flatc -b --schema --bfbs-comments --bfbs-builtins` 产出 `.bfbs` → `zfbs-parse` 产出 `.zon` → `zfbs-generate` 产出 Zig 绑定 → `zig fmt --stdin` 规范化，同时计算 `schema.sha256` 与 `schema_digest.zig`。生成物在写入前已经格式化，`zig fmt --check src` 不需要排除 `src/ast/gen/`。

## 测试脚本

脚本都在仓库根目录执行。`ast_cases.sh` 需要已构建的 `ast-dump`；`flatc_check.sh`、`ast_golden.sh` 与 `ast_verify.sh` 需要 `flatc`，`ast_verify.sh` 另外需要 C++ 编译器；`verify.sh` 需要 `cjc` 与 CJ Runtime。

| 脚本 | 说明 |
| :--- | :--- |
| `macro-rt/tests/ast_cases.sh` | 按 `tests/ast_cases.txt` 用 `ast-dump` 生成缓冲区到 `scratch/astcases/` |
| `macro-rt/tests/flatc_check.sh` | 用 `flatc -t --raw-binary --size-prefixed` 按 schema 把产物转成 JSON，转换失败即判定缓冲区不合法 |
| `macro-rt/tests/ast_verify.sh` | 用 `flatc --cpp` 生成绑定并编译 `tests/astverify/astverify.cpp`，用官方 `Verifier` 校验，`dump` 子命令按 schema 打印主要链路 |
| `macro-rt/tests/ast_golden.sh` | 把每个用例的 JSON 与 `tests/golden/<case>.json` 逐字节比较；`--update` 仅用于维护 |
| `macro-rt/tests/verify.sh` | 整体验证：各模块单元测试与格式检查、schema 摘要复核、重链接 `libcangjie-std-ast.so`、编译探针宏包、端到端展开与 `cjc --dump-ast` 基线对照 |

`tests/ast_cases.txt` 是固定用例集（`name|kind|source`），用例表只有这一份。`tests/macroprobe/` 存放探针宏包 `define.cj`、消费方 `app.cj` 与符号绑定探针 `bindprobe.c`。

## 依赖模块

### `ffi-abi`（`macro-shim`）

`std.ast` 的 C ABI 单一来源，逐条对应 `cangjie_runtime/stdlib/libs/std/ast/native/ast_api.h` 的 `extern "C"` 声明与 `ffi.cj:17-50` 的 `foreign` 声明。

```zig
pub const ParseRes = extern struct {
    node: ?[*]u8,
    e_msg: ?[*:0]u8,
};

pub const Entry = struct {
    symbol: []const u8,
    field: []const u8,
    Fn: type,
};

pub const entries: [16]Entry;
pub const Hooks = hooksType();
pub const shim_abi_version: u32 = 1;
pub const data_symbols = [_][]const u8{ "macro_shim_hooks", "macro_shim_abi_version" };

pub fn slotIndex(comptime field: []const u8) usize;
pub fn hook(comptime field: []const u8, table: *const Hooks) entries[slotIndex(field)].Fn;
```

`entries` 的顺序取 `ast_api.h` 的声明顺序；`ast_api.h` 未声明的 `CJ_GetMacroPosition` 与 `CJ_AST_Float64ToCPointer` 按 `ffi.cj` 的签名补在末尾，合计 16 项。`Hooks` 由 `entries` 生成，字段名取 `field`，字段类型是类型擦除的函数指针；`hook` 按字段名取出登记的函数指针类型，调用方用 `@call` 调用即可获得编译期签名检查。`macro-shim` 的转发层与 `macro-rt/hooks.zig` 的 `bound()` 都按这同一份登记工作，布局不存在第二份定义。

`macro-shim` 还导出数据符号 `macro_shim_hooks`（转发钩子表实例）与 `macro_shim_abi_version`；worker 在 `dlopen` 宏包之后按这两个符号写入钩子表并校验版本。升级 SDK 时按 `ast_api.h` 与 `ffi.cj` 更新 `entries`，布局或签名变化时递增 `shim_abi_version`。

### `flatbuffers`（`zfbs`）

`zfbs` 是 `nDimensional/zig-flatbuffers` `v0.4.0` 的本地补丁版本，导出三个模块：`flatbuffers`（运行时）、`parse`（`.bfbs` → `.zon`）、`generate`（`.zon` → Zig 绑定）。`macro-rt` 只引用 `flatbuffers` 运行时。

编码器使用的接口：

```zig
pub const Builder = struct {
    pub fn init(allocator: std.mem.Allocator) !Builder;
    pub fn deinit(self: *Builder) void;
    pub fn writeTable(self: *Builder, comptime T: type, fields: @field(T, "#constructor")) !T;
    pub fn writeRoot(self: *Builder, comptime T: type, root: T) !void;
    pub fn write(self: *Builder, writer: *std.Io.Writer) !void;
    pub fn writeAlloc(self: *Builder, allocator: std.mem.Allocator) ![]align(8) const u8;
};
```

生成的绑定通过 `#schema`、`#kind`、`#root`、`#type` 这些编译期字段把表与 schema 里的字段编号关联起来，`writeTable` 按生成的构造器写入标量与子表，字段缺失时使用生成代码给出的默认值。`ast.emit` 调用 `writeRoot` 与 `writeAlloc`，再补 4 字节长度头。

## 一致性约束

1. **钩子表版本**：`ffi_abi.shim_abi_version`、`macro-shim` 导出的 `macro_shim_abi_version`、`hooks.shim_abi_version` 与 `engine.shim_abi_version` 都是 1。宿主与 worker 握手时不比较 schema 版本，布局变化必须递增该常量。
2. **`TokenTag` 数量**：握手帧上报 `std.enums.values(common.TokenTag).len`，宿主用同一表达式核对；两端的标签集合不一致时判定为装配错误，不重试。
3. **`TokenKind` 数值表**：`token_kind.cj_kind_names` 固定 165 项，worker 启动时校验长度；`toCj` 与 `fromCj` 的映射表在编译期由同一组 `pairs` 生成。
4. **schema 摘要**：`src/ast/gen/schema_digest.zig` 的 `sha256`、`src/ast/gen/schema.sha256` 与 `schema/StdAstFormat.fbs` 的摘要一致。`zig build test` 做编译期比对，`zig build gen-check` 做逐字节比对，`tests/verify.sh` 用 `sha256sum -c` 复核。
5. **字面量内容**：`WireToken.value` 与 `LitConstExpr.literal` 都按仓颉 `Token.value` 的约定保存正文：普通字符串与 J 字符串去掉定界符，多行原始字符串同时去掉 `#`，字节字面量保留完整文本。主进程、worker 与探针统一用 `common.token.value` 读取 token 值；送上行时存原文会导致仓颉侧 `tokenToString` 补出双重引号。
6. **位置有效性**：仓颉侧以 `line == 0 && column == 0` 判定位置缺失并丢弃该 token。产物中新造的 token 可以没有位置，`fragment.parse` 会用片段自身坐标补齐 1 基位置。
7. **选择宏函数**：按 `CallSite.has_attr` 而不是 `attr_tokens.len` 在 `macroCall_a_*` 与 `macroCall_c_*` 之间二选一；`@M[]()` 的属性 token 为空，仍走带属性分支。
8. **宏包名来源**：根调用取 `CallSite.package`，嵌套调用按宏全名查 `SessionRequest.bindings`；查不到时报诊断并让该调用失败，不按配置顺序扫描全部宏包。
