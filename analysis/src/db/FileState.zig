// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 平台错误集合、单文件版本化查询内存池（`FileQueryState`）与声明头摘要指纹（`FileDeclFingerprint`）。

const std = @import("std");
const common = @import("common");
const frontend = @import("frontend");
const ids = @import("../ids.zig");
const scope_mod = @import("../resolve/scope.zig");
const checker_mod = @import("../typeck/checker.zig");
const expansion_mod = @import("../macro/Expansion.zig");
const preload_format = @import("../preload/Format.zig");
const compact_state = @import("CompactState.zig");

const PackageId = ids.PackageId;
const FileResolveData = scope_mod.FileResolveData;
const ItemTypeckData = checker_mod.ItemTypeckData;
const ExpansionRecord = expansion_mod.ExpansionRecord;

/// 平台级错误：仅用于句柄无效、参数范围非法或内存耗尽。
/// 仓颉源码语法与语义缺陷一律产出 `common.Diagnostic` 与 `TypeInterner.err_ty`。
pub const PlatformError =
    common.source.Error ||
    frontend.lexer.Lexer.Error ||
    preload_format.Format.Error ||
    error{
        InvalidPackageId,
        InvalidDefId,
        InvalidScopeId,
        InvalidItemId,
        /// 包内有文件尚未完成展开。展开只由写路径推进，读路径遇到这个错误说明调用方
        /// 直接读了一个未经过 `addWorkspaceFile`/`addExternalFile`/`updateFile` 的文件。
        ExpansionNotPrepared,
        /// `typeCheckItem` 连续三轮都因 `sema_arena` 重置而拿不到稳定结果。
        TypeCheckNotConverging,
        /// 连续重入同一文件的 `parse` 或 `allDiagnostics`（例如外部 lint 回调内再次查询同一文件）。
        /// 重入会破坏调用方正在借用的文件状态或 `diag_arena`，因此被显式拒绝。
        ReentrantQuery,
        /// 文件已压缩为符号态，请求依赖 CST/HIR/文本或已销毁包状态的查询。
        FileCompacted,
        /// 恢复文本与压缩时记录的文本指纹不一致。
        ContentMismatch,
    };

/// 文件存储态公开视图。
pub const FileStorageState = struct {
    residence: compact_state.Residence,
    text_resident: bool,
};

/// 单次宏调用名的解析结果。
///
/// 由写路径在 `ensureExpansions` 里对每个调用点解析一次后落盘（分配于 `expansion_arena`），
/// 展开（宏包绑定与根提交）和 `resolveFile`（早绑定与诊断）都只读这份结果，不再各自重解析。
pub const MacroCallResolution = struct {
    /// 调用所在的顶层声明项。
    item: common.ItemId,
    /// 调用节点在项内 HIR 中的句柄。
    hir: common.HirId,
    /// 宏名（末段名字）在源文件中的字节区间，诊断与段级定位以此为准。
    name_range: common.TextRange,
    /// 解析命中时宏定义声明原名的末段；别名导入调用下与调用点可见拼写不同，
    /// 供 `refreshMacroDefId` 按声明原名校验宏定义世代。未命中宏定义时为空串。
    ///
    /// 借用自 `StringInterner`（其文本随 `Database.deinit` 统一释放），不归本结构或
    /// `expansion_arena` 所有，调用方不得释放。
    symbol_name: []const u8 = "",
    /// 解析结果；`same_package` 表示单段调用名命中了本包声明的宏名。
    result: union(enum) {
        /// 解析到唯一的宏定义。
        found: ids.DefId,
        /// 恰好两个同形参个数的同名候选（二义）。
        ambiguous,
        /// 仅存在单个同名候选，但调用无属性而定义需要属性参数（2 形参）。
        expect_attributed,
        /// 仅存在单个同名候选，但调用带属性而定义只接受普通输入（1 形参）。
        expect_plain,
        /// 没有候选。
        not_found,
        /// 宏定义与宏调用位于同一包（编译器不允许，`src/Macro/MacroExpansion.cpp:37-52`）。
        same_package,
        /// 解析为自定义注解类（由 `@Annotation` 修饰），不参与宏展开，交由语义分析校验。
        custom_annotation,
    },
};

/// 128 位声明头摘要指纹。
///
/// 覆盖 `PackageHeader`、`FeaturesDirective`、`ImportItem` 列表，以及本文件全部非局部声明的
/// 名称、修饰符、泛型形参列表、父类型列表、`where` 约束、显式类型标注结构、成员排列顺序与
/// 前导文档注释 `doc_comment`（不含函数体内部语句、源码字节区间与普通注释）。
pub const FileDeclFingerprint = u128;

const DualHasher = struct {
    h0: std.hash.Wyhash,
    h1: std.hash.Wyhash,

    /// 初始化双路 64 位哈希器以产生 128 位指纹。
    inline fn init() DualHasher {
        return .{
            .h0 = std.hash.Wyhash.init(0x9e3779b97f4a7c15),
            .h1 = std.hash.Wyhash.init(0xbf58476d1ce4e5b9),
        };
    }

    /// 混入字节切片。
    inline fn update(self: *DualHasher, bytes: []const u8) void {
        self.h0.update(bytes);
        self.h1.update(bytes);
    }

    /// 混入单个字节标记。
    inline fn tag(self: *DualHasher, byte: u8) void {
        self.update(&.{byte});
    }

    /// 混入定宽整数。
    inline fn int(self: *DualHasher, v: u64) void {
        self.update(std.mem.asBytes(&v));
    }

    /// 混入带长度前缀的字符串切片，避免边界拼接碰撞。
    inline fn str(self: *DualHasher, text: []const u8) void {
        self.int(@intCast(text.len));
        self.update(text);
    }

    /// 混入 HIR 名称（包含 `is_raw` 标记，不含字节区间）。
    inline fn name(self: *DualHasher, n: common.Name) void {
        self.tag(@intFromBool(n.is_raw));
        self.str(n.text);
    }

    /// 输出最终 128 位摘要指纹。
    inline fn final(self: *DualHasher) FileDeclFingerprint {
        const lo: u128 = self.h0.final();
        const hi: u128 = self.h1.final();
        return (hi << 64) | lo;
    }
};

