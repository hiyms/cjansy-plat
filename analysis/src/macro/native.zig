// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! `macro-rt` 适配层：把 `analysis` 的展开接口接到 worker 池上。
//!
//! `analysis` 自身不含进程与动态库代码，宿主导入本模块后构造 provider 写入
//! `DatabaseConfig.macro`。这里负责两侧类型转换、错误映射与 `Engine` 生命周期。
//!
//! 内存约定：`expand`/`expand_many` 返回的 `Product` 指向本实例的内部内存池，在下一次
//! `expand`/`expand_many` 调用或 `deinit` 前有效；调用方在该窗口内消费或复制产物。并发调用
//! 在本层串行化，但产物寿命仍以「下一次任意线程的 `expand`/`expand_many`」为界。

const std = @import("std");
const common = @import("common");
const analysis = @import("analysis");
const macro_rt = @import("macro-rt");

const provider = analysis.macro_provider;
pub const MacroLibEntry = macro_rt.MacroLibEntry;
const Database = analysis.Database;

/// 适配层配置。切片必须在 `Native` 存活期间有效。
pub const Config = struct {
    /// CJ Runtime 动态库路径。
    runtime_lib: []const u8,
    /// `macro-rt-worker` 可执行文件路径。
    worker_exe: []const u8,
    /// 宏包全名（`org::a.b.c`）到动态库路径的映射。
    macro_libs: []const macro_rt.MacroLibEntry = &.{},
    /// 并行模式。
    expand_mode: macro_rt.ExpandMode = .parallel,
    /// 工具链版本标识。
    toolchain_version: []const u8 = "",
    /// worker 数上限；`0` 表示按 `cpu_count / 2` 计算。
    max_workers: u32 = 0,
    /// worker 连续空闲多久后退出（毫秒）。
    idle_timeout_ms: u32 = 60_000,
    /// 单次宏体调用超时（毫秒）。
    call_timeout_ms: u32 = 10_000,
    /// 单个会话超时（毫秒）。
    session_timeout_ms: u32 = 60_000,
    /// `deinit` 等待 worker 退出的超时（毫秒）。
    shutdown_timeout_ms: u32 = 2_000,
    /// 单帧字节上限。
    max_message_bytes: u32 = 64 * 1024 * 1024,
    /// 启用的 feature 总表；`null` 表示 worker 使用内置默认总表。
    features: ?common.features.FeatureSet = null,
};

/// 仅用于互斥量阻塞的静态单线程 `Io` 实例：不创建线程、不安装信号处理函数，
/// futex 调用在所有线程之间共享同一份系统接口（与 `macro-rt/src/sync.zig` 同一做法）。
var mutex_io: std.Io.Threaded = .init_single_threaded;

/// 适配层实例：持有 `Engine` 与产物内存池。
pub const Native = struct {
    gpa: std.mem.Allocator,
    config: Config,
    engine: *macro_rt.Engine,
    /// 产物内存池：每次 `expand`/`expand_many` 前重置，产物切片指向该池。
    /// 使用 arena 时 `macro-rt` 的结果释放调用退化为无操作，内存随重置归还。
    ///
    /// 批量提交期间驱动线程也从它分配（会话结构、解码临时区与结果），因此依赖
    /// `std.heap.ArenaAllocator` 分配接口的线程安全性；同一批会话全部取完结果后才允许重置。
    arena: std.heap.ArenaAllocator,
    /// 串行化 `expand`/`expand_many` 的互斥量。
    ///
    /// 每次调用先重置共享 `arena`，并发调用会回收对方刚返回的 `Product` 切片，
    /// 因此在适配层内部串行化，而不是把约束推给调用方。
    mutex: std.Io.Mutex = .init,

    /// 创建适配层并启动 worker 池。
    pub fn init(gpa: std.mem.Allocator, config: Config) provider.Error!*Native {
        const engine = macro_rt.Engine.init(gpa, .{
            .runtime_lib = config.runtime_lib,
            .worker_exe = config.worker_exe,
            .macro_libs = config.macro_libs,
            .expand_mode = config.expand_mode,
            .toolchain_version = config.toolchain_version,
            .max_workers = config.max_workers,
            .idle_timeout_ms = config.idle_timeout_ms,
            .call_timeout_ms = config.call_timeout_ms,
            .session_timeout_ms = config.session_timeout_ms,
            .shutdown_timeout_ms = config.shutdown_timeout_ms,
            .max_message_bytes = config.max_message_bytes,
            .features = config.features,
        }) catch |err| return mapError(err);
        // 实例分配失败时回收已启动的引擎，否则驱动线程与 worker 子进程无人回收。
        errdefer engine.deinit();

        const native = gpa.create(Native) catch return error.OutOfMemory;
        native.* = .{
            .gpa = gpa,
            .config = config,
            .engine = engine,
            .arena = std.heap.ArenaAllocator.init(gpa),
        };
        return native;
    }

    /// 关闭 worker 池并释放产物内存池。
    ///
    /// 调用方需保证此时没有线程阻塞在 `expand`/`expand_many` 上。
    pub fn deinit(self: *Native) void {
        self.engine.deinit();
        self.arena.deinit();
        const gpa = self.gpa;
        gpa.destroy(self);
    }

    /// 取得可写入 `DatabaseConfig.macro` 的 provider。
    pub fn asProvider(self: *Native) provider.Provider {
        return .{
            .ptr = self,
            .vtable = &.{ .expand = expandRaw, .expand_many = expandManyRaw },
        };
    }

    /// 宏包全名是否在配置里。
    pub fn hasMacroPackage(self: *const Native, pkg_name: []const u8) bool {
        for (self.config.macro_libs) |entry| {
            if (std.mem.eql(u8, entry.package, pkg_name)) return true;
        }
        return false;
    }
};

