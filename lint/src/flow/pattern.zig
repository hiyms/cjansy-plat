// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! HIR 模式的常量匹配与有用性矩阵：判定常量选择器下各 `match` 分支的可达性。

const std = @import("std");
const common = @import("common");
const frontend = @import("frontend");
const analysis = @import("analysis");

const ConstValue = analysis.const_value.ConstValue;

/// 模式绑定结果：变量名与选择器中的匹配常量值。
pub const PatternBinding = struct {
    name: []const u8,
    value: ConstValue,
};

/// 模式与具体常量值的匹配结论。
pub const MatchResult = enum(u8) {
    matches,
    not_matches,
    unknown,
};

/// 分支在模式矩阵中的有用性结论；只有 `unreachable` 可在常量选择器下证明分支不可达。
///
/// 该类型经 `flow` 与 `root` 对外重导出，保留以维持公开接口兼容。
pub const PatternUsefulness = enum(u8) {
    useful,
    @"unreachable",
    unknown,
};

/// 常量表达式求值回调，供常量模式比较时获取精确值。
pub const ConstEvaluator = struct {
    ctx: *anyopaque,
    eval: *const fn (ctx: *anyopaque, expr: *const common.HirExpr) std.mem.Allocator.Error!?ConstValue,
};

/// 模式判定上下文：借用数据库与当前文件、可选声明项解析、类型检查产物及可选常量求值器。
pub const PatternContext = struct {
    db: *analysis.Database,
    file: common.FileId,
    item: common.ItemId,
    rd: ?*const analysis.FileResolveData = null,
    tc: ?*const analysis.ItemTypeckData = null,
    evaluator: ?ConstEvaluator = null,
};

/// 单个 `match` 分支的判定结果；类型经 `flow` 对外重导出，保留以维持公开接口兼容。
pub const MatchCaseDecision = struct {
    case_index: u32,
    usefulness: PatternUsefulness,
    match_result: ?MatchResult = null,
    range: common.TextRange,
    body_range: common.TextRange,
};

/// 比较两个精确常量的语义值是否相同；整数按目标位宽转成有符号值比较，
/// 浮点要求数值相等且符号位相同（区分 `+0.0` 与 `-0.0`，与 cjc `ConstAnalysis` 一致）。
pub fn constValueEqual(db: *analysis.Database, a: ConstValue, b: ConstValue) bool {
    const target = db.config.target;
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .unit, .nothing => true,
        .bool_ => |av| av == b.bool_,
        .rune => |av| av == b.rune,
        .string => |av| std.mem.eql(u8, av, b.string),
        .int => |av| av.toI128(target) == b.int.toI128(target),
        .float => |av| av.value == b.float.value and
            (@as(u64, @bitCast(av.value)) >> 63) == (@as(u64, @bitCast(b.float.value)) >> 63),
        .array => |av| blk: {
            if (av.len != b.array.len) break :blk false;
            for (av, b.array) |x, y| if (!constValueEqual(db, x, y)) break :blk false;
            break :blk true;
        },
        .tuple => |av| blk: {
            if (av.len != b.tuple.len) break :blk false;
            for (av, b.tuple) |x, y| if (!constValueEqual(db, x, y)) break :blk false;
            break :blk true;
        },
        .enum_ctor => |av| blk: {
            if (!analysis.DefId.eql(av.def, b.enum_ctor.def)) break :blk false;
            if (av.args.len != b.enum_ctor.args.len) break :blk false;
            for (av.args, b.enum_ctor.args) |x, y| if (!constValueEqual(db, x, y)) break :blk false;
            break :blk true;
        },
        .ctor => |av| blk: {
            if (!analysis.DefId.eql(av.def, b.ctor.def)) break :blk false;
            if (av.args.len != b.ctor.args.len) break :blk false;
            for (av.args, b.ctor.args) |x, y| if (!constValueEqual(db, x, y)) break :blk false;
            break :blk true;
        },
    };
}

/// 解析枚举模式路径末尾的构造器名称文本；路径为空时返回空串。
fn enumPatternCtorName(pattern: *const common.HirPattern) []const u8 {
    const ep = pattern.enum_;
    if (ep.path.segments.len == 0) return "";
    return ep.path.segments[ep.path.segments.len - 1].name.text;
}

/// 读取枚举值的声明；非枚举构造器值返回 `null`。
fn enumValueDef(value: ConstValue) ?analysis.DefId {
    return switch (value) {
        .enum_ctor => |v| v.def,
        .ctor => |v| v.def,
        else => null,
    };
}

/// 读取枚举值的载荷实参；非枚举构造器值返回空切片。
fn enumValueArgs(value: ConstValue) []const ConstValue {
    return switch (value) {
        .enum_ctor => |v| v.args,
        .ctor => |v| v.args,
        else => &.{},
    };
}

/// 解析枚举模式对应的构造器 `DefId`，以便与常量值的声明直接比较。
fn resolveEnumPatternDef(ctx: *const PatternContext, pattern: *const common.HirPattern) ?analysis.DefId {
    if (ctx.tc) |tc| {
        if (tc.late_bindings.get(pattern.id())) |sym| {
            if (sym == .def) return sym.def;
        }
    }
    if (ctx.rd) |rd| {
        if (rd.early_bindings.get(.{ .item = ctx.item, .hir = pattern.id() })) |sym| {
            if (sym == .def) return sym.def;
        }
    }
    return null;
}

/// 判断常量值按精确类型是否匹配目标类型；无法判定时返回 `.unknown`。
fn matchTypedValue(
    ctx: *const PatternContext,
    target_ty: analysis.TypeId,
    value: ConstValue,
) analysis.PlatformError!MatchResult {
    const target_data = ctx.db.types.get(target_ty);
    if (value == .nothing) return .unknown;
    switch (target_data) {
        .prim => |target_prim| {
            const value_prim: ?analysis.PrimKind = switch (value) {
                .unit => .unit,
                .nothing => .nothing,
                .bool_ => .bool_,
                .rune => .rune,
                .int => |iv| iv.prim,
                .float => |fv| fv.prim,
                else => null,
            };
            const prim = value_prim orelse return .unknown;
            return if (prim == target_prim) .matches else .not_matches;
        },
        .nominal => |target_nominal| {
            const value_def = enumValueDef(value) orelse return .unknown;
            const value_entry = ctx.db.getDef(value_def) catch return .unknown;
            const enum_def = value_entry.owner orelse value_def;
            if (analysis.DefId.eql(enum_def, target_nominal.def)) return .matches;
            const target_entry = ctx.db.getDef(target_nominal.def) catch return .unknown;
            return switch (target_entry.kind) {
                .enum_ => .not_matches,
                .interface_, .class_ => blk: {
                    const nominal_ty = try ctx.db.types.intern(.{ .nominal = .{ .def = enum_def, .args = analysis.TypeListId.empty } });
                    const is_sub = analysis.subtype.isSubtype(ctx.db, ctx.file, nominal_ty, target_ty, pattern_subtype_opts) catch |err| switch (err) {
                        error.OutOfMemory => return error.OutOfMemory,
                        else => break :blk .unknown,
                    };
                    break :blk if (is_sub) .matches else .unknown;
                },
                else => .not_matches,
            };
        },
        .tuple => |target_list| {
            const elems = switch (value) {
                .tuple => |items| items,
                else => return .unknown,
            };
            const target_elems = ctx.db.types.getList(target_list);
            if (elems.len != target_elems.len) return .not_matches;
            var result: MatchResult = .matches;
            for (elems, target_elems) |elem, elem_ty| {
                const sub = try matchTypedValue(ctx, elem_ty, elem);
                if (sub == .not_matches) return .not_matches;
                if (sub == .unknown) result = .unknown;
            }
            return result;
        },
        else => return .unknown,
    }
}