/// 结合无损语法树与 `LoweredFile` 计算单文件声明头摘要指纹（含各声明前导文档注释）。
pub fn computeDeclFingerprint(
    syntax_tree: common.SyntaxTree,
    lowered: *const frontend.LoweredFile,
) FileDeclFingerprint {
    var h = DualHasher.init();
    const hf = lowered.hir_file;

    // 1. 包声明头
    if (hf.package) |pkg| {
        h.tag(1);
        h.tag(if (pkg.modifier) |m| @backingInt(m) else 0xFF);
        h.tag(@intFromBool(pkg.is_macro));
        if (pkg.org) |org| {
            h.tag(1);
            h.name(org);
        } else {
            h.tag(0);
        }
        h.int(@intCast(pkg.name.len));
        for (pkg.name) |seg| h.name(seg);
    } else {
        h.tag(0);
    }

    // 2. 特性指令
    if (hf.features) |feats| {
        h.tag(1);
        h.int(@intCast(feats.features.len));
        for (feats.features) |fid| {
            h.int(@intCast(fid.segments.len));
            for (fid.segments) |seg| h.name(seg);
        }
    } else {
        h.tag(0);
    }

    // 3. 导入列表
    h.int(@intCast(hf.imports.len));
    for (hf.imports) |imp| hashImport(&h, imp);

    // 4. 顶层非局部声明头
    h.int(@intCast(hf.items.len));
    for (hf.items) |*item| hashItemHeader(&h, item);

    // 5. 声明级前导文档注释（仅扫描顶层与成员声明体，不深入函数体或语句块）
    hashDeclDocComments(&h, syntax_tree.tree.root);

    return h.final();
}

/// 递归哈希单条 `ImportItem` 结构。
fn hashImport(h: *DualHasher, imp: common.ImportItem) void {
    hashAnnotations(h, imp.annotations);
    h.tag(if (imp.modifier) |m| @backingInt(m) else 0xFF);
    if (imp.org) |org| {
        h.tag(1);
        h.name(org);
    } else {
        h.tag(0);
    }
    h.int(@intCast(imp.prefix.len));
    for (imp.prefix) |seg| h.name(seg);
    h.tag(@backingInt(std.meta.activeTag(imp.kind)));
    switch (imp.kind) {
        .single => |n| h.name(n),
        .alias => |a| {
            h.name(a.name);
            h.name(a.alias);
        },
        .glob => {},
        .group => |items| {
            h.int(@intCast(items.len));
            for (items) |sub| hashImport(h, sub);
        },
    }
}

/// 哈希修饰符切片。
fn hashModifiers(h: *DualHasher, mods: []const common.Modifier) void {
    h.int(@intCast(mods.len));
    for (mods) |m| h.tag(@backingInt(m));
}

/// 哈希注解列表结构（名称、实参名与实参表达式结构）。
fn hashAnnotations(h: *DualHasher, annotations: []const common.Annotation) void {
    h.int(@intCast(annotations.len));
    for (annotations) |annotation| {
        h.int(@intCast(annotation.path.len));
        for (annotation.path) |seg| h.name(seg);
        h.int(@intCast(annotation.args.len));
        for (annotation.args) |arg| {
            if (arg.name) |n| {
                h.tag(1);
                h.name(n);
            } else {
                h.tag(0);
            }
            h.tag(@intFromBool(arg.is_inout));
            hashConstExpr(h, arg.value);
        }
    }
}

/// 哈希声明项上的注解列表。
fn hashItemAnnotations(h: *DualHasher, item: *const common.HirItem) void {
    switch (item.*) {
        inline else => |payload| hashAnnotations(h, payload.annotations),
    }
}