/// 提交一个根调用并等待展开结果。
fn expandRaw(
    ptr: *anyopaque,
    db: *Database,
    request: provider.Request,
) provider.Error!provider.Product {
    _ = db;
    const self: *Native = @ptrCast(@alignCast(ptr));
    // 共享产物内存池要求串行：并发进来会重置对方正在使用的产物。
    const io = mutex_io.io();
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);

    _ = self.arena.reset(.retain_capacity);
    const arena = self.arena.allocator();

    const session_request = try toSessionRequest(arena, request, self.config.macro_libs, self.config.runtime_lib);
    const result = self.engine.expandBlocking(arena, session_request) catch |err| return mapError(err);
    return toProduct(arena, result);
}

/// 批量提交同一顶层项的多个根调用，按请求顺序填 `out`。
///
/// 与 `expandRaw` 共用互斥量与产物内存池：整批会话的内存都来自本次重置后的 `arena`，产物切片
/// 因此在本实例的下一次 `expand`/`expand_many` 之前有效。流程分两步：
///
/// 1. 按请求顺序全部 `submitWith`：提交即入队，空闲驱动线程随即可取走一个会话，同一批的根
///    因此在各自 worker 上并发执行（`macro-rt/DESIGN.md` §9）；
/// 2. 再按提交顺序逐个 `wait`：`wait` 只阻塞在已提交的票据上，等待顺序不影响并发度，产物按
///    `requests` 顺序写回 `out`。
///
/// 单个根的会话级失败（超时、worker 崩溃、宏包缺失等）在该 `out` 槽位填一条 `failed` 调用结果；
/// 只有整体性错误（内存耗尽、worker 池不可用）才返回错误。
fn expandManyRaw(
    ptr: *anyopaque,
    db: *Database,
    requests: []const provider.Request,
    out: []provider.Product,
) provider.Error!void {
    _ = db;
    std.debug.assert(out.len == requests.len);
    const self: *Native = @ptrCast(@alignCast(ptr));
    // 共享产物内存池要求串行：并发进来会重置对方正在使用的产物。
    const io = mutex_io.io();
    self.mutex.lockUncancelable(io);
    defer self.mutex.unlock(io);

    _ = self.arena.reset(.retain_capacity);
    const arena = self.arena.allocator();
    const tickets = try arena.alloc(macro_rt.Ticket, requests.len);

    // 提交中途失败时仍要取完已提交的会话：它们的驱动线程会继续从共享 arena 分配，而本层返回后
    // arena 会在下一次调用里被重置。
    var submitted: usize = 0;
    errdefer {
        for (tickets[0..submitted]) |ticket| {
            _ = self.engine.wait(ticket) catch continue;
        }
    }
    for (requests, 0..) |request, index| {
        const session_request = try toSessionRequest(arena, request, self.config.macro_libs, self.config.runtime_lib);
        tickets[index] = self.engine.submitWith(arena, session_request) catch |err| return mapError(err);
        submitted += 1;
    }

    for (tickets, 0..) |ticket, index| {
        const result = self.engine.wait(ticket) catch |err| {
            out[index] = try failedProduct(arena, requests[index].root, err);
            continue;
        };
        out[index] = try toProduct(arena, result);
    }
}

