// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 宏展开内核：根调用收集、请求构造、合成文本组装与位置映射。
//!
//! 本文件只做「调用点文件原地一步」的工作，不接触 `Database`、不创建合成源：
//! - `collectRootCalls` 从 `LoweredFile` 的 HIR 节点池收集五类调用并按顶层项分组；
//! - `buildRequest` 把根调用点转换成 `Provider.Request`，并展开属性列表里的内置宏；
//! - `topItemRange` / `assembleSynthetic` 按顶层项组装合成文本并给出替换表；
//! - `mapToOrigin` 把合成缓冲区坐标映射回调用点文件坐标。
//!
//! 合成缓冲区的坐标系约定：缓冲区从顶层项完整区间（含前导文档注释与注解）的起点开始，
//! 因此缓冲区偏移 `0` 对应调用点文件中的顶层项起点。`Substitution.call_range` 使用调用点
//! 文件绝对坐标，`Substitution.product_range` 使用缓冲区坐标；两者的差并不恒定：
//! 对第 `i` 条替换，差等于第一条替换的差（即顶层项起点）加上前 `i` 次替换的长度差之和。
//! `mapToOrigin` 据此把缓冲区坐标换算回调用点文件坐标。

const std = @import("std");
const common = @import("common");
const frontend = @import("frontend");
const provider = @import("Provider.zig");

/// 单次展开的状态。
pub const ExpansionStatus = enum {
    /// 已展开，产物参与合成文本替换。
    expanded,
    /// 展开失败，合成文本保留调用点原文。
    failed,
    /// 本次展开没有产出可替换的文本（未接入提供方、提供方失败或组装失败），
    /// 合成文本保留调用点原文。
    unsupported,
};

/// 产物 token 在合成源/产物文本与调用点文件之间的区间对应。
///
/// 在 `RootProduct` 中 `product_range` 相对产物文本；写入替换表后相对合成源缓冲区。
pub const TokenOrigin = struct {
    /// 产物文本或合成源缓冲区中的 token 区间。
    product_range: common.TextRange,
    /// 调用点文件中的原始 token 区间。
    origin_range: common.TextRange,
};

/// 一次根调用在合成缓冲区中的替换记录。
pub const Substitution = struct {
    /// 调用点文件中的根调用区间。
    call_range: common.TextRange,
    /// 合成源缓冲区内该产物占据的区间。
    product_range: common.TextRange,
    /// 该次展开的状态。
    status: ExpansionStatus,
    /// 产物内保留调用点原始位置的 token 映射，`product_range` 使用合成源缓冲区坐标。
    ///
    /// 不变量：元素按 `product_range.start` 非降序排列（`assembleSynthetic` 在写入替换表前
    /// 排序）；`mapTokenOrigins` 依赖该顺序定位首末命中 token，乱序输入会被判为无法映射。
    token_origins: []const TokenOrigin = &.{},
};

/// 产物文本内一个宏调用的缓存描述（合成源缓冲区坐标）。
///
/// 缓存命中核验残留宏调用诊断时直接消费这些描述，不重新 `lower` 产物文件。
pub const ProductCall = struct {
    /// 调用在产物缓冲区中的区间。
    range: common.TextRange,
    /// 单段无括号调用时保存宏名文本（借用记录所属内存池），否则为 `null`。
    /// 仅在 `annotation_name != null` 时该调用可能被同包 `@Annotation` 类名消歧。
    annotation_name: ?[]const u8 = null,
};

/// 调用点文件中的一个位置（`mapToOrigin` 的返回类型）。
pub const OriginLocation = struct {
    /// 所在文件；恒为调用点文件。
    file: common.FileId,
    /// 调用点文件中的区间。
    range: common.TextRange,
};

/// 一个调用点文件的展开记录，按 `caller_item` 索引。
///
/// 由上层在合成源完成 `parse` 与 `lower` 之后填写：`substitutions` 来自 `Assembly`，
/// `product_file` 与 `product_items` 来自新建的合成源。
pub const ExpansionRecord = struct {
    /// 调用点文件。
    caller: common.FileId,
    /// 调用点文件中承载这些根的顶层声明项。
    caller_item: common.ItemId,
    /// 合成源文件。
    product_file: common.FileId,
    /// 替换表，按 `product_range.start` 升序。
    substitutions: []const Substitution,
    /// 产物顶层项下标，对应 `product_file` 的 `LoweredFile.lowered_items`。
    product_items: []const common.ItemId,
    /// 产物是否替换调用点项自身的声明。
    ///
    /// 产物里残留宏调用时编译器放弃替换（`HasMacroCallInNode`），调用点声明保留；
    /// 此处同样把该标志置 false，产物声明不进入包状态。
    replaces: bool = true,
    /// 宏体 `diagReport`、失败原因与「未接入提供方」的诊断，位置已在调用点坐标系。
    diagnostics: []const common.Diagnostic,
    /// `diagnostics` 前缀中来自调用点侧的条数；其后的条目为产物残留宏调用诊断。
    base_diagnostic_count: u32 = 0,
    /// 产物中是否存在单段无括号的宏调用：这类调用可能被同包 `@Annotation` 类名消歧，
    /// 其残留诊断与 `replaces` 随 `anno_names` 改变，缓存匹配时必须核验。
    annotation_sensitive: bool = false,
    /// 构建记录时同包活跃 `@Annotation` 类名集合的指纹，用于缓存命中前快速判定 `anno_names` 是否变化。
    annotation_names_fingerprint: u64 = 0,
    /// 产物内全部宏调用（仅 `insideExpandedProduct` 范围内）的缓存描述；由产物 lowering 收集，
    /// 供缓存匹配与残留诊断推导复用，避免匹配期重新 lowering 合成源。
    product_calls: []const ProductCall = &.{},
};

/// 一个宏调用点。
pub const RootCall = struct {
    /// 调用所在的顶层声明项（`LoweredFile.lowered_items` 下标）。
    caller_item: common.ItemId,
    /// 调用节点在项内 HIR 中的句柄。
    hir: common.HirId,
    /// 调用节点区间。声明、形参与枚举构造器位置覆盖被修饰的完整语法片段。
    range: common.TextRange,
    /// 宏名与调用标记，借用自 `LoweredFile`。
    call: *const common.MacroCall,
    /// 调用位置。
    position: provider.CallPosition,
};

/// 单个顶层项的宏调用集合。
pub const RootGroup = struct {
    /// 顶层声明项。
    caller_item: common.ItemId,
    /// 本项全部宏调用（含非根），按 `range.start` 升序、同起点时外层在前。
    /// 供 `buildRequest` 推导父宏调用链，并供 `buildMacroBindings` 为嵌套调用下发宏包绑定。
    calls: []const RootCall,
    /// 本项根调用：只含最外层调用，即不被同一项内其它调用的 `MacroCall.input` 区间包含的调用。
    /// 嵌套调用不单独提交：worker 先在父会话内展开它们，把产物替换进父调用输入后再求值父宏。
    roots: []const RootCall,
};

/// 收集根调用并按顶层项分组；只返回含根调用的项。
///
/// 指针内存约定：返回切片由 `alloc` 分配，调用方负责释放，其中每个元素的 `calls` 与 `roots`
/// 也各是 `alloc` 分配的独立切片，同样由调用方释放；`RootCall.call` 指向 `lowered` 内部的
/// `MacroCall`，其生命周期跟随 `lowered`。函数内的临时缓冲在返回前自行释放，出错时已构造的
/// 分组内容也一并释放。
pub fn collectRootCalls(
    alloc: std.mem.Allocator,
    lowered: *const frontend.LoweredFile,
) std.mem.Allocator.Error![]RootGroup {
    const a = alloc;
    var groups: std.ArrayListUnmanaged(RootGroup) = .empty;
    errdefer {
        for (groups.items) |group| {
            a.free(group.calls);
            a.free(group.roots);
        }
        groups.deinit(a);
    }
    var calls_buf: std.ArrayListUnmanaged(RootCall) = .empty;
    defer calls_buf.deinit(a);
    var roots_buf: std.ArrayListUnmanaged(RootCall) = .empty;
    defer roots_buf.deinit(a);
    var payload_ids: std.ArrayListUnmanaged(u32) = .empty;
    defer payload_ids.deinit(a);

    for (lowered.lowered_items) |li| {
        calls_buf.clearRetainingCapacity();
        roots_buf.clearRetainingCapacity();
        payload_ids.clearRetainingCapacity();
        try collectEnumPayloadMacroIds(a, li, &payload_ids);

        // `LoweredItem.nodes` 是项内全部 HIR 节点的扁平池，五类调用各对应一种节点视图。
        for (li.nodes) |node| {
            switch (node) {
                .item => |it| {
                    if (it.* != .macro_expand) continue;
                    const me = &it.macro_expand;
                    try calls_buf.append(a, .{
                        .caller_item = li.id,
                        .hir = me.id,
                        .range = me.range,
                        .call = &me.call,
                        .position = .decl,
                    });
                },
                .stmt => |st| {
                    if (st.* != .item or st.item != .macro_expand) continue;
                    const me = &st.item.macro_expand;
                    try calls_buf.append(a, .{
                        .caller_item = li.id,
                        .hir = me.id,
                        .range = me.range,
                        .call = &me.call,
                        .position = .decl,
                    });
                },
                .expr => |e| {
                    if (e.* != .macro_call) continue;
                    const mc = &e.macro_call;
                    try calls_buf.append(a, .{
                        .caller_item = li.id,
                        .hir = mc.id,
                        .range = mc.range,
                        .call = &mc.call,
                        .position = .expr,
                    });
                },
                .param => |p| {
                    if (p.* != .macro_call) continue;
                    const pm = &p.macro_call;
                    try calls_buf.append(a, .{
                        .caller_item = li.id,
                        .hir = pm.id,
                        .range = pm.range,
                        .call = &pm.call,
                        .position = if (containsHirIndex(payload_ids.items, pm.id)) .annotation else .param,
                    });
                },
                .variant => |v| {
                    if (v.* != .macro_call) continue;
                    const vm = &v.macro_call;
                    try calls_buf.append(a, .{
                        .caller_item = li.id,
                        .hir = vm.id,
                        .range = vm.range,
                        .call = &vm.call,
                        .position = .variant,
                    });
                },
                else => {},
            }
        }
        if (calls_buf.items.len == 0) continue;

        std.mem.sort(RootCall, calls_buf.items, {}, callOrder);
        // 根 = 不被同一项内其它调用的输入区间包含的调用。嵌套调用由 worker 在父会话内展开，
        // 产物先替换进父调用输入再求值父宏（`src/Macro/MacroEvaluation.cpp:287-350`、`:429-449`）；
        // 把嵌套调用也当根提交会让同一个宏体执行两次。
        for (calls_buf.items) |call| {
            if (isInsideOtherInput(call, calls_buf.items)) continue;
            try roots_buf.append(a, call);
        }
        if (roots_buf.items.len == 0) continue;

        const calls = try a.dupe(RootCall, calls_buf.items);
        errdefer a.free(calls);
        const roots = try a.dupe(RootCall, roots_buf.items);
        errdefer a.free(roots);
        try groups.append(a, .{
            .caller_item = li.id,
            .calls = calls,
            .roots = roots,
        });
    }
    return groups.toOwnedSlice(a);
}

/// 把宏名各段用 `.` 拼成全名（`a.b.Foo`）。
///
/// 指针内存约定：返回值由 `alloc` 分配，调用方负责释放。
pub fn macroFullName(alloc: std.mem.Allocator, call: *const common.MacroCall) std.mem.Allocator.Error![]const u8 {
    var total: usize = 0;
    for (call.path, 0..) |seg, i| {
        total += seg.text.len;
        if (i + 1 < call.path.len) total += 1;
    }
    const buf = try alloc.alloc(u8, total);
    var pos: usize = 0;
    for (call.path, 0..) |seg, i| {
        if (i > 0) {
            buf[pos] = '.';
            pos += 1;
        }
        @memcpy(buf[pos..][0..seg.text.len], seg.text);
        pos += seg.text.len;
    }
    return buf;
}