/// 哈希注解实参表达式结构（忽略源码字节区间，保证与位置无关的稳定指纹）。
fn hashConstExpr(h: *DualHasher, expr: *const common.HirExpr) void {
    h.tag(@backingInt(std.meta.activeTag(expr.*)));
    switch (expr.*) {
        .int_lit => |lit| {
            h.str(lit.text);
            if (lit.suffix) |s| {
                h.tag(1);
                h.tag(@backingInt(s));
            } else h.tag(0);
        },
        .float_lit => |lit| {
            h.str(lit.text);
            if (lit.suffix) |s| {
                h.tag(1);
                h.tag(@backingInt(s));
            } else h.tag(0);
        },
        .rune_lit => |lit| {
            h.int(@intCast(lit.value));
            h.tag(@intFromBool(lit.is_byte));
        },
        .string_lit => |lit| {
            h.tag(@backingInt(lit.kind));
            h.str(lit.text);
        },
        .bool_lit => |lit| h.tag(@intFromBool(lit.value)),
        .path => |p| {
            h.int(@intCast(p.segments.len));
            for (p.segments) |seg| {
                h.name(seg.name);
                h.int(@intCast(seg.type_args.len));
                for (seg.type_args) |*ta| hashHirType(h, ta);
            }
        },
        .field => |f| {
            hashConstExpr(h, f.base);
            h.name(f.name);
            h.int(@intCast(f.type_args.len));
            for (f.type_args) |*ta| hashHirType(h, ta);
            h.tag(@intFromBool(f.base_parenthesized));
        },
        .call => |c| {
            hashConstExpr(h, c.callee);
            h.tag(@intFromBool(c.base_parenthesized));
            h.int(@intCast(c.args.len));
            for (c.args) |arg| {
                if (arg.name) |n| {
                    h.tag(1);
                    h.name(n);
                } else h.tag(0);
                h.tag(@intFromBool(arg.is_inout));
                hashConstExpr(h, arg.value);
            }
            if (c.trailing_lambda) |tl| {
                h.tag(1);
                hashConstExpr(h, tl);
            } else h.tag(0);
        },
        .index => |idx| {
            hashConstExpr(h, idx.base);
            h.tag(@intFromBool(idx.base_parenthesized));
            h.int(@intCast(idx.indices.len));
            for (idx.indices) |*i| hashConstExpr(h, i);
        },
        .unary => |u| {
            h.tag(@backingInt(u.op));
            hashConstExpr(h, u.operand);
        },
        .binary => |b| {
            h.tag(@backingInt(b.op));
            hashConstExpr(h, b.lhs);
            hashConstExpr(h, b.rhs);
        },
        .tuple_lit => |t| {
            h.int(@intCast(t.elements.len));
            for (t.elements) |*el| hashConstExpr(h, el);
        },
        .array_lit => |al| {
            h.int(@intCast(al.elements.len));
            for (al.elements) |el| {
                h.tag(@intFromBool(el.spread));
                hashConstExpr(h, el.value);
            }
        },
        .varray => |va| {
            hashHirType(h, va.ty);
            h.int(@intCast(va.args.len));
            for (va.args) |arg| hashConstExpr(h, arg.value);
            if (va.trailing_lambda) |tl| {
                h.tag(1);
                hashConstExpr(h, tl);
            } else h.tag(0);
        },
        .range_expr => |r| {
            h.tag(@intFromBool(r.inclusive));
            if (r.start) |s| {
                h.tag(1);
                hashConstExpr(h, s);
            } else h.tag(0);
            if (r.end) |e| {
                h.tag(1);
                hashConstExpr(h, e);
            } else h.tag(0);
            if (r.step) |st| {
                h.tag(1);
                hashConstExpr(h, st);
            } else h.tag(0);
        },
        .is_expr => |is_e| {
            hashConstExpr(h, is_e.operand);
            hashHirType(h, is_e.ty);
        },
        .as_expr => |as_e| {
            hashConstExpr(h, as_e.operand);
            hashHirType(h, as_e.ty);
        },
        .type_conv => |tc| {
            hashHirType(h, tc.ty);
            hashConstExpr(h, tc.value);
        },
        else => {},
    }
}

/// 哈希泛型形参名称列表。
fn hashTypeParams(h: *DualHasher, tps: []const common.Name) void {
    h.int(@intCast(tps.len));
    for (tps) |tp| h.name(tp);
}

/// 哈希可选 `WhereClause`。
fn hashWhereClause(h: *DualHasher, wc: ?*const common.WhereClause) void {
    if (wc) |w| {
        h.tag(1);
        h.int(@intCast(w.constraints.len));
        for (w.constraints) |c| {
            hashHirType(h, c.subject);
            h.int(@intCast(c.bounds.len));
            for (c.bounds) |*b| hashHirType(h, b);
        }
    } else {
        h.tag(0);
    }
}

/// 递归哈希显式 `HirType` 结构（不含源码字节区间）。
fn hashHirType(h: *DualHasher, ty: *const common.HirType) void {
    h.tag(@backingInt(std.meta.activeTag(ty.*)));
    switch (ty.*) {
        .path => |p| {
            h.int(@intCast(p.segments.len));
            for (p.segments) |seg| {
                h.name(seg.name);
                h.int(@intCast(seg.type_args.len));
                for (seg.type_args) |*ta| hashHirType(h, ta);
            }
        },
        .option => |o| hashHirType(h, o.inner),
        .tuple => |t| {
            h.int(@intCast(t.elements.len));
            for (t.elements) |el| hashHirType(h, el.ty);
        },
        .func => |f| {
            h.int(@intCast(f.params.len));
            for (f.params) |p| hashHirType(h, p.ty);
            hashHirType(h, f.ret);
        },
        .varray => |v| {
            hashHirType(h, v.elem);
            h.str(v.size);
        },
        .this => {},
    }
}

/// 哈希形参列表结构（包含命名标记、默认值存在标记、主构造器字段绑定与显式类型）。
fn hashParams(h: *DualHasher, params: []const common.Param) void {
    h.int(@intCast(params.len));
    for (params) |param| {
        h.tag(@backingInt(std.meta.activeTag(param)));
        switch (param) {
            .param => |hp| {
                hashAnnotations(h, hp.annotations);
                hashModifiers(h, hp.modifiers);
                h.tag(if (hp.binding) |b| @backingInt(b) else 0xFF);
                if (hp.name) |n| {
                    h.tag(1);
                    h.name(n);
                } else {
                    h.tag(0);
                }
                h.tag(@intFromBool(hp.is_named));
                h.tag(@intFromBool(hp.default_value != null));
                if (hp.ty) |t| {
                    h.tag(1);
                    hashHirType(h, t);
                } else {
                    h.tag(0);
                }
            },
            .macro_call => |pm| {
                hashAnnotations(h, pm.annotations);
                h.int(@intCast(pm.call.path.len));
                for (pm.call.path) |seg| h.name(seg);
                if (pm.param) |inner| hashParams(h, inner[0..1]);
            },
        }
    }
}

