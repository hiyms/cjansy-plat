// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 展开会话驱动：post-order 展开一个会话内的全部宏调用。
//!
//! 流程与 `DESIGN.md` 5.2 一致：解析调用输入 → 收集其中的宏调用 → 递归展开子调用 →
//! 把产物替换回输入 token 区间 → 重新拼接与解析，直到没有子调用 → 调用宏体 → 对产物重复
//! 同样的子调用展开。
//!
//! 嵌套调用的宏包由客户端随请求下发：`SessionRequest.bindings` 给出「宏全名 → 宏包 → 库路径」，
//! 本模块只按该表查表。调用点文件一侧（`analysis`）才有导入环境与包状态，worker 里的片段文本
//! 无法再做名字解析，因此包名缺失时直接失败并回送诊断，而不退化为「扫全部宏包取第一个命中」。
//!
//! 已知取舍：`CallOutcome.range` 只有字节区间，嵌套调用的区间相对**父调用的片段文本**而不是
//! 源文件；根调用的区间与起止位置来自会话请求，是源文件坐标。

const std = @import("std");
const common = @import("common");
const ast_ctx = @import("ast/ctx.zig");
const hooks = @import("hooks.zig");
const fragment = @import("fragment.zig");
const wire = @import("wire.zig");
const types = @import("types.zig");
const cj_runtime = @import("cj_runtime.zig");
const std_pkg = @import("std_pkg.zig");

/// 单次会话展开的最大轮数，防止宏体不断产出新宏调用时无限循环。
pub const max_expansion_rounds: usize = 64;

/// 会话驱动错误。
pub const Error = error{
    /// 单次宏体调用等待超时；worker 必须退出，不能继续使用该进程。
    Timeout,
    /// 会话内存耗尽。
    OutOfMemory,
    /// 配置里没有该宏包的动态库路径。
    MacroLibMissing,
    /// 宏包动态库无法加载，或其中没有 `macro-shim` 的钩子表。
    MacroLibLoadFailed,
    /// 宏包的钩子表版本不是 1。
    ShimAbiMismatch,
    /// 展开轮数超过上限，输入或产物没有收敛。
    NotConverging,
};

/// 会话驱动配置。
pub const Options = struct {
    /// 单次宏体调用等待超时（毫秒）；`<= 0` 表示无限等待。
    call_timeout_ms: i64 = 10_000,
    /// 片段解析采用的 feature 总表，与 worker 启动参数设定的总表一致。
    features: common.features.FeatureSet = common.features.default_set,
};

/// 已加载的宏包。
const Package = struct {
    /// `dlopen` 返回的库句柄。
    lib: *anyopaque,
    /// 宏包全名，同时是 `packages` 的键。
    name: []const u8,
    /// 转发表的地址，指向宏包内 `macro_shim_hooks` 的实例。
    table: *hooks.Hooks,
    /// `global_init$_reset` 的地址；符号不存在时为 `null`。
    reset: ?*const anyopaque,
    /// 本次会话是否已执行过 `global_init$_reset`；`Session.run` 开始时复位。
    initialized: bool = false,
};

/// 片段文本中的一个宏调用节点。
const MacroCallNode = struct {
    /// 语法树节点。
    node: *const common.GreenNode,
    /// 片段文本中的起点。
    start: u32,
    /// 片段文本中的终点。
    end: u32,
    /// 片段内最近的声明作用域。
    scope: wire.CallScope = .unknown,
    /// 由语法树还原的调用点。
    site: wire.CallSite,
};

/// 子调用展开后的 token 流。
const Resolved = struct {
    tokens: []const wire.WireToken,
    parse: ?fragment.Result = null,
    failed: bool = false,
    /// 被转义 `@` 在 `tokens` 中的下标。
    escaped: []const usize = &.{},
};

/// 一次调用的产物。
const Product = struct {
    tokens: []const wire.WireToken,
    ok: bool,
    reason: []const u8 = "",
    parse: ?fragment.Result = null,
    /// 产物中被转义 `@` 在 `tokens` 中的下标（由输入转义位置沿用）。
    escaped: []const usize = &.{},
};

/// 一次宏体调用的堆上上下文单元。
///
/// `MacroContext` 与 `Invocation` 都会被运行中的 cjthread 读写（`CJ_*` 钩子与 `invokeTask`），
/// 因此不能是 `expandCall` 的栈局部变量：调用超时后 `expandCall` 已经返回，cjthread 仍在
/// 运行。两者放在同一个单元里，生命周期与 cjthread 对齐：正常路径在宏体返回后销毁；超时路径
/// 置 `MacroContext.aborted` 后故意泄漏，由随后 `_exit` 的 worker 进程整体回收（见 `DESIGN.md`）。
const CallUnit = struct {
    /// 调用上下文，`CJ_*` 钩子通过 `fptr` 取到它的地址。
    ctx: hooks.MacroContext,
    /// 本次调用的宏函数与输入；`expandCall` 调用 `invoke` 时写入，`ctx.invocation` 指向它。
    invocation: hooks.Invocation = undefined,
};