/// 在上下文下判定单个模式对一个精确常量值的匹配结论，并在 `bindings` 非空时收集绑定值。
fn matchPatternInternal(
    ctx: *const PatternContext,
    pattern: *const common.HirPattern,
    value: ConstValue,
    alloc: ?std.mem.Allocator,
    bindings: ?*std.ArrayListUnmanaged(PatternBinding),
) (std.mem.Allocator.Error || analysis.PlatformError)!MatchResult {
    switch (pattern.*) {
        .wildcard => return .matches,
        .binding => |bp| {
            const value_def = enumValueDef(value) orelse {
                if (bindings) |list| {
                    if (alloc) |a| try list.append(a, .{ .name = bp.name.text, .value = value });
                }
                return .matches;
            };
            const entry = ctx.db.getDef(value_def) catch return .unknown;
            const owner = entry.owner orelse {
                if (bindings) |list| {
                    if (alloc) |a| try list.append(a, .{ .name = bp.name.text, .value = value });
                }
                return .matches;
            };
            const owner_entry = ctx.db.getDef(owner) catch return .unknown;
            if (owner_entry.kind != .enum_) {
                if (bindings) |list| {
                    if (alloc) |a| try list.append(a, .{ .name = bp.name.text, .value = value });
                }
                return .matches;
            }
            for (owner_entry.members) |member| {
                const me = ctx.db.getDef(member) catch continue;
                if (me.kind != .enum_variant) continue;
                if (!std.mem.eql(u8, ctx.db.strings.get(me.name), bp.name.text)) continue;
                return if (analysis.DefId.eql(member, value_def)) .matches else .not_matches;
            }
            if (bindings) |list| {
                if (alloc) |a| try list.append(a, .{ .name = bp.name.text, .value = value });
            }
            return .matches;
        },
        .const_ => |cp| {
            if (value == .nothing) return .unknown;
            const ev = ctx.evaluator orelse return .unknown;
            const pv = try ev.eval(ev.ctx, cp.value) orelse return .unknown;
            // cjc 不对 Float16 常量模式做分支常量折叠，保持分支可达。
            if (value == .float and value.float.prim == .float16) return .unknown;
            return if (constValueEqual(ctx.db, pv, value)) .matches else .not_matches;
        },
        .tuple => |tp| {
            const elems = switch (value) {
                .tuple => |v| v,
                else => return .unknown,
            };
            if (elems.len != tp.elements.len) return .not_matches;
            var result: MatchResult = .matches;
            for (tp.elements, elems) |*pat, elem| {
                const sub = try matchPatternInternal(ctx, pat, elem, alloc, bindings);
                if (sub == .not_matches) return .not_matches;
                if (sub == .unknown) result = .unknown;
            }
            return result;
        },
        .enum_ => |ep| {
            const value_def = enumValueDef(value) orelse return .unknown;
            const target_def = resolveEnumPatternDef(ctx, pattern);
            if (target_def) |td| {
                if (!analysis.DefId.eql(td, value_def)) return .not_matches;
            } else {
                const wanted_name = enumPatternCtorName(pattern);
                const actual = ctx.db.getDef(value_def) catch return .unknown;
                if (!std.mem.eql(u8, ctx.db.strings.get(actual.name), wanted_name)) return .not_matches;
            }
            const args = enumValueArgs(value);
            if (args.len != ep.args.len) return .not_matches;
            var result: MatchResult = .matches;
            for (ep.args, args) |*pat, arg| {
                const sub = try matchPatternInternal(ctx, pat, arg, alloc, bindings);
                if (sub == .not_matches) return .not_matches;
                if (sub == .unknown) result = .unknown;
            }
            return result;
        },
        .typed => |tp| {
            if (value == .nothing) return .unknown;
            const resolved = if (ctx.rd) |rd| rd.resolved_types.get(.{ .item = ctx.item, .hir = tp.ty.id() }) else null;
            const target_ty = resolved orelse (if (ctx.tc) |tc| tc.typeOf(tp.ty.id()) else null) orelse return .unknown;
            const result = matchTypedValue(ctx, target_ty, value) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return .unknown,
            };
            if (result == .matches) {
                if (tp.name) |name| {
                    if (bindings) |list| {
                        if (alloc) |a| try list.append(a, .{ .name = name.text, .value = value });
                    }
                }
            }
            return result;
        },
        .except_type, .command_type => return .unknown,
    }
}

/// 在上下文下判定单个模式对一个精确常量值的匹配结论。
pub fn matchPattern(
    ctx: *const PatternContext,
    pattern: *const common.HirPattern,
    value: ConstValue,
) std.mem.Allocator.Error!MatchResult {
    return matchPatternInternal(ctx, pattern, value, null, null) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .unknown,
    };
}

/// 判定单个模式是否匹配并输出绑定值；`out_bindings` 由 `alloc` 追加，调用方负责清理。
pub fn matchPatternBind(
    alloc: std.mem.Allocator,
    ctx: *const PatternContext,
    pattern: *const common.HirPattern,
    value: ConstValue,
    out_bindings: *std.ArrayListUnmanaged(PatternBinding),
) std.mem.Allocator.Error!MatchResult {
    out_bindings.clearRetainingCapacity();
    return matchPatternInternal(ctx, pattern, value, alloc, out_bindings) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .unknown,
    };
}

/// 判定以 `|` 分隔的模式列表对常量值的匹配结论。
pub fn matchPatterns(
    ctx: *const PatternContext,
    patterns: []const common.HirPattern,
    value: ConstValue,
) std.mem.Allocator.Error!MatchResult {
    var saw_unknown = false;
    for (patterns) |*pat| {
        const result = try matchPattern(ctx, pat, value);
        if (result == .matches) return .matches;
        if (result == .unknown) saw_unknown = true;
    }
    return if (saw_unknown) .unknown else .not_matches;
}

/// 判断模式是否为无条件匹配的不可反驳模式；供 `isIrrefutableList` 内部复用。
fn isIrrefutablePattern(pattern: *const common.HirPattern) bool {
    return switch (pattern.*) {
        .wildcard, .binding => true,
        .tuple => |tp| blk: {
            for (tp.elements) |*el| if (!isIrrefutablePattern(el)) break :blk false;
            break :blk true;
        },
        else => false,
    };
}

/// 判断名称是否为当前可见包中的枚举构造器名，用于区分枚举模式与变量绑定。
fn isVisibleEnumCtorName(ctx: *const PatternContext, name: []const u8) bool {
    const rd = ctx.rd orelse return false;
    const ps = ctx.db.packageState(rd.pkg_id) catch return false;
    return analysis.resolve_file.isVisibleEnumCtorName(
        ctx.db,
        ctx.file,
        ps,
        &rd.explicit_imports,
        rd.glob_import_pkgs,
        .{ .text = name, .is_raw = false, .range = common.TextRange.zero },
    ) catch false;
}

/// 在上下文中判断模式是否为不可反驳模式；名为可见枚举构造器的绑定模式不是不可反驳模式。
pub fn isIrrefutablePatternCtx(ctx: *const PatternContext, pattern: *const common.HirPattern) bool {
    return switch (pattern.*) {
        .wildcard => true,
        .binding => |bp| !isVisibleEnumCtorName(ctx, bp.name.text),
        .tuple => |tp| blk: {
            for (tp.elements) |*el| if (!isIrrefutablePatternCtx(ctx, el)) break :blk false;
            break :blk true;
        },
        else => false,
    };
}

/// 在上下文中判断模式列表是否存在不可反驳模式。
pub fn isIrrefutableListCtx(ctx: *const PatternContext, patterns: []const common.HirPattern) bool {
    for (patterns) |*pat| if (isIrrefutablePatternCtx(ctx, pat)) return true;
    return false;
}

/// 判断模式列表中是否存在不可反驳模式；任一不可反驳即覆盖全部值。
pub fn isIrrefutableList(patterns: []const common.HirPattern) bool {
    for (patterns) |*pat| if (isIrrefutablePattern(pat)) return true;
    return false;
}