/// 哈希模式绑定名称结构（用于顶层或成员解构绑定 `let (a, b) = ...`）。
fn hashPatternHead(h: *DualHasher, pat: *const common.HirPattern) void {
    h.tag(@backingInt(std.meta.activeTag(pat.*)));
    switch (pat.*) {
        .binding => |b| h.name(b.name),
        .tuple => |t| {
            h.int(@intCast(t.elements.len));
            for (t.elements) |*el| hashPatternHead(h, el);
        },
        .typed => |tp| {
            if (tp.name) |n| {
                h.tag(1);
                h.name(n);
            } else {
                h.tag(0);
            }
            hashHirType(h, tp.ty);
        },
        else => {},
    }
}

/// 哈希单个非局部 `HirItem` 的声明头结构（忽略全部函数体与变量初始化表达式内部）。
fn hashItemHeader(h: *DualHasher, item: *const common.HirItem) void {
    h.tag(@backingInt(std.meta.activeTag(item.*)));
    hashItemAnnotations(h, item);
    switch (item.*) {
        .func => |f| {
            hashModifiers(h, f.modifiers);
            h.tag(@backingInt(std.meta.activeTag(f.name)));
            switch (f.name) {
                .ident, .operator => |n| h.name(n),
            }
            hashTypeParams(h, f.type_params);
            hashParams(h, f.params);
            h.tag(@intFromBool(f.is_variadic));
            h.tag(@intFromBool(f.body != null));
            if (hasConstModifier(f.modifiers)) {
                if (f.body) |body| hashBlockStructure(h, body);
            }
            if (f.ret_type) |rt| {
                h.tag(1);
                hashHirType(h, rt);
            } else {
                h.tag(0);
            }
            hashWhereClause(h, f.where_clause);
        },
        .main => |m| {
            hashModifiers(h, m.modifiers);
            hashParams(h, m.params);
            h.tag(@intFromBool(m.is_variadic));
            if (m.ret_type) |rt| {
                h.tag(1);
                hashHirType(h, rt);
            } else {
                h.tag(0);
            }
        },
        .class => |c| {
            hashModifiers(h, c.modifiers);
            h.name(c.name);
            hashTypeParams(h, c.type_params);
            h.int(@intCast(c.supertypes.len));
            for (c.supertypes) |*st| hashHirType(h, st);
            hashWhereClause(h, c.where_clause);
            h.int(@intCast(c.members.len));
            for (c.members) |*mem| hashItemHeader(h, mem);
        },
        .struct_ => |s| {
            hashModifiers(h, s.modifiers);
            h.name(s.name);
            hashTypeParams(h, s.type_params);
            h.int(@intCast(s.interfaces.len));
            for (s.interfaces) |*iface| hashHirType(h, iface);
            hashWhereClause(h, s.where_clause);
            h.int(@intCast(s.members.len));
            for (s.members) |*mem| hashItemHeader(h, mem);
        },
        .enum_ => |e| {
            hashModifiers(h, e.modifiers);
            h.name(e.name);
            hashTypeParams(h, e.type_params);
            h.int(@intCast(e.interfaces.len));
            for (e.interfaces) |*iface| hashHirType(h, iface);
            hashWhereClause(h, e.where_clause);
            h.tag(@intFromBool(e.is_non_exhaustive));
            h.int(@intCast(e.variants.len));
            for (e.variants) |*v| hashEnumVariantHeader(h, v);
            h.int(@intCast(e.members.len));
            for (e.members) |*mem| hashItemHeader(h, mem);
        },
        .interface => |i| {
            hashModifiers(h, i.modifiers);
            h.name(i.name);
            hashTypeParams(h, i.type_params);
            h.int(@intCast(i.interfaces.len));
            for (i.interfaces) |*iface| hashHirType(h, iface);
            hashWhereClause(h, i.where_clause);
            h.int(@intCast(i.members.len));
            for (i.members) |*mem| hashItemHeader(h, mem);
        },
        .extend_ => |ex| {
            hashModifiers(h, ex.modifiers);
            hashTypeParams(h, ex.type_params);
            hashHirType(h, ex.target);
            h.int(@intCast(ex.interfaces.len));
            for (ex.interfaces) |*iface| hashHirType(h, iface);
            hashWhereClause(h, ex.where_clause);
            h.int(@intCast(ex.members.len));
            for (ex.members) |*mem| hashItemHeader(h, mem);
        },
        .prop => |p| {
            hashModifiers(h, p.modifiers);
            h.name(p.name);
            hashHirType(h, p.ty);
            h.int(@intCast(p.accessors.len));
            for (p.accessors) |acc| h.name(acc.name);
        },
        .type_alias => |ta| {
            hashModifiers(h, ta.modifiers);
            h.name(ta.name);
            hashTypeParams(h, ta.type_params);
            hashHirType(h, ta.target);
        },
        .init => |in| {
            hashModifiers(h, in.modifiers);
            hashParams(h, in.params);
            h.tag(@intFromBool(in.is_variadic));
        },
        .finalizer => |fin| {
            hashModifiers(h, fin.modifiers);
            hashParams(h, fin.params);
        },
        .primary_ctor => |pc| {
            hashModifiers(h, pc.modifiers);
            h.name(pc.name);
            hashParams(h, pc.params);
            h.tag(@intFromBool(pc.is_variadic));
        },
        .binding => |b| {
            hashModifiers(h, b.modifiers);
            h.tag(@backingInt(b.kind));
            hashPatternHead(h, b.pattern);
            if (b.ty) |t| {
                h.tag(1);
                hashHirType(h, t);
            } else {
                h.tag(0);
            }
            h.tag(@intFromBool(b.init != null));
            if (b.kind == .const_ or hasConstModifier(b.modifiers)) {
                if (b.init) |ie| hashExprStructure(h, ie);
            }
        },
        .foreign => |fg| {
            hashModifiers(h, fg.modifiers);
            // 单声明 `foreign func` 与 `foreign { ... }` 的注解目标不同，块形式标志必须进入指纹，
            // 否则增量更新可能沿用旧的注解诊断。
            h.tag(@intFromBool(fg.is_block));
            h.int(@intCast(fg.members.len));
            for (fg.members) |*mem| hashItemHeader(h, mem);
        },
        .macro_ => |mc| {
            hashModifiers(h, mc.modifiers);
            h.name(mc.name);
            hashParams(h, mc.params);
            if (mc.ret_type) |rt| {
                h.tag(1);
                hashHirType(h, rt);
            } else {
                h.tag(0);
            }
        },
        .macro_expand => |me| {
            h.int(@intCast(me.call.path.len));
            for (me.call.path) |seg| h.name(seg);
            if (me.wrapped) |w| {
                h.tag(1);
                hashItemHeader(h, w);
            } else {
                h.tag(0);
            }
        },
    }
}