/// 展开会话驱动。一个 worker 常驻一个实例，跨会话复用已加载的宏包与钩子绑定。
pub const Session = struct {
    /// 长期分配器，持有宏包句柄与包名。
    gpa: std.mem.Allocator,
    /// 单次会话的 arena，`run` 结束时整体释放。
    arena: std.mem.Allocator,
    arena_state: std.heap.ArenaAllocator,
    /// CJ Runtime 绑定。
    runtime: *cj_runtime.Runtime,
    /// 宏包名到动态库路径的映射。
    macro_libs: []const types.MacroLibEntry,
    /// 超时配置。
    options: Options = .{},
    /// 已加载的宏包，键为宏包全名。
    packages: std.StringHashMapUnmanaged(*Package) = .empty,
    /// 本次会话的宏名绑定，由 `run` 从请求拷入，生命周期跟随请求内存。
    bindings: []const wire.MacroBinding = &.{},
    /// 本次会话收集的诊断。
    diagnostics: std.ArrayListUnmanaged(wire.MacroDiagnostic) = .empty,
    /// 本次会话收集的调用结果。
    calls: std.ArrayListUnmanaged(wire.CallOutcome) = .empty,
    /// 当前会话标识。
    session_id: u64 = 0,
    /// 当前会话的源文件标识。
    file_id: u32 = 0,
    /// 调用点文件所属包全名（嵌套内置宏 `@sourcePackage`）。
    builtin_package: []const u8 = "",
    /// 调用点文件路径（嵌套内置宏 `@sourceFile`）。
    builtin_file: []const u8 = "",

    /// 创建会话驱动。`macro_libs` 与 `runtime` 必须在驱动存活期间保持有效。
    pub fn init(
        gpa: std.mem.Allocator,
        runtime: *cj_runtime.Runtime,
        macro_libs: []const types.MacroLibEntry,
        options: Options,
    ) Session {
        return .{
            .gpa = gpa,
            .arena = undefined,
            .arena_state = std.heap.ArenaAllocator.init(gpa),
            .runtime = runtime,
            .macro_libs = macro_libs,
            .options = options,
        };
    }

    /// 关闭宏包句柄并释放内部缓冲。
    pub fn deinit(self: *Session) void {
        var iterator = self.packages.iterator();
        while (iterator.next()) |entry| {
            _ = std.c.dlclose(entry.value_ptr.*.lib);
            self.gpa.free(entry.value_ptr.*.name);
            self.gpa.destroy(entry.value_ptr.*);
        }
        self.packages.deinit(self.gpa);
        self.arena_state.deinit();
        self.* = undefined;
    }

    /// 驱动一个会话，返回交给主进程的会话结果。
    pub fn run(self: *Session, session_id: u64, request: wire.SessionRequest) Error!wire.SessionResult {
        _ = self.arena_state.reset(.retain_capacity);
        self.arena = self.arena_state.allocator();
        // `calls` 与 `diagnostics` 的存储来自上一会话的 arena，reset 后旧切片已悬垂，重新置空。
        self.calls = .empty;
        self.diagnostics = .empty;
        self.session_id = session_id;
        self.file_id = request.file_id;
        self.builtin_package = request.source_package;
        self.builtin_file = request.source_file;
        self.bindings = request.bindings;

        // 对应编译器 `ResetForNextEval()` 清空 `usedMacroPkgs`：每个会话重跑一次宏包的
        // `global_init$_reset`，宏包全局状态因此不跨会话残留。
        var packages = self.packages.iterator();
        while (packages.next()) |entry| entry.value_ptr.*.initialized = false;

        const product = try self.expandCall(&request.root, request.root.parents, null, true);
        return .{
            .root_tokens = product.tokens,
            .product_text = try self.renderText(product.tokens),
            .product_events = if (product.parse) |parsed| parsed.events else &.{},
            .calls = self.calls.items,
            .diagnostics = self.diagnostics.items,
        };
    }

    /// 展开单个调用，返回它的产物 token 流。
    ///
    /// `parents` 是由外到内的父宏全名链，`parent_ctx` 是父调用的上下文，用于接收本调用通过
    /// `setItem` 写回的消息。
    ///
    /// 上下文单元在堆上（见 `CallUnit`）：正常路径在返回前销毁，宏体调用超时后置
    /// `MacroContext.aborted` 并故意泄漏——cjthread 仍在运行，销毁会让它的 `CJ_*` 回调写进
    /// 已释放内存。
    fn expandCall(
        self: *Session,
        site: *const wire.CallSite,
        parents: []const []const u8,
        parent_ctx: ?*hooks.MacroContext,
        is_root: bool,
    ) Error!Product {
        const unit = try self.createUnit(site, parents);
        var owned = true;
        defer if (owned) self.destroyUnit(unit);
        const ctx = &unit.ctx;

        // 1. 先展开输入里的子调用：调用看到的输入必须已经包含全部子调用的产物。
        const resolved = try self.resolveChildren(site, parents, ctx, site.input_tokens, .input, is_root, false, &.{});
        if (resolved.failed) {
            try self.recordCall(site, .failed, "child macro expansion failed");
            return .{ .tokens = resolved.tokens, .ok = false, .reason = "child macro expansion failed" };
        }

        // 2. 调用宏体。超时后 cjthread 仍在运行并引用 `unit`，因此不能回收它。
        var escaped_input: std.ArrayListUnmanaged(wire.WireToken) = .empty;
        for (resolved.escaped) |index| {
            if (index < resolved.tokens.len) escaped_input.append(self.arena, resolved.tokens[index]) catch return error.OutOfMemory;
        }
        const body = self.invoke(unit, site, resolved.tokens, escaped_input.items) catch |err| {
            if (err == error.Timeout) {
                @atomicStore(bool, &ctx.aborted, true, .release);
                owned = false;
            }
            return err;
        };
        if (parent_ctx) |parent| try self.attachMessages(parent, ctx);
        if (!body.ok) {
            try self.recordCall(site, .failed, body.reason);
            // 失败的调用保持未展开，失败随之传给父调用（父调用同样不会调用宏体）。
            return .{ .tokens = site.input_tokens, .ok = false, .reason = body.reason };
        }

        // 3. 产物内部同样按 post-order 展开（仅展开产物中的内置宏；普通残留宏调用留给诊断）。
        const expanded = try self.resolveChildren(site, parents, ctx, body.tokens, .product, false, !is_root, body.escaped);
        if (expanded.failed) {
            try self.recordCall(site, .failed, "child macro expansion in product failed");
            return .{ .tokens = body.tokens, .ok = false, .reason = "child macro expansion in product failed" };
        }
        try self.recordCall(site, .expanded, "");
        return .{ .tokens = expanded.tokens, .ok = true, .parse = expanded.parse };
    }

    /// 解析给定 token 流的片段并递归展开其中的宏调用，直到没有子调用。
    ///
    /// 任一子调用失败即失败：参考实现 `IsMacroCallReadyForEval` 在子调用 `FAIL` 时把父调用置为
    /// `FAIL`（`MacroEvaluation.cpp:436-449`），父宏体不再执行，失败子调用的输入也不会被当成产物
    /// 替换回父调用。
    const Phase = enum { input, product };

    fn resolveChildren(
        self: *Session,
        site: *const wire.CallSite,
        parents: []const []const u8,
        ctx: *hooks.MacroContext,
        initial: []const wire.WireToken,
        phase: Phase,
        is_root: bool,
        lenient: bool,
        initial_escaped: []const usize,
    ) Error!Resolved {
        var current: []const wire.WireToken = initial;
        // 被转义 `@` 在当前 token 流里的下标。转义 `\` 在预处理时已删除，标记必须跨轮保留，
        // 否则后续轮次会把转义 `@` 当成真正的宏调用。
        var escaped: []usize = @constCast(initial_escaped);

        var rounds: usize = 0;
        while (rounds < max_expansion_rounds) : (rounds += 1) {
            const preprocessed = try preprocessTokens(self.arena, current, escaped) orelse {
                // `\` 位于 token 流末尾：参考实现 `PreprocessTokens` 同样判定输入非法。
                try self.recordDiagnostic(site, "macro input ends with a dangling escape `\\`");
                return .{ .tokens = current, .failed = true };
            };
            current = preprocessed.tokens;
            escaped = preprocessed.escaped;

            const kind: fragment.Kind = if (phase == .input and !site.has_paren_input)
                inputKindOf(site)
            else if (phase == .product and site.adaptive_product)
                adaptiveProductKind(site, current)
            else
                fragmentKindOf(site);
            const layout = fragment.layoutText(self.arena, current) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.NotConverging,
            };
            const escaped_at = try escapedOffsets(self.arena, escaped, layout.spans);
            var err_text: []const u8 = "";
            var parse_errors: std.ArrayListUnmanaged(common.ParseError) = .empty;
            const parsed = if (phase == .product)
                fragment.parseProductWithErrors(self.arena, self.arena, kind, layout.text, current, self.options.features, self.file_id, &err_text, &parse_errors) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.ParseFailed => {
                        if (lenient) return .{ .tokens = current, .parse = null };
                        for (parse_errors.items) |perr| {
                            const diag = common.parse_error.parseErrorToDiagnostic(
                                self.arena,
                                .{ .index = self.file_id, .generation = 0 },
                                layout.text,
                                perr,
                            ) catch return error.OutOfMemory;
                            try self.recordDiagnostic(site, diag.message);
                        }
                        return .{ .tokens = current, .parse = null, .failed = true };
                    },
                    else => return .{ .tokens = current, .parse = null, .failed = true },
                }
            else
                fragment.parseWithErrors(self.arena, self.arena, kind, layout.text, current, self.options.features, self.file_id, &err_text, &parse_errors) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    error.ParseFailed => {
                        // 输入是一段原始 token 流，编译器只在 `@` 处按 `ParseDecl` 尝试子宏调用，
                        // 不会把整段输入当表达式/声明校验（`@M(var a = 1)` 合法）。整段解析
                        // 失败时退回 token 级扫描，逐个 `@` 解析并展开子调用，不产生解析诊断。
                        if (phase == .input and (is_root or site.has_paren_input)) {
                            return try self.resolveInputByTokens(site, parents, ctx, current, escaped);
                        }
                        if (phase == .product and lenient) {
                            return .{ .tokens = current, .parse = null };
                        }
                        for (parse_errors.items) |perr| {
                            const diag = common.parse_error.parseErrorToDiagnostic(
                                self.arena,
                                .{ .index = self.file_id, .generation = 0 },
                                layout.text,
                                perr,
                            ) catch return error.OutOfMemory;
                            try self.recordDiagnostic(site, diag.message);
                        }
                        return .{ .tokens = current, .parse = null, .failed = true };
                    },
                    else => return .{ .tokens = current, .parse = null, .failed = true },
                };
            if (phase == .product and !lenient and isDeclFragmentKind(kind) and escaped.len != 0) {
                // 转义 `@` 保留在产物中：cjc 以 `EnableCustomAnno` 重解析产物，把 `@name`
                // 当作注解；注解之后不是合法声明起始时报 `expected declaration, found ...`。
                for (escaped) |index| {
                    if (index >= current.len or !isAtToken(current[index])) continue;
                    const next = annotationEndIndex(current, index);
                    if (next >= current.len) continue;
                    if (canStartDeclToken(current[next].tag)) continue;
                    const msg = std.fmt.allocPrint(self.arena, "expected declaration, found `{s}`", .{current[next].value}) catch return error.OutOfMemory;
                    try self.recordDiagnostic(site, msg);
                    return .{ .tokens = current, .parse = parsed, .failed = true };
                }
            }
            if (phase == .product and kind == .expr and !lenient) {
                // 表达式位置产物必须恰好是一个表达式：解析器只消费首表达式时剩余
                // `,`/`:` 等 token（`1,2`、`10:2`）按 cjc 报产物表达式数量/尾随 token 错误。
                var trailing: ?[]const u8 = null;
                for (current[parsed.processed_tokens..]) |tok| {
                    switch (tok.tag) {
                        .nl, .semi, .comment => continue,
                        else => {
                            trailing = tok.value;
                            break;
                        },
                    }
                }
                if (trailing) |tok_text| {
                    const msg = if (std.mem.eql(u8, tok_text, ":"))
                        "expected operator or end of expression"
                    else
                        "expected one expr, but found exprs or other node";
                    try self.recordDiagnostic(site, msg);
                    return .{ .tokens = current, .parse = parsed, .failed = true };
                }
            }
            const calls = try self.collectCalls(&parsed, current, site, escaped_at);
            if (calls.len == 0) return .{ .tokens = current, .parse = parsed, .escaped = escaped };

            var spliced: []const wire.WireToken = current;
            var index = calls.len;
            var expanded_any = false;
            while (index > 0) {
                index -= 1;
                const call = calls[index];
                var child_site = call.site;
                child_site.parents = try self.childParents(parents, site.name);
                var child_product: Product = undefined;
                if (builtinKindOf(child_site.name)) |builtin| {
                    child_product = try expandBuiltinChild(self, &child_site, builtin);
                    if (!child_product.ok) return .{ .tokens = current, .parse = parsed, .failed = true };
                } else if (child_site.package.len == 0 and !child_site.has_paren_input) {
                    // 未绑定宏定义且无括号：编译器按自定义注解处理，规范化注解头 token 后保留
                    // 被修饰声明；带括号的未绑定调用仍按宏调用失败。
                    var covered = parsed.tokenRangeOf(call.start, call.end);
                    // `tokenRangeOf` 可能把前导换行并入区间；注解头从 `@` 开始，前导词法单元留在原位。
                    while (covered.start < covered.end and
                        current[covered.start].tag != .at and current[covered.start].tag != .at_excl)
                    {
                        covered.start += 1;
                    }
                    if (covered.start >= covered.end) continue;
                    const annotation_tokens = try annotationCallTokens(self.arena, current[covered.start..covered.end]);
                    const before = current[covered.start..covered.end];
                    var unchanged = annotation_tokens.len == before.len;
                    if (unchanged) {
                        for (annotation_tokens, before) |a, b| {
                            if (a.tag != b.tag or !std.mem.eql(u8, a.value, b.value)) {
                                unchanged = false;
                                break;
                            }
                        }
                    }
                    if (unchanged) continue;
                    expanded_any = true;
                    escaped = shiftEscaped(escaped, covered.start, covered.end, annotation_tokens.len);
                    spliced = try self.splice(spliced, covered.start, covered.end, annotation_tokens);
                    continue;
                } else {
                    // 产物里的残留宏调用按编译器 `ReEvalAfterEvalMacroCalls` 继续递归展开；
                    // 只有展开后仍残留（绑定缺失/递归不收敛）才由 analysis 报残留诊断。
                    child_product = try self.expandCall(&child_site, child_site.parents, ctx, false);
                    if (!child_product.ok) return .{ .tokens = current, .parse = parsed, .failed = true };
                }
                const covered = parsed.tokenRangeOf(call.start, call.end);
                if (covered.start >= covered.end) continue;
                expanded_any = true;
                // 拼接改变了 token 下标，被转义 `@` 的标记随之修正。
                escaped = shiftEscaped(escaped, covered.start, covered.end, child_product.tokens.len);
                spliced = try self.splice(spliced, covered.start, covered.end, child_product.tokens);
            }
            if (!expanded_any) return .{ .tokens = current, .parse = parsed, .escaped = escaped };
            current = spliced;
        }
        return error.NotConverging;
    }

    /// 输入片段整段解析失败时的 token 级子调用扫描与展开。
    ///
    /// 对应编译器 `MacroEvaluation::CreateChildMacroCall`：按出现顺序扫描未转义的 `@`，
    /// 从该位置起按 `ParseDecl` 解析一个声明；解析结果若是宏调用节点则展开并替换回 token
    /// 流，否则跳过该 `@` 继续扫描。子调用解析产生的语法诊断照常回送（`invoke011` 一类
    /// 输入内嵌畸形声明由子解析报错）。
    fn resolveInputByTokens(
        self: *Session,
        site: *const wire.CallSite,
        parents: []const []const u8,
        ctx: *hooks.MacroContext,
        initial: []const wire.WireToken,
        initial_escaped: []usize,
    ) Error!Resolved {
        var current = initial;
        var escaped = initial_escaped;
        var rounds: usize = 0;
        while (rounds < max_expansion_rounds) : (rounds += 1) {
            const found = switch (try self.scanFirstInputCall(site, current, escaped)) {
                .none => return .{ .tokens = current, .parse = null, .escaped = escaped },
                .failed => return .{ .tokens = current, .parse = null, .failed = true, .escaped = escaped },
                .call => |call| call,
            };
            var child_site = found.node.site;
            child_site.parents = try self.childParents(parents, site.name);
            var child_product: Product = undefined;
            if (builtinKindOf(child_site.name)) |builtin| {
                child_product = try expandBuiltinChild(self, &child_site, builtin);
                if (!child_product.ok) return .{ .tokens = current, .parse = null, .failed = true };
            } else {
                child_product = try self.expandCall(&child_site, child_site.parents, ctx, false);
                if (!child_product.ok) return .{ .tokens = current, .parse = null, .failed = true };
            }
            if (found.start >= found.end or found.end > current.len) return .{ .tokens = current, .parse = null, .escaped = escaped };
            escaped = shiftEscaped(escaped, found.start, found.end, child_product.tokens.len);
            current = try self.splice(current, found.start, found.end, child_product.tokens);
        }
        return error.NotConverging;
    }

    /// 单次 token 级扫描结果。
    const InputScan = union(enum) {
        none,
        failed,
        call: struct { node: MacroCallNode, start: usize, end: usize },
    };

    /// 扫描当前 token 流中最靠左的子宏调用并解析出调用点。
    fn scanFirstInputCall(
        self: *Session,
        site: *const wire.CallSite,
        tokens: []const wire.WireToken,
        escaped: []const usize,
    ) Error!InputScan {
        var i: usize = 0;
        while (i < tokens.len) : (i += 1) {
            const tok = tokens[i];
            if (!isAtToken(tok)) continue;
            if (containsIndex(escaped, i)) continue;
            if (i + 1 >= tokens.len) continue;
            const next = tokens[i + 1];
            if (next.tag != .identifier and next.tag != .package_identifier) continue;
            if (std.mem.eql(u8, next.value, "When")) continue;
            const sub_tokens = tokens[i..];
            const layout = fragment.layoutText(self.arena, sub_tokens) catch return error.OutOfMemory;
            var err_text: []const u8 = "";
            var parse_errors: std.ArrayListUnmanaged(common.ParseError) = .empty;
            const parsed = fragment.parseWithErrors(self.arena, self.arena, .decl, layout.text, sub_tokens, self.options.features, self.file_id, &err_text, &parse_errors) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.ParseFailed => {
                    for (parse_errors.items) |perr| {
                        const diag = common.parse_error.parseErrorToDiagnostic(
                            self.arena,
                            .{ .index = self.file_id, .generation = 0 },
                            layout.text,
                            perr,
                        ) catch return error.OutOfMemory;
                        try self.recordDiagnostic(site, diag.message);
                    }
                    return .failed;
                },
                else => continue,
            };
            var nodes: std.ArrayListUnmanaged(MacroCallNode) = .empty;
            try collectCallNodes(self.arena, &nodes, parsed.root, parsed.root_start, &.{}, site.scope);
            if (nodes.items.len == 0) continue;
            const node = nodes.items[0];
            const covered = parsed.tokenRangeOf(node.start, node.end);
            if (covered.start >= covered.end) continue;
            var out_node = node;
            out_node.site = try callSiteOf(self.arena, node, &parsed, sub_tokens, site, self.bindings);
            return .{ .call = .{
                .node = out_node,
                .start = i + covered.start,
                .end = i + covered.end,
            } };
        }
        return .none;
    }

    /// 在堆上创建一次调用的上下文单元。
    ///
    /// 单元用 `gpa` 而不是会话 arena 分配：超时后它必须活到 worker 退出，不能被下一次会话的
    /// arena 重置回收。`ctx.invocation` 留待 `invoke` 填写，与「未挂起调用」的初始状态一致。
    fn createUnit(self: *Session, site: *const wire.CallSite, parents: []const []const u8) Error!*CallUnit {
        const unit = self.gpa.create(CallUnit) catch return error.OutOfMemory;
        unit.* = .{ .ctx = self.newContext(site, parents) };
        return unit;
    }

    /// 销毁一次调用的上下文单元：释放消息列表缓冲与单元内存。
    fn destroyUnit(self: *Session, unit: *CallUnit) void {
        unit.ctx.invocation = null;
        unit.ctx.deinit();
        self.gpa.destroy(unit);
    }

    /// 调用一次宏体：序列化输入、`RunCJTask`、等待结果并解码产物。
    ///
    /// 宏函数与输入 token 流写在 `unit.invocation` 里（与 cjthread 同寿命），`ctx.invocation`
    /// 指向它；超时后 cjthread 仍可能读写这两处内存。
    fn invoke(
        self: *Session,
        unit: *CallUnit,
        site: *const wire.CallSite,
        input: []const wire.WireToken,
        escaped_input: []const wire.WireToken,
    ) Error!Product {
        const ctx = &unit.ctx;
        const found = try self.lookupMacroFunction(site);
        const func = found.func orelse {
            try self.recordDiagnostic(site, found.reason);
            return .{ .tokens = input, .ok = false, .reason = "macro definition not found" };
        };
        ctx.package = found.package;

        const attr_tokens = (try self.prepareAttrTokens(site)) orelse
            return .{ .tokens = input, .ok = false, .reason = "macro attributes are invalid" };

        unit.invocation = .{
            .func = func,
            .is_attr = site.has_attr,
            .attr_bytes = try self.encodeTokens(attr_tokens),
            .input_bytes = try self.encodeTokens(input),
        };
        ctx.invocation = &unit.invocation;

        _ = cj_runtime.Waiter.run(self.runtime, hooks.invokeTask, ctx, self.options.call_timeout_ms) catch |err| switch (err) {
            error.Timeout => return error.Timeout,
            error.TaskSpawnFailed => return .{ .tokens = input, .ok = false, .reason = "failed to create a cjthread" },
            else => return .{ .tokens = input, .ok = false, .reason = "macro body threw an exception" },
        };

        // 宏体返回空 `Array<UInt8>` 时 C 侧指针为 null，等价于空 token 流。
        var empty_tokens: [0]types.WireToken = .{};
        var decoded: []types.WireToken = &empty_tokens;
        if (unit.invocation.raw_product) |raw| {
            defer std.c.free(@ptrCast(@constCast(raw)));
            const length = hooks.tokensByteLength(raw) orelse
                return .{ .tokens = input, .ok = false, .reason = "macro body returned a malformed token stream" };
            var decoder = wire.Decoder.init(raw[0..length]);
            decoded = decoder.getTokens(self.arena) catch
                return .{ .tokens = input, .ok = false, .reason = "macro body returned a malformed token stream" };
        }

        if (macroExpandFailed(decoded)) {
            return .{ .tokens = input, .ok = false, .reason = "macro body reported an expansion error" };
        }
        // 输入中被转义 `@` 的转义标记随 token 位置跨宏体保留：产物里仍落在同一位置的 `@`
        // 不参与后续子调用扫描（cjc `PreprocessTokens`/`escapePosVec` 语义）。
        var product_escaped: std.ArrayListUnmanaged(usize) = .empty;
        if (escaped_input.len != 0) {
            for (decoded, 0..) |tok, index| {
                if (!isAtToken(tok)) continue;
                for (escaped_input) |escaped_tok| {
                    if (tok.file_id == escaped_tok.file_id and tok.line == escaped_tok.line and tok.column == escaped_tok.column) {
                        product_escaped.append(self.arena, index) catch return error.OutOfMemory;
                        break;
                    }
                }
            }
        }
        // 产物位置按 cjc `IsTokenInCurFile`/`RefreshNewTokensPos` 语义整次处理：只有全部产物
        // token 都属于调用点文件（文件标识相同且位置有效）才保留各自原位置，否则整次调用全部
        // 改写到调用点起点，避免把新生成 token 与原始 token 混在不同坐标系。
        refreshProductPositions(decoded, ctx.begin);
        ctx.product = decoded;
        return .{ .tokens = decoded, .ok = true, .escaped = product_escaped.items };
    }

    /// 一次符号查找的结果。
    const Lookup = struct {
        /// 宏包全名；查找失败时为空串或调用点声明的包名。
        package: []const u8 = "",
        /// 宏函数地址；`null` 表示查找失败。
        func: ?*const anyopaque = null,
        /// 查找失败原因，用于回送诊断；成功时为空串。
        reason: []const u8 = "",
    };

    /// 在调用点声明的宏包里按符号名查找宏函数。
    ///
    /// 宏包由客户端随请求下发（`CallSite.package`）；包名或库缺失时直接失败并给出原因，
    /// 不退回「按配置顺序扫全部宏包取第一个命中」：两个宏包导出同名宏时那会静默取错定义，
    /// 并把错误的包名写进 `ctx.package` 与诊断。
    fn lookupMacroFunction(self: *Session, site: *const wire.CallSite) Error!Lookup {
        if (site.package.len == 0) {
            return .{ .reason = "macro package is not resolved for this call" };
        }
        const package = self.ensurePackage(site) catch |err| switch (err) {
            error.MacroLibMissing => return .{
                .package = site.package,
                .reason = "macro package library is not configured",
            },
            error.MacroLibLoadFailed, error.ShimAbiMismatch => return .{
                .package = site.package,
                .reason = "macro package library cannot be loaded",
            },
            else => return err,
        };
        const symbol_name = if (site.symbol_name.len != 0) site.symbol_name else site.name;
        const func = try self.lookupSymbol(package, symbol_name, site.package, site.has_attr);
        return .{
            .package = site.package,
            .func = func,
            .reason = if (func == null) "macro definition not found in the macro package" else "",
        };
    }

    /// 按 `macroCall_c_*` / `macroCall_a_*` 符号名从库句柄取函数地址。
    fn lookupSymbol(
        self: *Session,
        package: *Package,
        name: []const u8,
        package_name: []const u8,
        is_attr: bool,
    ) Error!?*const anyopaque {
        const symbol = macroFuncSymbol(self.gpa, name, package_name, is_attr) catch return error.OutOfMemory;
        defer self.gpa.free(symbol);
        return std.c.dlsym(package.lib, symbol.ptr);
    }

    /// 加载宏包并按需执行 `global_init$_reset`。
    ///
    /// 与编译器 `InvokeRuntime::OpenSymbolTable` 一致：先 `realpath` 规范化路径，再以
    /// `RTLD_LAZY | RTLD_GLOBAL` 打开——宏包之间需要互相解析符号，同一库经不同路径也只加载一次。
    /// 路径优先取请求下发的 `lib_path`，其次取配置里的映射表。
    fn ensurePackage(self: *Session, site: *const wire.CallSite) Error!*Package {
        if (self.packages.get(site.package)) |package| {
            try self.initializePackage(package, site);
            return package;
        }
        const name = site.package;
        const path = if (site.lib_path.len != 0) site.lib_path else for (self.macro_libs) |entry| {
            if (std.mem.eql(u8, entry.package, name)) break entry.path;
        } else return error.MacroLibMissing;

        const resolved = try self.resolveLibraryPath(path);
        defer self.gpa.free(resolved);
        const handle = std.c.dlopen(resolved.ptr, .{ .LAZY = true, .GLOBAL = true }) orelse
            return error.MacroLibLoadFailed;
        errdefer _ = std.c.dlclose(handle);
        const table_raw = std.c.dlsym(handle, "macro_shim_hooks") orelse return error.MacroLibLoadFailed;
        const table: *hooks.Hooks = @ptrCast(@alignCast(table_raw));
        const abi_raw = std.c.dlsym(handle, "macro_shim_abi_version") orelse return error.MacroLibLoadFailed;
        const abi_version: *const u32 = @ptrCast(@alignCast(abi_raw));
        if (abi_version.* != hooks.shim_abi_version) return error.ShimAbiMismatch;

        // 转发表位于重链接的 `libcangjie-std-ast.so`，每个 worker 进程一份；宏包通过依赖库共享它，
        // 重复写入相同值。
        table.* = hooks.bound();
        const reset_symbol = packageInitSymbol(self.gpa, name) catch return error.OutOfMemory;
        defer self.gpa.free(reset_symbol);
        const reset = std.c.dlsym(handle, reset_symbol.ptr);

        const package = self.gpa.create(Package) catch return error.OutOfMemory;
        package.* = .{
            .lib = handle,
            .name = self.gpa.dupe(u8, name) catch {
                self.gpa.destroy(package);
                return error.OutOfMemory;
            },
            .table = table,
            .reset = reset,
        };
        self.packages.put(self.gpa, package.name, package) catch {
            self.gpa.free(package.name);
            self.gpa.destroy(package);
            return error.OutOfMemory;
        };
        try self.initializePackage(package, site);
        return package;
    }

    /// 规范化宏包动态库路径：`realpath` 返回绝对路径，无法解析时视为库不可用。
    ///
    /// 指针内存约定：返回值为 NUL 结尾的绝对路径，由调用方用 `self.gpa` 释放。
    fn resolveLibraryPath(self: *Session, path: []const u8) Error![:0]u8 {
        const given = self.gpa.dupeSentinel(u8, path, 0) catch return error.OutOfMemory;
        defer self.gpa.free(given);
        var buffer: [std.fs.max_path_bytes]u8 = undefined;
        const resolved = std.c.realpath(given.ptr, &buffer) orelse return error.MacroLibLoadFailed;
        return self.gpa.dupeSentinel(u8, std.mem.span(resolved), 0) catch error.OutOfMemory;
    }

    /// 在任务里执行宏包的 `global_init$_reset`，每个会话对每个宏包执行一次。
    ///
    /// 对应编译器的 `InitGlobalVariable()`：它按 `usedMacroPkgs` 决定是否重跑，而
    /// `ResetForNextEval()` 在每次求值批次结束时清空该表，于是每个批次都会重跑一次。
    /// `initialized` 只在初始化成功或初始化符号确实不存在时置位；任务失败（非超时）只记一条
    /// 诊断而不使调用失败，与参考实现只打警告一致。超时必须向上传递：任务仍在运行，worker
    /// 不能继续复用。
    ///
    /// 初始化函数直接作为 cjthread 入口交给运行时（不经本地蹦床），完成回调唤醒等待者，
    /// 与编译器 `MacroEvaluation::InitGlobalVariable` 一致；原因见 `runGlobalInit`。
    fn initializePackage(self: *Session, package: *Package, site: *const wire.CallSite) Error!void {
        if (package.initialized) return;
        const reset = package.reset orelse {
            // 符号不存在：库里没有需要重置的全局变量。
            package.initialized = true;
            return;
        };
        const func: cj_runtime.TaskFunc = @ptrCast(reset);
        cj_runtime.runGlobalInit(self.runtime, func, self.options.call_timeout_ms) catch |err| switch (err) {
            error.Timeout => return error.Timeout,
            else => {
                const message = std.fmt.allocPrint(
                    self.arena,
                    "macro package global variable initialization failed: {s}",
                    .{package.name},
                ) catch return error.OutOfMemory;
                try self.recordDiagnostic(site, message);
                return;
            },
        };
        package.initialized = true;
    }

    /// 预处理属性 token，返回交给宏体的 token 流；属性非法时返回 `null` 且已记录诊断。
    ///
    /// 与参考实现 `CheckAttrTokens` 一致：先用 `PreprocessTokens` 删除 `@` 前的转义 `\`，
    /// 再拒绝属性里剩余的裸 `@`（参考实现报 `macro_expand_invalid_attr_tokens`：属性内容只能
    /// 是标识符或字面量，`@` 必须转义）。`\` 位于末尾时同样判定非法。
    fn prepareAttrTokens(self: *Session, site: *const wire.CallSite) Error!?[]const wire.WireToken {
        if (site.attr_tokens.len == 0) return &.{};
        const preprocessed = (try preprocessTokens(self.arena, site.attr_tokens, &.{})) orelse {
            try self.recordDiagnostic(site, "macro attributes end with a dangling escape `\\`");
            return null;
        };
        for (preprocessed.tokens, 0..) |tok, index| {
            if (!isAtToken(tok) or containsIndex(preprocessed.escaped, index)) continue;
            try self.recordDiagnostic(site, "macro attributes contain an unescaped `@`");
            return null;
        }
        return preprocessed.tokens;
    }

    /// 把未绑定宏定义的无括号 `@名称[...]` 调用规范化为自定义注解 token 序列。
    ///
    /// 与编译器 `RefreshMacroCallArgs` 的 `ANNOTATION` 分支一致：属性为空时省略 `[]`，
    /// 并在注解头与后续被修饰声明之间补一个换行（原 token 流已有换行时不重复补）。
    fn annotationCallTokens(
        arena: std.mem.Allocator,
        tokens: []const wire.WireToken,
    ) std.mem.Allocator.Error![]wire.WireToken {
        var out: std.ArrayListUnmanaged(wire.WireToken) = .empty;
        if (tokens.len == 0) return out.toOwnedSlice(arena);
        var at_idx: usize = 0;
        while (at_idx < tokens.len and tokens[at_idx].tag != .at and tokens[at_idx].tag != .at_excl) : (at_idx += 1) {}
        if (at_idx >= tokens.len) {
            try out.appendSlice(arena, tokens);
            return out.toOwnedSlice(arena);
        }
        // 保留宏调用节点区间内、`@` 之前的前导词法单元（如换行）。
        try out.appendSlice(arena, tokens[0..at_idx]);
        var i: usize = at_idx;
        // `@`/`@!` 与宏名（含点分路径）。
        try out.append(arena, tokens[i]);
        i += 1;
        while (i < tokens.len) : (i += 1) {
            const tag = tokens[i].tag;
            if (tag == .identifier or tag == .package_identifier or tag == .dot) {
                try out.append(arena, tokens[i]);
                continue;
            }
            break;
        }
        // `[...]` 属性列表：空列表按编译器行为省略。
        if (i < tokens.len and tokens[i].tag == .l_square) {
            var j = i + 1;
            var depth: usize = 1;
            while (j < tokens.len and depth > 0) : (j += 1) {
                if (tokens[j].tag == .l_square) depth += 1 else if (tokens[j].tag == .r_square) depth -= 1;
            }
            if (j == i + 2 and i + 1 < tokens.len and tokens[i + 1].tag == .r_square) {
                i = j;
            } else {
                try out.appendSlice(arena, tokens[i..j]);
                i = j;
            }
        }
        // 注解头后补换行，使被修饰声明与注解分离。
        if (i < tokens.len and tokens[i].tag != .nl) {
            var nl = tokens[i - 1];
            nl.tag = .nl;
            nl.value = "\n";
            nl.column += @intCast(tokens[i - 1].value.len);
            try out.append(arena, nl);
        }
        try out.appendSlice(arena, tokens[i..]);
        return out.toOwnedSlice(arena);
    }

    /// 由语法树还原片段内的全部宏调用，按出现顺序返回且不深入已收集的调用。
    ///
    /// `escaped_at` 是被转义 `@` 在片段文本中的偏移，起点落在它们的调用不算宏调用。
    fn collectCalls(
        self: *Session,
        parsed: *const fragment.Result,
        tokens: []const wire.WireToken,
        parent: *const wire.CallSite,
        escaped_at: []const u32,
    ) Error![]MacroCallNode {
        return collectCallsIn(self.arena, parsed, tokens, parent, self.bindings, escaped_at);
    }

    /// 创建一次调用的上下文。
    fn newContext(self: *Session, site: *const wire.CallSite, parents: []const []const u8) hooks.MacroContext {
        const begin: hooks.Position = .{
            .file_id = self.file_id,
            .line = site.begin.line,
            .column = site.begin.column,
        };
        return .{
            .arena = self.arena,
            .session_id = self.session_id,
            .package = site.package,
            .name = site.name,
            .file_id = self.file_id,
            .call_range = site.range,
            .ident_range = site.ident_range,
            .begin = begin,
            .end = .{
                .file_id = begin.file_id,
                .line = site.end.line,
                .column = site.end.column,
            },
            .parents = parents,
            .diagnostics = &self.diagnostics,
        };
    }

    /// 追加一级父链。
    fn childParents(self: *Session, parents: []const []const u8, name: []const u8) Error![]const []const u8 {
        const out = self.arena.alloc([]const u8, parents.len + 1) catch return error.OutOfMemory;
        @memcpy(out[0..parents.len], parents);
        out[parents.len] = name;
        return out;
    }

    /// 把子调用写回的消息连同它自己的子调用树挂到父上下文。
    ///
    /// 参考实现 `MacroCall::GetChildMessagesFromMacroContext` 递归整棵调用子树
    /// （`TraverseMacroNode`），所以子上下文的 `children` 必须随消息一起上挂，孙辈的
    /// `setItem` 才能被外层宏按全名取到。消息段、名称与子树都来自本会话的 arena，浅拷贝即可。
    ///
    /// 调用点在宏体返回之后、`resolveChildren` 处理产物之前：此时子上下文已收下输入里的
    /// 全部子调用消息，产物内的子调用（参考实现会报 `macro_undeclared_identifier` 的情形）
    /// 尚未展开，它们的消息不会上挂。
    fn attachMessages(
        self: *Session,
        parent: *hooks.MacroContext,
        child: *const hooks.MacroContext,
    ) Error!void {
        parent.children.append(self.arena, try copyMessages(self.arena, child)) catch return error.OutOfMemory;
    }

    /// 用产物 token 替换给定区间。
    fn splice(
        self: *Session,
        tokens: []const wire.WireToken,
        start: usize,
        end: usize,
        insert: []const wire.WireToken,
    ) Error![]const wire.WireToken {
        const tail = tokens.len - end;
        const out = self.arena.alloc(wire.WireToken, start + insert.len + tail) catch return error.OutOfMemory;
        @memcpy(out[0..start], tokens[0..start]);
        @memcpy(out[start..][0..insert.len], insert);
        @memcpy(out[start + insert.len ..][0..tail], tokens[end..]);
        return out;
    }

    /// 把 token 流序列化成宏体接收的 `[count][token]*`。
    fn encodeTokens(self: *Session, tokens: []const wire.WireToken) Error![]const u8 {
        var encoder = wire.FrameEncoder.init(self.arena);
        encoder.putTokens(tokens) catch return error.OutOfMemory;
        return encoder.buf.items;
    }

    /// 把 token 流拼接成文本。
    fn renderText(self: *Session, tokens: []const wire.WireToken) Error![]const u8 {
        const layout = fragment.layoutText(self.arena, tokens) catch return error.OutOfMemory;
        return layout.text;
    }

    /// 记录一次调用的结果。
    fn recordCall(
        self: *Session,
        site: *const wire.CallSite,
        status: @FieldType(wire.CallOutcome, "status"),
        reason: []const u8,
    ) Error!void {
        const reason_copy: ?[]const u8 = if (reason.len == 0)
            null
        else
            self.arena.dupe(u8, reason) catch return error.OutOfMemory;
        self.calls.append(self.arena, .{
            .name = site.name,
            .range = site.range,
            .status = status,
            .reason = reason_copy,
        }) catch return error.OutOfMemory;
    }

    /// 记录一条本模块产生的诊断。
    fn recordDiagnostic(self: *Session, site: *const wire.CallSite, message: []const u8) Error!void {
        const message_copy = self.arena.dupe(u8, message) catch return error.OutOfMemory;
        self.diagnostics.append(self.arena, .{
            .severity = .err,
            .file_id = self.file_id,
            .begin = site.begin,
            .end = site.end,
            .message = message_copy,
            .hint = "",
        }) catch return error.OutOfMemory;
    }
};

