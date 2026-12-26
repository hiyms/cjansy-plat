// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 宏展开提供方接口（`Provider`）：`analysis` 定义接口，宿主注入实现。
//!
//! `analysis` 自身不导入 `macro-rt`（后者需要创建进程与加载动态库，`wasm32-freestanding`
//! 目标无法编译），因此这里只声明展开协议，与 `PackageIndexProvider` 采用同一形态。
//! 原生适配层（类型转换 + `macro-rt`）放在独立模块 `analysis_macro`。

const common = @import("common");
const db_mod = @import("../db/Database.zig");

const Database = db_mod.Database;

/// 根调用所在位置，决定 `macro-rt` 选择哪一种片段解析入口。
pub const CallPosition = enum {
    /// 表达式位置（`HirExpr.macro_call`）。
    expr,
    /// 声明位置（`HirItem.macro_expand`）。
    decl,
    /// 形参位置（`Param.macro_call`）。
    param,
    /// 注解实参位置（`EnumPayloadElement.macro_call`，即枚举构造器载荷）。
    annotation,
    /// 枚举构造器位置（`EnumVariant.macro_call`）。
    variant,
};

/// 根调用所在作用域，由最近的声明祖先决定。
pub const CallScope = enum {
    /// 文件顶层。
    top_level,
    /// 类体。
    class_body,
    /// 结构体体。
    struct_body,
    /// 接口体。
    interface_body,
    /// 扩展体。
    extend_body,
    /// 枚举体。
    enum_body,
    /// 函数体（含属性访问器体与主构造器体）。
    func_body,
    /// 属性成员位置。
    prop_member,
    /// 主构造器参数位置。
    primary_ctor,
    /// 无法判定。
    unknown,
};

/// 自带文本的词法单元。
///
/// 宏输入的文本可以不属于任何源缓冲，因此除标签之外必须携带原文与行列。
pub const WireToken = struct {
    /// 词法单元标签。
    tag: common.TokenTag,
    /// 原始文本。
    value: []const u8,
    /// 源文件标识；`0` 表示无来源。
    file_id: u32 = 0,
    /// 起点行号（从 `0` 开始）。
    line: i32 = 0,
    /// 起点列号（从 `0` 开始，按字节计）。
    column: i32 = 0,
    /// 是否使用单引号形式（`Rune` 字面量）。
    is_single_quote: bool = false,
    /// 多行原始字符串的 `#` 数量；其余词法单元保持 `1`。
    delimiter_num: u16 = 1,
};

/// 源码位置，行与列均从 1 起，与仓颉 `Position` 一致。
pub const Position = struct {
    /// 行号，从 1 起。
    line: i32,
    /// 列号，从 1 起，按字节计。
    column: i32,
};

/// 一次展开请求的根调用点。
pub const CallSite = struct {
    /// 宏全名（`a.b.Foo`），由调用点的名字段拼接。
    name: []const u8,
    /// 宏定义所属包全名（`org::a.b.c`）。
    package: []const u8,
    /// 调用区间，覆盖 `@` 与被修饰的语法片段。
    range: common.TextRange,
    /// 宏名最后一个名字段的区间。
    ident_range: common.TextRange,
    /// 是否使用 `@!` 形式。
    has_bang: bool,
    /// 是否带括号输入。
    has_paren_input: bool,
    /// 是否写了 `[...]`（HIR 的 `MacroCall.attributes != null`）。
    ///
    /// 与 `attr_tokens.len` 相互独立：`@M[]()` 的属性 token 为空但仍按带属性宏查找与调用。
    has_attr: bool,
    /// `[...]` 内的属性词法单元，去掉首尾方括号。
    attr_tokens: []const WireToken = &.{},
    /// `(...)` 内的输入词法单元，去掉首尾圆括号。
    input_tokens: []const WireToken = &.{},
    /// 父宏调用全名链，由外向内。
    parents: []const []const u8 = &.{},
    /// 调用位置。
    position: CallPosition,
    /// 调用作用域。
    scope: CallScope,
    /// 调用起点位置（`@` 的位置，1 起）。
    begin: Position,
    /// 调用终点位置（调用区间结束位置，1 起）。
    end: Position,
    /// 宏定义声明原名的末段（别名调用时用于拼符号名）；空串回退 `name`。
    symbol_name: []const u8 = "",
    /// 产物按声明或表达式自适应重解析（语句位置的表达式宏、输入内嵌套声明的子调用）。
    adaptive_product: bool = false,
};

/// 客户端解析好的「宏全名 → 宏包」绑定。
///
/// worker 无法从片段文本重新做名字解析（它只有调用点文件一侧的 token），因此同一顶层项内
/// 每个调用（包括嵌套调用）的宏包都由本侧随请求下发。
pub const MacroBinding = struct {
    /// 宏全名（`a.b.Foo`），调用点可见拼写。
    name: []const u8,
    /// 宏定义所属包全名（`org::a.b.c`）。
    package: []const u8,
    /// 宏定义声明原名的末段。
    symbol_name: []const u8 = "",
    /// 宏定义形参数（1/2）。
    parameter_count: u8 = 1,
};

/// 一次展开请求。
pub const Request = struct {
    /// 调用点文件标识（`common.FileId.index`）；`0` 表示无来源。
    /// 自定义 provider 返回的 `ProductTokenOrigin.file_id` 必须为 `0` 或等于此值才进入位置映射。
    file_id: u32,
    /// 调用点文件所属包全名（供嵌套内置宏）。
    source_package: []const u8 = "",
    /// 调用点文件路径（供嵌套内置宏）。
    source_file: []const u8 = "",
    /// 根调用点。
    root: CallSite,
    /// 同一顶层项内全部调用的宏包绑定，按 `MacroBinding.name` 查表。
    bindings: []const MacroBinding = &.{},
};