/// 单个根的会话级失败产物：`calls` 只含该根一项，状态 `.failed`，原因取错误名。
///
/// `name` 与 `range` 借用自请求，`reason` 是 `@errorName` 的静态字符串，因此产物不持有会话内存。
fn failedProduct(
    alloc: std.mem.Allocator,
    root: provider.CallSite,
    err: macro_rt.Error,
) provider.Error!provider.Product {
    const calls = alloc.alloc(provider.CallOutcome, 1) catch return error.OutOfMemory;
    calls[0] = .{
        .name = root.name,
        .range = root.range,
        .status = .failed,
        .reason = @errorName(err),
    };
    return .{ .calls = calls };
}

/// `macro-rt` 的宏名绑定类型。
///
/// `macro-rt` 的模块入口只重导出 `SessionRequest`，绑定元素类型从它的字段取，避免另加一处
/// 需要两端同步的声明。
const RuntimeBinding = std.meta.Child(@FieldType(macro_rt.SessionRequest, "bindings"));

/// `analysis` 请求转成 `macro-rt` 会话请求。切片借用自 `request`，超出调用期无需存活。
///
/// 根调用与每个绑定的宏库路径都按配置的 `macro_libs` 填写（取绝对路径前先由 worker `realpath`
/// 规范化）；配置里没有对应宏包时留空，由 worker 报「宏包库未配置」诊断。
fn toSessionRequest(
    alloc: std.mem.Allocator,
    request: provider.Request,
    macro_libs: []const macro_rt.MacroLibEntry,
    runtime_lib: []const u8,
) provider.Error!macro_rt.SessionRequest {
    const root = request.root;
    return .{
        .file_id = request.file_id,
        .source_package = request.source_package,
        .source_file = request.source_file,
        .root = .{
            .name = root.name,
            .package = root.package,
            .range = root.range,
            .ident_range = root.ident_range,
            .has_bang = root.has_bang,
            .has_paren_input = root.has_paren_input,
            .has_attr = root.has_attr,
            .attr_tokens = try toWireTokens(alloc, root.attr_tokens),
            .input_tokens = try toWireTokens(alloc, root.input_tokens),
            .parents = root.parents,
            .position = toCallPosition(root.position),
            .scope = toCallScope(root.scope),
            .begin = .{ .line = root.begin.line, .column = root.begin.column },
            .end = .{ .line = root.end.line, .column = root.end.column },
            .lib_path = try libPathOf(alloc, macro_libs, runtime_lib, root.package),
            .symbol_name = root.symbol_name,
            .adaptive_product = root.adaptive_product,
        },
        .bindings = try toWireBindings(alloc, request.bindings, macro_libs, runtime_lib),
    };
}

/// 宏包全名到动态库路径；配置里没有时对 `std.*` 宏包按运行时库同目录的
/// `libcangjie-<点分名替换为连字符>.so` 约定回退，仍无则返回空串。
fn libPathOf(
    alloc: std.mem.Allocator,
    macro_libs: []const macro_rt.MacroLibEntry,
    runtime_lib: []const u8,
    package: []const u8,
) provider.Error![]const u8 {
    for (macro_libs) |entry| {
        if (std.mem.eql(u8, entry.package, package)) return entry.path;
    }
    if (!std.mem.startsWith(u8, package, "std.")) return "";
    const dir = std.fs.path.dirname(runtime_lib) orelse return "";
    var name = try alloc.alloc(u8, package.len);
    for (package, 0..) |ch, i| name[i] = if (ch == '.') '-' else ch;
    return std.fmt.allocPrint(alloc, "{s}/libcangjie-{s}.so", .{ dir, name });
}

/// 宏名绑定转换：名称与包名借用，库路径按配置填写。
fn toWireBindings(
    alloc: std.mem.Allocator,
    bindings: []const provider.MacroBinding,
    macro_libs: []const macro_rt.MacroLibEntry,
    runtime_lib: []const u8,
) provider.Error![]RuntimeBinding {
    const out = alloc.alloc(RuntimeBinding, bindings.len) catch return error.OutOfMemory;
    for (bindings, 0..) |binding, index| {
        out[index] = .{
            .name = binding.name,
            .package = binding.package,
            .lib_path = try libPathOf(alloc, macro_libs, runtime_lib, binding.package),
            .symbol_name = binding.symbol_name,
            .parameter_count = binding.parameter_count,
        };
    }
    return out;
}