/// 预处理后的 token 流。
const Preprocessed = struct {
    /// 删除 `@` 前的转义 `\` 之后的 token 流。
    tokens: []const wire.WireToken,
    /// 被转义 `@` 在 `tokens` 中的下标。
    escaped: []usize,
};

/// 判定 token 是否是转义用的 `\`：本仓库词法器对它产出 `value == "\\"` 的 `.illegal`。
///
/// 与参考实现一样只比较文本，不看标签：`PreprocessTokens` 同样按 `Value() == "\\"` 判定。
fn isEscapeBackslash(tok: wire.WireToken) bool {
    return std.mem.eql(u8, tok.value, "\\");
}

/// 判定 token 是否是 `@`，同样只比较文本（参考实现按 `Value() == "@"` 判定）。
fn isAtToken(tok: wire.WireToken) bool {
    return std.mem.eql(u8, tok.value, "@");
}

/// 判定产物 token 是否位于调用点文件的有效位置（文件标识相同且行列从 1 起大于 0）。
fn tokenInCurrentFile(tok: wire.WireToken, file_id: u32) bool {
    return tok.file_id == file_id and tok.line > 0 and tok.column > 0;
}

/// 按 cjc `IsTokenInCurFile`/`RefreshNewTokensPos` 语义改写产物 token 位置。
///
/// 与逐 token 判断不同：只有全部产物 token 都属于调用点文件时才保留各自原位置；只要有一个
/// token 来自外部文件或位置缺失，整次调用的全部产物 token 都改写为调用点起点 `begin`。
/// `tokens` 原地修改，空切片保持不变。
fn refreshProductPositions(tokens: []wire.WireToken, begin: hooks.Position) void {
    for (tokens) |tok| {
        if (!tokenInCurrentFile(tok, begin.file_id)) {
            for (tokens) |*rewritten| {
                rewritten.file_id = begin.file_id;
                rewritten.line = begin.line;
                rewritten.column = begin.column;
            }
            return;
        }
    }
}