/// 编译器内置宏（`include/cangjie/Macro/MacroCall.h:22-25` 的 `BUILD_IN_MACROS`）。
///
/// 内置宏不进 provider：调用点由 `Database.expandRoot` 直接产出字面量，外层宏调用属性列表里的
/// 同名调用在 `buildRequest` 里替换成字面量词法单元。
pub const BuiltinMacro = enum {
    /// `@sourcePackage`：本文件所属包的包全名。
    source_package,
    /// `@sourceFile`：调用点文件的路径。
    source_file,
    /// `@sourceLine`：调用点 `@` 所在行号。
    source_line,
};

/// 内置宏名到取值的查找表，与编译器 `BUILD_IN_MACROS` 的成员一致。
const builtin_macro_by_name = std.StaticStringMap(BuiltinMacro).initComptime(.{
    .{ "sourcePackage", .source_package },
    .{ "sourceFile", .source_file },
    .{ "sourceLine", .source_line },
});

/// 按调用名判定内置宏；不是内置宏时返回 `null`。
///
/// 只认单段（未限定）名：编译器用 `MacroCall::GetFullName()` 与 `BUILD_IN_MACROS` 比较，
/// `a.b.sourceLine` 这种限定名不算内置宏。
pub fn builtinMacro(path: []const common.Name) ?BuiltinMacro {
    if (path.len != 1) return null;
    return builtin_macro_by_name.get(path[0].text);
}

/// 内置宏在展开期的取值，由调用点一侧计算后传入 `buildRequest`。
pub const BuiltinValues = struct {
    /// 调用点文件所属包的全名（`org::a.b.c`）。
    package: []const u8,
    /// 调用点文件的路径；合成源取最外层调用点的路径，没有路径时为空串。
    file: []const u8,
    /// 根调用 `@` 的行号，从 1 起。
    line: u32,
};

/// `buildRequest` 的错误集。
pub const BuildError = std.mem.Allocator.Error || error{
    /// `MacroCall.path` 为空，无法取得宏名。
    EmptyMacroPath,
    /// 偏移超出文件文本，无法换算行列。
    InvalidPosition,
};

/// 请求构造只读上下文（调用点文件一侧）。
pub const RequestContext = struct {
    /// 调用点文件文本。
    text: []const u8,
    /// 该文件保留的词法单元序列（`FileQueryState.tokens`）。
    tokens: []const common.Token,
    /// 该文件的行列索引，用于换算词法单元起点的行列。
    line_index: *common.LineIndex,
    /// `line_index` 自身的分配器（`Source` 中为 `db.gpa`）；行列索引内部的扫描缓冲由它分配。
    index_alloc: std.mem.Allocator,
    /// 该文件的语法树，用于判定调用作用域。
    tree: common.SyntaxTree,
    /// 该文件句柄。
    file: common.FileId,
    /// 词法特性表，用于补词法分析字符串插值内的宏调用区间。
    lexer_features: common.features.PartTable = common.features.default_lexer_table,
};

/// 把根调用点转换成提供方请求。
///
/// `macro_package` 是该宏定义所属包的全名（`org::a.b.c`），由调用点的名字解析给出。
/// `calls` 传同一顶层项的 `RootGroup.calls`，用于推导父宏调用全名链；`bindings` 是同一
/// 顶层项的宏名绑定表，原样随请求下发，供 worker 解析嵌套调用的宏包。`builtin` 是内置宏
/// 的取值，用于展开属性列表里的 `@sourcePackage()`/`@sourceFile()`/`@sourceLine()`。
///
/// 指针内存约定：返回的 `Request` 内部切片（宏名、父链、词法单元数组）由 `alloc` 分配，长度与
/// 分配长度一致，调用方负责 `alloc.free`；`package` 借用调用方传入的 `macro_package`，`bindings`
/// 借用传入的切片，`builtin.package` 与 `builtin.file` 借用调用方传入的切片。
pub fn buildRequest(
    alloc: std.mem.Allocator,
    ctx: RequestContext,
    macro_package: []const u8,
    root: RootCall,
    calls: []const RootCall,
    bindings: []const provider.MacroBinding,
    builtin: BuiltinValues,
) BuildError!provider.Request {
    if (root.call.path.len == 0) return error.EmptyMacroPath;
    const file = ctx.file;

    var parents: std.ArrayListUnmanaged([]const u8) = .empty;
    errdefer parents.deinit(alloc);
    for (calls) |other| {
        if (other.caller_item == root.caller_item and other.hir == root.hir) continue;
        if (other.range.start == root.range.start and other.range.end == root.range.end) continue;
        if (other.range.start > root.range.start or root.range.end > other.range.end) continue;
        try parents.append(alloc, try macroFullName(alloc, other.call));
    }
    const parent_slice = try parents.toOwnedSlice(alloc);
    errdefer alloc.free(parent_slice);

    return .{
        .file_id = file.index,
        .source_package = builtin.package,
        .source_file = builtin.file,
        .root = .{
            .name = try macroFullName(alloc, root.call),
            .package = macro_package,
            .range = root.range,
            .ident_range = root.call.path[root.call.path.len - 1].range,
            .has_bang = root.call.has_bang,
            .has_paren_input = root.call.has_parenthesis,
            .has_attr = root.call.attributes != null,
            .attr_tokens = try expandBuiltinAttrs(alloc, try wireTokens(alloc, ctx, root.call.attributes, true, true), builtin),
            .input_tokens = try wireTokens(alloc, ctx, root.call.input, false, root.call.has_parenthesis),
            .parents = parent_slice,
            .position = root.position,
            // 带括号的宏调用不按语法位置推导作用域：编译器在 `GetMacroScopeKind` 里对
            // `invocation.hasParenthesis` 直接返回 `UNKNOWN_SCOPE`，避免产物按成员规则解析
            // 产生编译器没有的作用域与修饰符诊断（`src/Macro/MacroEvaluation.cpp:87-90`）。
            .scope = if (root.call.has_parenthesis) .unknown else resolveCallScope(ctx.tree, root.range.start),
            .begin = try wirePosition(ctx, root.range.start),
            .end = try wirePosition(ctx, root.range.end),
            .symbol_name = root.call.path[root.call.path.len - 1].text,
            .adaptive_product = isAdaptiveProductCall(ctx.tree, root.range.start),
        },
        .bindings = bindings,
    };
}

/// 调用点文件偏移对应的 1 基行列，用于请求里的起止位置。
fn wirePosition(ctx: RequestContext, offset: u32) BuildError!provider.Position {
    const pos = try ctx.line_index.positionOf(ctx.index_alloc, ctx.text, offset);
    return .{ .line = @intCast(pos.line + 1), .column = @intCast(pos.column + 1) };
}

/// 判定 `offset` 所在的最内层声明作用域。
///
/// 从绿树根节点逐层下降到覆盖 `offset` 的子节点，取路径上最内层的受支持节点：
/// `class_body`/`struct_body`/`interface_body`/`extend_body`/`enum_body` 直接给出同名作用域，
/// `prop_decl` 与属性访问器给出 `prop_member`，`primary_ctor_decl` 给出 `primary_ctor`，
/// 可调用声明的语句块给出 `func_body`；路径上没有受支持节点时为 `top_level`。
/// 判定偏移处的宏调用产物是否按声明/表达式自适应解析。
///
/// 编译器 `ParseExprOrDecl` 对块内语句位置的宏调用创建 `MacroExpandExpr` 并把
/// `invocation.scope` 保留为 `ScopeKind`（`ParseNodes` 因此按首个 token 选择声明或表达式），
/// 项目解析器把无括号语句宏记作 `macro_expand_decl`，同样落在语句块 `stmt_list` 下；
/// 位于初始化器、实参等值位置或顶层/成员声明位置的宏调用保持严格类别。
fn isAdaptiveProductCall(tree: common.SyntaxTree, offset: u32) bool {
    if (offset > tree.textLen()) return false;
    var node = tree.tree.root;
    var node_start: u32 = 0;
    while (true) {
        const children = node.children();
        var cur = node_start;
        var next: ?*const common.GreenNode = null;
        var next_start: u32 = 0;
        for (children, 0..) |child, i| {
            const child_end = cur + child.text_len;
            const is_last = i + 1 == children.len;
            if ((offset >= cur and offset < child_end) or (is_last and offset == child_end)) {
                next = child;
                next_start = cur;
                break;
            }
            cur = child_end;
        }
        const child = next orelse return false;
        if (child.kind == .macro_expand_expr) return node.kind == .expression_statement;
        if (child.kind == .macro_expand_decl) return node.kind == .stmt_list;
        node = child;
        node_start = next_start;
    }
}

pub fn resolveCallScope(tree: common.SyntaxTree, offset: u32) provider.CallScope {
    if (offset > tree.textLen()) return .unknown;

    var scope: provider.CallScope = .top_level;
    var node = tree.tree.root;
    var node_start: u32 = 0;
    while (true) {
        const children = node.children();
        var cur = node_start;
        var next: ?*const common.GreenNode = null;
        var next_start: u32 = 0;
        for (children, 0..) |child, i| {
            const child_end = cur + child.text_len;
            const is_last = i + 1 == children.len;
            if ((offset >= cur and offset < child_end) or (is_last and offset == child_end)) {
                next = child;
                next_start = cur;
                break;
            }
            cur = child_end;
        }
        const child = next orelse return scope;
        if (scopeOfNode(child.kind, node.kind)) |found| scope = found;
        node = child;
        node_start = next_start;
    }
}

/// 顶层项在调用点文件中的完整区间（含前导文档注释与注解）。
///
/// `decl_range` 是该顶层项的 HIR 区间（已剥离前导 trivia），函数在绿树根的声明子节点中定位
/// 覆盖它的节点并返回节点的完整区间；未找到时返回 `null`。
pub fn topItemRange(tree: common.SyntaxTree, decl_range: common.TextRange) ?common.TextRange {
    var offset: u32 = 0;
    for (tree.tree.root.children()) |child| {
        const start = offset;
        const end = start + child.text_len;
        offset = end;
        if (!isTopLevelDeclKind(child.kind)) continue;
        if (decl_range.start < start or decl_range.end > end) continue;
        return .{ .start = start, .end = end };
    }
    return null;
}

/// 单个根调用的展开产物，供 `assembleSynthetic` 组装合成文本。
pub const RootProduct = struct {
    /// 根调用。
    root: RootCall,
    /// 提供方返回的产物文本。
    product_text: []const u8,
    /// 展开状态；非 `expanded` 的根不参与替换，合成文本保留原文。
    status: ExpansionStatus,
    /// 产物内 token 的原始位置映射，`product_range` 相对 `product_text`。
    token_origins: []const TokenOrigin = &.{},
};

/// 一个顶层项的合成文本。
pub const Assembly = struct {
    /// 顶层声明项。
    caller_item: common.ItemId,
    /// 顶层项在调用点文件中的完整区间，也是合成缓冲区的覆盖范围。
    item_range: common.TextRange,
    /// 合成源文本。
    text: []const u8,
    /// 替换表，按 `product_range.start` 升序。
    substitutions: []const Substitution,
};

/// `assembleSynthetic` 的错误集。
pub const AssembleError = std.mem.Allocator.Error || error{
    /// `item_range` 越出调用点文件文本。
    ItemRangeOutOfBounds,
    /// 根调用区间反向、越出 `item_range`，或与已替换区间重叠。
    CallRangeOutOfBounds,
};