/// 测试辅助：遍历 `match` 各分支并返回每个分支的有用性结论；切片由 `alloc` 分配，调用者负责释放。
fn analyzeMatchCases(
    alloc: std.mem.Allocator,
    ctx: *const PatternContext,
    match_expr: *const common.MatchExpr,
    selector_value: ?ConstValue,
) std.mem.Allocator.Error![]MatchCaseDecision {
    if (match_expr.cases.len == 0) return alloc.alloc(MatchCaseDecision, 0);
    const out = try alloc.alloc(MatchCaseDecision, match_expr.cases.len);
    errdefer alloc.free(out);
    var prior_irrefutable = false;
    var prior_matched = false;
    for (match_expr.cases, 0..) |mc, idx| {
        switch (mc) {
            .pattern => |pc| {
                const match_result: ?MatchResult = if (selector_value) |v| try matchPatterns(ctx, pc.patterns, v) else null;
                const usefulness: PatternUsefulness = if (prior_irrefutable or prior_matched)
                    .@"unreachable"
                else if (match_result) |mr| switch (mr) {
                    .matches => .useful,
                    .not_matches => .@"unreachable",
                    .unknown => .unknown,
                } else .useful;
                out[idx] = .{
                    .case_index = @intCast(idx),
                    .usefulness = usefulness,
                    .match_result = match_result,
                    .range = pc.range,
                    .body_range = pc.body.range,
                };
                if (selector_value) |_| {
                    if (match_result == .matches and pc.guard == null) prior_matched = true;
                } else if (pc.guard == null and isIrrefutableListCtx(ctx, pc.patterns)) {
                    prior_irrefutable = true;
                }
            },
            .expr => |ec| {
                out[idx] = .{
                    .case_index = @intCast(idx),
                    .usefulness = if (prior_irrefutable) .@"unreachable" else .useful,
                    .match_result = null,
                    .range = ec.range,
                    .body_range = ec.body.range,
                };
            },
        }
    }
    return out;
}

/// 模式类型判定使用的子类型选项：禁止 `Option` 自动装箱（对应 cjc `allowOptionBox = false`）。
pub const pattern_subtype_opts: analysis.SubtypeOptions = .{
    .implicit_boxed = true,
    .allow_option_box = false,
};

/// 判定类型内部是否含未实例化泛型形参，递归扫描复合类型实参。
fn typeContainsTypeParam(db: *analysis.Database, ty: analysis.TypeId, depth: u32) analysis.PlatformError!bool {
    if (depth > 32) return true;
    const data = db.types.get(ty);
    return switch (data) {
        .type_param => true,
        .class_this => |def| blk: {
            const entry = try db.getDef(def);
            break :blk entry.type_param_names.len > 0;
        },
        .tuple => |list| blk: {
            for (db.types.getList(list)) |elem| {
                if (try typeContainsTypeParam(db, elem, depth + 1)) break :blk true;
            }
            break :blk false;
        },
        .func => |f| blk: {
            for (db.types.getList(f.params)) |param_ty| {
                if (try typeContainsTypeParam(db, param_ty, depth + 1)) break :blk true;
            }
            break :blk try typeContainsTypeParam(db, f.ret, depth + 1);
        },
        .nominal => |nom| blk: {
            const args = db.types.getList(nom.args);
            for (args) |arg| {
                if (try typeContainsTypeParam(db, arg, depth + 1)) break :blk true;
            }
            if (args.len == 0) {
                const entry = db.getDef(nom.def) catch break :blk false;
                if (entry.kind != .builtin_type and entry.type_param_names.len > 0) break :blk true;
            }
            break :blk false;
        },
        .cpointer, .raw_array => |elem| try typeContainsTypeParam(db, elem, depth + 1),
        .varray => |v| try typeContainsTypeParam(db, v.elem, depth + 1),
        else => false,
    };
}

/// 判断类型内部是否含未实例化泛型形参。
pub fn containsTypeParam(db: *analysis.Database, ty: analysis.TypeId) analysis.PlatformError!bool {
    return typeContainsTypeParam(db, ty, 0);
}

/// 读取类型对应的声明标识；基础类型与内建泛型没有名义声明。
fn declIdOfType(db: *analysis.Database, ty: analysis.TypeId) ?analysis.DefId {
    return switch (db.types.get(ty)) {
        .nominal => |nom| nom.def,
        else => null,
    };
}

/// 判断类型在运行时不可再派生子类型（对应 cjc `IsNeedRuntimeCheck` 的 `isFinalType`）。
fn isFinalType(db: *analysis.Database, ty: analysis.TypeId) analysis.PlatformError!bool {
    return switch (db.types.get(ty)) {
        .prim, .cpointer, .raw_array, .varray => true,
        .nominal => |nom| blk: {
            const entry = try db.getDef(nom.def);
            break :blk switch (entry.kind) {
                .struct_, .enum_ => true,
                .class_ => !entry.flags.is_abstract and !entry.flags.is_open,
                else => false,
            };
        },
        else => false,
    };
}

/// 递归判定“含隐式装箱”的结构子类型（对应 cjc `IsSubtypeBoxed`：元组协变、函数参数逆变/返回协变）。
fn isSubtypeBoxedDepth(
    db: *analysis.Database,
    file: common.FileId,
    leaf: analysis.TypeId,
    root: analysis.TypeId,
    depth: u32,
) analysis.PlatformError!bool {
    if (depth > 32) return false;
    const leaf_data = db.types.get(leaf);
    const root_data = db.types.get(root);
    if (leaf_data == .tuple and root_data == .tuple) {
        const leaf_elems = db.types.getList(leaf_data.tuple);
        const root_elems = db.types.getList(root_data.tuple);
        if (leaf_elems.len != root_elems.len) return false;
        for (leaf_elems, root_elems) |le, re| {
            if (!try isSubtypeBoxedDepth(db, file, le, re, depth + 1)) return false;
        }
        return true;
    }
    if (leaf_data == .func and root_data == .func) {
        const lf = leaf_data.func;
        const rf = root_data.func;
        if (lf.is_cfunc != rf.is_cfunc) return false;
        const leaf_params = db.types.getList(lf.params);
        const root_params = db.types.getList(rf.params);
        if (leaf_params.len != root_params.len) return false;
        for (root_params, leaf_params) |rp, lp| {
            if (!try isSubtypeBoxedDepth(db, file, rp, lp, depth + 1)) return false;
        }
        return isSubtypeBoxedDepth(db, file, lf.ret, rf.ret, depth + 1);
    }
    return analysis.subtype.isSubtype(db, file, leaf, root, pattern_subtype_opts);
}

/// 判定选择器类型到模式类型是否满足含装箱的子类型关系（对应 cjc `IsSubtypeBoxed`）。
pub fn isSubtypeBoxed(
    db: *analysis.Database,
    file: common.FileId,
    leaf: analysis.TypeId,
    root: analysis.TypeId,
) analysis.PlatformError!bool {
    return isSubtypeBoxedDepth(db, file, leaf, root, 0);
}

/// 判断类型判定是否需要在运行时执行类型检查（对应 cjc `IsNeedRuntimeCheck`）。
pub fn isNeedRuntimeCheck(
    db: *analysis.Database,
    file: common.FileId,
    src_ty: analysis.TypeId,
    target_ty: analysis.TypeId,
) analysis.PlatformError!bool {
    const target_data = db.types.get(target_ty);
    if (target_data == .prim and target_data.prim == .nothing) return false;
    if (try isFinalType(db, src_ty) and try isFinalType(db, target_ty)) {
        const src_decl = declIdOfType(db, src_ty);
        const target_decl = declIdOfType(db, target_ty);
        if (src_decl != null or target_decl != null) {
            if (src_decl == null or target_decl == null) return false;
            return analysis.DefId.eql(src_decl.?, target_decl.?);
        }
    }
    const opts: analysis.SubtypeOptions = .{ .implicit_boxed = true, .allow_option_box = false };
    if (try analysis.subtype.isClassLike(db, src_ty) and try analysis.subtype.isClassLike(db, target_ty)) return true;
    if (try typeContainsTypeParam(db, src_ty, 0) or try typeContainsTypeParam(db, target_ty, 0)) return true;
    if (try analysis.subtype.isSubtype(db, file, src_ty, target_ty, opts)) return true;
    if (try analysis.subtype.isSubtype(db, file, target_ty, src_ty, opts)) return true;
    return false;
}