/// 判定下标是否在给定下标列表里。
fn containsIndex(indexes: []const usize, index: usize) bool {
    for (indexes) |candidate| {
        if (candidate == index) return true;
    }
    return false;
}

/// 判定片段文本偏移是否正好是被转义 `@` 的位置。
fn isEscapedAt(escaped_at: []const u32, offset: u32) bool {
    for (escaped_at) |candidate| {
        if (candidate == offset) return true;
    }
    return false;
}

/// 按参考实现 `PreprocessTokens`（`MacroEvaluation.cpp:33-53`）处理 `@` 的转义。
///
/// 删除紧邻在 `@` 之前的 `\`，把被转义 `@` 在结果 token 流中的下标记进 `escaped`。
/// `previous` 是上一轮记下的下标，按本轮删除的 `\` 重新映射后一并返回：`\` 一旦删除，
/// 后续轮次就无法再从 token 流看出转义，标记必须跨轮保留，否则转义 `@` 会被当成宏调用。
/// `\` 位于 token 流末尾时返回 `null`，与参考实现返回失败一致。
///
/// 返回的切片由 `arena` 持有。
fn preprocessTokens(
    arena: std.mem.Allocator,
    tokens: []const wire.WireToken,
    previous: []const usize,
) Error!?Preprocessed {
    const kept = arena.alloc(wire.WireToken, tokens.len) catch return error.OutOfMemory;
    const remap = arena.alloc(usize, tokens.len) catch return error.OutOfMemory;
    var escaped: std.ArrayListUnmanaged(usize) = .empty;
    var count: usize = 0;
    for (tokens, 0..) |tok, index| {
        // `\` 只占一个 token，删除后它的位置就是紧随其后的 `@` 的位置。
        remap[index] = count;
        if (isEscapeBackslash(tok)) {
            if (index + 1 == tokens.len) return null;
            if (isAtToken(tokens[index + 1])) {
                escaped.append(arena, count) catch return error.OutOfMemory;
                continue;
            }
        }
        kept[count] = tok;
        count += 1;
    }
    for (previous) |index| {
        // 上一轮的下标必定落在本轮 token 范围内：拼接修正（`shiftEscaped`）会丢弃被换走的标记。
        std.debug.assert(index < tokens.len);
        escaped.append(arena, remap[index]) catch return error.OutOfMemory;
    }
    return .{ .tokens = kept[0..count], .escaped = escaped.items };
}