/// 按顶层项组装合成文本。
///
/// 只替换根调用。`collectRootCalls` 已排除落在其它调用输入区间内的嵌套调用，它们的展开由 worker
/// 在父会话内完成（子宏产物先替换进父调用输入，再求值父宏，`src/Macro/MacroEvaluation.cpp:287-350`），
/// 因此外层产物已经覆盖内层调用所在的整段文本；根集合因此互不包含，出现重叠区间按
/// `error.CallRangeOutOfBounds` 拒绝。
///
/// 指针内存约定：返回的 `text` 与 `substitutions` 由 `alloc` 经 `toOwnedSlice` 分配，长度与
/// 分配长度一致，调用方负责 `alloc.free`；非空的 `substitutions[i].token_origins` 各自由
/// `alloc.alloc` 分配，调用方需逐个 `alloc.free`；`product_text` 仅作只读借用。
pub fn assembleSynthetic(
    alloc: std.mem.Allocator,
    caller_text: []const u8,
    caller_item: common.ItemId,
    item_range: common.TextRange,
    products: []const RootProduct,
) AssembleError!Assembly {
    if (item_range.start > item_range.end or item_range.end > caller_text.len) return error.ItemRangeOutOfBounds;

    var replaced: std.ArrayListUnmanaged(RootProduct) = .empty;
    defer replaced.deinit(alloc);
    for (products) |product| {
        if (product.status != .expanded) continue;
        try replaced.append(alloc, product);
    }
    std.mem.sort(RootProduct, replaced.items, {}, productOrder);

    var text_buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer text_buf.deinit(alloc);
    var substitutions: std.ArrayListUnmanaged(Substitution) = .empty;
    // 失败路径必须释放已加入替换表的内层 `token_origins`：`ArrayListUnmanaged.deinit` 只释放
    // 外层数组，与函数约定「调用方逐个 `alloc.free`」保持一致。
    errdefer {
        for (substitutions.items) |sub| {
            if (sub.token_origins.len != 0) alloc.free(sub.token_origins);
        }
        substitutions.deinit(alloc);
    }
    var cursor: u32 = item_range.start;
    for (replaced.items) |product| {
        const call_range = product.root.range;
        if (call_range.start > call_range.end) return error.CallRangeOutOfBounds;
        if (call_range.start < item_range.start or call_range.start > item_range.end) return error.CallRangeOutOfBounds;
        if (call_range.end > item_range.end) return error.CallRangeOutOfBounds;
        if (call_range.start < cursor) return error.CallRangeOutOfBounds;

        try text_buf.appendSlice(alloc, caller_text[cursor..call_range.start]);
        const product_start: u32 = @intCast(text_buf.items.len);
        try text_buf.appendSlice(alloc, product.product_text);
        if (product.token_origins.len != 0) {
            const origins = try alloc.alloc(TokenOrigin, product.token_origins.len);
            // `origins` 尚未加入替换表时失败（含 `append` 的 `OutOfMemory`）由这里回收，
            // 加入成功后改由外层 `errdefer` 统一释放。
            errdefer alloc.free(origins);
            for (product.token_origins, 0..) |origin, index| {
                origins[index] = .{
                    .product_range = .{
                        .start = origin.product_range.start + product_start,
                        .end = origin.product_range.end + product_start,
                    },
                    .origin_range = origin.origin_range,
                };
            }
            // 调用方与 provider 提供的 token 位置不保证有序；写入替换表前按产物起点排序，
            // 建立 `Substitution.token_origins` 的升序不变量。
            std.mem.sort(TokenOrigin, origins, {}, tokenOriginOrder);
            try substitutions.append(alloc, .{
                .call_range = call_range,
                .product_range = .{ .start = product_start, .end = @intCast(text_buf.items.len) },
                .status = .expanded,
                .token_origins = origins,
            });
        } else {
            try substitutions.append(alloc, .{
                .call_range = call_range,
                .product_range = .{ .start = product_start, .end = @intCast(text_buf.items.len) },
                .status = .expanded,
                .token_origins = &.{},
            });
        }
        cursor = call_range.end;
    }
    try text_buf.appendSlice(alloc, caller_text[cursor..item_range.end]);

    const text = try text_buf.toOwnedSlice(alloc);
    errdefer alloc.free(text);
    const substitution_items = try substitutions.toOwnedSlice(alloc);
    return .{
        .caller_item = caller_item,
        .item_range = item_range,
        .text = text,
        .substitutions = substitution_items,
    };
}

/// 判定区间是否完整落在某个已完成替换的产物区间内。
///
/// 替换表的 `product_range` 使用合成源（缓冲区）坐标，`range` 必须是对应合成源文件的坐标；
/// `call_range` 是调用点绝对坐标，不能与 `range` 直接比较。
///
/// 指针内存约定：`substitutions` 仅作只读借用。
pub fn insideExpandedProduct(substitutions: []const Substitution, range: common.TextRange) bool {
    for (substitutions) |sub| {
        if (sub.status != .expanded) continue;
        if (range.start >= sub.product_range.start and range.end <= sub.product_range.end) return true;
    }
    return false;
}

/// 把合成源缓冲区中的区间映射回调用点文件。
///
/// 落在某个产物区间内的区间优先按该替换的 `token_origins` 经 `mapTokenOrigins` 精确映射，
/// 没有可用 token 映射时退回该根的 `call_range`；完全包住某条替换表项的区间按两端长度差平移。
/// 其余区间按它前面各次替换造成的长度差平移（第 `i` 条替换的差等于第一条替换的差加上前 `i` 次
/// 替换的长度差之和）。`substitutions` 必须按 `product_range.start` 非降序；缓冲区与调用点文件的
/// 坐标基准由第一条替换记录推出（`call_range.start - product_range.start`，即顶层项起点），
/// 空替换表时按基准 `0` 恒等映射。替换表本身倒置或乱序、区间反向、与产物区间部分重叠，
/// 或端点落在产物内部且不在任何产物区间内时返回 `null`。
pub fn mapToOrigin(
    synthetic_range: common.TextRange,
    substitutions: []const Substitution,
    caller_file: common.FileId,
) ?OriginLocation {
    return mapToOriginInternal(synthetic_range, substitutions, caller_file, null, false);
}

/// 严格映射：产物内区间必须由产物 token 精确映射，无法映射时返回 `null`。
///
/// `synthetic_text` 用于验证多个映射 token 之间的间隙仅包含空白；为 `null` 时不校验间隙。
pub fn mapToOriginExact(
    synthetic_range: common.TextRange,
    substitutions: []const Substitution,
    caller_file: common.FileId,
    synthetic_text: ?[]const u8,
) ?OriginLocation {
    return mapToOriginInternal(synthetic_range, substitutions, caller_file, synthetic_text, true);
}

/// 实现普通与严格两种产物区间映射。
fn mapToOriginInternal(
    synthetic_range: common.TextRange,
    substitutions: []const Substitution,
    caller_file: common.FileId,
    synthetic_text: ?[]const u8,
    require_token_origins: bool,
) ?OriginLocation {
    if (synthetic_range.end < synthetic_range.start) return null;
    if (!substitutionsValid(substitutions)) return null;
    if (substitutions.len == 0) return .{ .file = caller_file, .range = synthetic_range };

    const first = substitutions[0];
    const base: i64 = @as(i64, first.call_range.start) - @as(i64, first.product_range.start);

    for (substitutions) |sub| {
        if (sub.product_range.start == sub.product_range.end) continue;
        const disjoint = synthetic_range.end <= sub.product_range.start or synthetic_range.start >= sub.product_range.end;
        if (disjoint) continue;
        if (synthetic_range.start >= sub.product_range.start and synthetic_range.end <= sub.product_range.end) {
            if (mapTokenOrigins(synthetic_range, sub.token_origins, synthetic_text)) |mapped| {
                return .{ .file = caller_file, .range = mapped };
            }
            if (require_token_origins) return null;
            return .{ .file = caller_file, .range = sub.call_range };
        }
        if (!(synthetic_range.start < sub.product_range.start and synthetic_range.end > sub.product_range.end)) {
            return null;
        }
    }

    const start = translateOffset(synthetic_range.start, substitutions, base) orelse return null;
    const end = translateOffset(synthetic_range.end, substitutions, base) orelse return null;
    if (start < 0 or end < start) return null;
    return .{ .file = caller_file, .range = .{
        .start = std.math.cast(u32, start) orelse return null,
        .end = std.math.cast(u32, end) orelse return null,
    } };
}

/// 判断产物文本区间是否仅由空白组成。
fn gapIsWhitespace(text: []const u8, start: u32, end: u32) bool {
    if (start > end or end > text.len) return false;
    for (text[start..end]) |byte| {
        if (byte != ' ' and byte != '\t' and byte != '\r' and byte != '\n') return false;
    }
    return true;
}

/// 按产物 token 的原始区间映射产物内区间；区间没有命中任何 token 时返回 `null`。
///
/// 区间端点必须被首个与末个命中 token 覆盖，多个映射 token 之间出现非空白间隙（宏生成且无原始
/// 位置的 token）时返回 `null`；零长度区间只映射到单个 token 边界，避免跨越调用点无关源码。
fn mapTokenOrigins(
    range: common.TextRange,
    origins: []const TokenOrigin,
    synthetic_text: ?[]const u8,
) ?common.TextRange {
    if (origins.len == 0) return null;
    var previous_start: u32 = 0;
    for (origins, 0..) |origin, index| {
        if (origin.product_range.start > origin.product_range.end or
            origin.origin_range.start > origin.origin_range.end) return null;
        // 不变量：`token_origins` 按 `product_range.start` 非降序；乱序时首末命中 token
        // 无法唯一确定，直接判为不可精确映射而非退化为错误区间。
        if (index != 0 and origin.product_range.start < previous_start) return null;
        previous_start = origin.product_range.start;
    }
    if (range.start == range.end) {
        var chosen: ?TokenOrigin = null;
        for (origins) |origin| {
            if (!(origin.product_range.start <= range.start and range.start <= origin.product_range.end)) continue;
            if (chosen == null) chosen = origin;
            if (origin.product_range.end == range.start) {
                chosen = origin;
                break;
            }
        }
        const token = chosen orelse return null;
        const mapped = mapOffsetWithinToken(token, range.start) orelse return null;
        return .{ .start = mapped, .end = mapped };
    }
    var first: ?usize = null;
    var last: ?usize = null;
    for (origins, 0..) |origin, index| {
        if (range.end > origin.product_range.start and range.start < origin.product_range.end) {
            if (first == null) first = index;
            last = index;
        }
    }
    const first_index = first orelse return null;
    const last_index = last orelse return null;
    if (range.start < origins[first_index].product_range.start) return null;
    if (range.end > origins[last_index].product_range.end) return null;
    var previous: ?TokenOrigin = null;
    for (origins[first_index .. last_index + 1]) |origin| {
        if (previous) |prev| {
            if (origin.product_range.start > prev.product_range.end) {
                if (synthetic_text) |text| {
                    if (!gapIsWhitespace(text, prev.product_range.end, origin.product_range.start)) return null;
                }
            }
        }
        previous = origin;
    }
    const start_token = origins[first_index];
    const end_token = origins[last_index];
    const mapped_start = mapOffsetWithinToken(start_token, range.start) orelse return null;
    const mapped_end = mapOffsetWithinToken(end_token, range.end) orelse return null;
    if (mapped_start > mapped_end) return null;
    return .{ .start = mapped_start, .end = mapped_end };
}

/// 把产物 token 内的偏移换算到原始 token 内。
///
/// token 文本长度一致时按偏移精确换算；长度不一致时仅允许映射 token 两端边界。
fn mapOffsetWithinToken(token: TokenOrigin, offset: u32) ?u32 {
    if (offset <= token.product_range.start) return token.origin_range.start;
    if (offset >= token.product_range.end) return token.origin_range.end;
    const product_len = token.product_range.end - token.product_range.start;
    const origin_len = token.origin_range.end - token.origin_range.start;
    if (product_len != origin_len) return null;
    return token.origin_range.start + (offset - token.product_range.start);
}

