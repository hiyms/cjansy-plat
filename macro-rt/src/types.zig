// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! `macro-rt` 对外类型与协议消息结构。
//!
//! 这些类型不持有内存：切片由调用方或解码时传入的分配器持有，所有权规则见各字段
//! 文档与 `Engine` 的接口约定。

const std = @import("std");
const common = @import("common");

/// 宏展开引擎的错误集合。
pub const Error = error{
    /// 无法创建 worker 进程。
    SpawnFailed,
    /// worker 未按协议完成握手。
    HandshakeFailed,
    /// 帧长度、消息种类或字段编码非法。
    ProtocolError,
    /// worker 进程异常退出。
    WorkerCrashed,
    /// 宏体主动以退出码 0 结束 worker 进程（例如 `Process.current.exit(0)`），
    /// 编译器语义为编译过程随之成功结束。
    WorkerExitedCleanly,
    /// 配置中缺少宏包动态库。
    MacroLibMissing,
    /// 宏包链接的 `macro-shim` 与 worker 的钩子表版本不匹配。
    ShimAbiMismatch,
    /// 会话或单次宏体调用等待超时。
    Timeout,
    /// 会话被取消。
    Cancelled,
    /// 票据不存在或已被取走。
    UnknownTicket,
    /// 内存耗尽。
    OutOfMemory,
};

/// worker 池的并行模式。
pub const ExpandMode = enum { serial, parallel };

/// 宏包名到动态库路径的映射项。
pub const MacroLibEntry = struct {
    /// 宏包全名（`org::a.b.c`）。
    package: []const u8,
    /// 动态库路径。
    path: []const u8,
};

/// 引擎配置。
pub const Config = struct {
    /// CJ Runtime 动态库路径。
    runtime_lib: []const u8,
    /// worker 可执行文件路径。
    worker_exe: []const u8,
    /// 宏包名到动态库路径的映射表。
    macro_libs: []const MacroLibEntry,
    /// 并行模式。
    expand_mode: ExpandMode,
    /// 工具链版本标识。
    toolchain_version: []const u8,
    /// worker 数上限；为 0 时按 `cpu_count / 2` 计算，至少 1。
    max_workers: u32 = 0,
    /// worker 连续空闲超过该毫秒数后退出，池保留一个 worker 作为下限。
    idle_timeout_ms: u32 = 60_000,
    /// 单次宏体调用等待超时（毫秒）。
    call_timeout_ms: u32 = 10_000,
    /// 单个会话等待超时（毫秒）。
    session_timeout_ms: u32 = 60_000,
    /// `Engine.deinit` 等待 worker 退出的超时（毫秒）。
    shutdown_timeout_ms: u32 = 2_000,
    /// 单帧字节上限。
    max_message_bytes: u32 = 64 * 1024 * 1024,
    /// 启用的 feature 总表。
    ///
    /// `null` 表示 worker 使用内置默认总表；非 `null` 时把该总表内的规范文本通过 `--features`
    /// 下发给 worker。
    features: ?common.features.FeatureSet = null,
};

/// 宏调用在源码中的位置类别。
pub const CallPosition = enum(u8) {
    /// 表达式位置。
    expr,
    /// 声明位置或自定义注解。
    decl,
    /// 形参位置。
    param,
    /// 注解实参位置。
    annotation,
    /// 枚举构造器位置。
    variant,
};

/// 宏调用所在的声明作用域。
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

/// 源码位置，行与列均从 1 起，与仓颉 `Position` 一致。
pub const SourcePosition = struct {
    /// 行号，从 1 起。
    line: i32,
    /// 列号，从 1 起，按字节计。
    column: i32,
};

/// 自带文本的词法单元。
///
/// 宏输入的文本可以不属于任何源缓冲，因此不能只携带字节区间。`value` 是 token 的
/// 原始文本，`file_id`、`line`、`column` 是它在调用点坐标系中的起点。
pub const WireToken = struct {
    tag: common.TokenTag,
    value: []const u8,
    /// 源文件标识，0 表示无来源。
    file_id: u32 = 0,
    line: i32 = 0,
    column: i32 = 0,
    is_single_quote: bool = false,
    delimiter_num: u16 = 1,
};