/// 取被转义 `@` 在片段文本中的偏移，可直接与语法树节点的起点比较。
///
/// `spans` 是 `fragment.layoutText` 为同一 token 流算出的输出区间。返回的切片由
/// `arena` 持有。
fn escapedOffsets(arena: std.mem.Allocator, escaped: []const usize, spans: []const common.TextRange) Error![]const u32 {
    if (escaped.len == 0) return &.{};
    const out = arena.alloc(u32, escaped.len) catch return error.OutOfMemory;
    for (escaped, 0..) |index, position| out[position] = spans[index].start;
    return out;
}

/// 拼接后修正被转义 `@` 的下标：`[start, end)` 被 `insert_len` 个 token 取代。
///
/// 区间内的被转义 `@` 随被替换的 token 一起消失，标记丢弃；其后的下标整体平移。返回缩短
/// 或平移后的同一段缓冲的切片。
fn shiftEscaped(escaped: []usize, start: usize, end: usize, insert_len: usize) []usize {
    const removed = end - start;
    var kept: usize = 0;
    for (escaped) |index| {
        if (index >= start and index < end) continue;
        escaped[kept] = if (index >= end) index - removed + insert_len else index;
        kept += 1;
    }
    return escaped[0..kept];
}

/// 判定片段类别是否属于声明类解析。
fn isDeclFragmentKind(kind: fragment.Kind) bool {
    return switch (kind) {
        .decl, .prop_member, .primary_ctor, .enum_variant, .class_body_decl, .struct_body_decl, .interface_body_decl, .enum_body_decl, .extend_body_decl, .local_body_decl, .top_level => true,
        else => false,
    };
}

/// 跳过 `@` 注解头（`@`/`@!` + 点分名 + 可选 `[...]` 属性），返回注解之后首个 token 下标。
fn annotationEndIndex(tokens: []const wire.WireToken, at_index: usize) usize {
    var i = at_index + 1;
    while (i < tokens.len and (tokens[i].tag == .identifier or tokens[i].tag == .package_identifier or tokens[i].tag == .dot)) : (i += 1) {}
    if (i < tokens.len and tokens[i].tag == .l_square) {
        var depth: usize = 0;
        while (i < tokens.len) : (i += 1) {
            if (tokens[i].tag == .l_square) depth += 1 else if (tokens[i].tag == .r_square) {
                depth -= 1;
                if (depth == 0) {
                    i += 1;
                    break;
                }
            }
        }
    }
    return i;
}

/// 判定 token 标签能否作为声明起始（用于转义 `@` 注解后接声明的判定）。
fn canStartDeclToken(tag: common.TokenTag) bool {
    return switch (tag) {
        .identifier, .package_identifier, .at, .at_excl, .kw_public, .kw_private, .kw_protected, .kw_internal, .kw_static, .kw_open, .kw_abstract, .kw_sealed, .kw_override, .kw_operator, .kw_const, .kw_var, .kw_let, .kw_func, .kw_class, .kw_struct, .kw_enum, .kw_interface, .kw_extend, .kw_type, .kw_prop, .kw_init, .kw_main, .kw_macro, .kw_foreign => true,
        else => false,
    };
}

/// 自适应产物解析：语句位置表达式宏与输入内嵌套声明的子调用按首个有效 token 选择
/// 声明或表达式片段（对应编译器 `ParseNodes` 在 `ScopeKind` 下先判 `CheckIfSeeingDecl`）。
fn adaptiveProductKind(site: *const wire.CallSite, tokens: []const wire.WireToken) fragment.Kind {
    for (tokens) |tok| {
        switch (tok.tag) {
            .nl, .comment => continue,
            .kw_var, .kw_let, .kw_const, .kw_func, .kw_class, .kw_struct, .kw_enum, .kw_interface, .kw_extend, .kw_type, .kw_prop, .kw_init, .kw_main, .kw_macro, .kw_foreign, .kw_public, .kw_private, .kw_internal, .kw_protected, .kw_static, .kw_abstract, .kw_open, .kw_sealed, .kw_override, .kw_operator, .at, .at_excl => return declKindForScope(site.scope),
            else => return .expr,
        }
    }
    return .expr;
}

/// 无括号宏调用的输入片段类别：表达式/声明位置输入按声明解析，形参按模式。
fn inputKindOf(site: *const wire.CallSite) fragment.Kind {
    return switch (site.position) {
        .expr, .decl => declKindForScope(site.scope),
        .param => .pattern,
        else => fragmentKindOf(site),
    };
}

/// 声明作用域对应的片段入口：类/结构体/接口/枚举/扩展体与函数块各自使用对应声明作用域，
/// 使主构造器、成员声明等上下文敏感语法按 cjc `ParseDecl(scopeKind)` 解析。
fn declKindForScope(scope: wire.CallScope) fragment.Kind {
    return switch (scope) {
        .top_level => .top_level,
        .class_body => .class_body_decl,
        .struct_body => .struct_body_decl,
        .interface_body => .interface_body_decl,
        .enum_body => .enum_body_decl,
        .extend_body => .extend_body_decl,
        .func_body => .local_body_decl,
        .prop_member => .prop_member,
        .primary_ctor => .primary_ctor,
        .unknown => .decl,
    };
}

/// 内置宏名称判定；仅接受未限定的三个内置名。
const BuiltinChild = enum { source_package, source_file, source_line };
fn builtinKindOf(name: []const u8) ?BuiltinChild {
    if (std.mem.eql(u8, name, "sourcePackage")) return .source_package;
    if (std.mem.eql(u8, name, "sourceFile")) return .source_file;
    if (std.mem.eql(u8, name, "sourceLine")) return .source_line;
    return null;
}

/// 展开嵌套内置宏为单个字面量 token。
fn expandBuiltinChild(self: *Session, site: *const wire.CallSite, builtin: BuiltinChild) Error!Product {
    if (site.has_attr) try self.recordDiagnostic(site, "built-in macro does not accept attributes");
    if (site.has_paren_input and site.input_tokens.len != 0) try self.recordDiagnostic(site, "built-in macro does not accept parameters");
    const line_num: i32 = if (site.begin.line > 0) site.begin.line else 1;
    const value = switch (builtin) {
        .source_package => try cangjieStringLiteral(self.arena, self.builtin_package),
        .source_file => try cangjieStringLiteral(self.arena, self.builtin_file),
        .source_line => try std.fmt.allocPrint(self.arena, "{d}", .{line_num}),
    };
    const out = try self.arena.alloc(wire.WireToken, 1);
    out[0] = .{
        .tag = switch (builtin) {
            .source_line => .integer_literal,
            else => .string_literal,
        },
        .value = value,
        .file_id = self.file_id,
        .line = site.begin.line,
        .column = site.begin.column,
    };
    return .{ .tokens = out, .ok = true };
}

/// 把文本转义成仓颉单行字符串字面量的正文（不含首尾引号，由 token 渲染补回）。
fn cangjieStringLiteral(alloc: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error![]const u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    for (text) |c| switch (c) {
        '\\' => try out.appendSlice(alloc, "\\\\"),
        '"' => try out.appendSlice(alloc, "\\\""),
        '\n' => try out.appendSlice(alloc, "\\n"),
        '\r' => try out.appendSlice(alloc, "\\r"),
        '\t' => try out.appendSlice(alloc, "\\t"),
        else => try out.append(alloc, c),
    };
    return out.toOwnedSlice(alloc);
}

/// 调用位置类别对应的片段入口。
///
/// 与 `DESIGN.md` 5.2 的「按调用位置选择片段解析入口」一致：表达式、声明、形参、注解实参与
/// 枚举构造器各自对应一个入口，声明位置再按作用域细分。
fn fragmentKindOf(site: *const wire.CallSite) fragment.Kind {
    return switch (site.position) {
        .expr => .expr,
        .annotation => .annotation_args,
        .param => .pattern,
        .variant => .enum_variant,
        .decl => declKindForScope(site.scope),
    };
}

/// 组装 `macroCall_c_<ident>_<package>` 形式的宏函数符号名。
///
/// 与编译器的 `Utils::GetMacroFuncName` 一致：带属性的宏用 `macroCall_a_` 前缀，包名里的
/// `.` 与 `:` 换成 `_`。
fn macroFuncSymbol(
    gpa: std.mem.Allocator,
    name: []const u8,
    package: []const u8,
    is_attr: bool,
) ![:0]u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, if (is_attr) "macroCall_a_" else "macroCall_c_");
    const segment_start: usize = if (std.mem.lastIndexOfScalar(u8, name, '.')) |index| index + 1 else 0;
    try out.appendSlice(gpa, name[segment_start..]);
    try out.append(gpa, '_');
    for (package) |byte| {
        try out.append(gpa, switch (byte) {
            '.', ':' => '_',
            else => byte,
        });
    }
    return out.toOwnedSliceSentinel(gpa, 0);
}