/// 按 `product_range.start` 非降序、同起点时按终点升序比较两个产物 token 区间。
///
/// 供 `assembleSynthetic` 与 `convertProductTokenOrigins` 排序产物 token 映射，建立
/// `Substitution.token_origins` 的升序不变量。入参为值结构，不涉及所有权。
pub fn tokenOriginOrder(_: void, a: TokenOrigin, b: TokenOrigin) bool {
    if (a.product_range.start != b.product_range.start) return a.product_range.start < b.product_range.start;
    return a.product_range.end < b.product_range.end;
}

/// 校验替换表：区间不能倒置，`product_range.start` 必须非降序；不拒绝替换区间重叠。
/// 同时校验每个 `token_origins` 的两端区间合法且 `product_range.start` 非降序，
/// 避免外部或手写替换表把乱序 token 映射带入 `mapTokenOrigins`。
///
/// 生产路径的替换表由 `assembleSynthetic` 排序构造，这里拒绝外部输入可能引入的
/// 倒置或乱序项，避免下游的 `u32` 减法与偏移换算溢出或退化映射。
fn substitutionsValid(substitutions: []const Substitution) bool {
    var previous_product_start: u32 = 0;
    for (substitutions, 0..) |sub, index| {
        if (sub.call_range.start > sub.call_range.end) return false;
        if (sub.product_range.start > sub.product_range.end) return false;
        if (index != 0 and sub.product_range.start < previous_product_start) return false;
        previous_product_start = sub.product_range.start;
        var previous_origin_start: u32 = 0;
        for (sub.token_origins, 0..) |origin, origin_index| {
            if (origin.product_range.start > origin.product_range.end) return false;
            if (origin.origin_range.start > origin.origin_range.end) return false;
            if (origin_index != 0 and origin.product_range.start < previous_origin_start) return false;
            previous_origin_start = origin.product_range.start;
        }
    }
    return true;
}

/// 把单个缓冲区偏移换算成调用点文件偏移；落在产物内部（不可表示）时返回 `null`。
fn translateOffset(offset: u32, substitutions: []const Substitution, base: i64) ?i64 {
    var mapped: i64 = @as(i64, offset) + base;
    for (substitutions) |sub| {
        if (offset <= sub.product_range.start) break;
        if (offset < sub.product_range.end) return null;
        const product_len = @as(i64, sub.product_range.end - sub.product_range.start);
        const call_len = @as(i64, sub.call_range.end - sub.call_range.start);
        mapped -= product_len - call_len;
    }
    return mapped;
}

/// 区间起点升序、同起点时外层（终点大者）在前。
fn callOrder(_: void, a: RootCall, b: RootCall) bool {
    if (a.range.start != b.range.start) return a.range.start < b.range.start;
    return a.range.end > b.range.end;
}

/// 产物组装顺序：区间起点升序、同起点时外层在前。
fn productOrder(_: void, a: RootProduct, b: RootProduct) bool {
    return callOrder({}, a.root, b.root);
}

/// 判定调用的区间是否落在同一项的其它调用的 `MacroCall.input` 之内。
/// 判定 `call` 是否落在同组其它调用的输入区间内。
pub fn isInsideOtherInput(call: RootCall, calls: []const RootCall) bool {
    for (calls) |other| {
        if (other.caller_item == call.caller_item and other.hir == call.hir) continue;
        const input = other.call.input orelse continue;
        if (call.range.start >= input.start and call.range.end <= input.end) return true;
    }
    return false;
}

/// 收集枚举构造器载荷位置的宏调用 HIR 下标（含链式嵌套的参数宏）。
fn collectEnumPayloadMacroIds(
    alloc: std.mem.Allocator,
    li: frontend.LoweredItem,
    out: *std.ArrayListUnmanaged(u32),
) std.mem.Allocator.Error!void {
    for (li.nodes) |node| {
        const variant = switch (node) {
            .variant => |v| v,
            else => continue,
        };
        if (variant.* != .constructor) continue;
        for (variant.constructor.payload) |elem| {
            if (elem != .macro_call) continue;
            try out.append(alloc, elem.macro_call.id.index());
            var chained = elem.macro_call.param;
            while (chained) |param| {
                if (param.* != .macro_call) break;
                try out.append(alloc, param.macro_call.id.index());
                chained = param.macro_call.param;
            }
        }
    }
}

/// 判定项内 HIR 下标是否已在列表中。
fn containsHirIndex(list: []const u32, id: common.HirId) bool {
    for (list) |idx| {
        if (idx == id.index()) return true;
    }
    return false;
}

/// 把一段源码区间内的词法单元转换为自带文本的线上表示，并去掉首尾括号。
fn wireTokens(
    alloc: std.mem.Allocator,
    ctx: RequestContext,
    range: ?common.TextRange,
    is_attr: bool,
    strip_delimiters: bool,
) BuildError![]const provider.WireToken {
    const r = range orelse return &.{};
    const text = ctx.text;
    const tokens = ctx.tokens;
    if (r.start > r.end or r.end > text.len) return error.InvalidPosition;
    if (tokens.len == 0) return wireTokensFromSlice(alloc, ctx, r, is_attr, strip_delimiters);

    var lo = lowerBoundToken(tokens, r.start);
    var hi = lo;
    while (hi < tokens.len and tokens[hi].span.end <= r.end) : (hi += 1) {}
    if (lo == hi) {
        // 字符串插值里的宏调用位于外层字符串字面量词法单元内部，文件词法单元表里没有
        // 对应 token；对调用区间切片重新词法分析后再走同一转换。
        return wireTokensFromSlice(alloc, ctx, r, is_attr, strip_delimiters);
    }
    if (strip_delimiters) {
        if (lo < hi and isOpenBracket(tokens[lo].tag)) lo += 1;
        if (hi > lo and isCloseBracket(tokens[hi - 1].tag)) hi -= 1;
    }

    // 字面量必须送正文：仓颉侧 `tokenToString` 会补回定界符，送原文会得到双重引号。
    // 同时对应编译器 `ParseMacroCallEscapeTokens`：属性里的 `\[`/`\]` 与输入里的 `\(`/`\)`
    // 丢掉反斜杠保留括号；`\@`/`\@!` 保留反斜杠与 `@` 交给 `PreprocessTokens` 处理。
    var out: std.ArrayListUnmanaged(provider.WireToken) = .empty;
    var i = lo;
    while (i < hi) : (i += 1) {
        const tok = tokens[i];
        const value = common.token.value(text, tok);
        if (tok.tag == .illegal and std.mem.eql(u8, value.text, "\\") and i + 1 < hi) {
            const next = tokens[i + 1];
            const adjacent = tok.span.end == next.span.start;
            const bracket_escape = if (is_attr)
                (next.tag == .l_square or next.tag == .r_square)
            else
                (next.tag == .l_paren or next.tag == .r_paren);
            if (adjacent and bracket_escape) continue;
        }
        // 全链路统一 1 基：行列器返回 0 基，这里加 1；`macro-rt` 只在 token 没有位置时
        // 才用片段自身坐标补位，不会重复加。
        const pos = try ctx.line_index.positionOf(ctx.index_alloc, text, tok.span.start);
        try out.append(alloc, .{
            .tag = tok.tag,
            .value = value.text,
            .file_id = ctx.file.index,
            .line = @intCast(pos.line + 1),
            .column = @intCast(pos.column + 1),
            .is_single_quote = value.is_single_quote,
            .delimiter_num = value.delimiter_num,
        });
    }
    return out.toOwnedSlice(alloc);
}

/// 对调用区间文本重新词法分析并转换为线上词法单元。
///
/// 用于文件词法单元表不覆盖的区间（典型是字符串插值 `${@M(...)}` 内部）。token 区间
/// 平移回调用点文件的绝对偏移，行列换算与词法单元值提取因此与常规路径一致。
/// 返回切片由 `alloc` 分配，调用方负责释放。
fn wireTokensFromSlice(
    alloc: std.mem.Allocator,
    ctx: RequestContext,
    r: common.TextRange,
    is_attr: bool,
    strip_delimiters: bool,
) BuildError![]const provider.WireToken {
    const text = ctx.text;
    if (r.start >= r.end or r.end > text.len) return &.{};
    const slice = text[r.start..r.end];
    var lex = frontend.lexer.Lexer.newWithTable(slice, ctx.lexer_features) catch return error.InvalidPosition;
    var local_tokens: std.ArrayListUnmanaged(common.Token) = .empty;
    defer local_tokens.deinit(alloc);
    while (true) {
        const tok = lex.gen() catch return error.InvalidPosition;
        if (tok.tag == .end) break;
        local_tokens.append(alloc, .{
            .tag = tok.tag,
            .span = .{ .start = r.start + tok.span.start, .end = r.start + tok.span.end },
        }) catch return error.OutOfMemory;
    }
    var lo: usize = 0;
    var hi = local_tokens.items.len;
    if (strip_delimiters) {
        if (lo < hi and isOpenBracket(local_tokens.items[lo].tag)) lo += 1;
        if (hi > lo and isCloseBracket(local_tokens.items[hi - 1].tag)) hi -= 1;
    }
    var out: std.ArrayListUnmanaged(provider.WireToken) = .empty;
    var i = lo;
    while (i < hi) : (i += 1) {
        const tok = local_tokens.items[i];
        const value = common.token.value(text, tok);
        if (tok.tag == .illegal and std.mem.eql(u8, value.text, "\\") and i + 1 < hi) {
            const next = local_tokens.items[i + 1];
            const adjacent = tok.span.end == next.span.start;
            const bracket_escape = if (is_attr)
                (next.tag == .l_square or next.tag == .r_square)
            else
                (next.tag == .l_paren or next.tag == .r_paren);
            if (adjacent and bracket_escape) continue;
        }
        const pos = try ctx.line_index.positionOf(ctx.index_alloc, text, tok.span.start);
        try out.append(alloc, .{
            .tag = tok.tag,
            .value = value.text,
            .file_id = ctx.file.index,
            .line = @intCast(pos.line + 1),
            .column = @intCast(pos.column + 1),
            .is_single_quote = value.is_single_quote,
            .delimiter_num = value.delimiter_num,
        });
    }
    return out.toOwnedSlice(alloc);
}

/// 把属性词法单元里的内置宏调用替换成字面量词法单元。
///
/// 对应编译器 `ExpandBuildInMacro`（`src/Macro/MacroEvaluation.cpp:456-490`）：`@`、内置宏名、
/// `(`、`)` 四个词法单元整体换成单个字面量，`sourcePackage`/`sourceFile` 产出字符串字面量，
/// `sourceLine` 产出整数字面量。
///
/// 替换后的词法单元取被替换的 `@` 的位置与 `file_id`。带参数（括号内不空）或其它形式一律不替换。
///
/// 指针内存约定：返回的新数组由 `alloc` 经 `toOwnedSlice` 分配，长度与分配长度一致；
/// 未发生替换时原样返回 `tokens`（借用）。
pub fn expandBuiltinAttrs(
    alloc: std.mem.Allocator,
    tokens: []const provider.WireToken,
    builtin: BuiltinValues,
) std.mem.Allocator.Error![]const provider.WireToken {
    var out: std.ArrayListUnmanaged(provider.WireToken) = .empty;
    var i: usize = 0;
    while (i < tokens.len) {
        const found = builtinAttrAt(tokens, i) orelse {
            try out.append(alloc, tokens[i]);
            i += 1;
            continue;
        };
        const at = tokens[i];
        try out.append(alloc, .{
            .tag = switch (found.macro) {
                .source_package, .source_file => .string_literal,
                .source_line => .integer_literal,
            },
            .value = switch (found.macro) {
                .source_package => builtin.package,
                .source_file => builtin.file,
                .source_line => try std.fmt.allocPrint(alloc, "{d}", .{builtin.line}),
            },
            .file_id = at.file_id,
            .line = at.line,
            .column = at.column,
            .is_single_quote = false,
        });
        i = found.end;
    }
    if (out.items.len == tokens.len) {
        // 没有替换：返回借用切片，丢弃拷贝缓冲。
        out.deinit(alloc);
        return tokens;
    }
    return out.toOwnedSlice(alloc);
}