/// 判定修饰符切片中是否包含 `const`。
fn hasConstModifier(mods: []const common.Modifier) bool {
    for (mods) |m| if (m == .const_) return true;
    return false;
}

/// 哈希 `const` 函数体的 HIR 语句块结构，使常量函数体改动触发包级缓存失效。
fn hashBlockStructure(h: *DualHasher, blk: *const common.BlockExpr) void {
    h.tag(0xB1);
    h.int(@intCast(blk.stmts.len));
    for (blk.stmts) |*stmt| {
        h.tag(@backingInt(std.meta.activeTag(stmt.*)));
        switch (stmt.*) {
            .binding => |b| {
                h.tag(@backingInt(b.kind));
                hashPatternHead(h, b.pattern);
                if (b.init) |ie| hashExprStructure(h, ie);
            },
            .expr => |es| hashExprStructure(h, es.value),
            .item => |*it| hashItemHeader(h, it),
        }
    }
    if (blk.tail) |tail| {
        h.tag(1);
        hashExprStructure(h, tail);
    } else {
        h.tag(0);
    }
}

/// 哈希 `const` 初始化器与 `const` 函数体中的 HIR 表达式结构。
fn hashExprStructure(h: *DualHasher, expr: *const common.HirExpr) void {
    h.tag(@backingInt(std.meta.activeTag(expr.*)));
    switch (expr.*) {
        .int_lit => |il| {
            h.str(il.text);
            h.tag(if (il.suffix) |s| @backingInt(s) + 1 else 0);
        },
        .float_lit => |fl| {
            h.str(fl.text);
            h.tag(if (fl.suffix) |s| @backingInt(s) + 1 else 0);
        },
        .bool_lit => |bl| h.tag(@intFromBool(bl.value)),
        .rune_lit => |rl| h.int(rl.value),
        .string_lit => |sl| h.str(sl.text),
        .path => |p| {
            h.int(@intCast(p.segments.len));
            for (p.segments) |seg| h.name(seg.name);
        },
        .unary => |u| {
            h.tag(@backingInt(u.op));
            hashExprStructure(h, u.operand);
        },
        .binary => |b| {
            h.tag(@backingInt(b.op));
            hashExprStructure(h, b.lhs);
            hashExprStructure(h, b.rhs);
        },
        .type_conv => |tc| {
            hashHirType(h, tc.ty);
            hashExprStructure(h, tc.value);
        },
        .call => |c| {
            hashExprStructure(h, c.callee);
            h.int(@intCast(c.args.len));
            for (c.args) |arg| {
                if (arg.name) |n| h.name(n);
                hashExprStructure(h, arg.value);
            }
        },
        .field => |f| {
            hashExprStructure(h, f.base);
            h.name(f.name);
        },
        .index => |idx| {
            hashExprStructure(h, idx.base);
            h.int(@intCast(idx.indices.len));
            for (idx.indices) |*i| hashExprStructure(h, i);
        },
        .tuple_lit => |tl| {
            h.int(@intCast(tl.elements.len));
            for (tl.elements) |*el| hashExprStructure(h, el);
        },
        .array_lit => |al| {
            h.int(@intCast(al.elements.len));
            for (al.elements) |el| hashExprStructure(h, el.value);
        },
        .if_expr => |ie| {
            hashExprStructure(h, ie.condition);
            hashBlockStructure(h, ie.then_branch);
            if (ie.else_branch) |eb| hashExprStructure(h, eb);
        },
        .block => |*blk| hashBlockStructure(h, blk),
        .return_expr => |ret| {
            if (ret.value) |rv| hashExprStructure(h, rv);
        },
        .range_expr => |re| {
            if (re.start) |s| hashExprStructure(h, s);
            if (re.end) |e| hashExprStructure(h, e);
            if (re.step) |st| hashExprStructure(h, st);
        },
        else => {},
    }
}