/// 组装宏包全局重初始化符号名：`_C` + `GP` + `<可选包名>` + `ir` + `H` + `v`。
///
/// 包名部分与编译器的 `MangleUtils::GetOptPkgName` 一致：`std` 包用 `StdPkg.inc` 的两位短名
/// （`std.deriving` → `ad`，符号为 `_CGPadirHv`），其余包用 `<长度><包名>`。
fn packageInitSymbol(gpa: std.mem.Allocator, package: []const u8) ![:0]u8 {
    if (std_pkg.shortNameOf(package)) |short| {
        return std.fmt.allocPrintSentinel(gpa, "_CGP{s}irHv", .{short}, 0);
    }
    return std.fmt.allocPrintSentinel(gpa, "_CGP{d}{s}irHv", .{ package.len, package }, 0);
}

/// 判定宏体是否报告展开失败：恰好一个 `ILLEGAL` token，与编译器 `MacroExpandFailed`
/// （`MacroCommon.cpp:317-323`）一致。包装函数在捕获异常后正是返回这个形态。
fn macroExpandFailed(tokens: []const wire.WireToken) bool {
    return tokens.len == 1 and tokens[0].tag == .illegal;
}

/// 由语法树还原片段内的全部宏调用，按出现顺序返回且不深入已收集的调用。
///
/// `bindings` 是客户端下发的宏名绑定，用于给子调用填宏包与库路径；`escaped_at` 是被转义 `@`
/// 在片段文本中的偏移，起点落在它们的 `@` 不是宏调用。
fn collectCallsIn(
    arena: std.mem.Allocator,
    parsed: *const fragment.Result,
    tokens: []const wire.WireToken,
    parent: *const wire.CallSite,
    bindings: []const wire.MacroBinding,
    escaped_at: []const u32,
) std.mem.Allocator.Error![]MacroCallNode {
    var nodes: std.ArrayListUnmanaged(MacroCallNode) = .empty;
    try collectCallNodes(arena, &nodes, parsed.root, parsed.root_start, escaped_at, parent.scope);
    const out = try arena.alloc(MacroCallNode, nodes.items.len);
    for (nodes.items, 0..) |node, index| {
        out[index] = .{
            .node = node.node,
            .start = node.start,
            .end = node.end,
            .scope = node.scope,
            .site = try callSiteOf(arena, node, parsed, tokens, parent, bindings),
        };
    }
    return out;
}

/// 按宏全名与形参数（1/2）选择客户端下发的绑定；无匹配返回 `null`。
///
/// 同一可见名可同时存在普通宏与属性宏两个定义，按调用是否带 `[...]` 选择对应形参数；
/// 同形参多个候选时取首个（客户端按可见顺序下发）。
fn bindingOf(bindings: []const wire.MacroBinding, name: []const u8, want_params: u8) ?*const wire.MacroBinding {
    for (bindings) |*binding| {
        if (std.mem.eql(u8, binding.name, name) and binding.parameter_count == want_params) return binding;
    }
    // 手工构造的绑定未填写形参数（兼容旧请求）：按名称回退，默认普通宏。
    if (want_params == 1) {
        for (bindings) |*binding| {
            if (std.mem.eql(u8, binding.name, name) and binding.parameter_count == 0) return binding;
        }
    }
    return null;
}

/// 由片段 token 子切片上界出调用的起止位置。
///
/// 片段的 token 保留调用点文件里的行列（1 起），因此起点取调用区间覆盖的第一个 token；
/// 终点取末个 token 的起点加上它在片段文本里的宽度。多行 token 只推进列，是近似值。
fn spanPositions(
    parsed: *const fragment.Result,
    tokens: []const wire.WireToken,
    range: common.TextRange,
) struct { begin: wire.SourcePosition, end: wire.SourcePosition } {
    const zero: wire.SourcePosition = .{ .line = 0, .column = 0 };
    if (range.isEmpty()) return .{ .begin = zero, .end = zero };
    const covered = parsed.tokenRangeOf(range.start, range.end);
    if (covered.start >= covered.end or covered.end > tokens.len) return .{ .begin = zero, .end = zero };
    const first = tokens[covered.start];
    const last = tokens[covered.end - 1];
    const last_span = parsed.source_map[covered.end - 1];
    return .{
        .begin = .{ .line = first.line, .column = first.column },
        .end = .{ .line = last.line, .column = last.column + @as(i32, @intCast(last_span.end - last_span.start)) },
    };
}

/// 由语法树节点还原调用点：宏名、属性 token、输入 token、区间与起止位置。
///
/// `@[属性]` 与 `(输入)` 的定界符各占一个字节，区间向内收缩一个字节即得内部 token 区间；
/// 无括号的声明位置宏调用把其后的声明节点整体当作输入。宏包与库路径按宏全名从 `bindings`
/// 查出，查不到就留空并由 `lookupMacroFunction` 报诊断。
fn callSiteOf(
    arena: std.mem.Allocator,
    node: MacroCallNode,
    parsed: *const fragment.Result,
    tokens: []const wire.WireToken,
    parent: *const wire.CallSite,
    bindings: []const wire.MacroBinding,
) std.mem.Allocator.Error!wire.CallSite {
    var name: std.ArrayListUnmanaged(u8) = .empty;
    var has_bang = false;
    var has_paren_input = false;
    var has_attr = false;
    var has_input = false;
    var ident_range: ?common.TextRange = null;
    var attr_range = common.TextRange.zero;
    var input_range = common.TextRange.zero;

    var cursor = node.start;
    var stage: enum { header, name, rest } = .header;
    for (node.node.children()) |child| {
        const child_start = cursor;
        const child_end = cursor + child.text_len;
        cursor = child_end;
        if (ast_ctx.isTrivia(child.kind)) continue;
        switch (child.kind) {
            .at, .at_excl => {
                has_bang = child.kind == .at_excl;
                stage = .name;
            },
            .dot => {},
            .identifier, .package_identifier => {
                if (stage == .rest) continue;
                if (name.items.len != 0) try name.append(arena, '.');
                try name.appendSlice(arena, child.tokenText() orelse "");
                if (ident_range) |current| {
                    ident_range = .{ .start = current.start, .end = child_end };
                } else {
                    ident_range = .{ .start = child_start, .end = child_end };
                }
                stage = .name;
            },
            .macro_attributes => {
                stage = .rest;
                has_attr = true;
                // 去掉首尾的中括号。
                if (child_end > child_start + 1) attr_range = .{ .start = child_start + 1, .end = child_end - 1 };
            },
            .macro_input => {
                stage = .rest;
                has_paren_input = true;
                has_input = true;
                // 去掉首尾的圆括号。
                if (child_end > child_start + 1) input_range = .{ .start = child_start + 1, .end = child_end - 1 };
            },
            else => {
                if (stage != .header and !has_input) {
                    has_input = true;
                    input_range = .{ .start = child_start, .end = child_end };
                }
                stage = .rest;
            },
        }
    }

    const binding = bindingOf(bindings, name.items, if (has_attr) 2 else 1);
    const range: common.TextRange = .{ .start = node.start, .end = node.end };
    const span = spanPositions(parsed, tokens, range);
    return .{
        .name = name.items,
        .package = if (binding) |b| b.package else "",
        .range = range,
        .ident_range = ident_range orelse range,
        .has_bang = has_bang,
        .has_paren_input = has_paren_input,
        .has_attr = has_attr,
        .attr_tokens = sliceTokens(parsed, tokens, attr_range),
        .input_tokens = if (has_input) sliceTokens(parsed, tokens, input_range) else &.{},
        .parents = &.{},
        .position = switch (node.node.kind) {
            .macro_expand_param => .param,
            .macro_expand_expr => .expr,
            else => parent.position,
        },
        .scope = node.scope,
        .begin = span.begin,
        .end = span.end,
        .lib_path = if (binding) |b| b.lib_path else "",
        .symbol_name = if (binding) |b| b.symbol_name else "",
        .adaptive_product = parent.has_paren_input or parent.adaptive_product or
            (node.node.kind == .macro_expand_decl and parent.adaptive_product),
    };
}

/// 取片段文本区间覆盖的 token 子切片。
fn sliceTokens(
    parsed: *const fragment.Result,
    tokens: []const wire.WireToken,
    range: common.TextRange,
) []const wire.WireToken {
    if (range.isEmpty()) return &.{};
    const covered = parsed.tokenRangeOf(range.start, range.end);
    if (covered.start >= covered.end or covered.end > tokens.len) return &.{};
    return tokens[covered.start..covered.end];
}

/// 把上下文的 `setItem` 消息与子调用树复制成可挂到父上下文的节点。
///
/// 名称与消息数组复制到 `arena`；`children` 数组浅拷贝，因为其中的名称、消息与更深的子树
/// 已经由同一 arena 持有。
fn copyMessages(arena: std.mem.Allocator, ctx: *const hooks.MacroContext) Error!hooks.ChildMessages {
    return .{
        .name = arena.dupe(u8, ctx.name) catch return error.OutOfMemory,
        .items = arena.dupe(hooks.Item, ctx.items.items) catch return error.OutOfMemory,
        .children = arena.dupe(hooks.ChildMessages, ctx.children.items) catch return error.OutOfMemory,
    };
}

/// 递归收集宏调用节点，命中后不再深入（嵌套调用由该调用自身的展开处理）。
///
/// 起点落在 `escaped_at`（被转义 `@`）的节点不是宏调用（参考实现 `HasMacroCallToEval` 跳过
/// 转义位置），但它的子节点仍然要遍历：转义只取消这一个 `@`，括号内的真调用照旧。
fn collectCallNodes(
    arena: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(MacroCallNode),
    node: *const common.GreenNode,
    start: u32,
    escaped_at: []const u32,
    scope: wire.CallScope,
) std.mem.Allocator.Error!void {
    switch (node.kind) {
        .macro_expand_expr, .macro_expand_decl, .macro_expand_param => {
            if (!isEscapedAt(escaped_at, start)) {
                try out.append(arena, .{
                    .node = node,
                    .start = start,
                    .end = start + node.text_len,
                    .scope = scope,
                    .site = undefined,
                });
                return;
            }
        },
        else => {},
    }
    var cursor = start;
    for (node.children()) |child| {
        const child_scope = scopeForBody(child.kind) orelse scope;
        try collectCallNodes(arena, out, child, cursor, escaped_at, child_scope);
        cursor += child.text_len;
    }
}

/// 语法树体节点对应的声明作用域；非作用域载体返回 `null`。
fn scopeForBody(kind: common.SyntaxKind) ?wire.CallScope {
    return switch (kind) {
        .class_body => .class_body,
        .struct_body => .struct_body,
        .interface_body => .interface_body,
        .enum_body => .enum_body,
        .extend_body => .extend_body,
        .block => .func_body,
        else => null,
    };
}