/// `tokens[start..]` 处的内置宏调用形态。
const BuiltinAttr = struct {
    /// 命中的内置宏。
    macro: BuiltinMacro,
    /// 被替换词法单元区间的结束下标（不含）。
    end: usize,
};

/// 识别 `tokens[start..]` 处的 `@sourceXxx()`；不是内置宏调用时返回 `null`。
///
/// 只接受无参数的四个词法单元形式（`@`、标识符、`(`、`)`），带参数时原样保留。
fn builtinAttrAt(tokens: []const provider.WireToken, start: usize) ?BuiltinAttr {
    if (start + 3 >= tokens.len) return null;
    if (tokens[start].tag != .at) return null;
    if (tokens[start + 1].tag != .identifier) return null;
    if (tokens[start + 2].tag != .l_paren) return null;
    if (tokens[start + 3].tag != .r_paren) return null;
    const macro = builtin_macro_by_name.get(tokens[start + 1].value) orelse return null;
    return .{ .macro = macro, .end = start + 4 };
}

/// 判定 `range` 内是否有实参词法单元：括号、注释与换行不算。
///
/// 对应编译器对内置宏的 `!args.empty()` 判定：`@sourceLine()` 的括号里不是空的，但没有任何
/// 实参 token，因此不报「内置宏不支持参数」。
pub fn hasArgumentTokens(tokens: []const common.Token, range: ?common.TextRange) bool {
    const r = range orelse return false;
    var i = lowerBoundToken(tokens, r.start);
    while (i < tokens.len and tokens[i].span.end <= r.end) : (i += 1) {
        switch (tokens[i].tag) {
            .l_paren, .r_paren, .comment, .nl => continue,
            else => return true,
        }
    }
    return false;
}

/// 首个起点不早于 `offset` 的词法单元下标。
fn lowerBoundToken(tokens: []const common.Token, offset: u32) usize {
    var lo: usize = 0;
    var hi: usize = tokens.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (tokens[mid].span.start < offset) lo = mid + 1 else hi = mid;
    }
    return lo;
}

/// 判定标签是否为左括号。
fn isOpenBracket(tag: common.TokenTag) bool {
    return switch (tag) {
        .l_square, .l_paren => true,
        else => false,
    };
}

/// 判定标签是否为右括号。
fn isCloseBracket(tag: common.TokenTag) bool {
    return switch (tag) {
        .r_square, .r_paren => true,
        else => false,
    };
}

/// 语法标签给出的作用域；不是作用域载体时返回 `null`。
fn scopeOfNode(kind: common.SyntaxKind, parent: common.SyntaxKind) ?provider.CallScope {
    return switch (kind) {
        .class_body => .class_body,
        .struct_body => .struct_body,
        .interface_body => .interface_body,
        .extend_body => .extend_body,
        .enum_body => .enum_body,
        .prop_decl, .prop_getter, .prop_setter => .prop_member,
        .primary_ctor_decl => .primary_ctor,
        .block => switch (parent) {
            .func_decl, .main_decl, .init_decl, .finalizer_decl, .primary_ctor_decl, .macro_decl, .prop_getter, .prop_setter => .func_body,
            else => null,
        },
        else => null,
    };
}

/// 判定语法标签是否为可出现在文件顶层的声明节点。
fn isTopLevelDeclKind(kind: common.SyntaxKind) bool {
    return switch (kind) {
        .func_decl,
        .main_decl,
        .class_decl,
        .struct_decl,
        .enum_decl,
        .interface_decl,
        .extend_decl,
        .prop_decl,
        .type_alias_decl,
        .var_decl,
        .init_decl,
        .finalizer_decl,
        .primary_ctor_decl,
        .macro_decl,
        .foreign_decl,
        .macro_expand_decl,
        => true,
        else => false,
    };
}

// =============================================================================
// 单元测试
// =============================================================================

const testing = std.testing;

/// 测试用调用点文件句柄。
const test_file_id: common.FileId = .{ .index = 3, .generation = 1 };

/// 测试用内置宏取值：包全名、调用点路径与 `@` 的行号。
const test_builtin_values: BuiltinValues = .{ .package = "demo::macro_pkg", .file = "/w/a.cj", .line = 7 };

/// 测试用调用点文件：词法单元、语法树与 lowering 产物。
const TestFile = struct {
    gpa: std.mem.Allocator,
    arena: std.heap.ArenaAllocator,
    line_index: common.LineIndex = .{},
    text: []const u8,
    tokens: []const common.Token,
    tree: common.SyntaxTree,
    lowered: frontend.LoweredFile,

    /// 词法分析、语法分析并 lowering 给定源码；产出内存全部落在内部 arena。
    fn init(gpa: std.mem.Allocator, text: []const u8) !TestFile {
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();

        var tokens: std.ArrayListUnmanaged(common.Token) = .empty;
        var lex = try frontend.lexer.Lexer.new(text);
        while (true) {
            const tok = try lex.gen();
            try tokens.append(a, tok);
            if (tok.tag == .end) break;
        }

        var parser = frontend.parser.Parser.new(gpa, text, tokens.items);
        defer parser.deinit();
        try parser.parse();
        const green = try frontend.treeBuild(gpa, a, text, parser.events.items);
        const tree: common.SyntaxTree = .{ .file = test_file_id, .version = 1, .tree = green };

        var lowerer = frontend.Lowerer.init(gpa, a, test_file_id, 1, null);
        defer lowerer.deinit();
        const lowered = try lowerer.lowerFile(tree.tree.root);

        return .{
            .gpa = gpa,
            .arena = arena,
            .text = text,
            .tokens = tokens.items,
            .tree = tree,
            .lowered = lowered,
        };
    }

    /// 释放 arena。行列索引的扫描缓冲由使用它的分配器持有（测试里是调用方的 arena），
    /// 因此这里不单独释放 `line_index`。
    fn deinit(self: *TestFile) void {
        self.arena.deinit();
    }
};

/// 在根调用列表中按宏全名查找。
fn findRootByName(alloc: std.mem.Allocator, roots: []const RootCall, name: []const u8) !?RootCall {
    for (roots) |root| {
        const full = try macroFullName(alloc, root.call);
        if (std.mem.eql(u8, full, name)) return root;
    }
    return null;
}

test "collectRootCalls 识别五类调用位置并排除输入内的嵌套调用" {
    const gpa = testing.allocator;
    const src =
        \\package demo
        \\
        \\@Decl
        \\class C {
        \\    @MemberFunc func f(@ParamMacro x: Int64): Unit {}
        \\}
        \\
        \\enum E {
        \\    @VariantMacro
        \\    A |
        \\    B(@PayloadMacro(Int64))
        \\}
        \\
        \\func call(): Unit {
        \\    @Outer()
        \\    @Plain()
        \\}
    ;
    var file = try TestFile.init(gpa, src);
    defer file.deinit();

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const groups = try collectRootCalls(a, &file.lowered);
    try testing.expectEqual(@as(usize, 3), groups.len);

    // 第一项：`@Decl` 无括号，其输入就是被修饰的整个类声明，因此类体内的两个调用不是根；
    // 它们仍保留在 `calls` 里，供父宏链与绑定表使用。
    try testing.expectEqual(@as(usize, 3), groups[0].calls.len);
    try testing.expectEqual(provider.CallPosition.decl, groups[0].calls[0].position);
    try testing.expectEqual(provider.CallPosition.decl, groups[0].calls[1].position);
    try testing.expectEqual(provider.CallPosition.param, groups[0].calls[2].position);
    try testing.expectEqualStrings("Decl", (try macroFullName(a, groups[0].calls[0].call)));
    try testing.expectEqualStrings("MemberFunc", (try macroFullName(a, groups[0].calls[1].call)));
    try testing.expectEqualStrings("ParamMacro", (try macroFullName(a, groups[0].calls[2].call)));
    try testing.expectEqual(@as(usize, 1), groups[0].roots.len);
    try testing.expectEqualStrings("Decl", (try macroFullName(a, groups[0].roots[0].call)));

    // 枚举项：构造器位置与载荷（注解实参）位置。
    try testing.expectEqual(@as(usize, 2), groups[1].roots.len);
    try testing.expectEqual(provider.CallPosition.variant, groups[1].roots[0].position);
    try testing.expectEqual(provider.CallPosition.annotation, groups[1].roots[1].position);
    try testing.expectEqualStrings("VariantMacro", (try macroFullName(a, groups[1].roots[0].call)));
    try testing.expectEqualStrings("PayloadMacro", (try macroFullName(a, groups[1].roots[1].call)));

    // 函数项：表达式位置的两个根。
    try testing.expectEqual(@as(usize, 2), groups[2].roots.len);
    try testing.expectEqual(provider.CallPosition.expr, groups[2].roots[0].position);
    try testing.expectEqual(provider.CallPosition.expr, groups[2].roots[1].position);
    try testing.expectEqualStrings("Outer", (try macroFullName(a, groups[2].roots[0].call)));
    try testing.expectEqualStrings("Plain", (try macroFullName(a, groups[2].roots[1].call)));
}

test "collectRootCalls 把落在其它调用输入区间内的调用从根集合排除" {
    const gpa = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    // 手工构造的 HIR：声明宏的 `input` 覆盖了表达式宏的区间，只有外层调用是根，外层排在前。
    const outer_call: common.MacroCall = .{
        .path = try a.dupe(common.Name, &.{.{
            .text = "Outer",
            .is_raw = false,
            .range = .{ .start = 1, .end = 6 },
        }}),
        .attributes = null,
        .input = .{ .start = 7, .end = 20 },
    };
    const outer_item: common.HirItem = .{ .macro_expand = .{
        .id = .fromIndex(0),
        .call = outer_call,
        .wrapped = null,
        .range = .{ .start = 0, .end = 20 },
    } };
    const inner_call: common.MacroCall = .{
        .path = try a.dupe(common.Name, &.{.{
            .text = "Inner",
            .is_raw = false,
            .range = .{ .start = 9, .end = 14 },
        }}),
        .input = .{ .start = 14, .end = 18 },
    };
    const inner_expr: common.HirExpr = .{ .macro_call = .{
        .id = .fromIndex(1),
        .call = inner_call,
        .inner = null,
        .range = .{ .start = 8, .end = 18 },
    } };

    const items = [_]common.HirItem{outer_item};
    const nodes = [_]common.HirNode{ .{ .item = &items[0] }, .{ .expr = &inner_expr } };
    const lowered_items = [_]frontend.LoweredItem{.{
        .id = .fromIndex(0),
        .item = &items[0],
        .hir_id_start = .fromIndex(0),
        .hir_id_end = .fromIndex(2),
        .nodes = &nodes,
        .exprs = &.{&inner_expr},
        .diagnostics = &.{},
    }};
    const lowered: frontend.LoweredFile = .{
        .hir_file = .{
            .file = test_file_id,
            .version = 1,
            .package = null,
            .features = null,
            .imports = &.{},
            .items = &items,
        },
        .lowered_items = &lowered_items,
        .diagnostics = &.{},
    };

    const groups = try collectRootCalls(a, &lowered);
    try testing.expectEqual(@as(usize, 1), groups.len);
    try testing.expectEqual(@as(usize, 2), groups[0].calls.len);
    try testing.expectEqual(@as(usize, 1), groups[0].roots.len);
    try testing.expectEqualStrings("Outer", (try macroFullName(a, groups[0].roots[0].call)));
    try testing.expectEqualStrings("Inner", (try macroFullName(a, groups[0].calls[1].call)));
}

test "topItemRange 覆盖前导文档注释" {
    const gpa = testing.allocator;
    const src =
        \\package demo
        \\
        \\/// 文档注释
        \\func run(): Unit {}
    ;
    var file = try TestFile.init(gpa, src);
    defer file.deinit();

    const decl_range = file.lowered.lowered_items[0].item.range();
    const full = topItemRange(file.tree, decl_range) orelse return error.TestExpectedItemRange;
    try testing.expect(full.start < decl_range.start);
    try testing.expect(full.end >= decl_range.end);
    const item_text = src[full.start..full.end];
    try testing.expect(std.mem.indexOf(u8, item_text, "/// 文档注释") != null);
}