/// 会话根调用点。
pub const CallSite = struct {
    /// 宏全名（`a.b.Foo`）。
    name: []const u8,
    /// 宏定义所属包全名（`org::a.b.c`）。
    package: []const u8,
    /// 调用区间，覆盖 `@` 与输入。
    range: common.TextRange,
    /// 宏名标识符区间。
    ident_range: common.TextRange,
    /// 是否带 `!`。
    has_bang: bool,
    /// 是否带括号输入。
    has_paren_input: bool,
    /// 是否写了 `[...]`，对应编译器的 `MacroInvocation::HasAttr()`。
    ///
    /// 与 `attr_tokens.len` 相互独立：`@M[]()` 的属性 token 为空但仍按带属性宏查找与调用。
    /// 缺省值 `false` 只服务于手工构造请求的工具与测试，`analysis` 的构造路径总是显式填写。
    has_attr: bool = false,
    /// 属性 token，已去掉首尾 `[` 与 `]`。
    attr_tokens: []const WireToken,
    /// 输入 token，已去掉首尾 `(` 与 `)`。
    input_tokens: []const WireToken,
    /// 父宏调用全名链，由外到内。
    parents: []const []const u8,
    /// 调用位置类别。
    position: CallPosition,
    /// 声明作用域。
    scope: CallScope,
    /// 调用起点位置，即 `@` 的位置。缺省 `(0, 0)` 表示未提供。
    begin: SourcePosition = .{ .line = 0, .column = 0 },
    /// 调用终点位置，即调用区间的结束位置。缺省 `(0, 0)` 表示未提供。
    end: SourcePosition = .{ .line = 0, .column = 0 },
    /// 宏包动态库路径；空串表示由 worker 按 `Config.macro_libs` 查找。
    lib_path: []const u8 = "",
    /// 宏定义声明原名的末段（别名调用时用于拼 `macroCall_*` 符号）；空串回退 `name`。
    symbol_name: []const u8 = "",
    /// 产物按声明或表达式自适应重解析。
    adaptive_product: bool = false,
};

/// 客户端解析好的「宏全名 → 宏包 → 动态库」绑定。
///
/// 嵌套调用的宏包由客户端随请求下发：本仓库在同一个 worker 内展开子调用与查找符号，
/// 无法像编译器那样另起进程按调用点解析，只能沿用调用点文件一侧的解析结果。
pub const MacroBinding = struct {
    /// 宏全名（`a.b.Foo`），与 `CallSite.name` 的拼写一致。
    name: []const u8,
    /// 宏定义所属包全名（`org::a.b.c`）。
    package: []const u8,
    /// 宏包动态库路径；空串表示由 worker 按 `Config.macro_libs` 查找。
    lib_path: []const u8 = "",
    /// 宏定义声明原名的末段（别名/重导出可见名与定义名不同）。
    symbol_name: []const u8 = "",
    /// 宏定义形参数（1 = 普通宏，2 = 属性宏）；用于按调用是否带 `[...]` 选择候选。
    parameter_count: u8 = 1,
};

/// 会话请求。
pub const SessionRequest = struct {
    /// 调用点文件标识。
    file_id: u32,
    /// 调用点文件所属包全名，供嵌套内置宏 `@sourcePackage`。
    source_package: []const u8 = "",
    /// 调用点文件路径，供嵌套内置宏 `@sourceFile`。
    source_file: []const u8 = "",
    /// 根调用点。
    root: CallSite,
    /// 同一顶层项内全部调用的宏包绑定，按 `MacroBinding.name` 查表。
    /// 缺省值 `&.{}` 只服务于手工构造请求的工具与测试。
    bindings: []const MacroBinding = &.{},
};

/// 引擎累计统计。
pub const Stats = struct {
    workers_live: u32 = 0,
    workers_spawned: u64 = 0,
    sessions_done: u64 = 0,
    sessions_failed: u64 = 0,
    sessions_retried: u64 = 0,
};

/// 宏体通过 `diagReport` 上报的诊断。
///
/// 位置是调用点坐标系里的行列区间，从 1 起。宏体只认得 token 的行列，没有调用点文件的
/// 字节↔行列映射，因此线格式不能携带字节区间；由 `analysis` 换算回字节区间。
pub const MacroDiagnostic = struct {
    /// 诊断级别。
    severity: common.Severity,
    /// 源文件标识；`0` 表示无来源。
    file_id: u32,
    /// 诊断起点，从 1 起。
    begin: SourcePosition,
    /// 诊断终点（不含），从 1 起。
    end: SourcePosition,
    /// 诊断文本。
    message: []const u8,
    /// 附加提示，空串表示无提示。
    hint: []const u8,
};

/// 会话内单个调用点的展开结果。
pub const CallOutcome = struct {
    /// 宏全名。
    name: []const u8,
    /// 调用区间。
    range: common.TextRange,
    status: enum(u8) { expanded, failed, skipped },
    /// 失败原因；`status == .expanded` 时为 `null`。
    reason: ?[]const u8 = null,
};

/// 会话结果。
pub const SessionResult = struct {
    /// 根产物 token。
    root_tokens: []const WireToken,
    /// 产物文本；`product_events` 的区间相对该缓冲区。
    product_text: []const u8,
    /// 产物解析事件。
    product_events: []const common.Event,
    /// 会话内每个调用点的结果。
    calls: []const CallOutcome,
    /// 宏体上报的诊断。
    diagnostics: []const MacroDiagnostic,
};

/// 会话票据。
pub const Ticket = struct { id: u64 };