test "子调用位置取片段 token 的行列，宏包取绑定表" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // `@Inner(x)`：token 带调用点文件里的 1 基行列。
    const tokens = [_]wire.WireToken{
        .{ .tag = .at, .value = "@", .file_id = 7, .line = 3, .column = 5 },
        .{ .tag = .identifier, .value = "Inner", .file_id = 7, .line = 3, .column = 6 },
        .{ .tag = .l_paren, .value = "(", .file_id = 7, .line = 3, .column = 11 },
        .{ .tag = .identifier, .value = "x", .file_id = 7, .line = 3, .column = 12 },
        .{ .tag = .r_paren, .value = ")", .file_id = 7, .line = 3, .column = 13 },
    };
    const layout = try fragment.layoutText(arena, &tokens);
    var err_text: []const u8 = "";
    const parsed = try fragment.parse(arena, arena, .expr, layout.text, &tokens, common.features.default_set, 7, &err_text);

    const bindings = [_]wire.MacroBinding{
        .{ .name = "Inner", .package = "demo::macros", .lib_path = "/lib/libdemo.so" },
    };
    const parent: wire.CallSite = .{
        .name = "Outer",
        .package = "demo::macros",
        .range = .{ .start = 0, .end = 0 },
        .ident_range = .{ .start = 0, .end = 0 },
        .has_bang = false,
        .has_paren_input = true,
        .attr_tokens = &.{},
        .input_tokens = &.{},
        .parents = &.{},
        .position = .expr,
        .scope = .func_body,
    };
    const calls = try collectCallsIn(arena, &parsed, &tokens, &parent, &bindings, &.{});
    try std.testing.expectEqual(@as(usize, 1), calls.len);
    const site = calls[0].site;
    try std.testing.expectEqualStrings("demo::macros", site.package);
    try std.testing.expectEqualStrings("/lib/libdemo.so", site.lib_path);
    try std.testing.expectEqual(wire.SourcePosition{ .line = 3, .column = 5 }, site.begin);
    try std.testing.expectEqual(wire.SourcePosition{ .line = 3, .column = 14 }, site.end);
    try std.testing.expect(!site.has_attr);
    try std.testing.expectEqual(fragment.Kind.expr, fragmentKindOf(&site));

    // 没有绑定时宏包与库路径留空，由 `lookupMacroFunction` 直接失败。
    const unbound = try collectCallsIn(arena, &parsed, &tokens, &parent, &.{}, &.{});
    try std.testing.expectEqualStrings("", unbound[0].site.package);
    try std.testing.expectEqualStrings("", unbound[0].site.lib_path);
}

test "宏包未解析时符号查找直接失败并给出原因" {
    var session: Session = .{
        .gpa = std.testing.allocator,
        .arena = undefined,
        .arena_state = std.heap.ArenaAllocator.init(std.testing.allocator),
        .runtime = undefined,
        .macro_libs = &.{},
    };
    defer session.arena_state.deinit();

    const site: wire.CallSite = .{
        .name = "a.b.M",
        .package = "",
        .range = .{ .start = 100, .end = 120 },
        .ident_range = .{ .start = 102, .end = 105 },
        .has_bang = false,
        .has_paren_input = true,
        .attr_tokens = &.{},
        .input_tokens = &.{},
        .parents = &.{},
        .position = .expr,
        .scope = .func_body,
    };
    const found = try session.lookupMacroFunction(&site);
    try std.testing.expect(found.func == null);
    try std.testing.expectEqualStrings("macro package is not resolved for this call", found.reason);

    // 包名齐备但配置里没有该库：报「库未配置」，同样不扫其它宏包。
    var resolved_site = site;
    resolved_site.package = "a::b";
    const missing = try session.lookupMacroFunction(&resolved_site);
    try std.testing.expect(missing.func == null);
    try std.testing.expectEqualStrings("macro package library is not configured", missing.reason);
}

test "宏函数符号名与全局初始化符号名" {
    const gpa = std.testing.allocator;
    const plain = try macroFuncSymbol(gpa, "a.b.Foo", "demo.macros", false);
    defer gpa.free(plain);
    try std.testing.expectEqualStrings("macroCall_c_Foo_demo_macros", plain);

    const attr = try macroFuncSymbol(gpa, "Foo", "org::a.b", true);
    defer gpa.free(attr);
    try std.testing.expectEqualStrings("macroCall_a_Foo_org__a_b", attr);

    const init_symbol = try packageInitSymbol(gpa, "demo.macros");
    defer gpa.free(init_symbol);
    try std.testing.expectEqualStrings("_CGP11demo.macrosirHv", init_symbol);

    // `std` 包用 `StdPkg.inc` 的两位短名：`std.deriving` 的符号是 `_CGPadirHv`（SDK 里存在），
    // `std.ast` 的符号是 `_CGPaxirHv`（`libcangjie-std-ast.so` 里存在）。
    const deriving_symbol = try packageInitSymbol(gpa, "std.deriving");
    defer gpa.free(deriving_symbol);
    try std.testing.expectEqualStrings("_CGPadirHv", deriving_symbol);

    const ast_symbol = try packageInitSymbol(gpa, "std.ast");
    defer gpa.free(ast_symbol);
    try std.testing.expectEqualStrings("_CGPaxirHv", ast_symbol);
}

test "从片段中收集嵌套宏调用的名称、属性与输入" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // `@Outer[@Attr](1 + @Inner(x))`
    const tokens = [_]wire.WireToken{
        .{ .tag = .at, .value = "@" },
        .{ .tag = .identifier, .value = "Outer" },
        .{ .tag = .l_square, .value = "[" },
        .{ .tag = .at, .value = "@" },
        .{ .tag = .identifier, .value = "Attr" },
        .{ .tag = .r_square, .value = "]" },
        .{ .tag = .l_paren, .value = "(" },
        .{ .tag = .integer_literal, .value = "1" },
        .{ .tag = .add, .value = "+" },
        .{ .tag = .at, .value = "@" },
        .{ .tag = .identifier, .value = "Inner" },
        .{ .tag = .l_paren, .value = "(" },
        .{ .tag = .identifier, .value = "x" },
        .{ .tag = .r_paren, .value = ")" },
        .{ .tag = .r_paren, .value = ")" },
    };
    const layout = try fragment.layoutText(arena, &tokens);
    var err_text: []const u8 = "";
    const parsed = try fragment.parse(arena, arena, .expr, layout.text, &tokens, common.features.default_set, 1, &err_text);

    const root: wire.CallSite = .{
        .name = "Outer",
        .package = "p",
        .range = .{ .start = 0, .end = 0 },
        .ident_range = .{ .start = 0, .end = 0 },
        .has_bang = false,
        .has_paren_input = true,
        .attr_tokens = &.{},
        .input_tokens = &.{},
        .parents = &.{},
        .position = .expr,
        .scope = .func_body,
    };
    const calls = try collectCallsIn(arena, &parsed, &tokens, &root, &.{}, &.{});
    try std.testing.expectEqual(@as(usize, 1), calls.len);
    try std.testing.expectEqualStrings("Outer", calls[0].site.name);
    try std.testing.expect(calls[0].site.has_paren_input);
    try std.testing.expect(calls[0].site.has_attr);
    try std.testing.expectEqual(wire.CallPosition.expr, calls[0].site.position);
    try std.testing.expectEqual(common.SyntaxKind.macro_expand_expr, calls[0].node.kind);
    try std.testing.expectEqualStrings("Attr", calls[0].site.attr_tokens[1].value);
    try std.testing.expectEqual(@as(usize, 7), calls[0].site.input_tokens.len);

    // 输入里的 `@Inner(x)` 只有在展开 Outer 的输入时才会被收集：它的区间相对重新拼接的输入文本。
    const inner_layout = try fragment.layoutText(arena, calls[0].site.input_tokens);
    const inner_parsed = try fragment.parse(
        arena,
        arena,
        .expr,
        inner_layout.text,
        calls[0].site.input_tokens,
        common.features.default_set,
        1,
        &err_text,
    );
    const inner_calls = try collectCallsIn(arena, &inner_parsed, calls[0].site.input_tokens, &calls[0].site, &.{}, &.{});
    try std.testing.expectEqual(@as(usize, 1), inner_calls.len);
    try std.testing.expectEqualStrings("Inner", inner_calls[0].site.name);
    try std.testing.expectEqual(@as(usize, 1), inner_calls[0].site.input_tokens.len);
    try std.testing.expectEqualStrings("x", inner_calls[0].site.input_tokens[0].value);
}

test "子上下文的消息连同子调用树复制给父上下文" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var diagnostics: std.ArrayListUnmanaged(wire.MacroDiagnostic) = .empty;
    const key = try arena.dupeSentinel(u8, "k", 0);
    const value = try arena.dupeSentinel(u8, "v", 0);
    const inner_items = [_]hooks.Item{.{ .key = key, .kind = .string, .value = value.ptr }};
    const grandchild = [_]hooks.ChildMessages{.{ .name = "a.b.Grand", .items = &inner_items }};

    var child: hooks.MacroContext = .{
        .arena = arena,
        .session_id = 1,
        .package = "a::b",
        .name = "a.b.Inner",
        .file_id = 1,
        .call_range = .{ .start = 0, .end = 4 },
        .ident_range = .{ .start = 1, .end = 2 },
        .begin = .{ .file_id = 1, .line = 1, .column = 1 },
        .end = .{ .file_id = 1, .line = 1, .column = 8 },
        .parents = &.{},
        .diagnostics = &diagnostics,
        .children = .empty,
    };
    try child.items.append(arena, inner_items[0]);
    try child.children.appendSlice(arena, &grandchild);
    defer child.deinit();

    var parent: hooks.MacroContext = .{
        .arena = arena,
        .session_id = 1,
        .package = "a::b",
        .name = "a.b.Outer",
        .file_id = 1,
        .call_range = .{ .start = 0, .end = 4 },
        .ident_range = .{ .start = 1, .end = 2 },
        .begin = .{ .file_id = 1, .line = 1, .column = 1 },
        .end = .{ .file_id = 1, .line = 1, .column = 8 },
        .parents = &.{},
        .diagnostics = &diagnostics,
    };
    defer parent.deinit();

    parent.children.append(arena, try copyMessages(arena, &child)) catch return error.OutOfMemory;
    try std.testing.expectEqual(@as(usize, 1), parent.children.items.len);
    const attached = parent.children.items[0];
    try std.testing.expectEqualStrings("a.b.Inner", attached.name);
    try std.testing.expectEqual(@as(usize, 1), attached.items.len);
    try std.testing.expectEqualStrings("k", attached.items[0].key);
    try std.testing.expectEqual(@as(usize, 1), attached.children.len);
    try std.testing.expectEqualStrings("a.b.Grand", attached.children[0].name);
    try std.testing.expectEqual(@as(usize, 1), attached.children[0].items.len);
}

test "转义 `@` 前的 `\\` 被删除，转义标记跨轮保留" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // `\@Foo`：词法器对 `\` 产出值为 `\` 的 `.illegal`。
    const tokens = [_]wire.WireToken{
        .{ .tag = .illegal, .value = "\\" },
        .{ .tag = .at, .value = "@" },
        .{ .tag = .identifier, .value = "Foo" },
    };
    const preprocessed = (try preprocessTokens(arena, &tokens, &.{})).?;
    // `\` 被删除，`@` 留在流里并被标记为转义。
    try std.testing.expectEqual(@as(usize, 2), preprocessed.tokens.len);
    try std.testing.expectEqualStrings("@", preprocessed.tokens[0].value);
    try std.testing.expectEqualSlices(usize, &[_]usize{0}, preprocessed.escaped);

    // 下一轮看不到 `\`，标记随 `previous` 传下去继续有效。
    const again = (try preprocessTokens(arena, preprocessed.tokens, preprocessed.escaped)).?;
    try std.testing.expectEqual(@as(usize, 2), again.tokens.len);
    try std.testing.expectEqualSlices(usize, &[_]usize{0}, again.escaped);

    // `\` 位于末尾：参考实现 `PreprocessTokens` 同样判定输入非法。
    const dangling = [_]wire.WireToken{
        .{ .tag = .identifier, .value = "a" },
        .{ .tag = .illegal, .value = "\\" },
    };
    try std.testing.expect((try preprocessTokens(arena, &dangling, &.{})) == null);

    // 不紧邻 `@` 的 `\` 原样保留（参考实现只删 `\` 后紧跟 `@` 的那个）。
    const plain = [_]wire.WireToken{
        .{ .tag = .illegal, .value = "\\" },
        .{ .tag = .identifier, .value = "a" },
    };
    const kept = (try preprocessTokens(arena, &plain, &.{})).?;
    try std.testing.expectEqual(@as(usize, 2), kept.tokens.len);
    try std.testing.expectEqual(@as(usize, 0), kept.escaped.len);
}