/// 判断 `value_ty is target_ty` 能否在编译期确定（对应 cjc `matchBeforeRuntime` 与 `needRuntimeTypeCheck`）。
pub fn typeTestDeterminable(
    db: *analysis.Database,
    file: common.FileId,
    value_ty: analysis.TypeId,
    target_ty: analysis.TypeId,
) analysis.PlatformError!bool {
    const opts: analysis.SubtypeOptions = .{ .implicit_boxed = true, .allow_option_box = false };
    if (try analysis.subtype.isSubtype(db, file, value_ty, target_ty, opts)) return true;
    return !(try isNeedRuntimeCheck(db, file, value_ty, target_ty));
}

/// 判断类型是否为错误或待定类型；此类类型不参与结构可达性判定。
fn isUnknownType(db: *analysis.Database, ty: analysis.TypeId) bool {
    return switch (db.types.get(ty)) {
        .err, .quest => true,
        else => false,
    };
}

/// 判断类型是否为 `Nothing`。
fn isNothingType(db: *analysis.Database, ty: analysis.TypeId) bool {
    return switch (db.types.get(ty)) {
        .prim => |prim| prim == .nothing,
        else => false,
    };
}

/// 判断列举类型是否存在公开或受保护构造函数，用于近似 cjc `HasVisibleInit`。
fn hasVisibleConstructor(db: *analysis.Database, def: analysis.DefId) bool {
    const entry = db.getDef(def) catch return false;
    for (entry.members) |member| {
        const me = db.getDef(member) catch continue;
        if (me.kind != .constructor and me.kind != .primary_ctor) continue;
        switch (me.declared_vis) {
            .public, .protected => return true,
            else => {},
        }
    }
    return false;
}

/// 判断名义类型或基础类型是否满足 cjc `IsSealedLike`。
fn isSealedLikeType(db: *analysis.Database, ty: analysis.TypeId) bool {
    return switch (db.types.get(ty)) {
        .prim, .tuple, .func, .cpointer, .raw_array, .varray, .ideal_int, .ideal_float => true,
        .nominal => |nom| blk: {
            const entry = db.getDef(nom.def) catch break :blk false;
            break :blk switch (entry.kind) {
                .struct_, .enum_ => true,
                .class_ => entry.flags.is_sealed or entry.declared_vis == .private or !hasVisibleConstructor(db, nom.def),
                .interface_ => entry.flags.is_sealed or entry.declared_vis == .private,
                else => false,
            };
        },
        else => false,
    };
}

/// 判断类型模式在未实例化泛型上下文中因名义类型头不同且均为 final 而必然不匹配。
pub fn typePatternDefinitelyUnreachable(
    db: *analysis.Database,
    file: common.FileId,
    goal_ty: analysis.TypeId,
    pat_ty: analysis.TypeId,
) bool {
    if (isNothingType(db, pat_ty)) return true;
    if (analysis.subtype.isSubtype(db, file, goal_ty, pat_ty, pattern_subtype_opts) catch return false) return false;
    if (isSubtypeBoxed(db, file, goal_ty, pat_ty) catch return false) return true;
    const goal_data = db.types.get(goal_ty);
    const pat_data = db.types.get(pat_ty);
    if (goal_data == .nominal and pat_data == .nominal) {
        if (!analysis.DefId.eql(goal_data.nominal.def, pat_data.nominal.def)) {
            const goal_final = isFinalType(db, goal_ty) catch return false;
            const pat_final = isFinalType(db, pat_ty) catch return false;
            if (goal_final and pat_final) return true;
        }
    }
    return false;
}

/// 判断类型模式在给定选择器类型下是否可证明不可达。
fn typePatternUnreachable(
    db: *analysis.Database,
    file: common.FileId,
    goal_ty: analysis.TypeId,
    pat_ty: analysis.TypeId,
) bool {
    if (isNothingType(db, pat_ty)) return true;
    const generics = containsTypeParam(db, goal_ty) catch return false;
    if (generics) return false;
    const pat_generics = containsTypeParam(db, pat_ty) catch return false;
    if (pat_generics) return false;
    const opts = pattern_subtype_opts;
    const goal_sub_pat = analysis.subtype.isSubtype(db, file, goal_ty, pat_ty, opts) catch return false;
    if (goal_sub_pat) return false;
    if (isSubtypeBoxed(db, file, goal_ty, pat_ty) catch return false) return true;
    if (!isSealedLikeType(db, goal_ty) or !isSealedLikeType(db, pat_ty)) return false;
    const pat_sub_goal = analysis.subtype.isSubtype(db, file, pat_ty, goal_ty, opts) catch return false;
    return !pat_sub_goal;
}

/// 模式矩阵节点：规范化后的模式结构。
const MatPatKind = enum { wild, lit, ctor, tuple, type_, impossible, unknown_pat };

/// 规范化模式节点；子模式切片由分析 arena 持有。
const MatPat = struct {
    kind: MatPatKind,
    lit: ConstValue = .unit,
    def: analysis.DefId = undefined,
    ty: analysis.TypeId = undefined,
    subs: []const MatPat = &.{},
};

/// 模式矩阵行。
const MatRow = []const MatPat;

/// 枚举构造器可能载荷数量，供矩阵通配展开使用。
const VariantShape = struct {
    arity: u32 = 0,
    payload_ty: ?analysis.TypeId = null,
};

/// 读取枚举构造器形参数量与载荷类型。
fn variantShape(db: *analysis.Database, def: analysis.DefId) VariantShape {
    const ps = db.packageState(def.pkg) catch return .{};
    const sig = ps.callable_headers.get(def.idx) orelse return .{};
    return .{
        .arity = @intCast(sig.params.len),
        .payload_ty = if (sig.params.len == 1) sig.params[0].ty else null,
    };
}

/// 读取类型对应的枚举声明标识；非枚举返回 `null`。
fn enumDefOfType(db: *analysis.Database, ty: analysis.TypeId) ?analysis.DefId {
    const data = db.types.get(ty);
    if (data != .nominal) return null;
    const entry = db.getDef(data.nominal.def) catch return null;
    if (entry.kind == .enum_) return data.nominal.def;
    if (db.enumDeclOf(data.nominal.def) catch null) |decl_def| return decl_def;
    return null;
}

/// 按枚举类型与模式名称、载荷个数解析枚举构造器声明；歧义或缺失返回 `null`。
fn resolveCtorForPattern(
    ctx: *const PatternContext,
    pattern: *const common.HirPattern,
    sel_ty: ?analysis.TypeId,
    arg_count: usize,
) ?analysis.DefId {
    if (pattern.* == .enum_) {
        if (resolveEnumPatternDef(ctx, pattern)) |def| return def;
    }
    const name: []const u8 = switch (pattern.*) {
        .enum_ => enumPatternCtorName(pattern),
        .binding => |bp| bp.name.text,
        else => return null,
    };
    const sel_enum = if (sel_ty) |st| enumDefOfType(ctx.db, st) else null;
    const enum_def = sel_enum orelse return null;
    const entry = ctx.db.getDef(enum_def) catch return null;
    var found: ?analysis.DefId = null;
    var found_count: usize = 0;
    for (entry.members) |member| {
        const me = ctx.db.getDef(member) catch continue;
        if (me.kind != .enum_variant) continue;
        if (!std.mem.eql(u8, ctx.db.strings.get(me.name), name)) continue;
        const shape = variantShape(ctx.db, member);
        if (shape.arity != arg_count) continue;
        found = member;
        found_count += 1;
    }
    return if (found_count == 1) found else null;
}

/// 读取模式内类型标注的解析结果。
fn resolvedPatternType(ctx: *const PatternContext, tp: common.TypePattern) ?analysis.TypeId {
    if (ctx.rd) |rd| {
        if (rd.resolved_types.get(.{ .item = ctx.item, .hir = tp.ty.id() })) |ty| return ty;
    }
    if (ctx.tc) |tc| return tc.typeOf(tp.ty.id());
    return null;
}