/// 词法单元数组转换。元素文本借用，无需复制。
fn toWireTokens(
    alloc: std.mem.Allocator,
    tokens: []const provider.WireToken,
) provider.Error![]macro_rt.WireToken {
    const out = alloc.alloc(macro_rt.WireToken, tokens.len) catch return error.OutOfMemory;
    for (tokens, 0..) |token, index| {
        out[index] = .{
            .tag = token.tag,
            .value = token.value,
            .file_id = token.file_id,
            .line = token.line,
            .column = token.column,
            .is_single_quote = token.is_single_quote,
            .delimiter_num = token.delimiter_num,
        };
    }
    return out;
}

/// 会话结果转成产物。产物文本与事件借用 `macro-rt` 结果，其余字段转换到同一内存池。
fn toProduct(
    alloc: std.mem.Allocator,
    result: macro_rt.SessionResult,
) provider.Error!provider.Product {
    const calls = alloc.alloc(provider.CallOutcome, result.calls.len) catch return error.OutOfMemory;
    for (result.calls, 0..) |call, index| {
        calls[index] = .{
            .name = call.name,
            .range = call.range,
            .status = toCallStatus(call.status),
            .reason = call.reason,
        };
    }

    const diagnostics = alloc.alloc(provider.MacroDiagnostic, result.diagnostics.len) catch
        return error.OutOfMemory;
    for (result.diagnostics, 0..) |diagnostic, index| {
        diagnostics[index] = .{
            .severity = diagnostic.severity,
            .file_id = diagnostic.file_id,
            .begin = .{ .line = diagnostic.begin.line, .column = diagnostic.begin.column },
            .end = .{ .line = diagnostic.end.line, .column = diagnostic.end.column },
            .message = diagnostic.message,
            .hint = diagnostic.hint,
        };
    }

    const product_tokens = try toProductTokens(alloc, result);
    return .{
        .product_text = result.product_text,
        .product_events = result.product_events,
        .product_tokens = product_tokens,
        .calls = calls,
        .diagnostics = diagnostics,
    };
}

/// 把宏体返回的 token 流与其产物文本区间转换成可映射的调用点坐标。
///
/// `layoutText` 与 worker 渲染 `product_text` 使用同一布局规则；文本不一致说明两侧布局
/// 规则漂移，返回 `error.Internal` 避免产出错误的位置映射。
fn toProductTokens(
    alloc: std.mem.Allocator,
    result: macro_rt.SessionResult,
) provider.Error![]provider.ProductTokenOrigin {
    if (result.root_tokens.len == 0) return &.{};
    var layout = macro_rt.layoutText(alloc, result.root_tokens) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.Internal,
    };
    defer layout.deinit(alloc);
    if (!std.mem.eql(u8, layout.text, result.product_text)) return error.Internal;

    const out = alloc.alloc(provider.ProductTokenOrigin, result.root_tokens.len) catch return error.OutOfMemory;
    for (result.root_tokens, layout.spans, 0..) |tok, span, index| {
        out[index] = .{
            .product_range = span,
            .tag = tok.tag,
            .line = tok.line,
            .column = tok.column,
            .file_id = tok.file_id,
        };
    }
    return out;
}

/// 调用位置枚举转换。
fn toCallPosition(position: provider.CallPosition) macro_rt.CallPosition {
    return switch (position) {
        .expr => .expr,
        .decl => .decl,
        .param => .param,
        .annotation => .annotation,
        .variant => .variant,
    };
}

/// 调用作用域枚举转换。
fn toCallScope(scope: provider.CallScope) macro_rt.CallScope {
    return switch (scope) {
        .top_level => .top_level,
        .class_body => .class_body,
        .struct_body => .struct_body,
        .interface_body => .interface_body,
        .extend_body => .extend_body,
        .enum_body => .enum_body,
        .func_body => .func_body,
        .prop_member => .prop_member,
        .primary_ctor => .primary_ctor,
        .unknown => .unknown,
    };
}

/// 展开状态枚举转换。
const analysis_status = @TypeOf(@as(provider.CallOutcome, undefined).status);
const runtime_status = @TypeOf(@as(macro_rt.CallOutcome, undefined).status);

fn toCallStatus(status: runtime_status) analysis_status {
    return switch (status) {
        .expanded => .expanded,
        .failed => .failed,
        .skipped => .skipped,
    };
}