/// 单次展开请求内某个调用的展开结果。
pub const CallOutcome = struct {
    /// 调用对应的宏全名。
    name: []const u8,
    /// 调用区间。
    range: common.TextRange,
    /// 展开状态。
    status: enum { expanded, failed, skipped },
    /// 失败或被跳过时的原因。
    reason: ?[]const u8 = null,
};

/// 宏体通过 `diagReport` 上报的诊断。
///
/// 位置是调用点坐标系里的行列区间，从 1 起；本侧负责换算成字节区间，换算不了说明两侧对
/// 调用点坐标的理解不一致，按内部错误处理。
pub const MacroDiagnostic = struct {
    /// 诊断级别。
    severity: common.Severity,
    /// 源文件标识；`0` 表示无来源。
    file_id: u32 = 0,
    /// 诊断起点，从 1 起。
    begin: Position,
    /// 诊断终点（不含），从 1 起。
    end: Position,
    /// 诊断文本。
    message: []const u8,
    /// 附加提示，空串表示无提示。
    hint: []const u8 = "",
};

/// 产物 token 在产物文本中的区间与它在调用点文件中的坐标。
///
/// 坐标来自宏体返回的 token（1 基行列）；调用侧据此把产物诊断映射回调用点原始区间。
pub const ProductTokenOrigin = struct {
    /// token 在 `Product.product_text` 中的输出区间。
    product_range: common.TextRange,
    /// token 标签。
    tag: common.TokenTag,
    /// 调用点文件中的 1 基行号；`<= 0` 表示无有效位置。
    line: i32 = 0,
    /// 调用点文件中的 1 基列号（按字节计）；`<= 0` 表示无有效位置。
    column: i32 = 0,
    /// 调用点文件标识（`common.FileId.index`）；`0` 表示无来源。
    ///
    /// 只有 `0` 或等于调用点文件标识的 token 才会被换算回调用点区间；
    /// 其它文件的 token 即使行列落在调用区间内也不进入映射。
    file_id: u32 = 0,
};

/// 一次展开请求的产物。
pub const Product = struct {
    /// 产物文本；`product_events` 中的区间相对该缓冲区计算。
    product_text: []const u8 = "",
    /// 产物语法事件流。
    product_events: []const common.Event = &.{},
    /// 产物 token 的文本区间与调用点坐标，按 `product_range.start` 升序。
    product_tokens: []const ProductTokenOrigin = &.{},
    /// 请求内每个调用的结果，按 post-order 排列。
    calls: []const CallOutcome = &.{},
    /// 宏体诊断。
    diagnostics: []const MacroDiagnostic = &.{},
};

/// 展开错误。
pub const Error = error{
    /// 宏包对应的动态库缺失或无法加载。
    MacroLibraryMissing,
    /// worker 池不可用（未启动、已关闭或全部退出）。
    WorkerUnavailable,
    /// 展开超时。
    Timeout,
    /// 宏体主动以退出码 0 结束执行进程，宿主按编译器语义将其视为本次编译成功结束。
    MacroTerminated,
    /// 提供方内部错误（帧格式、版本协商等）。
    Internal,
    /// 内存耗尽。
    OutOfMemory,
};

/// 宏展开提供方（宿主注入实现）。
pub const Provider = struct {
    /// 实现方上下文，由实现方解释。
    ptr: *anyopaque,
    /// 实现方虚表。
    vtable: *const VTable,

    /// 提供方虚表。
    ///
    /// 指针内存约定：`ptr` 由实现方持有；`db` 仅作只读借用。`expand`/`expand_many` 返回的
    /// `Product` 内部切片由实现方分配，由调用方按实现方约定释放。
    pub const VTable = struct {
        /// 提交一个根调用并等待展开结果。实现方负责 worker 池、超时与重试。
        ///
        /// 串行约束：同一个 `Provider` 上的 `expand` 调用必须由调用方串行发起，或由实现方
        /// 自行加锁。实现方通常在一块可复用的产物内存池上工作，并发调用会让后一次调用
        /// 回收前一次返回的 `Product` 内部切片。
        expand: *const fn (ptr: *anyopaque, db: *Database, request: Request) Error!Product,

        /// 批量入口（可选）：一次提交多个根调用，按 `requests` 顺序填满 `out`。
        ///
        /// 约定：
        /// - `out.len == requests.len`，实现方按 `requests` 的顺序填每个槽位，不要求按完成顺序；
        /// - 单个根的会话级失败（超时、worker 崩溃、宏包缺失、宏体报错等）不是错误：实现方在
        ///   该槽位填入 `Product`，其 `calls` 带上该根的 `failed` 结果与原因，其余槽位照常填写；
        /// - 只有整体性错误（内存耗尽、worker 池不可用）才返回错误，此时 `out` 的内容不被使用。
        ///
        /// 调用方在 `requests.len > 1` 时优先走本入口：一次提交让实现方把同一顶层项的多个根
        /// 交给各自 worker 并发执行，等价于编译器一次请求携带 `MultiMacroCalls`
        /// （`schema/MacroMsgFormat.fbs:94-96`）。实现方不实现本入口时保持 `null`，调用方逐根
        /// 提交。产物寿命与 `expand` 相同：下一次 `expand`/`expand_many` 之前有效。
        expand_many: ?*const fn (ptr: *anyopaque, db: *Database, requests: []const Request, out: []Product) Error!void = null,
    };
};