/// 哈希单个枚举构造器头结构。
fn hashEnumVariantHeader(h: *DualHasher, variant: *const common.EnumVariant) void {
    h.tag(@backingInt(std.meta.activeTag(variant.*)));
    switch (variant.*) {
        .constructor => |c| {
            hashAnnotations(h, c.annotations);
            h.name(c.name);
            h.int(@intCast(c.payload.len));
            for (c.payload) |el| {
                switch (el) {
                    .ty => |pt| hashHirType(h, pt.ty),
                    .macro_call => |pm| {
                        hashAnnotations(h, pm.annotations);
                        h.int(@intCast(pm.call.path.len));
                        for (pm.call.path) |seg| h.name(seg);
                    },
                }
            }
        },
        .macro_call => |vm| {
            hashAnnotations(h, vm.annotations);
            h.int(@intCast(vm.call.path.len));
            for (vm.call.path) |seg| h.name(seg);
            if (vm.constructor) |inner| hashEnumVariantHeader(h, inner);
        },
    }
}

/// 递归哈希顶层与容器体成员节点上的前导文档注释 `doc_comment`（跳过函数体与表达式语句块，避免函数体内部编辑导致指纹抖动）。
fn hashDeclDocComments(h: *DualHasher, node: *const common.GreenNode) void {
    switch (node.kind) {
        .block, .stmt_list => return,
        .doc_comment => {
            h.tag(0xDC);
            if (node.tokenText()) |txt| h.str(txt);
            return;
        },
        else => {},
    }
    for (node.children()) |child| {
        hashDeclDocComments(h, child);
    }
}

/// 从声明 `GreenNode` 的前导子节点提取并规范化文档注释正文（去除 `///`、`/**`、`*/` 与每行前导 `*`）。
/// 返回切片由调用者传入的 `alloc` 分配，结束后须由调用者通过 `alloc.free` 释放；无文档注释返回 `null`。
pub fn extractLeadingDocComment(
    alloc: std.mem.Allocator,
    decl_node: *const common.GreenNode,
) std.mem.Allocator.Error!?[]u8 {
    var buf: std.ArrayListUnmanaged(u8) = .empty;
    errdefer buf.deinit(alloc);

    var found = false;
    for (decl_node.children()) |child| {
        switch (child.kind) {
            .doc_comment => {
                const raw = child.tokenText() orelse continue;
                if (found) try buf.append(alloc, '\n');
                try appendCleanedDocComment(alloc, &buf, raw);
                found = true;
            },
            .whitespace, .newline, .line_comment, .block_comment, .annotation => {},
            else => break,
        }
    }
    if (!found) return null;
    return try buf.toOwnedSlice(alloc);
}

/// 清理单段仓颉文档注释文本定界符并追加至 `out`。
fn appendCleanedDocComment(
    alloc: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(u8),
    raw: []const u8,
) std.mem.Allocator.Error!void {
    if (std.mem.startsWith(u8, raw, "///")) {
        var content = raw[3..];
        if (content.len > 0 and content[0] == ' ') content = content[1..];
        content = std.mem.trimEnd(u8, content, "\r");
        try out.appendSlice(alloc, content);
        return;
    }
    if (std.mem.startsWith(u8, raw, "/**") and std.mem.endsWith(u8, raw, "*/") and raw.len >= 5) {
        const inner = raw[3 .. raw.len - 2];
        var lines = std.mem.splitScalar(u8, inner, '\n');
        var emitted_any = false;
        while (lines.next()) |line_raw| {
            var line = std.mem.trim(u8, line_raw, " \t\r");
            if (std.mem.startsWith(u8, line, "*")) {
                line = line[1..];
                if (line.len > 0 and line[0] == ' ') line = line[1..];
            }
            if (!emitted_any and line.len == 0) {
                continue;
            }
            if (emitted_any) try out.append(alloc, '\n');
            emitted_any = true;
            try out.appendSlice(alloc, line);
        }
        while (out.items.len > 0 and (out.items[out.items.len - 1] == '\n' or out.items[out.items.len - 1] == ' ')) {
            _ = out.pop();
        }
        return;
    }
    try out.appendSlice(alloc, raw);
}