/// `macro-rt` 错误映射到 provider 错误集合。
fn mapError(err: macro_rt.Error) provider.Error {
    return switch (err) {
        error.SpawnFailed, error.WorkerCrashed => error.WorkerUnavailable,
        error.WorkerExitedCleanly => error.MacroTerminated,
        error.MacroLibMissing => error.MacroLibraryMissing,
        error.Timeout => error.Timeout,
        error.OutOfMemory => error.OutOfMemory,
        error.HandshakeFailed,
        error.ProtocolError,
        error.ShimAbiMismatch,
        error.Cancelled,
        error.UnknownTicket,
        => error.Internal,
    };
}

test "调用位置与作用域枚举一一对应" {
    inline for (
        @typeInfo(provider.CallPosition).@"enum".field_names,
        @typeInfo(provider.CallPosition).@"enum".field_values,
    ) |name, value| {
        const converted = toCallPosition(@fromBackingInt(@intCast(value)));
        try std.testing.expectEqualStrings(name, @tagName(converted));
    }
    inline for (
        @typeInfo(provider.CallScope).@"enum".field_names,
        @typeInfo(provider.CallScope).@"enum".field_values,
    ) |name, value| {
        const converted = toCallScope(@fromBackingInt(@intCast(value)));
        try std.testing.expectEqualStrings(name, @tagName(converted));
    }
}

test "会话级失败的产物带一条 failed 调用结果" {
    const gpa = std.testing.allocator;
    const root = provider.CallSite{
        .name = "demo.Derive",
        .package = "demo.macros",
        .range = .{ .start = 21, .end = 32 },
        .ident_range = .{ .start = 21, .end = 27 },
        .has_bang = false,
        .has_paren_input = false,
        .has_attr = false,
        .position = .decl,
        .scope = .class_body,
        .begin = .{ .line = 4, .column = 1 },
        .end = .{ .line = 4, .column = 13 },
    };

    const product = try failedProduct(gpa, root, error.Timeout);
    defer gpa.free(product.calls);

    try std.testing.expectEqual(@as(usize, 1), product.calls.len);
    try std.testing.expectEqualStrings("demo.Derive", product.calls[0].name);
    try std.testing.expect(product.calls[0].status == .failed);
    try std.testing.expectEqualStrings("Timeout", product.calls[0].reason.?);
    try std.testing.expectEqual(root.range, product.calls[0].range);
    try std.testing.expectEqualStrings("", product.product_text);
    try std.testing.expectEqual(@as(usize, 0), product.diagnostics.len);
}

test "宏包全名匹配配置项" {
    const gpa = std.testing.allocator;
    const libs = [_]macro_rt.MacroLibEntry{
        .{ .package = "org::a.b", .path = "/lib/libmacro_a.so" },
    };
    const native = Native{
        .gpa = gpa,
        .config = .{
            .runtime_lib = "",
            .worker_exe = "",
            .macro_libs = &libs,
        },
        .engine = undefined,
        .arena = std.heap.ArenaAllocator.init(gpa),
    };
    try std.testing.expect(native.hasMacroPackage("org::a.b"));
    try std.testing.expect(!native.hasMacroPackage("org::a.c"));
}

test "toProductTokens 保留产物区间与调用点 token 坐标" {
    const gpa = std.testing.allocator;
    const tokens = [_]macro_rt.WireToken{
        .{ .tag = .identifier, .value = "a", .file_id = 3, .line = 2, .column = 5 },
        .{ .tag = .equal, .value = "==", .file_id = 3, .line = 2, .column = 7 },
        .{ .tag = .identifier, .value = "b", .file_id = 3, .line = 2, .column = 10 },
    };
    const result: macro_rt.SessionResult = .{
        .root_tokens = &tokens,
        .product_text = "a == b",
        .product_events = &.{},
        .calls = &.{},
        .diagnostics = &.{},
    };
    const origins = try toProductTokens(gpa, result);
    defer gpa.free(origins);
    try std.testing.expectEqual(@as(usize, 3), origins.len);
    try std.testing.expectEqual(common.TextRange{ .start = 0, .end = 1 }, origins[0].product_range);
    try std.testing.expectEqual(common.TokenTag.identifier, origins[0].tag);
    try std.testing.expectEqual(@as(i32, 2), origins[0].line);
    try std.testing.expectEqual(@as(i32, 5), origins[0].column);
    try std.testing.expectEqual(common.TextRange{ .start = 2, .end = 4 }, origins[1].product_range);
    try std.testing.expectEqual(common.TokenTag.equal, origins[1].tag);
    try std.testing.expectEqual(@as(i32, 7), origins[1].column);
    try std.testing.expectEqual(common.TextRange{ .start = 5, .end = 6 }, origins[2].product_range);
    try std.testing.expectEqual(@as(i32, 10), origins[2].column);
}