test "assembleSynthetic 两个根调用替换后的文本与替换表一致" {
    const gpa = testing.allocator;
    const src =
        \\package demo
        \\
        \\/// 文档注释
        \\func run(): Unit {
        \\    @A()
        \\    @B()
        \\}
    ;
    var file = try TestFile.init(gpa, src);
    defer file.deinit();

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const groups = try collectRootCalls(a, &file.lowered);
    try testing.expectEqual(@as(usize, 1), groups.len);
    try testing.expectEqual(@as(usize, 2), groups[0].roots.len);
    const call_a = groups[0].roots[0].range;
    const call_b = groups[0].roots[1].range;

    const item_decl_range = file.lowered.lowered_items[0].item.range();
    const item_range = topItemRange(file.tree, item_decl_range) orelse return error.TestExpectedItemRange;

    const products = [_]RootProduct{
        .{ .root = groups[0].roots[0], .product_text = "AAA", .status = .expanded },
        .{ .root = groups[0].roots[1], .product_text = "BBB", .status = .expanded },
    };
    const assembly = try assembleSynthetic(a, src, groups[0].caller_item, item_range, &products);

    var expected: std.ArrayListUnmanaged(u8) = .empty;
    try expected.appendSlice(a, src[item_range.start..call_a.start]);
    try expected.appendSlice(a, "AAA");
    try expected.appendSlice(a, src[call_a.end..call_b.start]);
    try expected.appendSlice(a, "BBB");
    try expected.appendSlice(a, src[call_b.end..item_range.end]);
    try testing.expectEqualStrings(expected.items, assembly.text);

    // 合成源保留顶层项的前导文档注释。
    try testing.expect(std.mem.indexOf(u8, assembly.text, "/// 文档注释") != null);

    try testing.expectEqual(@as(usize, 2), assembly.substitutions.len);
    const sub_a = assembly.substitutions[0];
    const sub_b = assembly.substitutions[1];
    try testing.expect(sub_a.product_range.start < sub_b.product_range.start);
    try testing.expectEqual(call_a, sub_a.call_range);
    try testing.expectEqual(call_b, sub_b.call_range);
    try testing.expectEqual(@as(u32, 3), sub_a.product_range.end - sub_a.product_range.start);
    try testing.expectEqual(
        item_range.end - item_range.start - (call_a.end - call_a.start) - (call_b.end - call_b.start) + 6,
        assembly.text.len,
    );
    try testing.expectEqual(sub_a.product_range.start, std.mem.indexOf(u8, assembly.text, "AAA").?);
    try testing.expectEqual(sub_b.product_range.start, std.mem.indexOf(u8, assembly.text, "BBB").?);

    // 产物区间映射回根调用区间。
    const mapped_a = mapToOrigin(sub_a.product_range, assembly.substitutions, test_file_id) orelse return error.TestExpectedOrigin;
    try testing.expectEqual(test_file_id, mapped_a.file);
    try testing.expectEqual(call_a, mapped_a.range);
    const mapped_b = mapToOrigin(sub_b.product_range, assembly.substitutions, test_file_id) orelse return error.TestExpectedOrigin;
    try testing.expectEqual(call_b, mapped_b.range);

    // 两次替换之间的原文区间按长度差平移。
    const between: common.TextRange = .{ .start = sub_a.product_range.end, .end = sub_b.product_range.start };
    const mapped_between = mapToOrigin(between, assembly.substitutions, test_file_id) orelse return error.TestExpectedOrigin;
    try testing.expectEqual(common.TextRange{ .start = call_a.end, .end = call_b.start }, mapped_between.range);

    // 缓冲区起点映射回顶层项起点。
    const head = mapToOrigin(.{ .start = 0, .end = sub_a.product_range.start }, assembly.substitutions, test_file_id) orelse return error.TestExpectedOrigin;
    try testing.expectEqual(common.TextRange{ .start = item_range.start, .end = call_a.start }, head.range);

    // 尾部区间同样平移。
    const tail = mapToOrigin(.{ .start = sub_b.product_range.end, .end = @intCast(assembly.text.len) }, assembly.substitutions, test_file_id) orelse return error.TestExpectedOrigin;
    try testing.expectEqual(common.TextRange{ .start = call_b.end, .end = item_range.end }, tail.range);

    // 展开记录：替换表来自组装结果，产物文件与产物项由合成源 parse + lower 后补齐。
    const record: ExpansionRecord = .{
        .caller = test_file_id,
        .caller_item = assembly.caller_item,
        .product_file = .{ .index = 4, .generation = 1 },
        .substitutions = assembly.substitutions,
        .product_items = &.{},
        .diagnostics = &.{},
    };
    try testing.expectEqual(@as(usize, 2), record.substitutions.len);
    try testing.expectEqual(assembly.caller_item, record.caller_item);
}

test "assembleSynthetic 只替换根调用，嵌套调用不进根集合" {
    const gpa = testing.allocator;
    const src =
        \\package demo
        \\
        \\@Foo func f(): Unit { @Bar() }
    ;
    var file = try TestFile.init(gpa, src);
    defer file.deinit();

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const groups = try collectRootCalls(a, &file.lowered);
    try testing.expectEqual(@as(usize, 1), groups.len);
    try testing.expectEqual(@as(usize, 2), groups[0].calls.len);
    // `@Bar()` 落在 `@Foo` 的输入区间内：它由 worker 在父会话内展开，不单独提交。
    try testing.expectEqual(@as(usize, 1), groups[0].roots.len);
    const foo = (try findRootByName(a, groups[0].roots, "Foo")) orelse return error.TestExpectedRoot;
    try testing.expect((try findRootByName(a, groups[0].roots, "Bar")) == null);
    const bar = (try findRootByName(a, groups[0].calls, "Bar")) orelse return error.TestExpectedRoot;
    // 外层根的区间覆盖内层根。
    try testing.expect(foo.range.start <= bar.range.start);
    try testing.expect(bar.range.end <= foo.range.end);

    const item_decl_range = file.lowered.lowered_items[0].item.range();
    const item_range = topItemRange(file.tree, item_decl_range) orelse return error.TestExpectedItemRange;

    const products = [_]RootProduct{
        .{ .root = foo, .product_text = "FOO", .status = .expanded },
    };
    const assembly = try assembleSynthetic(a, src, groups[0].caller_item, item_range, &products);

    var expected: std.ArrayListUnmanaged(u8) = .empty;
    try expected.appendSlice(a, src[item_range.start..foo.range.start]);
    try expected.appendSlice(a, "FOO");
    try expected.appendSlice(a, src[foo.range.end..item_range.end]);
    try testing.expectEqualStrings(expected.items, assembly.text);

    try testing.expectEqual(@as(usize, 1), assembly.substitutions.len);
    try testing.expectEqual(foo.range, assembly.substitutions[0].call_range);
}

test "assembleSynthetic 未展开的根保留原文" {
    const gpa = testing.allocator;
    const src =
        \\package demo
        \\
        \\func run(): Unit {
        \\    @A()
        \\}
    ;
    var file = try TestFile.init(gpa, src);
    defer file.deinit();

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const groups = try collectRootCalls(a, &file.lowered);
    const item_decl_range = file.lowered.lowered_items[0].item.range();
    const item_range = topItemRange(file.tree, item_decl_range) orelse return error.TestExpectedItemRange;

    const statuses = [_]ExpansionStatus{ .failed, .unsupported };
    for (statuses) |status| {
        const products = [_]RootProduct{
            .{ .root = groups[0].roots[0], .product_text = "IGNORED", .status = status },
        };
        const assembly = try assembleSynthetic(a, src, groups[0].caller_item, item_range, &products);
        try testing.expectEqualStrings(src[item_range.start..item_range.end], assembly.text);
        try testing.expectEqual(@as(usize, 0), assembly.substitutions.len);
    }
}

test "assembleSynthetic 拒绝反向、越界与重叠的根调用区间" {
    const gpa = testing.allocator;
    const src = "abcdefghij";
    const caller_item = common.ItemId.fromIndex(0);
    const item_range: common.TextRange = .{ .start = 0, .end = @intCast(src.len) };
    var call: common.MacroCall = .{ .path = &.{} };

    // 反向区间、终点越过顶层项、起点越过顶层项末尾：均按越界拒绝。
    const banned = [_]common.TextRange{
        .{ .start = 8, .end = 2 },
        .{ .start = 0, .end = 11 },
        .{ .start = 11, .end = 11 },
    };
    for (banned) |call_range| {
        const products = [_]RootProduct{.{
            .root = .{
                .caller_item = caller_item,
                .hir = common.HirId.fromIndex(0),
                .range = call_range,
                .call = &call,
                .position = .decl,
            },
            .product_text = "X",
            .status = .expanded,
        }};
        try testing.expectError(
            error.CallRangeOutOfBounds,
            assembleSynthetic(gpa, src, caller_item, item_range, &products),
        );
    }

    // 两个根区间重叠：第二个起点落在已替换区间内。
    const overlapping = [_]RootProduct{
        .{
            .root = .{
                .caller_item = caller_item,
                .hir = common.HirId.fromIndex(0),
                .range = .{ .start = 0, .end = 5 },
                .call = &call,
                .position = .decl,
            },
            .product_text = "X",
            .status = .expanded,
        },
        .{
            .root = .{
                .caller_item = caller_item,
                .hir = common.HirId.fromIndex(1),
                .range = .{ .start = 3, .end = 7 },
                .call = &call,
                .position = .decl,
            },
            .product_text = "Y",
            .status = .expanded,
        },
    };
    try testing.expectError(
        error.CallRangeOutOfBounds,
        assembleSynthetic(gpa, src, caller_item, item_range, &overlapping),
    );
}

test "assembleSynthetic 第二个根越界时释放已分配 token_origins" {
    const gpa = testing.allocator;
    const src = "abcdefghij";
    const caller_item = common.ItemId.fromIndex(0);
    const item_range: common.TextRange = .{ .start = 0, .end = @intCast(src.len) };
    var call: common.MacroCall = .{ .path = &.{} };
    const first_origins = [_]TokenOrigin{.{
        .product_range = .{ .start = 1, .end = 2 },
        .origin_range = .{ .start = 1, .end = 2 },
    }};
    const products = [_]RootProduct{
        .{
            .root = .{
                .caller_item = caller_item,
                .hir = common.HirId.fromIndex(0),
                .range = .{ .start = 0, .end = 4 },
                .call = &call,
                .position = .decl,
            },
            .product_text = "P",
            .status = .expanded,
            .token_origins = &first_origins,
        },
        .{
            .root = .{
                .caller_item = caller_item,
                .hir = common.HirId.fromIndex(1),
                .range = .{ .start = 20, .end = 22 },
                .call = &call,
                .position = .decl,
            },
            .product_text = "Q",
            .status = .expanded,
        },
    };
    try testing.expectError(
        error.CallRangeOutOfBounds,
        assembleSynthetic(gpa, src, caller_item, item_range, &products),
    );
}