/// 单文件版本化查询缓存与五个隔离单文件内存池。
///
/// 五个内存池为 `ast_hir_arena`、`sema_arena`、`view_arena`、`expansion_arena` 与
/// `diag_arena`。文件内容发生实际变更时调用 `invalidateAll`，重置其中三个（`ast_hir_arena`、
/// `sema_arena`、`view_arena`），保留 `expansion_arena` 与 `diag_arena`；
/// `invalidateSemaAndView` 只重置 `sema_arena` 与 `view_arena`。
pub const FileQueryState = struct {
    file: common.FileId,
    /// 当前缓存对应的 `common.File.version`。
    cached_version: ?u32 = null,
    /// 上一次稳定解析出的包标识与声明头指纹，用于两级增量失效判定。
    last_pkg: ?PackageId = null,
    last_decl_fp: ?FileDeclFingerprint = null,

    /// 承载 `SyntaxTree`、`LoweredFile`、`GreenToHirMap` 与词法/语法/`lower` 阶段诊断。
    ast_hir_arena: std.heap.ArenaAllocator,
    /// 承载 `FileResolveData` 与本文件各顶层声明项的 `ItemTypeckData`。
    sema_arena: std.heap.ArenaAllocator,
    /// 承载对外只读视图层生成的格式化签名与展示切片。
    view_arena: std.heap.ArenaAllocator,
    /// 承载展开期产物：`ExpansionRecord`、产物文本副本、替换表与展开诊断。
    ///
    /// 只在文件内容变更、文件移除与 `gcTypes` 时重置；包重建不重跑宏展开。
    expansion_arena: std.heap.ArenaAllocator,
    /// 承载 `Queries.allDiagnostics` 返回值里的诊断文本（`message` 与 `related[].message` 的深拷贝）。
    ///
    /// 每次进入 `allDiagnostics` 时整体重置，因此上一次返回值里的文本到那时失效；
    /// 展开与语义层的内存池重置不影响它。
    diag_arena: std.heap.ArenaAllocator,

    syntax_tree: ?common.SyntaxTree = null,
    /// 普通词法、语法与 `lower` 之前的解析诊断（不含 lint）；分配于 `ast_hir_arena`。
    parse_diagnostics: []const common.Diagnostic = &.{},
    /// 解析阶段 lint 钩子诊断；仅当 `parse_lint_bridge_ctx` 与当前 `Database.lint_bridge` 的
    /// `ctx` 一致时有效。分配于 `ast_hir_arena`，与 `parse_diagnostics` 分离，
    /// 桥接挂载/卸载或上下文变化后在下次 `Database.parse` 重新计算或清空。
    lint_parse_diagnostics: []const common.Diagnostic = &.{},
    /// 产出 `lint_parse_diagnostics` 时挂载的 `lint_bridge.Bridge.ctx`；
    /// `null` 表示成功缓存解析结果时未挂载桥接。
    parse_lint_bridge_ctx: ?*anyopaque = null,
    /// `Database.parse` 正在执行中的重入守卫；嵌套调用返回 `error.ReentrantQuery`。
    parse_in_progress: bool = false,
    /// `Database.allDiagnostics` 正在执行中的重入守卫；嵌套调用返回 `error.ReentrantQuery`。
    diag_query_in_progress: bool = false,
    lowered: ?frontend.LoweredFile = null,
    /// `declCheck` 阶段产出的声明级诊断；分配于 `ast_hir_arena`，随文件版本失效。
    decl_diagnostics: ?[]const common.Diagnostic = null,
    green_to_hir: common.GreenToHirMap = .empty,
    /// `parse` 阶段保留的词法单元序列，供宏输入与属性提取使用；分配于 `ast_hir_arena`。
    tokens: []const common.Token = &.{},
    /// 本文件各顶层项的展开记录，按 `caller_item` 索引；分配于 `expansion_arena`。
    expansions: []const ?*const ExpansionRecord = &.{},
    /// 本文件全部宏调用点的名字解析结果；分配于 `expansion_arena`，与 `expansions` 同寿命
    /// （`rebuildExpansions` 深拷贝写入，`expansion_arena` 重置时一并作废）。
    macro_calls: []const MacroCallResolution = &.{},
    /// 已完成的展开对应的 `common.File.version`；`null` 表示尚未展开。
    expanded_version: ?u32 = null,

    resolve_data: ?*const FileResolveData = null,
    /// 长度等于 `lowered.lowered_items.len`，按 `ItemId.index()` 懒加载填充。
    item_typeck: []?*const ItemTypeckData = &.{},
    /// 当前存储态；只有 external 文件可进入 `.symbol_only`。
    residence: compact_state.Residence = .full,
    /// 符号态快照；仅在 `.symbol_only` 下非空。
    snapshot: ?compact_state.SymbolSnapshot = null,
    /// 文本一致性指纹；压缩时记录，恢复成功后清除。
    text_fingerprint: ?compact_state.TextFingerprint = null,
    /// 跨文件 `inferred_deps` 导致局部声明项失效重算的累计次数；超过阈值时触发整文件 `sema_arena` 重置以控制内存水位。
    sema_recheck_count: u32 = 0,
    /// `sema_arena` 的重置世代号：`invalidateAll` 与 `invalidateSemaAndView` 各自增一次。
    ///
    /// 检查或推导过程中触发的重置会让这之前取得的切片（含 `inferred_deps`）与
    /// `ItemTypeckData` 失效，消费方据此判定拿到的结果是否仍属于当前内存池。
    sema_generation: u32 = 0,

    /// 初始化单文件状态；底层分配器统一传入 `Database.gpa`。
    pub fn init(gpa: std.mem.Allocator, file: common.FileId) FileQueryState {
        return .{
            .file = file,
            .ast_hir_arena = .init(gpa),
            .sema_arena = .init(gpa),
            .view_arena = .init(gpa),
            .expansion_arena = .init(gpa),
            .diag_arena = .init(gpa),
        };
    }

    /// 释放符号态快照与全部单文件内存池。
    pub fn deinit(self: *FileQueryState) void {
        if (self.snapshot) |*snap| snap.deinit();
        self.snapshot = null;
        self.text_fingerprint = null;
        self.diag_arena.deinit();
        self.expansion_arena.deinit();
        self.view_arena.deinit();
        self.sema_arena.deinit();
        self.ast_hir_arena.deinit();
        self.* = undefined;
    }

    /// 清空当前文件的源码派生层与语义层，保留展开记录与 `expansion_arena`、`diag_arena`。
    ///
    /// 五个内存池中重置 `ast_hir_arena`、`sema_arena`、`view_arena`；`expansion_arena` 与
    /// `diag_arena` 保持不变。内容变更时只清 `expanded_version`，让 `ensureExpansions` 重新
    /// 比对产物文本；比对结果一致时直接复用旧合成源与记录，不一致时由 `ensureExpansions`
    /// 销毁旧源并重置展开内存池。
    pub fn invalidateAll(self: *FileQueryState) void {
        self.cached_version = null;
        self.syntax_tree = null;
        self.parse_diagnostics = &.{};
        self.lint_parse_diagnostics = &.{};
        self.parse_lint_bridge_ctx = null;
        self.lowered = null;
        self.decl_diagnostics = null;
        self.green_to_hir = .empty;
        self.tokens = &.{};
        self.expanded_version = null;
        self.resolve_data = null;
        self.item_typeck = &.{};
        self.sema_recheck_count = 0;
        self.sema_generation +%= 1;
        _ = self.view_arena.reset(.retain_capacity);
        _ = self.sema_arena.reset(.retain_capacity);
        _ = self.ast_hir_arena.reset(.retain_capacity);
    }

    /// 仅失效语义分析与视图产物（用于上游包结构变更但本文件源码未变更的场景）。
    ///
    /// `expansion_arena` 与展开记录不受影响：包失效不重跑宏展开。
    pub fn invalidateSemaAndView(self: *FileQueryState) void {
        self.resolve_data = null;
        self.item_typeck = &.{};
        self.sema_recheck_count = 0;
        self.sema_generation +%= 1;
        _ = self.view_arena.reset(.retain_capacity);
        _ = self.sema_arena.reset(.retain_capacity);
    }
};