/// 将枚举载荷类型按选择器名义类型实参实例化。
fn instantiatePayloadType(
    db: *analysis.Database,
    enum_ty: ?analysis.TypeId,
    enum_def: analysis.DefId,
    payload_ty: analysis.TypeId,
) analysis.TypeId {
    const ty = enum_ty orelse return payload_ty;
    const data = db.types.get(ty);
    if (data != .nominal) return payload_ty;
    const header = db.nominalHeaderOf(enum_def) catch return payload_ty;
    const args = db.types.getList(data.nominal.args);
    if (header.type_params.len == 0 or header.type_params.len != args.len) return payload_ty;
    return analysis.subtype.substituteNominalParams(db, payload_ty, header.type_params, args) catch payload_ty;
}

/// 将 HIR 模式规范化为矩阵节点；无法精确建模时返回 unknown_pat 保守节点。
fn normalizeMatPattern(
    alloc: std.mem.Allocator,
    ctx: *const PatternContext,
    pattern: *const common.HirPattern,
    goal_ty: ?analysis.TypeId,
) std.mem.Allocator.Error!MatPat {
    switch (pattern.*) {
        .wildcard => return .{ .kind = .wild },
        .binding => |bp| {
            if (resolveCtorForPattern(ctx, pattern, goal_ty, 0)) |def| {
                return .{ .kind = .ctor, .def = def, .subs = &.{} };
            }
            _ = bp;
            return .{ .kind = .wild };
        },
        .const_ => |cp| {
            const ev = ctx.evaluator orelse return .{ .kind = .unknown_pat };
            const value = (ev.eval(ev.ctx, cp.value) catch return error.OutOfMemory) orelse return .{ .kind = .unknown_pat };
            return .{ .kind = .lit, .lit = value };
        },
        .tuple => |tp| {
            var elem_goals: ?[]const analysis.TypeId = null;
            if (goal_ty) |gt| {
                const data = ctx.db.types.get(gt);
                if (data == .tuple) {
                    const elems = ctx.db.types.getList(data.tuple);
                    if (elems.len == tp.elements.len) elem_goals = elems;
                }
            }
            const subs = try alloc.alloc(MatPat, tp.elements.len);
            for (tp.elements, 0..) |*el, idx| {
                const sub_goal: ?analysis.TypeId = if (elem_goals) |eg| eg[idx] else null;
                const sub = try normalizeMatPattern(alloc, ctx, el, sub_goal);
                if (sub.kind == .impossible) return sub;
                subs[idx] = sub;
            }
            return .{ .kind = .tuple, .subs = subs };
        },
        .enum_ => |ep| {
            const def = resolveCtorForPattern(ctx, pattern, goal_ty, ep.args.len) orelse return .{ .kind = .unknown_pat };
            const shape = variantShape(ctx.db, def);
            if (shape.arity != ep.args.len) return .{ .kind = .unknown_pat };
            var payload_ty: ?analysis.TypeId = if (shape.arity == 1) shape.payload_ty else null;
            if (payload_ty) |pty| {
                const enum_def = if (ctx.db.getDef(def) catch null) |ce| ce.owner orelse def else def;
                const enum_ty = if (goal_ty) |gt| blk: {
                    const gd = ctx.db.types.get(gt);
                    break :blk if (gd == .nominal) gt else null;
                } else null;
                payload_ty = instantiatePayloadType(ctx.db, enum_ty, enum_def, pty);
            }
            const subs = try alloc.alloc(MatPat, ep.args.len);
            for (ep.args, 0..) |*arg, idx| {
                const sub_goal: ?analysis.TypeId = if (shape.arity == 1 and idx == 0) payload_ty else null;
                const sub = try normalizeMatPattern(alloc, ctx, arg, sub_goal);
                if (sub.kind == .impossible) return sub;
                subs[idx] = sub;
            }
            return .{ .kind = .ctor, .def = def, .subs = subs };
        },
        .typed => |tp| {
            const pat_ty = resolvedPatternType(ctx, tp) orelse return .{ .kind = .unknown_pat };
            if (isUnknownType(ctx.db, pat_ty)) return .{ .kind = .unknown_pat };
            if (isNothingType(ctx.db, pat_ty)) return .{ .kind = .impossible };
            if (goal_ty) |gt| {
                if (isUnknownType(ctx.db, gt)) return .{ .kind = .unknown_pat };
                const opts = pattern_subtype_opts;
                const goal_sub = analysis.subtype.isSubtype(ctx.db, ctx.file, gt, pat_ty, opts) catch |err| switch (err) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => null,
                };
                if (goal_sub) |is_sub| {
                    if (is_sub) return .{ .kind = .wild };
                }
                if (typePatternUnreachable(ctx.db, ctx.file, gt, pat_ty)) return .{ .kind = .impossible };
            }
            return .{ .kind = .type_, .ty = pat_ty };
        },
        .except_type, .command_type => return .{ .kind = .unknown_pat },
    }
}

/// 有限代数类型的构造器描述。
const MatCtor = union(enum) {
    lit: ConstValue,
    ctor: analysis.DefId,
    tuple,
};

/// 单个构造器及其子目标类型。
const MatCtorInfo = struct {
    spec: MatCtor,
    arg_goals: []const ?analysis.TypeId,
};

/// 判断枚举声明是否带有 `...` 未穷尽标记。
fn enumIsNonExhaustive(db: *analysis.Database, enum_def: analysis.DefId) bool {
    const entry = db.getDef(enum_def) catch return false;
    const origin = entry.origin orelse return false;
    switch (origin) {
        .top_item => |ti| {
            const lf = db.lower(ti.file) catch return false;
            if (ti.item.index() >= lf.lowered_items.len) return false;
            const top = analysis.resolve_package.unwrapMacroItem(lf.lowered_items[ti.item.index()].item);
            return if (top.* == .enum_) top.enum_.is_non_exhaustive else false;
        },
        .member => |mi| {
            const lf = db.lower(mi.file) catch return false;
            if (mi.item.index() >= lf.lowered_items.len) return false;
            const top = analysis.resolve_package.unwrapMacroItem(lf.lowered_items[mi.item.index()].item);
            const member = analysis.resolve_package.getContainerMember(top, mi.member_idx) orelse return false;
            const item = analysis.resolve_package.unwrapMacroItem(member);
            return if (item.* == .enum_) item.enum_.is_non_exhaustive else false;
        },
        else => return false,
    }
}

/// 返回类型的有限构造器集合；非有限或未知类型返回 `null`。
fn constructorsOfType(
    alloc: std.mem.Allocator,
    db: *analysis.Database,
    ty: analysis.TypeId,
) std.mem.Allocator.Error!?[]const MatCtorInfo {
    switch (db.types.get(ty)) {
        .prim => |prim| {
            if (prim == .bool_) {
                const ctors = try alloc.alloc(MatCtorInfo, 2);
                ctors[0] = .{ .spec = .{ .lit = .{ .bool_ = false } }, .arg_goals = &.{} };
                ctors[1] = .{ .spec = .{ .lit = .{ .bool_ = true } }, .arg_goals = &.{} };
                return ctors;
            }
            if (prim == .unit) {
                const ctors = try alloc.alloc(MatCtorInfo, 1);
                ctors[0] = .{ .spec = .{ .lit = .unit }, .arg_goals = &.{} };
                return ctors;
            }
            return null;
        },
        .tuple => |list| {
            const elems = db.types.getList(list);
            const arg_goals = try alloc.alloc(?analysis.TypeId, elems.len);
            for (elems, 0..) |elem, idx| arg_goals[idx] = elem;
            const ctors = try alloc.alloc(MatCtorInfo, 1);
            ctors[0] = .{ .spec = .tuple, .arg_goals = arg_goals };
            return ctors;
        },
        .nominal => |nom| {
            const enum_def = enumDefOfType(db, ty) orelse return null;
            if (enumIsNonExhaustive(db, enum_def)) return null;
            const entry = db.getDef(enum_def) catch return null;
            const header = db.nominalHeaderOf(enum_def) catch null;
            const sel_args = db.types.getList(nom.args);
            var list: std.ArrayListUnmanaged(MatCtorInfo) = .empty;
            for (entry.members) |member| {
                const me = db.getDef(member) catch continue;
                if (me.kind != .enum_variant) continue;
                const shape = variantShape(db, member);
                const arg_goals = try alloc.alloc(?analysis.TypeId, shape.arity);
                for (arg_goals) |*goal| goal.* = null;
                if (shape.arity == 1) {
                    if (shape.payload_ty) |pty| {
                        var instantiated = pty;
                        if (header) |nh| {
                            if (nh.type_params.len == sel_args.len and nh.type_params.len > 0) {
                                instantiated = analysis.subtype.substituteNominalParams(db, pty, nh.type_params, sel_args) catch pty;
                            }
                        }
                        arg_goals[0] = instantiated;
                    }
                }
                try list.append(alloc, .{ .spec = .{ .ctor = member }, .arg_goals = arg_goals });
            }
            return try list.toOwnedSlice(alloc);
        },
        else => return null,
    }
}