test "buildRequest 生成宏名、属性与输入词法单元、作用域与父链" {
    const gpa = testing.allocator;
    const src =
        \\package demo
        \\
        \\@Foo
        \\func f(): Unit { @Bar() }
        \\
        \\class C {
        \\    @!Member[Debug](1)
        \\}
    ;
    var file = try TestFile.init(gpa, src);
    defer file.deinit();

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const groups = try collectRootCalls(a, &file.lowered);
    try testing.expectEqual(@as(usize, 2), groups.len);

    const foo = (try findRootByName(a, groups[0].roots, "Foo")) orelse return error.TestExpectedRoot;
    // `@Bar()` 是 `@Foo` 的嵌套调用，不在根集合里，但仍参与父链推导。
    try testing.expect((try findRootByName(a, groups[0].roots, "Bar")) == null);
    const bar = (try findRootByName(a, groups[0].calls, "Bar")) orelse return error.TestExpectedRoot;

    const ctx: RequestContext = .{
        .text = src,
        .tokens = file.tokens,
        .line_index = &file.line_index,
        .index_alloc = a,
        .tree = file.tree,
        .file = test_file_id,
    };

    const bindings = [_]provider.MacroBinding{
        .{ .name = "Foo", .package = "demo::macro_pkg" },
        .{ .name = "Bar", .package = "demo::macro_pkg" },
    };

    const foo_req = try buildRequest(a, ctx, "demo::macro_pkg", foo, groups[0].calls, &bindings, test_builtin_values);
    try testing.expectEqualStrings("Foo", foo_req.root.name);
    try testing.expectEqualStrings("demo::macro_pkg", foo_req.root.package);
    try testing.expectEqual(test_file_id.index, foo_req.file_id);
    try testing.expectEqual(provider.CallPosition.decl, foo_req.root.position);
    try testing.expectEqual(provider.CallScope.top_level, foo_req.root.scope);
    try testing.expectEqual(@as(usize, 0), foo_req.root.parents.len);
    try testing.expect(!foo_req.root.has_bang);
    try testing.expect(!foo_req.root.has_paren_input);
    try testing.expect(!foo_req.root.has_attr);
    try testing.expectEqual(@as(usize, 0), foo_req.root.attr_tokens.len);
    // 无括号的声明宏输入就是被修饰的声明本身。
    try testing.expect(foo_req.root.input_tokens.len > 0);
    try testing.expectEqualStrings("func", foo_req.root.input_tokens[0].value);
    try testing.expectEqualStrings("}", foo_req.root.input_tokens[foo_req.root.input_tokens.len - 1].value);
    try testing.expectEqualStrings("Foo", src[foo_req.root.ident_range.start..foo_req.root.ident_range.end]);
    // 起止位置是 1 基行列：`@Foo` 在第 3 行第 1 列，未被括号的调用终点到被修饰声明的末尾。
    try testing.expectEqual(provider.Position{ .line = 3, .column = 1 }, foo_req.root.begin);
    try testing.expect(foo_req.root.end.line > foo_req.root.begin.line);
    // 词法单元行列也是 1 基：`func` 在第 4 行第 1 列。
    try testing.expectEqual(@as(i32, 4), foo_req.root.input_tokens[0].line);
    try testing.expectEqual(@as(i32, 1), foo_req.root.input_tokens[0].column);
    try testing.expectEqual(@as(usize, 2), foo_req.bindings.len);
    try testing.expectEqualStrings("demo::macro_pkg", foo_req.bindings[1].package);

    const bar_req = try buildRequest(a, ctx, "demo::macro_pkg", bar, groups[0].calls, &bindings, test_builtin_values);
    try testing.expectEqualStrings("Bar", bar_req.root.name);
    try testing.expectEqual(provider.CallPosition.expr, bar_req.root.position);
    // 带括号的宏调用不按语法位置推导作用域（编译器的 `UNKNOWN_SCOPE`）。
    try testing.expectEqual(provider.CallScope.unknown, bar_req.root.scope);
    try testing.expectEqual(@as(usize, 1), bar_req.root.parents.len);
    try testing.expectEqualStrings("Foo", bar_req.root.parents[0]);
    try testing.expect(bar_req.root.has_paren_input);
    try testing.expectEqual(@as(usize, 0), bar_req.root.input_tokens.len);
    // `@Bar()` 的起点是 `@` 的位置，终点在 `)` 之后。
    try testing.expectEqual(@as(i32, 4), bar_req.root.begin.line);
    try testing.expectEqual(@as(i32, 18), bar_req.root.begin.column);
    try testing.expectEqual(@as(i32, 4), bar_req.root.end.line);
    try testing.expectEqual(@as(i32, 24), bar_req.root.end.column);

    const member = (try findRootByName(a, groups[1].roots, "Member")) orelse return error.TestExpectedRoot;
    const member_req = try buildRequest(a, ctx, "demo::macro_pkg", member, groups[1].calls, &bindings, test_builtin_values);
    try testing.expectEqualStrings("Member", member_req.root.name);
    try testing.expectEqual(provider.CallPosition.decl, member_req.root.position);
    try testing.expectEqual(provider.CallScope.unknown, member_req.root.scope);
    try testing.expect(member_req.root.has_bang);
    try testing.expect(member_req.root.has_paren_input);
    try testing.expect(member_req.root.has_attr);
    try testing.expectEqual(@as(usize, 1), member_req.root.attr_tokens.len);
    try testing.expectEqualStrings("Debug", member_req.root.attr_tokens[0].value);
    try testing.expectEqual(test_file_id.index, member_req.root.attr_tokens[0].file_id);
    try testing.expectEqual(@as(usize, 1), member_req.root.input_tokens.len);
    try testing.expectEqualStrings("1", member_req.root.input_tokens[0].value);
    try testing.expectEqual(@as(i32, 7), member_req.root.input_tokens[0].line);
    try testing.expectEqual(@as(i32, 21), member_req.root.input_tokens[0].column);
}

test "buildRequest 带括号的宏调用作用域为 unknown" {
    const gpa = testing.allocator;
    const src =
        \\package demo
        \\
        \\class C {
        \\    @NoParen
        \\    func a(): Unit {}
        \\
        \\    @WithParen(1)
        \\    func b(): Unit {}
        \\}
    ;
    var file = try TestFile.init(gpa, src);
    defer file.deinit();

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const groups = try collectRootCalls(a, &file.lowered);
    try testing.expectEqual(@as(usize, 1), groups.len);
    try testing.expectEqual(@as(usize, 2), groups[0].roots.len);

    const ctx: RequestContext = .{
        .text = src,
        .tokens = file.tokens,
        .line_index = &file.line_index,
        .index_alloc = a,
        .tree = file.tree,
        .file = test_file_id,
    };

    const no_paren = (try findRootByName(a, groups[0].roots, "NoParen")) orelse return error.TestExpectedRoot;
    const no_paren_req = try buildRequest(a, ctx, "demo::macro_pkg", no_paren, groups[0].calls, &.{}, test_builtin_values);
    try testing.expect(!no_paren_req.root.has_paren_input);
    try testing.expectEqual(provider.CallScope.class_body, no_paren_req.root.scope);

    // `@WithParen(1)` 同样位于类体，但带括号时不按成员规则推导作用域。
    const with_paren = (try findRootByName(a, groups[0].roots, "WithParen")) orelse return error.TestExpectedRoot;
    const with_paren_req = try buildRequest(a, ctx, "demo::macro_pkg", with_paren, groups[0].calls, &.{}, test_builtin_values);
    try testing.expect(with_paren_req.root.has_paren_input);
    try testing.expectEqual(provider.CallScope.unknown, with_paren_req.root.scope);
}

test "buildRequest 把属性里的内置宏调用替换成字面量词法单元" {
    const gpa = testing.allocator;
    const src =
        \\package demo
        \\
        \\@Foo[@sourceLine() @sourceFile() @sourcePackage() @sourceLine(1) @a.b.sourceLine()]
        \\func f(): Unit {}
    ;
    var file = try TestFile.init(gpa, src);
    defer file.deinit();

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();

    const groups = try collectRootCalls(a, &file.lowered);
    try testing.expectEqual(@as(usize, 1), groups.len);
    const foo = (try findRootByName(a, groups[0].roots, "Foo")) orelse return error.TestExpectedRoot;

    const ctx: RequestContext = .{
        .text = src,
        .tokens = file.tokens,
        .line_index = &file.line_index,
        .index_alloc = a,
        .tree = file.tree,
        .file = test_file_id,
    };
    const req = try buildRequest(a, ctx, "demo::macro_pkg", foo, groups[0].calls, &.{}, .{
        .package = "demo.app",
        .file = "/w/a.cj",
        .line = 7,
    });

    // 三个无参数调用各缩成单个字面量，带参数与限定名的写法原样保留（`@`、名、`(`、参、`)`）。
    try testing.expectEqual(@as(usize, 16), req.root.attr_tokens.len);

    // `sourceLine` → 整数字面量；位置与被替换的 `@` 一致。
    try testing.expectEqual(common.TokenTag.integer_literal, req.root.attr_tokens[0].tag);
    try testing.expectEqualStrings("7", req.root.attr_tokens[0].value);
    try testing.expect(!req.root.attr_tokens[0].is_single_quote);
    try testing.expectEqual(test_file_id.index, req.root.attr_tokens[0].file_id);
    try testing.expectEqual(@as(i32, 3), req.root.attr_tokens[0].line);
    try testing.expectEqual(@as(i32, 6), req.root.attr_tokens[0].column);

    // `sourceFile` → 字符串字面量，`value` 是不含定界符的路径。
    try testing.expectEqual(common.TokenTag.string_literal, req.root.attr_tokens[1].tag);
    try testing.expectEqualStrings("/w/a.cj", req.root.attr_tokens[1].value);
    try testing.expectEqual(@as(i32, 3), req.root.attr_tokens[1].line);

    // `sourcePackage` → 字符串字面量。
    try testing.expectEqual(common.TokenTag.string_literal, req.root.attr_tokens[2].tag);
    try testing.expectEqualStrings("demo.app", req.root.attr_tokens[2].value);

    // 带参数的形式不替换。
    try testing.expectEqual(common.TokenTag.at, req.root.attr_tokens[3].tag);
    try testing.expectEqualStrings("sourceLine", req.root.attr_tokens[4].value);
    try testing.expectEqual(common.TokenTag.l_paren, req.root.attr_tokens[5].tag);
    try testing.expectEqualStrings("1", req.root.attr_tokens[6].value);
    try testing.expectEqual(common.TokenTag.r_paren, req.root.attr_tokens[7].tag);

    // 限定名不是内置宏。
    try testing.expectEqual(common.TokenTag.at, req.root.attr_tokens[8].tag);
    try testing.expectEqualStrings("a", req.root.attr_tokens[9].value);
}

test "mapToOrigin 空替换表恒等映射" {
    const range: common.TextRange = .{ .start = 10, .end = 20 };
    const mapped = mapToOrigin(range, &.{}, test_file_id) orelse return error.TestExpectedOrigin;
    try testing.expectEqual(test_file_id, mapped.file);
    try testing.expectEqual(range, mapped.range);
}