test "computeDeclFingerprint 忽略函数体内部修改但感知文档注释与声明头变更" {
    const gpa = std.testing.allocator;
    const src1 = "/// 类型文档\npublic class Foo {\n    public func bar(): Int64 { 1 }\n}\n";
    const src2 = "/// 类型文档\npublic class Foo {\n    public func bar(): Int64 { let x = 2; x + 3 }\n}\n";
    const src3 = "/// 修改后的文档\npublic class Foo {\n    public func bar(): Int64 { 1 }\n}\n";

    const fp1 = try computeTestFp(gpa, src1);
    const fp2 = try computeTestFp(gpa, src2);
    const fp3 = try computeTestFp(gpa, src3);

    try std.testing.expectEqual(fp1, fp2);
    try std.testing.expect(fp1 != fp3);
}

test "decl fingerprint 感知 foreign 块形式标志" {
    const gpa = std.testing.allocator;
    const single = "@FastNative\nforeign func f(): Int64\n";
    const block = "@FastNative\nforeign {\n    func f(): Int64\n}\n";

    const fp_single = try computeTestFp(gpa, single);
    const fp_block = try computeTestFp(gpa, block);
    try std.testing.expect(fp_single != fp_block);
}

/// 解析并计算单段源码声明头指纹的测试辅助函数。
fn computeTestFp(gpa: std.mem.Allocator, text: []const u8) !FileDeclFingerprint {
    var tokens: std.ArrayListUnmanaged(common.Token) = .empty;
    defer tokens.deinit(gpa);
    var lex = try frontend.lexer.Lexer.new(text);
    while (true) {
        const tok = try lex.gen();
        try tokens.append(gpa, tok);
        if (tok.tag == .end) break;
    }
    var parser = frontend.parser.Parser.new(gpa, text, tokens.items);
    defer parser.deinit();
    try parser.parse();

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const green = try frontend.treeBuild(gpa, arena.allocator(), text, parser.events.items);
    const st: common.SyntaxTree = .{ .file = .{ .index = 0, .generation = 0 }, .version = 0, .tree = green };
    const lowered = try frontend.lowerFile(gpa, arena.allocator(), st, null);
    return computeDeclFingerprint(st, &lowered);
}

test "展开期字段在语义失效与内容失效时都保留，由销毁展开入口清理" {
    const gpa = std.testing.allocator;
    var fs = FileQueryState.init(gpa, .{ .index = 3, .generation = 0 });
    defer fs.deinit();

    const a = fs.expansion_arena.allocator();
    const tokens = try a.alloc(common.Token, 2);
    tokens[0] = .{ .tag = .identifier, .span = .{ .start = 0, .end = 1 } };
    tokens[1] = .{ .tag = .end, .span = .{ .start = 1, .end = 1 } };
    const expansions = try a.alloc(?*const ExpansionRecord, 2);
    expansions[0] = null;
    expansions[1] = null;

    const macro_calls = try a.alloc(MacroCallResolution, 1);
    macro_calls[0] = .{
        .item = common.ItemId.fromIndex(0),
        .hir = common.HirId.fromIndex(0),
        .name_range = .{ .start = 0, .end = 1 },
        .result = .not_found,
    };

    fs.tokens = tokens;
    fs.expansions = expansions;
    fs.macro_calls = macro_calls;
    fs.expanded_version = 7;

    fs.invalidateSemaAndView();
    try std.testing.expectEqual(@as(usize, 2), fs.tokens.len);
    try std.testing.expectEqual(@as(usize, 2), fs.expansions.len);
    try std.testing.expectEqual(@as(usize, 1), fs.macro_calls.len);
    try std.testing.expectEqual(@as(?u32, 7), fs.expanded_version);
    try std.testing.expectEqual(@as(u32, 1), fs.sema_generation);

    // 内容失效：源码派生层清空，但展开记录与解析结果保留，供 `ensureExpansions` 复用比较。
    fs.invalidateAll();
    try std.testing.expectEqual(@as(usize, 0), fs.tokens.len);
    try std.testing.expectEqual(@as(usize, 2), fs.expansions.len);
    try std.testing.expectEqual(@as(usize, 1), fs.macro_calls.len);
    try std.testing.expectEqual(@as(?u32, null), fs.expanded_version);
    try std.testing.expectEqual(@as(u32, 2), fs.sema_generation);
}