/// 读取模式构造器（枚举或元组）的子目标类型。
fn patternCtorArgGoals(
    alloc: std.mem.Allocator,
    db: *analysis.Database,
    goal_ty: ?analysis.TypeId,
    def: ?analysis.DefId,
    arity: usize,
) std.mem.Allocator.Error![]const ?analysis.TypeId {
    const goals = try alloc.alloc(?analysis.TypeId, arity);
    for (goals) |*goal| goal.* = null;
    if (def) |ctor_def| {
        if (goal_ty) |gt| {
            const data = db.types.get(gt);
            if (data == .nominal) {
                const enum_def = enumDefOfType(db, gt) orelse ctor_def;
                const shape = variantShape(db, ctor_def);
                if (shape.arity == arity and arity == 1) {
                    if (shape.payload_ty) |pty| goals[0] = instantiatePayloadType(db, gt, enum_def, pty);
                }
            }
        }
    } else if (goal_ty) |gt| {
        const data = db.types.get(gt);
        if (data == .tuple) {
            const elems = db.types.getList(data.tuple);
            if (elems.len == arity) {
                for (elems, 0..) |elem, idx| goals[idx] = elem;
            }
        }
    }
    return goals;
}

/// 判断矩阵头是否含无法分析的 unknown_pat 节点。
fn matrixHasOpaqueHead(matrix: []const MatRow) bool {
    for (matrix) |row| {
        if (row.len > 0 and row[0].kind == .unknown_pat) return true;
    }
    return false;
}

/// 特化矩阵：保留与构造器匹配的行并展开其子模式。
fn specializeMatrix(
    alloc: std.mem.Allocator,
    db: *analysis.Database,
    matrix: []const MatRow,
    ctor: MatCtorInfo,
) std.mem.Allocator.Error![]const MatRow {
    var out: std.ArrayListUnmanaged(MatRow) = .empty;
    for (matrix) |row| {
        try appendSpecializedRowDb(alloc, db, &out, row, ctor);
    }
    return try out.toOwnedSlice(alloc);
}

/// 带数据库上下文的单行特化。
fn appendSpecializedRowDb(
    alloc: std.mem.Allocator,
    db: *analysis.Database,
    out: *std.ArrayListUnmanaged(MatRow),
    row: MatRow,
    ctor: MatCtorInfo,
) std.mem.Allocator.Error!void {
    if (row.len == 0) return;
    const head = row[0];
    switch (head.kind) {
        .impossible, .unknown_pat, .type_ => return,
        .wild => {
            const arity = ctor.arg_goals.len;
            const new_row = try alloc.alloc(MatPat, arity + row.len - 1);
            for (0..arity) |idx| new_row[idx] = .{ .kind = .wild };
            @memcpy(new_row[arity..], row[1..]);
            try out.append(alloc, new_row);
        },
        .lit => switch (ctor.spec) {
            .lit => |cl| if (constValueEqual(db, head.lit, cl)) {
                const new_row = try alloc.alloc(MatPat, row.len - 1);
                @memcpy(new_row, row[1..]);
                try out.append(alloc, new_row);
            },
            else => {},
        },
        .ctor => switch (ctor.spec) {
            .ctor => |cd| if (analysis.DefId.eql(head.def, cd)) {
                const arity = head.subs.len;
                const new_row = try alloc.alloc(MatPat, arity + row.len - 1);
                @memcpy(new_row[0..arity], head.subs);
                @memcpy(new_row[arity..], row[1..]);
                try out.append(alloc, new_row);
            },
            else => {},
        },
        .tuple => switch (ctor.spec) {
            .tuple => {
                const arity = head.subs.len;
                const new_row = try alloc.alloc(MatPat, arity + row.len - 1);
                @memcpy(new_row[0..arity], head.subs);
                @memcpy(new_row[arity..], row[1..]);
                try out.append(alloc, new_row);
            },
            else => {},
        },
    }
}

/// 递归判定模式向量相对矩阵是否存在见证（即模式是否可达）。
fn patternUseful(
    alloc: std.mem.Allocator,
    db: *analysis.Database,
    file: common.FileId,
    matrix: []const MatRow,
    vec: []const MatPat,
    goals: []const ?analysis.TypeId,
    depth: u32,
) std.mem.Allocator.Error!bool {
    if (depth > 24) return true;
    if (vec.len == 0) return matrix.len == 0;
    if (matrixHasOpaqueHead(matrix)) return true;
    for (vec) |pat| if (pat.kind == .impossible) return false;
    if (matrix.len == 0) return vec[0].kind != .unknown_pat;

    const head = vec[0];
    const goal = goals[0];
    switch (head.kind) {
        .impossible => return false,
        .unknown_pat => return true,
        .lit => {
            const ctor = MatCtorInfo{ .spec = .{ .lit = head.lit }, .arg_goals = &.{} };
            const specialized = try specializeMatrix(alloc, db, matrix, ctor);
            return patternUseful(alloc, db, file, specialized, vec[1..], goals[1..], depth + 1);
        },
        .ctor => {
            const arity = head.subs.len;
            const arg_goals = try patternCtorArgGoals(alloc, db, goal, head.def, arity);
            const ctor = MatCtorInfo{ .spec = .{ .ctor = head.def }, .arg_goals = arg_goals };
            const specialized = try specializeMatrix(alloc, db, matrix, ctor);
            const new_vec = try alloc.alloc(MatPat, arity + vec.len - 1);
            @memcpy(new_vec[0..arity], head.subs);
            @memcpy(new_vec[arity..], vec[1..]);
            const new_goals = try alloc.alloc(?analysis.TypeId, arity + goals.len - 1);
            @memcpy(new_goals[0..arity], arg_goals);
            @memcpy(new_goals[arity..], goals[1..]);
            return patternUseful(alloc, db, file, specialized, new_vec, new_goals, depth + 1);
        },
        .tuple => {
            const arity = head.subs.len;
            const arg_goals = try patternCtorArgGoals(alloc, db, goal, null, arity);
            const ctor = MatCtorInfo{ .spec = .tuple, .arg_goals = arg_goals };
            const specialized = try specializeMatrix(alloc, db, matrix, ctor);
            const new_vec = try alloc.alloc(MatPat, arity + vec.len - 1);
            @memcpy(new_vec[0..arity], head.subs);
            @memcpy(new_vec[arity..], vec[1..]);
            const new_goals = try alloc.alloc(?analysis.TypeId, arity + goals.len - 1);
            @memcpy(new_goals[0..arity], arg_goals);
            @memcpy(new_goals[arity..], goals[1..]);
            return patternUseful(alloc, db, file, specialized, new_vec, new_goals, depth + 1);
        },
        .wild => {
            const finite = try constructorsOfType(alloc, db, goal orelse return defaultWildUseful(alloc, db, file, matrix, vec, goals, depth));
            if (finite) |ctors| {
                for (ctors) |ctor| {
                    const specialized = try specializeMatrix(alloc, db, matrix, ctor);
                    const arity = ctor.arg_goals.len;
                    const new_vec = try alloc.alloc(MatPat, arity + vec.len - 1);
                    for (0..arity) |idx| new_vec[idx] = .{ .kind = .wild };
                    @memcpy(new_vec[arity..], vec[1..]);
                    const new_goals = try alloc.alloc(?analysis.TypeId, arity + goals.len - 1);
                    @memcpy(new_goals[0..arity], ctor.arg_goals);
                    @memcpy(new_goals[arity..], goals[1..]);
                    if (try patternUseful(alloc, db, file, specialized, new_vec, new_goals, depth + 1)) return true;
                }
                return false;
            }
            return defaultWildUseful(alloc, db, file, matrix, vec, goals, depth);
        },
        .type_ => {
            const pty = head.ty;
            var wild_vec = try alloc.alloc(MatPat, vec.len);
            @memcpy(wild_vec, vec);
            wild_vec[0] = .{ .kind = .wild };
            if (!(try patternUseful(alloc, db, file, matrix, wild_vec, goals, depth + 1))) return false;
            var out: std.ArrayListUnmanaged(MatRow) = .empty;
            for (matrix) |row| {
                if (row.len == 0) continue;
                const row_head = row[0];
                switch (row_head.kind) {
                    .wild => {
                        const new_row = try alloc.alloc(MatPat, row.len - 1);
                        @memcpy(new_row, row[1..]);
                        try out.append(alloc, new_row);
                    },
                    .type_ => {
                        const qty = row_head.ty;
                        const covered = analysis.subtype.isSubtype(db, file, pty, qty, pattern_subtype_opts) catch false;
                        if (covered) {
                            const new_row = try alloc.alloc(MatPat, row.len - 1);
                            @memcpy(new_row, row[1..]);
                            try out.append(alloc, new_row);
                        }
                    },
                    else => {},
                }
            }
            const specialized = try out.toOwnedSlice(alloc);
            return patternUseful(alloc, db, file, specialized, vec[1..], goals[1..], depth + 1);
        },
    }
}