test "mapToOrigin 单替换命中产物区间返回根调用区间" {
    const substitutions = [_]Substitution{.{
        .call_range = .{ .start = 1010, .end = 1020 },
        .product_range = .{ .start = 10, .end = 30 },
        .status = .expanded,
    }};

    // 产物内部。
    const inside = mapToOrigin(.{ .start = 15, .end = 25 }, &substitutions, test_file_id) orelse return error.TestExpectedOrigin;
    try testing.expectEqual(common.TextRange{ .start = 1010, .end = 1020 }, inside.range);

    // 产物区间本身。
    const whole = mapToOrigin(.{ .start = 10, .end = 30 }, &substitutions, test_file_id) orelse return error.TestExpectedOrigin;
    try testing.expectEqual(common.TextRange{ .start = 1010, .end = 1020 }, whole.range);

    // 产物之前。
    const before = mapToOrigin(.{ .start = 0, .end = 10 }, &substitutions, test_file_id) orelse return error.TestExpectedOrigin;
    try testing.expectEqual(common.TextRange{ .start = 1000, .end = 1010 }, before.range);

    // 产物之后。
    const after = mapToOrigin(.{ .start = 30, .end = 40 }, &substitutions, test_file_id) orelse return error.TestExpectedOrigin;
    try testing.expectEqual(common.TextRange{ .start = 1020, .end = 1030 }, after.range);

    // 左端点恰在产物起点、右端点在产物之后：跨越边界不可表示。
    try testing.expectEqual(@as(?OriginLocation, null), mapToOrigin(.{ .start = 10, .end = 40 }, &substitutions, test_file_id));
    // 跨越产物左边界。
    try testing.expectEqual(@as(?OriginLocation, null), mapToOrigin(.{ .start = 5, .end = 15 }, &substitutions, test_file_id));
    // 反向区间。
    try testing.expectEqual(@as(?OriginLocation, null), mapToOrigin(.{ .start = 20, .end = 10 }, &substitutions, test_file_id));

    // 替换表自身倒置：直接返回 `null`，不做任何偏移换算。
    const inverted = [_]Substitution{.{
        .call_range = .{ .start = 1020, .end = 1010 },
        .product_range = .{ .start = 10, .end = 30 },
        .status = .expanded,
    }};
    try testing.expectEqual(@as(?OriginLocation, null), mapToOrigin(.{ .start = 0, .end = 10 }, &inverted, test_file_id));

    // 替换表未按 `product_range.start` 升序：同样返回 `null`。
    const out_of_order = [_]Substitution{
        .{ .call_range = .{ .start = 1040, .end = 1045 }, .product_range = .{ .start = 50, .end = 57 }, .status = .expanded },
        .{ .call_range = .{ .start = 1010, .end = 1020 }, .product_range = .{ .start = 10, .end = 30 }, .status = .expanded },
    };
    try testing.expectEqual(@as(?OriginLocation, null), mapToOrigin(.{ .start = 0, .end = 10 }, &out_of_order, test_file_id));
}

test "mapToOrigin 多替换按前缀长度差平移" {
    // 调用点文本：顶层项起点 1000；产品 A 在缓冲区 [10,30)，产品 B 在 [50,57)。
    const substitutions = [_]Substitution{
        .{ .call_range = .{ .start = 1010, .end = 1020 }, .product_range = .{ .start = 10, .end = 30 }, .status = .expanded },
        .{ .call_range = .{ .start = 1040, .end = 1045 }, .product_range = .{ .start = 50, .end = 57 }, .status = .expanded },
    };

    const before_first = mapToOrigin(.{ .start = 0, .end = 5 }, &substitutions, test_file_id) orelse return error.TestExpectedOrigin;
    try testing.expectEqual(common.TextRange{ .start = 1000, .end = 1005 }, before_first.range);

    const inside_first = mapToOrigin(.{ .start = 12, .end = 14 }, &substitutions, test_file_id) orelse return error.TestExpectedOrigin;
    try testing.expectEqual(common.TextRange{ .start = 1010, .end = 1020 }, inside_first.range);

    const between = mapToOrigin(.{ .start = 30, .end = 50 }, &substitutions, test_file_id) orelse return error.TestExpectedOrigin;
    try testing.expectEqual(common.TextRange{ .start = 1020, .end = 1040 }, between.range);

    const inside_second = mapToOrigin(.{ .start = 52, .end = 56 }, &substitutions, test_file_id) orelse return error.TestExpectedOrigin;
    try testing.expectEqual(common.TextRange{ .start = 1040, .end = 1045 }, inside_second.range);

    const after_second = mapToOrigin(.{ .start = 57, .end = 60 }, &substitutions, test_file_id) orelse return error.TestExpectedOrigin;
    try testing.expectEqual(common.TextRange{ .start = 1045, .end = 1048 }, after_second.range);

    // 跨两个替换的区间不可表示。
    try testing.expectEqual(@as(?OriginLocation, null), mapToOrigin(.{ .start = 20, .end = 55 }, &substitutions, test_file_id));
    // 空区间落在产物边界上取值正常。
    const boundary = mapToOrigin(.{ .start = 30, .end = 30 }, &substitutions, test_file_id) orelse return error.TestExpectedOrigin;
    try testing.expectEqual(common.TextRange{ .start = 1020, .end = 1020 }, boundary.range);
}

test "mapToOrigin 按产物 token 原始区间映射内部位置" {
    const origins = [_]TokenOrigin{
        .{ .product_range = .{ .start = 20, .end = 22 }, .origin_range = .{ .start = 1020, .end = 1022 } },
        .{ .product_range = .{ .start = 23, .end = 24 }, .origin_range = .{ .start = 1030, .end = 1031 } },
    };
    const substitutions = [_]Substitution{.{
        .call_range = .{ .start = 1010, .end = 1050 },
        .product_range = .{ .start = 10, .end = 30 },
        .status = .expanded,
        .token_origins = &origins,
    }};

    const exact = mapToOrigin(.{ .start = 20, .end = 22 }, &substitutions, test_file_id) orelse return error.TestExpectedOrigin;
    try testing.expectEqual(common.TextRange{ .start = 1020, .end = 1022 }, exact.range);

    const inner = mapToOrigin(.{ .start = 20, .end = 21 }, &substitutions, test_file_id) orelse return error.TestExpectedOrigin;
    try testing.expectEqual(common.TextRange{ .start = 1020, .end = 1021 }, inner.range);

    const across = mapToOrigin(.{ .start = 20, .end = 24 }, &substitutions, test_file_id) orelse return error.TestExpectedOrigin;
    try testing.expectEqual(common.TextRange{ .start = 1020, .end = 1031 }, across.range);

    // 产物内但未命中任何 token（生成文本）时退回根调用区间。
    const fallback = mapToOrigin(.{ .start = 10, .end = 12 }, &substitutions, test_file_id) orelse return error.TestExpectedOrigin;
    try testing.expectEqual(common.TextRange{ .start = 1010, .end = 1050 }, fallback.range);
}

test "mapToOriginExact 拒绝生成文本间隙、部分 token 偏移与跨 token 零长度边界" {
    const origins = [_]TokenOrigin{
        .{ .product_range = .{ .start = 20, .end = 22 }, .origin_range = .{ .start = 1020, .end = 1022 } },
        .{ .product_range = .{ .start = 24, .end = 26 }, .origin_range = .{ .start = 1040, .end = 1042 } },
    };
    const substitutions = [_]Substitution{.{
        .call_range = .{ .start = 1010, .end = 1050 },
        .product_range = .{ .start = 10, .end = 30 },
        .status = .expanded,
        .token_origins = &origins,
    }};
    var text: [30]u8 = undefined;
    @memset(&text, ' ');
    text[23] = 'x';
    try testing.expectEqual(
        @as(?OriginLocation, null),
        mapToOriginExact(.{ .start = 20, .end = 26 }, &substitutions, test_file_id, &text),
    );
    text[23] = ' ';
    const spanned = mapToOriginExact(.{ .start = 20, .end = 26 }, &substitutions, test_file_id, &text) orelse return error.TestExpectedOrigin;
    try testing.expectEqual(common.TextRange{ .start = 1020, .end = 1042 }, spanned.range);

    const partial_origins = [_]TokenOrigin{
        .{ .product_range = .{ .start = 20, .end = 24 }, .origin_range = .{ .start = 1020, .end = 1022 } },
    };
    const partial_substitutions = [_]Substitution{.{
        .call_range = .{ .start = 1010, .end = 1050 },
        .product_range = .{ .start = 10, .end = 30 },
        .status = .expanded,
        .token_origins = &partial_origins,
    }};
    try testing.expectEqual(
        @as(?OriginLocation, null),
        mapToOriginExact(.{ .start = 21, .end = 23 }, &partial_substitutions, test_file_id, &text),
    );
    const whole = mapToOriginExact(.{ .start = 20, .end = 24 }, &partial_substitutions, test_file_id, &text) orelse return error.TestExpectedOrigin;
    try testing.expectEqual(common.TextRange{ .start = 1020, .end = 1022 }, whole.range);

    const boundary_origins = [_]TokenOrigin{
        .{ .product_range = .{ .start = 20, .end = 22 }, .origin_range = .{ .start = 1020, .end = 1022 } },
        .{ .product_range = .{ .start = 22, .end = 24 }, .origin_range = .{ .start = 1050, .end = 1052 } },
    };
    const boundary_substitutions = [_]Substitution{.{
        .call_range = .{ .start = 1010, .end = 1050 },
        .product_range = .{ .start = 10, .end = 30 },
        .status = .expanded,
        .token_origins = &boundary_origins,
    }};
    const boundary = mapToOriginExact(.{ .start = 22, .end = 22 }, &boundary_substitutions, test_file_id, &text) orelse return error.TestExpectedOrigin;
    try testing.expectEqual(common.TextRange{ .start = 1022, .end = 1022 }, boundary.range);
}

test "mapToOrigin 区间完全包住替换时平移两端" {
    const substitutions = [_]Substitution{.{
        .call_range = .{ .start = 1010, .end = 1050 },
        .product_range = .{ .start = 100, .end = 110 },
        .status = .expanded,
    }};
    const containing = mapToOrigin(.{ .start = 90, .end = 120 }, &substitutions, test_file_id) orelse return error.TestExpectedOrigin;
    try testing.expectEqual(common.TextRange{ .start = 1000, .end = 1060 }, containing.range);
    // 仅一端落在产物内部时仍不可表示。
    try testing.expectEqual(@as(?OriginLocation, null), mapToOrigin(.{ .start = 105, .end = 120 }, &substitutions, test_file_id));
}

test "mapTokenOrigins 拒绝未按产物起点升序排列的 token_origins" {
    const unordered = [_]TokenOrigin{
        .{ .product_range = .{ .start = 24, .end = 26 }, .origin_range = .{ .start = 1040, .end = 1042 } },
        .{ .product_range = .{ .start = 20, .end = 22 }, .origin_range = .{ .start = 1020, .end = 1022 } },
    };
    const substitutions = [_]Substitution{.{
        .call_range = .{ .start = 1010, .end = 1050 },
        .product_range = .{ .start = 10, .end = 30 },
        .status = .expanded,
        .token_origins = &unordered,
    }};
    try testing.expectEqual(@as(?common.TextRange, null), mapTokenOrigins(.{ .start = 20, .end = 22 }, &unordered, null));
    try testing.expectEqual(
        @as(?OriginLocation, null),
        mapToOriginExact(.{ .start = 20, .end = 22 }, &substitutions, test_file_id, null),
    );
    try testing.expectEqual(@as(?OriginLocation, null), mapToOrigin(.{ .start = 20, .end = 22 }, &substitutions, test_file_id));
}

test "assembleSynthetic 将未排序的产物 token_origins 排序后写入替换表" {
    const gpa = testing.allocator;
    const src = "abcdefghij";
    const caller_item = common.ItemId.fromIndex(0);
    const item_range: common.TextRange = .{ .start = 0, .end = @intCast(src.len) };
    var call: common.MacroCall = .{ .path = &.{} };
    const product_origins = [_]TokenOrigin{
        .{ .product_range = .{ .start = 2, .end = 3 }, .origin_range = .{ .start = 2, .end = 3 } },
        .{ .product_range = .{ .start = 0, .end = 1 }, .origin_range = .{ .start = 0, .end = 1 } },
    };
    const products = [_]RootProduct{.{
        .root = .{
            .caller_item = caller_item,
            .hir = common.HirId.fromIndex(0),
            .range = .{ .start = 0, .end = 3 },
            .call = &call,
            .position = .decl,
        },
        .product_text = "XYZ",
        .status = .expanded,
        .token_origins = &product_origins,
    }};
    const assembly = try assembleSynthetic(gpa, src, caller_item, item_range, &products);
    defer {
        gpa.free(assembly.text);
        for (assembly.substitutions) |sub| {
            if (sub.token_origins.len != 0) gpa.free(sub.token_origins);
        }
        gpa.free(assembly.substitutions);
    }
    try testing.expectEqual(@as(usize, 1), assembly.substitutions.len);
    const origins = assembly.substitutions[0].token_origins;
    try testing.expectEqual(@as(usize, 2), origins.len);
    try testing.expectEqual(@as(u32, 0), origins[0].product_range.start);
    try testing.expectEqual(@as(u32, 2), origins[1].product_range.start);
}