test "起点位于转义偏移的宏调用不被收集" {
    const gpa = std.testing.allocator;
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    // `\@Foo()`：删除 `\` 后片段文本是 `@Foo()`，与真正的宏调用完全同形。
    const tokens = [_]wire.WireToken{
        .{ .tag = .illegal, .value = "\\" },
        .{ .tag = .at, .value = "@" },
        .{ .tag = .identifier, .value = "Foo" },
        .{ .tag = .l_paren, .value = "(" },
        .{ .tag = .r_paren, .value = ")" },
    };
    const preprocessed = (try preprocessTokens(arena, &tokens, &.{})).?;
    const layout = try fragment.layoutText(arena, preprocessed.tokens);
    try std.testing.expectEqualStrings("@Foo()", layout.text);
    const escaped_at = try escapedOffsets(arena, preprocessed.escaped, layout.spans);
    try std.testing.expectEqualSlices(u32, &[_]u32{0}, escaped_at);

    var err_text: []const u8 = "";
    const parsed = try fragment.parse(arena, arena, .expr, layout.text, preprocessed.tokens, common.features.default_set, 1, &err_text);
    const root: wire.CallSite = .{
        .name = "Outer",
        .package = "demo.macros",
        .range = .{ .start = 0, .end = 0 },
        .ident_range = .{ .start = 0, .end = 0 },
        .has_bang = false,
        .has_paren_input = true,
        .attr_tokens = &.{},
        .input_tokens = &.{},
        .parents = &.{},
        .position = .expr,
        .scope = .func_body,
    };
    const escaped_calls = try collectCallsIn(arena, &parsed, preprocessed.tokens, &root, &.{}, escaped_at);
    try std.testing.expectEqual(@as(usize, 0), escaped_calls.len);

    // 没有转义偏移时同一个节点就是宏调用：被跳过的是转义标记，而不是解析结果。
    const calls = try collectCallsIn(arena, &parsed, preprocessed.tokens, &root, &.{}, &.{});
    try std.testing.expectEqual(@as(usize, 1), calls.len);
    try std.testing.expectEqualStrings("Foo", calls[0].site.name);
}

test "拼接后修正或丢弃转义下标" {
    var indexes = [_]usize{ 1, 4, 7 };
    // `[2, 4)` 被 1 个 token 取代：4 与 7 前移，1 不变。
    try std.testing.expectEqualSlices(usize, &[_]usize{ 1, 3, 6 }, shiftEscaped(&indexes, 2, 4, 1));

    // 区间内的标记随被替换的 token 一起消失。
    var dropped = [_]usize{ 0, 2 };
    try std.testing.expectEqualSlices(usize, &[_]usize{0}, shiftEscaped(&dropped, 1, 3, 0));
}

test "产物位置全部属于调用点文件才保留，否则整次调用全部改写" {
    const begin: hooks.Position = .{ .file_id = 7, .line = 3, .column = 5 };

    // 全部属于调用点文件：逐个保留原始位置。
    var all_in_cur_file = [_]wire.WireToken{
        .{ .tag = .identifier, .value = "a", .file_id = 7, .line = 1, .column = 1 },
        .{ .tag = .identifier, .value = "b", .file_id = 7, .line = 2, .column = 4 },
    };
    refreshProductPositions(&all_in_cur_file, begin);
    try std.testing.expectEqual(@as(u32, 7), all_in_cur_file[0].file_id);
    try std.testing.expectEqual(@as(i32, 1), all_in_cur_file[0].line);
    try std.testing.expectEqual(@as(i32, 1), all_in_cur_file[0].column);
    try std.testing.expectEqual(@as(i32, 2), all_in_cur_file[1].line);
    try std.testing.expectEqual(@as(i32, 4), all_in_cur_file[1].column);

    // 混合原始与外部文件 token：即使首个 token 位置有效，整次调用仍全部改写到 begin。
    var mixed = [_]wire.WireToken{
        .{ .tag = .identifier, .value = "a", .file_id = 7, .line = 1, .column = 1 },
        .{ .tag = .identifier, .value = "b", .file_id = 8, .line = 2, .column = 4 },
        .{ .tag = .identifier, .value = "c", .file_id = 7, .line = 3, .column = 6 },
    };
    refreshProductPositions(&mixed, begin);
    for (mixed) |tok| {
        try std.testing.expectEqual(begin.file_id, tok.file_id);
        try std.testing.expectEqual(begin.line, tok.line);
        try std.testing.expectEqual(begin.column, tok.column);
    }

    // 缺失位置（行列 <= 0）同样触发整次重排。
    var missing = [_]wire.WireToken{
        .{ .tag = .identifier, .value = "a", .file_id = 7, .line = 0, .column = 0 },
        .{ .tag = .identifier, .value = "b", .file_id = 7, .line = 2, .column = 4 },
    };
    refreshProductPositions(&missing, begin);
    for (missing) |tok| {
        try std.testing.expectEqual(begin.file_id, tok.file_id);
        try std.testing.expectEqual(begin.line, tok.line);
        try std.testing.expectEqual(begin.column, tok.column);
    }

    // 空产物保持为空且不崩溃。
    var empty: [0]wire.WireToken = .{};
    refreshProductPositions(&empty, begin);
}

test "宏体失败要求恰好一个 ILLEGAL token" {
    try std.testing.expect(!macroExpandFailed(&.{}));
    try std.testing.expect(macroExpandFailed(&[_]wire.WireToken{.{ .tag = .illegal, .value = "" }}));
    // 首 token 是 `ILLEGAL` 但后面还有 token：不算失败（参考实现 `MacroExpandFailed`）。
    try std.testing.expect(!macroExpandFailed(&[_]wire.WireToken{
        .{ .tag = .illegal, .value = "" },
        .{ .tag = .identifier, .value = "a" },
    }));
    try std.testing.expect(!macroExpandFailed(&[_]wire.WireToken{.{ .tag = .identifier, .value = "a" }}));
}

test "子调用失败使父调用直接失败并保留未展开的输入" {
    var session: Session = .{
        .gpa = std.testing.allocator,
        .arena = undefined,
        .arena_state = std.heap.ArenaAllocator.init(std.testing.allocator),
        .runtime = undefined,
        .macro_libs = &.{},
    };
    defer session.arena_state.deinit();
    _ = session.arena_state.reset(.retain_capacity);
    session.arena = session.arena_state.allocator();

    const root: wire.CallSite = .{
        .name = "Outer",
        .package = "demo.macros",
        .range = .{ .start = 0, .end = 0 },
        .ident_range = .{ .start = 0, .end = 0 },
        .has_bang = false,
        .has_paren_input = true,
        .attr_tokens = &.{},
        .input_tokens = &.{},
        .parents = &.{},
        .position = .expr,
        .scope = .func_body,
    };
    // 输入 `@Inner(x)`：`Inner` 没有绑定，子调用按「宏包未解析」失败（不需要运行时）。
    const tokens = [_]wire.WireToken{
        .{ .tag = .at, .value = "@" },
        .{ .tag = .identifier, .value = "Inner" },
        .{ .tag = .l_paren, .value = "(" },
        .{ .tag = .identifier, .value = "x" },
        .{ .tag = .r_paren, .value = ")" },
    };
    var ctx = session.newContext(&root, &.{});
    defer ctx.deinit();

    const resolved = try session.resolveChildren(&root, &.{}, &ctx, &tokens, .input, false, false, &.{});
    try std.testing.expect(resolved.failed);
    // 失败子调用没有被替换成括号内的输入，父调用拿到的是本轮未展开的输入。
    try std.testing.expectEqual(tokens.len, resolved.tokens.len);
    try std.testing.expectEqualStrings("@", resolved.tokens[0].value);
    try std.testing.expectEqual(@as(usize, 1), session.diagnostics.items.len);
    try std.testing.expectEqualStrings(
        "macro package is not resolved for this call",
        session.diagnostics.items[0].message,
    );
}

test "属性里的裸 `@` 非法，转义后合法" {
    var session: Session = .{
        .gpa = std.testing.allocator,
        .arena = undefined,
        .arena_state = std.heap.ArenaAllocator.init(std.testing.allocator),
        .runtime = undefined,
        .macro_libs = &.{},
    };
    defer session.arena_state.deinit();
    _ = session.arena_state.reset(.retain_capacity);
    session.arena = session.arena_state.allocator();

    const plain_attr = [_]wire.WireToken{
        .{ .tag = .at, .value = "@" },
        .{ .tag = .identifier, .value = "Foo" },
    };
    const escaped_attr = [_]wire.WireToken{
        .{ .tag = .illegal, .value = "\\" },
        .{ .tag = .at, .value = "@" },
        .{ .tag = .identifier, .value = "Foo" },
    };
    const dangling_attr = [_]wire.WireToken{
        .{ .tag = .identifier, .value = "Foo" },
        .{ .tag = .illegal, .value = "\\" },
    };
    const base: wire.CallSite = .{
        .name = "M",
        .package = "demo.macros",
        .range = .{ .start = 0, .end = 0 },
        .ident_range = .{ .start = 0, .end = 0 },
        .has_bang = false,
        .has_paren_input = true,
        .has_attr = true,
        .attr_tokens = &.{},
        .input_tokens = &.{},
        .parents = &.{},
        .position = .expr,
        .scope = .func_body,
    };

    // 没有任何属性 token：原样通过。
    try std.testing.expect((try session.prepareAttrTokens(&base)) != null);
    try std.testing.expectEqual(@as(usize, 0), session.diagnostics.items.len);

    // 未转义的 `@`：报诊断并让调用失败（参考实现 `macro_expand_invalid_attr_tokens`）。
    var illegal = base;
    illegal.attr_tokens = &plain_attr;
    try std.testing.expect((try session.prepareAttrTokens(&illegal)) == null);
    try std.testing.expectEqual(@as(usize, 1), session.diagnostics.items.len);
    try std.testing.expectEqualStrings("macro attributes contain an unescaped `@`", session.diagnostics.items[0].message);

    // `\@` 是合法的转义：`\` 被删除，剩下的 `@ Foo` 交给宏体。
    var escaped_site = base;
    escaped_site.attr_tokens = &escaped_attr;
    const prepared = (try session.prepareAttrTokens(&escaped_site)).?;
    try std.testing.expectEqual(@as(usize, 2), prepared.len);
    try std.testing.expectEqualStrings("@", prepared[0].value);
    try std.testing.expectEqual(@as(usize, 1), session.diagnostics.items.len);

    // `\` 位于末尾：属性非法。
    var dangling_site = base;
    dangling_site.attr_tokens = &dangling_attr;
    try std.testing.expect((try session.prepareAttrTokens(&dangling_site)) == null);
    try std.testing.expectEqual(@as(usize, 2), session.diagnostics.items.len);
    try std.testing.expectEqualStrings(
        "macro attributes end with a dangling escape `\\`",
        session.diagnostics.items[1].message,
    );
}

test "转义 `@` 注解后接非法声明起始的判定" {
    const tokens = [_]wire.WireToken{
        .{ .tag = .at, .value = "@" },
        .{ .tag = .identifier, .value = "compile" },
        .{ .tag = .l_paren, .value = "(" },
        .{ .tag = .identifier, .value = "var" },
        .{ .tag = .r_paren, .value = ")" },
    };
    const end = annotationEndIndex(&tokens, 0);
    try std.testing.expectEqual(@as(usize, 2), end);
    try std.testing.expect(!canStartDeclToken(tokens[end].tag));
    try std.testing.expect(canStartDeclToken(.kw_var));
    try std.testing.expect(canStartDeclToken(.identifier));
    try std.testing.expect(isDeclFragmentKind(.class_body_decl));
    try std.testing.expect(!isDeclFragmentKind(.expr));
}