/// 无限或未知类型上通配模式的默认矩阵判定：仅通配行覆盖新值。
fn defaultWildUseful(
    alloc: std.mem.Allocator,
    db: *analysis.Database,
    file: common.FileId,
    matrix: []const MatRow,
    vec: []const MatPat,
    goals: []const ?analysis.TypeId,
    depth: u32,
) std.mem.Allocator.Error!bool {
    var out: std.ArrayListUnmanaged(MatRow) = .empty;
    for (matrix) |row| {
        if (row.len == 0 or row[0].kind != .wild) continue;
        const new_row = try alloc.alloc(MatPat, row.len - 1);
        @memcpy(new_row, row[1..]);
        try out.append(alloc, new_row);
    }
    const default_matrix = try out.toOwnedSlice(alloc);
    return patternUseful(alloc, db, file, default_matrix, vec[1..], goals[1..], depth + 1);
}

/// 结构模式矩阵中单个分支的可达性结论。
pub const StructuralCaseDecision = struct {
    case_unreachable: bool = false,
    alternatives: []const bool = &.{},
};

/// 判定 `match` 各分支在结构矩阵（不依赖选择器具体值）下的可达性。
///
/// 指针内存约定：外层切片与每个分支的 `alternatives` 切片均由 `alloc` 分配；
/// 调用者须使用 `deinitStructuralMatchCases(alloc, decisions)` 释放全部内存。
pub fn analyzeStructuralMatchCases(
    alloc: std.mem.Allocator,
    ctx: *const PatternContext,
    match_expr: *const common.MatchExpr,
    selector_ty: analysis.TypeId,
) std.mem.Allocator.Error![]StructuralCaseDecision {
    const out = try alloc.alloc(StructuralCaseDecision, match_expr.cases.len);
    for (out) |*entry| entry.* = .{};
    errdefer {
        for (out) |entry| {
            if (entry.alternatives.len > 0) alloc.free(entry.alternatives);
        }
        alloc.free(out);
    }
    if (isUnknownType(ctx.db, selector_ty)) return out;

    var arena = std.heap.ArenaAllocator.init(alloc);
    defer arena.deinit();
    const work = arena.allocator();
    var main_rows: std.ArrayListUnmanaged(MatRow) = .empty;

    for (match_expr.cases, 0..) |mc, case_idx| {
        const pc = switch (mc) {
            .pattern => |value| value,
            .expr => continue,
        };
        if (pc.patterns.len == 0) continue;
        const alt_unreachable = try alloc.alloc(bool, pc.patterns.len);
        out[case_idx].alternatives = alt_unreachable;
        @memset(alt_unreachable, false);
        var work_rows: std.ArrayListUnmanaged(MatRow) = .empty;
        try work_rows.appendSlice(work, main_rows.items);
        var case_rows: std.ArrayListUnmanaged(MatRow) = .empty;
        var any_useful = false;
        for (pc.patterns, 0..) |*pat, alt_idx| {
            const mp = try normalizeMatPattern(work, ctx, pat, selector_ty);
            if (mp.kind == .impossible) {
                alt_unreachable[alt_idx] = true;
                continue;
            }
            const single = try work.alloc(MatPat, 1);
            single[0] = mp;
            const single_goals = try work.alloc(?analysis.TypeId, 1);
            single_goals[0] = selector_ty;
            const useful = try patternUseful(work, ctx.db, ctx.file, work_rows.items, single, single_goals, 0);
            if (!useful) {
                alt_unreachable[alt_idx] = true;
                continue;
            }
            any_useful = true;
            const row = try work.alloc(MatPat, 1);
            row[0] = mp;
            try work_rows.append(work, row);
            try case_rows.append(work, row);
        }
        if (pc.guard == null and any_useful) {
            try main_rows.appendSlice(work, case_rows.items);
        }
        out[case_idx].case_unreachable = !any_useful;
    }
    return out;
}

/// 释放 `analyzeStructuralMatchCases` 返回的结构可达性结论及其全部子切片。
///
/// `alloc` 必须与构建时使用的分配器一致；空切片安全。
pub fn deinitStructuralMatchCases(
    alloc: std.mem.Allocator,
    decisions: []const StructuralCaseDecision,
) void {
    for (decisions) |decision| {
        if (decision.alternatives.len > 0) alloc.free(decision.alternatives);
    }
    if (decisions.len > 0) alloc.free(decisions);
}

/// 判断枚举模式载荷中是否含元组或枚举等复合子模式。
pub fn patternPayloadHasContainer(pattern: *const common.HirPattern) bool {
    return switch (pattern.*) {
        .enum_ => |ep| blk: {
            for (ep.args) |*arg| {
                switch (arg.*) {
                    .tuple, .enum_ => break :blk true,
                    else => {},
                }
            }
            break :blk false;
        },
        .binding => true,
        else => false,
    };
}

/// 判断模式内部是否嵌套枚举子模式；对应 cjc 中无法降级为表匹配的嵌套枚举模式。
pub fn patternHasNestedEnum(pattern: *const common.HirPattern) bool {
    return switch (pattern.*) {
        .enum_ => |ep| blk: {
            for (ep.args) |*arg| {
                if (arg.* == .enum_ or patternHasNestedEnum(arg)) break :blk true;
            }
            break :blk false;
        },
        .tuple => |tp| blk: {
            for (tp.elements) |*el| if (patternHasNestedEnum(el)) break :blk true;
            break :blk false;
        },
        else => false,
    };
}

/// 判断载荷子模式是否会在 CHIR 常量分析中生成条件分支；绑定与通配符不生成分支。
fn patternProducesCondition(pattern: *const common.HirPattern) bool {
    return switch (pattern.*) {
        .const_, .enum_, .typed => true,
        .tuple => |tp| blk: {
            for (tp.elements) |*el| if (patternProducesCondition(el)) break :blk true;
            break :blk false;
        },
        else => false,
    };
}

/// 判断枚举模式在标签检查后是否仍有载荷条件分支；常量失败时 cjc 会沿该分支链继续告警后续分支。
pub fn enumPatternHasBranchingPayload(pattern: *const common.HirPattern) bool {
    return switch (pattern.*) {
        .enum_ => |ep| blk: {
            if (ep.args.len == 0) break :blk false;
            for (ep.args) |*arg| if (patternProducesCondition(arg)) break :blk true;
            break :blk false;
        },
        else => false,
    };
}

/// 判断模式顶层构造器是否与常量选择器的构造器同类，用于选择或模式中的具体失败子模式。
pub fn patternTopCtorMatchesValue(
    ctx: *const PatternContext,
    pattern: *const common.HirPattern,
    value: ConstValue,
    sel_ty: ?analysis.TypeId,
) bool {
    const value_def = enumValueDef(value) orelse {
        return switch (pattern.*) {
            .enum_, .binding, .tuple, .const_, .typed, .wildcard => true,
            else => false,
        };
    };
    return switch (pattern.*) {
        .enum_, .binding => blk: {
            const arg_count: usize = if (pattern.* == .enum_) pattern.enum_.args.len else 0;
            const def = resolveCtorForPattern(ctx, pattern, sel_ty, arg_count) orelse switch (pattern.*) {
                .binding => |bp| blk2: {
                    const entry = ctx.db.getDef(value_def) catch break :blk2 null;
                    const owner = entry.owner orelse break :blk2 null;
                    const owner_entry = ctx.db.getDef(owner) catch break :blk2 null;
                    for (owner_entry.members) |member| {
                        const me = ctx.db.getDef(member) catch continue;
                        if (me.kind != .enum_variant) continue;
                        if (std.mem.eql(u8, ctx.db.strings.get(me.name), bp.name.text)) break :blk2 member;
                    }
                    break :blk2 null;
                },
                else => null,
            };
            break :blk if (def) |d| analysis.DefId.eql(d, value_def) else false;
        },
        .tuple => switch (value) {
            .tuple => true,
            else => false,
        },
        .const_, .typed, .wildcard => true,
        else => false,
    };
}

test "模式常量匹配与常量选择器分支有用性" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\enum Color {
        \\    | Red
        \\    | Blue(Int64)
        \\}
        \\
        \\func f(c: Color): Int64 {
        \\    match (c) {
        \\        case Red => 1
        \\        case Blue(x) => x
        \\    }
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/pattern.cj", src, .{});
    const lowered = try db.lower(file);
    const rd = try db.resolve(file);
    const item = common.ItemId.fromIndex(1);
    const tc = try db.typeCheckItem(.{ .file = file, .item = item });
    const ps = try db.packageState(rd.pkg_id);
    const color_def = ps.lookupTop(try db.strings.intern("Color"))[0].def;
    const color_entry = try db.getDef(color_def);
    var red_def: ?analysis.DefId = null;
    var blue_def: ?analysis.DefId = null;
    for (color_entry.members) |member| {
        const me = try db.getDef(member);
        if (std.mem.eql(u8, db.strings.get(me.name), "Red")) red_def = member;
        if (std.mem.eql(u8, db.strings.get(me.name), "Blue")) blue_def = member;
    }
    const ctx: PatternContext = .{
        .db = &db,
        .file = file,
        .item = item,
        .rd = rd,
        .tc = tc,
    };
    const match_expr: *const common.MatchExpr = blk: {
        const li = lowered.lowered_items[item.index()];
        for (li.exprs) |expr| {
            if (expr.* == .match_expr) break :blk &expr.match_expr;
        }
        return error.TestUnexpectedResult;
    };
    const red_val: ConstValue = .{ .enum_ctor = .{ .def = red_def.?, .args = &.{} } };
    const blue_val: ConstValue = .{ .enum_ctor = .{ .def = blue_def.?, .args = &.{.{ .int = analysis.const_value.IntValue.fromI128(7, .int64, .default, db.config.target) }} } };
    const decisions = try analyzeMatchCases(gpa, &ctx, match_expr, blue_val);
    defer gpa.free(decisions);
    try std.testing.expectEqual(@as(usize, 2), decisions.len);
    try std.testing.expectEqual(PatternUsefulness.@"unreachable", decisions[0].usefulness);
    try std.testing.expectEqual(PatternUsefulness.useful, decisions[1].usefulness);
    try std.testing.expectEqual(MatchResult.matches, decisions[1].match_result.?);

    const decisions_red = try analyzeMatchCases(gpa, &ctx, match_expr, red_val);
    defer gpa.free(decisions_red);
    try std.testing.expectEqual(PatternUsefulness.useful, decisions_red[0].usefulness);
    try std.testing.expectEqual(PatternUsefulness.@"unreachable", decisions_red[1].usefulness);

    const color_ty = try db.types.intern(.{ .nominal = .{ .def = color_def, .args = analysis.TypeListId.empty } });
    const structural = try analyzeStructuralMatchCases(gpa, &ctx, match_expr, color_ty);
    defer deinitStructuralMatchCases(gpa, structural);
    try std.testing.expectEqual(@as(usize, 2), structural.len);
    try std.testing.expect(structural[1].alternatives.len == 1);
}

/// 在失败分配器下运行结构模式可达性分析并释放返回切片，用于校验分配失败路径不泄漏。
fn structuralMatchAllocFailure(alloc: std.mem.Allocator) !void {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const src =
        \\enum Color {
        \\    | Red
        \\    | Blue(Int64)
        \\}
        \\func f(c: Color): Int64 {
        \\    match (c) {
        \\        case Red => 1
        \\        case Blue(x) => x
        \\    }
        \\}
    ;
    const file = try db.addWorkspaceFile("/flow/pattern_alloc.cj", src, .{});
    const lowered = try db.lower(file);
    const rd = try db.resolve(file);
    const item = common.ItemId.fromIndex(1);
    const tc = try db.typeCheckItem(.{ .file = file, .item = item });
    const ps = try db.packageState(rd.pkg_id);
    const color_def = ps.lookupTop(try db.strings.intern("Color"))[0].def;
    const color_ty = try db.types.intern(.{ .nominal = .{ .def = color_def, .args = analysis.TypeListId.empty } });
    const match_expr: *const common.MatchExpr = blk: {
        for (lowered.lowered_items[item.index()].exprs) |expr| {
            if (expr.* == .match_expr) break :blk &expr.match_expr;
        }
        return error.TestUnexpectedResult;
    };
    const ctx: PatternContext = .{ .db = &db, .file = file, .item = item, .rd = rd, .tc = tc };
    const decisions = try analyzeStructuralMatchCases(alloc, &ctx, match_expr, color_ty);
    defer deinitStructuralMatchCases(alloc, decisions);
    try std.testing.expectEqual(@as(usize, 2), decisions.len);
}

test "analyzeStructuralMatchCases 在任意分配失败点不泄漏" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, structuralMatchAllocFailure, .{});
}

test "constValueEqual 区分正零与负零并保持同值浮点相等" {
    const gpa = std.testing.allocator;
    var db = try analysis.Database.init(gpa, .{});
    defer db.deinit();
    const pos_zero: f64 = 0.0;
    const neg_zero: f64 = @bitCast(@as(u64, 0x8000000000000000));
    const pos_value: ConstValue = .{ .float = .{ .value = pos_zero, .prim = .float64 } };
    const neg_value: ConstValue = .{ .float = .{ .value = neg_zero, .prim = .float64 } };
    const same_value: ConstValue = .{ .float = .{ .value = 0.0, .prim = .float64 } };
    const other_value: ConstValue = .{ .float = .{ .value = 1.5, .prim = .float64 } };
    const other_same: ConstValue = .{ .float = .{ .value = 1.5, .prim = .float64 } };
    try std.testing.expect(constValueEqual(&db, pos_value, same_value));
    try std.testing.expect(!constValueEqual(&db, pos_value, neg_value));
    try std.testing.expect(!constValueEqual(&db, neg_value, pos_value));
    try std.testing.expect(constValueEqual(&db, other_value, other_same));
}
