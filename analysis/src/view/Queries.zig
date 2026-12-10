// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 面向消费端的聚合查询实现（`symbolAt`、`references`、`completionsAt`、`allDiagnostics`）。

const std = @import("std");
const common = @import("common");
const ids = @import("../ids.zig");
const diag_specs = @import("../diag/Specs.zig");
const file_state_mod = @import("../db/FileState.zig");
const db_mod = @import("../db/Database.zig");
const scope_mod = @import("../resolve/scope.zig");
const access_mod = @import("../resolve/access.zig");
const subtype_mod = @import("../typeck/subtype.zig");
const symbol_view_mod = @import("SymbolView.zig");
const fuzzy = @import("Fuzzy.zig");

const Database = db_mod.Database;
const DefId = ids.DefId;
const InternedId = ids.InternedId;
const PackageId = ids.PackageId;
const PlatformError = file_state_mod.PlatformError;
const SymbolKind = ids.SymbolKind;
const SymbolRef = ids.SymbolRef;
const SymbolView = symbol_view_mod.SymbolView;

/// 跨文件源码定位坐标。
pub const Location = struct {
    file: common.FileId,
    range: common.TextRange,

    /// 供 `std.mem.sort` 按 `(file.index, file.generation, range.start, range.end)` 升序排序的比较函数。
    pub fn lessThan(_: void, a: Location, b: Location) bool {
        if (a.file.index != b.file.index) return a.file.index < b.file.index;
        if (a.file.generation != b.file.generation) return a.file.generation < b.file.generation;
        if (a.range.start != b.range.start) return a.range.start < b.range.start;
        return a.range.end < b.range.end;
    }
};

/// 补全候选的来源分类，供 LSP 映射 `CompletionItemKind` 与排序。
pub const CompletionKind = enum {
    /// 普通符号（函数、类型、变量等）。
    symbol,
    /// 语言关键字。
    keyword,
    /// 内置注解（`@C`、`@When` 等）。
    annotation,
    /// 用户声明的宏或注解宏。
    macro,
    /// 包路径（`import` 上下文）。
    package,
};

/// 补全候选条目（文本切片借用自 `StringInterner` 与 `view_arena`，调用者不得单独释放）。
pub const CompletionCandidate = struct {
    target: SymbolRef,
    kind: SymbolKind,
    completion_kind: CompletionKind = .symbol,
    label: []const u8,
    detail: ?[]const u8 = null,
    doc: ?[]const u8 = null,
    /// 来自 `extend` 扩展方法时为 `true`。
    is_extension_member: bool = false,
    /// 若该符号来自尚未导入的外部包（含预编译 `std` 子包），给出建议补充的包路径。
    auto_import_pkg: ?PackageId = null,
    /// 自动导入时建议写入 `import` 语句的包完整路径。
    auto_import_path: ?[]const u8 = null,
    /// 模糊匹配得分；越大越靠前，精确前缀匹配额外加分。
    fuzzy_score: u32 = 0,
};

/// 定位单文件字节位置 `offset` 处的符号并返回只读 `SymbolView`（仅按需触发所在单个顶层声明项的 `typeCheckItem`）。
/// 返回值内部字符串与切片借用自 `StringInterner` 或当前文件 `view_arena`，调用者不得释放。
pub fn symbolAt(db: *Database, file: common.FileId, offset: u32) PlatformError!?SymbolView {
    // 合成源是展开产物，对外不提供符号定位；调用点处的符号由调用点文件回答。
    if (db.source.expansionOrigin(file) != null) return null;
    if (db.isPreloadViewFile(file)) return null;

    const lowered = try db.lower(file);
    const rd = try db.resolve(file);

    // 1. 定位包含 offset 的单个顶层声明项，优先查找该项晚绑定记录（精确覆盖成员、重载与运算符）
    for (lowered.hir_file.items, 0..) |*item, idx| {
        const r = item.range();
        if (offset >= r.start and offset <= r.end) {
            const tc = try db.typeCheckItem(.{ .file = file, .item = common.ItemId.fromIndex(@intCast(idx)) });
            if (scope_mod.binarySearchOccurrence(tc.late_occurrences, offset)) |occ| {
                return try symbol_view_mod.buildSymbolView(db, file, occ.target);
            }
            break;
        }
    }

    // 2. 回退到文件级有序早绑定段定位表
    if (rd.occurrenceAt(offset)) |occ| {
        return try symbol_view_mod.buildSymbolView(db, file, occ.target);
    }
    return null;
}

/// 按目标符号的 `AccessDomain` 精准限定候选文件范围，扫描对应引用并按 `(file, range.start, range.end)` 排序返回。
/// 返回切片由调用者传入的 `alloc` 分配，结束后须由调用者通过 `alloc.free` 释放。
pub fn references(
    db: *Database,
    alloc: std.mem.Allocator,
    target: SymbolRef,
    include_decl: bool,
) PlatformError![]Location {
    var locs: std.ArrayListUnmanaged(Location) = .empty;
    errdefer locs.deinit(alloc);

    switch (target) {
        .local => |loc_id| {
            const file = loc_id.global_item.file;
            const rd = try db.resolve(file);
            for (rd.early_occurrences) |occ| {
                if (!SymbolRef.eql(occ.target, target)) continue;
                if (!include_decl and occ.kind == .decl) continue;
                try locs.append(alloc, mappedLocation(db, file, occ.range));
            }
            const tc = try db.typeCheckItem(loc_id.global_item);
            for (tc.late_occurrences) |occ| {
                if (!SymbolRef.eql(occ.target, target)) continue;
                if (!include_decl and occ.kind == .decl) continue;
                try locs.append(alloc, mappedLocation(db, file, occ.range));
            }
        },
        .def => |def_id| {
            const domain = try access_mod.effectiveDomain(db, def_id);
            // 收集受 AccessDomain 约束的候选文件集合
            var candidate_files: std.ArrayListUnmanaged(common.FileId) = .empty;
            defer candidate_files.deinit(db.gpa);

            var it = db.source.iterator();
            while (it.next()) |entry| {
                const fid = entry.id;
                if (db.isPreloadViewFile(fid)) continue;
                const match = switch (domain) {
                    .file_only => |f| common.FileId.eql(fid, f),
                    .def_body => |d| blk: {
                        const de = db.getDef(d) catch break :blk false;
                        break :blk de.source_file != null and common.FileId.eql(fid, de.source_file.?);
                    },
                    .package_subtree => |p| blk: {
                        const fp = try db.packageOfFile(fid);
                        const rel = db.pkg_interner.relation(fp, p);
                        break :blk rel == .same_package or rel == .child_of_target;
                    },
                    .package_subtree_and_parent => |p| blk: {
                        const fp = try db.packageOfFile(fid);
                        const rel = db.pkg_interner.relation(fp, p);
                        break :blk rel == .same_package or rel == .child_of_target or rel == .direct_parent_of_target;
                    },
                    .module_only => |m| blk: {
                        const fp = try db.packageOfFile(fid);
                        break :blk db.pkg_interner.getPackage(fp).module_id == m;
                    },
                    .module_and_subclasses => true,
                    .everywhere => true,
                };
                if (match) try candidate_files.append(db.gpa, fid);
            }

            for (candidate_files.items) |fid| {
                const rd = try db.resolve(fid);
                for (rd.early_occurrences) |occ| {
                    if (!SymbolRef.eql(occ.target, target)) continue;
                    if (!include_decl and occ.kind == .decl) continue;
                    try locs.append(alloc, mappedLocation(db, fid, occ.range));
                }
                const lowered = try db.lower(fid);
                for (0..lowered.lowered_items.len) |i| {
                    const tc = try db.typeCheckItem(.{ .file = fid, .item = common.ItemId.fromIndex(@intCast(i)) });
                    for (tc.outgoing_refs) |oref| {
                        if (!DefId.eql(oref.target, def_id)) continue;
                        try locs.append(alloc, mappedLocation(db, fid, oref.range));
                    }
                }
            }
        },
        else => {},
    }

    // 排序并去重（避免同一位置在早绑定与晚绑定中重复输出）
    std.mem.sort(Location, locs.items, {}, Location.lessThan);
    var write: usize = 0;
    for (locs.items) |loc| {
        if (write == 0 or
            !common.FileId.eql(locs.items[write - 1].file, loc.file) or
            locs.items[write - 1].range.start != loc.range.start or
            locs.items[write - 1].range.end != loc.range.end)
        {
            locs.items[write] = loc;
            write += 1;
        }
    }
    locs.shrinkRetainingCapacity(write);
    return locs.toOwnedSlice(alloc);
}

/// 类型推断 inlay hint：绑定名之后应展示的推断类型。
pub const InlayHint = struct {
    /// 插入位置（绑定名之后）的字节偏移。
    offset: u32,
    /// 类型的可读显示文本。
    display: []const u8,
    /// 类型自身的文档注释；无文档为 `null`。
    doc: ?[]const u8 = null,
};

/// 收集指定字节区间内、未写显式类型标注的 `let`/`var`/`const` 绑定的推断类型。
///
/// 返回切片由 `alloc` 分配；`display` 与 `doc` 借用自 `view_arena`/`StringInterner`。
pub fn inlayHints(
    db: *Database,
    alloc: std.mem.Allocator,
    file: common.FileId,
    range: common.TextRange,
) PlatformError![]InlayHint {
    if (db.isPreloadViewFile(file)) return alloc.alloc(InlayHint, 0);
    const rd = try db.resolve(file);
    var out: std.ArrayListUnmanaged(InlayHint) = .empty;
    errdefer out.deinit(alloc);

    for (rd.locals) |local| {
        // 只看 let/var/const 绑定：排除形参、条件模式、资源声明与局部函数。
        if (local.kind != .variable and local.kind != .constant) continue;
        if (local.callable_sig_idx != null) continue;
        if (local.is_block_head_binding) continue;
        if (local.annotated_ty != null) continue;
        if (local.is_uninitialized_let) continue;
        const decl_range = local.name_range;
        if (decl_range.start < range.start or decl_range.end > range.end) continue;

        const view = (try symbolAt(db, file, decl_range.start)) orelse continue;
        if (view.type_view.id == ids.TypeId.fromIndex(0)) continue;
        try out.append(alloc, .{
            .offset = decl_range.end,
            .display = view.type_view.display,
            .doc = view.type_view.doc,
        });
    }
    return out.toOwnedSlice(alloc);
}

/// 收集目标位置所属重载组的全部可调用声明视图。
///
/// 悬停函数名或调用点时，LSP 需要列出全部重载；返回切片由 `alloc` 分配，视图内部字符串借用
/// 当前文件 `view_arena` 与 `StringInterner`。非可调用符号或只有一个候选时返回单元素切片。
pub fn overloadsAt(
    db: *Database,
    alloc: std.mem.Allocator,
    file: common.FileId,
    offset: u32,
) PlatformError![]SymbolView {
    const primary = (try symbolAt(db, file, offset)) orelse return alloc.alloc(SymbolView, 0);
    if (primary.target != .def) return singleView(alloc, primary);
    const def_id = primary.target.def;
    const entry = db.getDef(def_id) catch return singleView(alloc, primary);
    if (!isCallableKind(entry.kind)) return singleView(alloc, primary);
    const ps = db.packageState(def_id.pkg) catch return singleView(alloc, primary);
    const query_pkg = db.packageOfFile(file) catch def_id.pkg;

    var group: std.ArrayListUnmanaged(DefId) = .empty;
    defer group.deinit(db.gpa);
    if (entry.owner) |owner| {
        for (ps.defs) |de| {
            const member_owner = de.owner orelse continue;
            if (!DefId.eql(member_owner, owner)) continue;
            if (de.name != entry.name) continue;
            if (!isCallableKind(de.kind)) continue;
            if (de.effective_vis == .private and de.id.pkg.index() != query_pkg.index()) continue;
            try group.append(db.gpa, de.id);
        }
    } else {
        for (ps.lookupTop(entry.name)) |exp| {
            const de = db.getDef(exp.def) catch continue;
            if (!isCallableKind(de.kind)) continue;
            try group.append(db.gpa, exp.def);
        }
    }

    std.mem.sort(DefId, group.items, {}, struct {
        fn lessThan(_: void, a: DefId, b: DefId) bool {
            if (a.pkg.index() != b.pkg.index()) return a.pkg.index() < b.pkg.index();
            if (a.pkg_gen != b.pkg_gen) return a.pkg_gen < b.pkg_gen;
            return a.idx < b.idx;
        }
    }.lessThan);

    var write: usize = 0;
    for (group.items) |id| {
        if (write > 0 and DefId.eql(group.items[write - 1], id)) continue;
        group.items[write] = id;
        write += 1;
    }
    group.shrinkRetainingCapacity(write);
    if (group.items.len <= 1) return singleView(alloc, primary);

    const views = try alloc.alloc(SymbolView, group.items.len);
    errdefer alloc.free(views);
    for (group.items, 0..) |id, i| {
        views[i] = try symbol_view_mod.buildSymbolView(db, file, .{ .def = id });
    }
    return views;
}

/// 可调用声明种类判定（重载组只包含这些声明）。
fn isCallableKind(kind: SymbolKind) bool {
    return switch (kind) {
        .func_, .method, .constructor, .primary_ctor => true,
        else => false,
    };
}

/// 把单个视图包装成调用者持有的切片。
fn singleView(alloc: std.mem.Allocator, view: SymbolView) ![]SymbolView {
    const views = try alloc.alloc(SymbolView, 1);
    views[0] = view;
    return views;
}

/// 判定 `offset` 是否处于语句/声明起始位置：当前行前缀为空，或以 `{`、`}`、`;` 结尾。
fn isStatementStart(content: []const u8, offset: u32) bool {
    const limit: usize = @min(@as(usize, offset), content.len);
    var start = limit;
    while (start > 0 and content[start - 1] != '\n') start -= 1;
    const line_prefix = std.mem.trimStart(u8, content[start..limit], " \t");
    if (line_prefix.len == 0) return true;
    const last = line_prefix[line_prefix.len - 1];
    return last == '{' or last == '}' or last == ';';
}

/// 光标处的词法上下文：代码、字符串（含原始字符串）或注释。
const LexicalContext = enum { code, string, comment };

/// 扫描到 `offset` 为止的字符，判定是否处于字符串或注释内部。
fn lexicalContext(content: []const u8, offset: u32) LexicalContext {
    const limit = @min(@as(usize, offset), content.len);
    var state: LexicalContext = .code;
    var block_depth: usize = 0;
    var raw_hashes: usize = 0;
    var i: usize = 0;
    while (i < limit) {
        const char = content[i];
        switch (state) {
            .code => {
                if (char == '/' and i + 1 < content.len and content[i + 1] == '*') {
                    state = .comment;
                    block_depth = 1;
                    i += 2;
                    continue;
                }
                if (char == '/' and i + 1 < content.len and content[i + 1] == '/') {
                    state = .comment;
                    block_depth = 0;
                    i += 2;
                    continue;
                }
                if (char == '#' and i + 1 < content.len and content[i + 1] == '"') {
                    raw_hashes = 0;
                    while (i + raw_hashes < content.len and content[i + raw_hashes] == '#') raw_hashes += 1;
                    state = .string;
                    i += raw_hashes + 1;
                    continue;
                }
                if (char == '"' or char == '\'') {
                    state = .string;
                    raw_hashes = 0;
                    i += 1;
                    continue;
                }
            },
            .string => {
                if (raw_hashes > 0) {
                    if (char == '"') {
                        var matched = true;
                        for (0..raw_hashes) |k| {
                            if (i + 1 + k >= content.len or content[i + 1 + k] != '#') {
                                matched = false;
                                break;
                            }
                        }
                        if (matched) {
                            state = .code;
                            i += 1 + raw_hashes;
                            continue;
                        }
                    }
                    i += 1;
                    continue;
                }
                if (char == '\\') {
                    i += 2;
                    continue;
                }
                if (char == '"' or char == '\'') {
                    state = .code;
                    i += 1;
                    continue;
                }
            },
            .comment => {
                if (block_depth > 0) {
                    if (char == '*' and i + 1 < content.len and content[i + 1] == '/') {
                        block_depth -= 1;
                        i += 2;
                        if (block_depth == 0) state = .code;
                        continue;
                    }
                    i += 1;
                    continue;
                }
                if (char == '\n') {
                    state = .code;
                    i += 1;
                    continue;
                }
            },
        }
        i += 1;
    }
    return state;
}

/// 关键字补全的作用域分类。
const KeywordGroup = enum { none, top_level, member, statement };

/// 顶层关键字：包/导入、类型与函数声明、顶层变量与修饰符。
const top_level_keywords = [_][]const u8{
    "import",  "package",   "func",     "class",   "struct", "enum",     "interface",
    "extend",  "type",      "macro",    "let",     "var",    "const",    "public",
    "private", "protected", "internal", "foreign", "open",   "abstract", "sealed",
};

/// 类型体关键字：成员声明与修饰符。
const member_keywords = [_][]const u8{
    "func",   "init",    "prop",      "let",      "var",      "const", "mut",
    "static", "open",    "abstract",  "sealed",   "override", "redef", "operator",
    "public", "private", "protected", "internal", "foreign",
};

/// 函数体/语句关键字：局部声明与流程控制。
const statement_keywords = [_][]const u8{
    "let",  "var",   "const",   "if",     "else",  "while",    "for",
    "in",   "match", "case",    "return", "break", "continue", "throw",
    "try",  "catch", "finally", "spawn",  "sync",  "unsafe",   "func",
    "this", "super", "true",    "false",  "None",
};

/// 按作用域取关键字表。
fn keywordsFor(group: KeywordGroup) []const []const u8 {
    return switch (group) {
        .top_level => &top_level_keywords,
        .member => &member_keywords,
        .statement => &statement_keywords,
        .none => &.{},
    };
}

/// 判定光标所在作用域对应的关键字分组。
///
/// 通过文本定位最近的未闭合 `{`：没有则是顶层；头部是类型/扩展声明则是类型体；
/// 其余（函数体、流程控制块、lambda）按语句处理；位于未闭合 `(` 内视为参数列表，不提示关键字。
fn keywordGroupAt(content: []const u8, offset: u32) KeywordGroup {
    const limit: usize = @min(@as(usize, offset), content.len);
    var paren_depth: i32 = 0;
    var brace_depth: i32 = 0;
    var brace_pos: ?usize = null;
    var i = limit;
    while (i > 0) {
        i -= 1;
        switch (content[i]) {
            ')' => paren_depth += 1,
            '(' => {
                if (paren_depth == 0) return .none;
                paren_depth -= 1;
            },
            '}' => brace_depth += 1,
            '{' => {
                if (brace_depth == 0) {
                    brace_pos = i;
                    break;
                }
                brace_depth -= 1;
            },
            else => {},
        }
    }
    const brace = brace_pos orelse return .top_level;

    var start = brace;
    var scanned: usize = 0;
    while (start > 0 and scanned < 400) : (scanned += 1) {
        const char = content[start - 1];
        if (char == '{' or char == '}' or char == ';') break;
        start -= 1;
    }
    const header = content[start..brace];
    const type_keywords = [_][]const u8{ "class", "struct", "enum", "interface", "extend" };
    for (type_keywords) |keyword| {
        if (std.mem.indexOf(u8, header, keyword) != null) return .member;
    }
    return .statement;
}

/// 仓颉关键字表，用于补全；顺序按语言参考的声明与语句顺序排列。
pub const keywords = [_][]const u8{
    "abstract", "as",        "break",  "case",      "catch",    "class",    "const",   "continue",
    "enum",     "extend",    "false",  "finally",   "for",      "foreign",  "func",    "if",
    "import",   "in",        "init",   "interface", "internal", "is",       "let",     "macro",
    "match",    "mut",       "None",   "open",      "operator", "override", "package", "private",
    "prop",     "protected", "public", "redef",     "return",   "sealed",   "spawn",   "static",
    "struct",   "super",     "sync",   "this",      "throw",    "true",     "try",     "type",
    "unsafe",   "var",       "where",  "while",
};

/// 当前行是否处于 `import` 语句中；返回 `import` 之后到光标处的包路径片段。
fn importPathPrefix(content: []const u8, offset: u32) ?[]const u8 {
    var line_start: usize = @min(offset, content.len);
    while (line_start > 0 and content[line_start - 1] != '\n') line_start -= 1;
    const line = std.mem.trimStart(u8, content[line_start..@min(offset, content.len)], " \t");
    const prefixes = [_][]const u8{
        "public import ", "protected import ", "internal import ", "private import ", "import ",
    };
    for (prefixes) |prefix| {
        if (std.mem.startsWith(u8, line, prefix))
            return std.mem.trimStart(u8, line[prefix.len..], " \t");
    }
    return null;
}

/// 注解上下文补全：内置注解与当前作用域可见的用户宏。
fn collectAnnotationCompletions(
    db: *Database,
    alloc: std.mem.Allocator,
    file: common.FileId,
    offset: u32,
    prefix: []const u8,
) PlatformError![]CompletionCandidate {
    var out: std.ArrayListUnmanaged(CompletionCandidate) = .empty;
    errdefer out.deinit(alloc);

    for (common.annotation.name_specs) |spec| {
        if (prefix.len > 0 and !std.mem.startsWith(u8, spec.name, prefix)) continue;
        if (!common.isBuiltinAnnotationNameWithFeatures(spec.name, db.feature_set)) continue;
        try out.append(alloc, .{
            .target = .{ .prim = .unit },
            .kind = .macro_,
            .completion_kind = .annotation,
            .label = spec.name,
            .detail = "内置注解",
        });
    }

    if (try db.scopeAt(file, offset)) |scope| {
        const visible = try scope.collectVisibleSymbols(db.gpa, offset);
        defer db.gpa.free(visible);
        for (visible) |cand| {
            if (cand.kind != .macro_) continue;
            if (prefix.len > 0 and !std.mem.startsWith(u8, cand.label, prefix)) continue;
            var dup = false;
            for (out.items) |existing| {
                if (std.mem.eql(u8, existing.label, cand.label)) {
                    dup = true;
                    break;
                }
            }
            if (dup) continue;
            try out.append(alloc, .{
                .target = cand.target,
                .kind = .macro_,
                .completion_kind = .macro,
                .label = cand.label,
                .detail = "宏",
                .doc = cand.doc,
            });
        }
    }
    return out.toOwnedSlice(alloc);
}

/// `import` 上下文补全：优先识别最长包前缀，补全该包的公开符号与子包，同时保留包路径候选。
fn collectImportCompletions(
    db: *Database,
    alloc: std.mem.Allocator,
    path_prefix: []const u8,
) PlatformError![]CompletionCandidate {
    var out: std.ArrayListUnmanaged(CompletionCandidate) = .empty;
    errdefer out.deinit(alloc);
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(alloc);

    // 去掉末尾的空段（`import std.collection.` 的尾点），得到用于查找包前缀的分段。
    var segments: [64][]const u8 = undefined;
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, path_prefix, '.');
    while (it.next()) |segment| {
        if (segment.len == 0) continue;
        if (count >= segments.len) break;
        segments[count] = segment;
        count += 1;
    }

    var package: ?PackageId = null;
    var package_len: usize = 0;
    var length = count;
    while (length > 0) : (length -= 1) {
        const path = try joinSegments(alloc, segments[0..length]);
        if (try lookupPackage(db, path)) |pkg| {
            package = pkg;
            package_len = length;
            break;
        }
    }

    if (package) |pkg| {
        const symbol_prefix = if (count > package_len)
            try joinSegments(alloc, segments[package_len..count])
        else
            "";
        const package_path = try db.packageFullName(alloc, pkg);

        // 包内公开顶层符号。
        if (db.packageState(pkg)) |state| {
            var exports_it = state.top_exports.iterator();
            while (exports_it.next()) |entry| {
                const name = db.strings.get(entry.key_ptr.*);
                if (symbol_prefix.len > 0 and !fuzzy.matches(symbol_prefix, name)) continue;
                var chosen_kind: ?SymbolKind = null;
                for (entry.value_ptr.*) |exp| {
                    if (exp.vis != .public) continue;
                    const entry_def = db.getDef(exp.def) catch continue;
                    chosen_kind = entry_def.kind;
                    break;
                }
                const kind = chosen_kind orelse continue;
                const gop = try seen.getOrPut(alloc, name);
                if (gop.found_existing) continue;
                try out.append(alloc, .{
                    .target = .{ .pkg = pkg },
                    .kind = kind,
                    .completion_kind = .symbol,
                    .label = name,
                    .detail = package_path,
                });
            }
        } else |_| {}

        // 子包：与输入路径前缀匹配的完整包路径。
        if (db.config.preload_provider) |prov| {
            const children = try prov.vtable.listSubpackages(prov.ptr, db, pkg, db.gpa);
            defer db.gpa.free(children);
            for (children) |child| {
                const name = try db.packageFullName(alloc, child);
                if (!std.mem.startsWith(u8, name, path_prefix)) continue;
                const gop = try seen.getOrPut(alloc, name);
                if (gop.found_existing) continue;
                try out.append(alloc, .{
                    .target = .{ .pkg = child },
                    .kind = .package,
                    .completion_kind = .package,
                    .label = name,
                    .detail = "包",
                });
            }
        }
    }

    // 其余包路径候选（未识别出包前缀时用于逐段输入）。
    const paths = try collectPackagePathCompletions(db, alloc, path_prefix);
    defer alloc.free(paths);
    for (paths) |cand| {
        const gop = try seen.getOrPut(alloc, cand.label);
        if (gop.found_existing) continue;
        try out.append(alloc, cand);
    }
    return out.toOwnedSlice(alloc);
}

/// 用点号拼接路径分段。
fn joinSegments(alloc: std.mem.Allocator, segments: []const []const u8) std.mem.Allocator.Error![]const u8 {
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    for (segments, 0..) |segment, i| {
        if (i > 0) try out.append(alloc, '.');
        try out.appendSlice(alloc, segment);
    }
    return out.toOwnedSlice(alloc);
}

/// 按点分包路径查找包：先查工作区驻留表，再查预编译 Provider。
fn lookupPackage(db: *Database, path: []const u8) !?PackageId {
    var interned: [64]InternedId = undefined;
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, path, '.');
    while (it.next()) |segment| {
        if (segment.len == 0) return null;
        if (count >= interned.len) return null;
        interned[count] = try db.strings.intern(segment);
        count += 1;
    }
    if (count > 0) {
        if (db.pkg_interner.lookupPackage(null, interned[0..count])) |pkg| return pkg;
    }
    if (db.config.preload_provider) |prov| {
        if (prov.vtable.lookupPackagePath(prov.ptr, db, path)) |pkg| return pkg;
    }
    return null;
}

/// `import` 上下文补全包路径：工作区包与预编译索引提供的全部子包。
fn collectPackagePathCompletions(
    db: *Database,
    alloc: std.mem.Allocator,
    prefix: []const u8,
) PlatformError![]CompletionCandidate {
    var out: std.ArrayListUnmanaged(CompletionCandidate) = .empty;
    errdefer out.deinit(alloc);
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    defer seen.deinit(alloc);

    var pkg_it = db.packages.keyIterator();
    while (pkg_it.next()) |pkg_ptr| {
        const pkg = pkg_ptr.*;
        const name = try db.packageFullName(alloc, pkg);
        try appendPackageCandidate(db, alloc, &out, &seen, pkg, name, prefix);
    }

    if (db.config.preload_provider) |prov| {
        var queue: std.ArrayListUnmanaged(PackageId) = .empty;
        defer queue.deinit(db.gpa);
        const roots = try prov.vtable.listSubpackages(prov.ptr, db, null, db.gpa);
        defer db.gpa.free(roots);
        try queue.appendSlice(db.gpa, roots);
        while (queue.pop()) |pkg| {
            const name = try db.packageFullName(alloc, pkg);
            try appendPackageCandidate(db, alloc, &out, &seen, pkg, name, prefix);
            const children = try prov.vtable.listSubpackages(prov.ptr, db, pkg, db.gpa);
            defer db.gpa.free(children);
            try queue.appendSlice(db.gpa, children);
        }
    }
    return out.toOwnedSlice(alloc);
}

/// 追加一个包路径候选，按前缀过滤并按包名去重。
fn appendPackageCandidate(
    db: *Database,
    alloc: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(CompletionCandidate),
    seen: *std.StringHashMapUnmanaged(void),
    pkg: PackageId,
    name: []const u8,
    prefix: []const u8,
) !void {
    _ = db;
    if (prefix.len > 0 and !std.mem.startsWith(u8, name, prefix)) return;
    const gop = try seen.getOrPut(alloc, name);
    if (gop.found_existing) return;
    try out.append(alloc, .{
        .target = .{ .pkg = pkg },
        .kind = .package,
        .completion_kind = .package,
        .label = name,
        .detail = "包",
    });
}

/// 补全列表里是否已有同名候选（可见符号优先，不再补自动导入项）。
fn isAlreadyVisible(candidates: []const CompletionCandidate, label: []const u8) bool {
    for (candidates) |cand| {
        if (cand.completion_kind == .symbol and std.mem.eql(u8, cand.label, label)) return true;
    }
    return false;
}

/// 目标包是否已通过通配符导入。
fn isPackageGlobImported(rd: *const @import("../resolve/scope.zig").FileResolveData, pkg: PackageId) bool {
    for (rd.glob_import_pkgs) |imported| {
        if (imported.index() == pkg.index()) return true;
    }
    return false;
}

/// 按名字查找可见符号视图（含预编译包公开符号），用于悬停回退。
pub fn symbolsNamed(
    db: *Database,
    alloc: std.mem.Allocator,
    file: common.FileId,
    offset: u32,
    name: []const u8,
) PlatformError![]SymbolView {
    var out: std.ArrayListUnmanaged(SymbolView) = .empty;
    errdefer out.deinit(alloc);
    var seen: std.AutoHashMapUnmanaged(DefId, void) = .empty;
    defer seen.deinit(db.gpa);

    if (try db.scopeAt(file, offset)) |scope| {
        const visible = try scope.collectVisibleSymbols(db.gpa, offset);
        defer db.gpa.free(visible);
        for (visible) |cand| {
            if (!std.mem.eql(u8, cand.label, name)) continue;
            if (cand.target != .def) continue;
            if (seen.contains(cand.target.def)) continue;
            try seen.put(db.gpa, cand.target.def, {});
            try out.append(alloc, try symbol_view_mod.buildSymbolView(db, file, cand.target));
        }
    }
    if (out.items.len > 0) return out.toOwnedSlice(alloc);

    if (db.config.preload_provider) |prov| {
        const matches = try prov.vtable.searchExportedSymbols(prov.ptr, db, name, db.gpa);
        defer db.gpa.free(matches);
        for (matches) |m| {
            if (!std.mem.eql(u8, db.strings.get(m.name), name)) continue;
            const state = db.packageState(m.pkg) catch continue;
            for (state.lookupTop(m.name)) |exp| {
                const entry = db.getDef(exp.def) catch continue;
                if (entry.effective_vis != .public) continue;
                if (seen.contains(exp.def)) continue;
                try seen.put(db.gpa, exp.def, {});
                try out.append(alloc, try symbol_view_mod.buildSymbolView(db, file, .{ .def = exp.def }));
            }
        }
    }
    return out.toOwnedSlice(alloc);
}

/// 为预编译包里的候选补上签名与文档：加载目标包并构造符号视图。
fn fillPreloadCandidateDetails(
    db: *Database,
    alloc: std.mem.Allocator,
    file: common.FileId,
    cand: *CompletionCandidate,
) !void {
    _ = alloc;
    const ps = db.packageState(cand.auto_import_pkg.?) catch return;
    const name_id = try db.strings.intern(cand.label);
    for (ps.lookupTop(name_id)) |exp| {
        const entry = db.getDef(exp.def) catch continue;
        if (entry.kind != cand.kind) continue;
        const view = symbol_view_mod.buildSymbolView(db, file, .{ .def = exp.def }) catch continue;
        cand.detail = if (view.signature_view) |sig| sig.display else view.type_view.display;
        cand.doc = view.doc;
        return;
    }
}

/// 收集类型声明的全部构造器视图（用于构造调用的签名帮助）。
///
/// 目标不是 class/struct 声明时返回空切片；返回切片由 `alloc` 分配。
pub fn constructorsAt(
    db: *Database,
    alloc: std.mem.Allocator,
    file: common.FileId,
    offset: u32,
) PlatformError![]SymbolView {
    const primary = (try symbolAt(db, file, offset)) orelse return alloc.alloc(SymbolView, 0);
    if (primary.target != .def) return alloc.alloc(SymbolView, 0);
    return constructorsAtDef(db, alloc, file, primary.target.def);
}

/// 收集指定类型声明的全部构造器视图；目标不是 class/struct 时返回空切片。
fn constructorsAtDef(
    db: *Database,
    alloc: std.mem.Allocator,
    file: common.FileId,
    def_id: DefId,
) PlatformError![]SymbolView {
    const entry = db.getDef(def_id) catch return alloc.alloc(SymbolView, 0);
    if (entry.kind != .class_ and entry.kind != .struct_) return alloc.alloc(SymbolView, 0);

    // 预编译包的 `DefEntry.members` 不落盘，按 `owner` 扫描包内声明以同时覆盖源码与预编译包。
    var views: std.ArrayListUnmanaged(SymbolView) = .empty;
    errdefer views.deinit(alloc);
    const state = db.packageState(def_id.pkg) catch return alloc.alloc(SymbolView, 0);
    for (state.defs) |member_entry| {
        const owner = member_entry.owner orelse continue;
        if (!DefId.eql(owner, def_id)) continue;
        if (member_entry.kind != .constructor and member_entry.kind != .primary_ctor) continue;
        try views.append(alloc, try symbol_view_mod.buildSymbolView(db, file, .{ .def = member_entry.id }));
    }
    return views.toOwnedSlice(alloc);
}

/// 按名字查找可调用声明（含类型构造器）：先查当前作用域，再查预编译包的公开符号。
///
/// 用于签名帮助在代码未写完（解析/类型检查未完成）时仍能按标识符文本找到候选。
pub fn callablesNamed(
    db: *Database,
    alloc: std.mem.Allocator,
    file: common.FileId,
    offset: u32,
    name: []const u8,
) PlatformError![]SymbolView {
    var out: std.ArrayListUnmanaged(SymbolView) = .empty;
    errdefer out.deinit(alloc);
    var seen: std.AutoHashMapUnmanaged(DefId, void) = .empty;
    defer seen.deinit(db.gpa);

    if (try db.scopeAt(file, offset)) |scope| {
        const visible = try scope.collectVisibleSymbols(db.gpa, offset);
        defer db.gpa.free(visible);
        for (visible) |cand| {
            if (!std.mem.eql(u8, cand.label, name)) continue;
            if (cand.target != .def) continue;
            if (seen.contains(cand.target.def)) continue;
            const entry = db.getDef(cand.target.def) catch continue;
            if (isCallableKind(entry.kind)) {
                try seen.put(db.gpa, cand.target.def, {});
                try out.append(alloc, try symbol_view_mod.buildSymbolView(db, file, cand.target));
            } else if (entry.kind == .class_ or entry.kind == .struct_) {
                try seen.put(db.gpa, cand.target.def, {});
                const ctors = try constructorsAtDef(db, alloc, file, cand.target.def);
                try out.appendSlice(alloc, ctors);
            }
        }
    }
    if (out.items.len > 0) return out.toOwnedSlice(alloc);

    if (db.config.preload_provider) |prov| {
        const matches = try prov.vtable.searchExportedSymbols(prov.ptr, db, name, db.gpa);
        defer db.gpa.free(matches);
        for (matches) |m| {
            if (!std.mem.eql(u8, db.strings.get(m.name), name)) continue;
            const state = db.packageState(m.pkg) catch continue;
            for (state.lookupTop(m.name)) |exp| {
                const entry = db.getDef(exp.def) catch continue;
                if (entry.effective_vis != .public) continue;
                if (seen.contains(exp.def)) continue;
                if (isCallableKind(entry.kind)) {
                    try seen.put(db.gpa, exp.def, {});
                    try out.append(alloc, try symbol_view_mod.buildSymbolView(db, file, .{ .def = exp.def }));
                } else if (entry.kind == .class_ or entry.kind == .struct_) {
                    try seen.put(db.gpa, exp.def, {});
                    const ctors = try constructorsAtDef(db, alloc, file, exp.def);
                    try out.appendSlice(alloc, ctors);
                }
            }
        }
    }
    return out.toOwnedSlice(alloc);
}

/// 收集指定位置的补全候选列表（自动区分点分成员补全、包/导入路径补全与无限定作用域补全）。
/// 返回切片由调用者传入的 `alloc` 分配，结束后须由调用者释放；条目内文本切片借用自 `StringInterner` 与 `view_arena`。
pub fn completionsAt(
    db: *Database,
    alloc: std.mem.Allocator,
    file: common.FileId,
    offset: u32,
) PlatformError![]CompletionCandidate {
    if (db.isPreloadViewFile(file)) return try alloc.alloc(CompletionCandidate, 0);
    const content = try db.fileContent(file);
    const safe_off = @min(offset, @as(u32, @intCast(content.len)));

    // 字符串与注释里不提供补全，避免关键字/注解候选污染文本。
    if (lexicalContext(content, safe_off) != .code) return try alloc.alloc(CompletionCandidate, 0);

    // 探测光标前最近非空白字符是否为 '.'（点分成员或子包补全）
    var cur = safe_off;
    while (cur > 0 and (content[cur - 1] == ' ' or content[cur - 1] == '\t')) cur -= 1;
    // 回退已输入的标识符前缀
    const prefix_end = cur;
    while (cur > 0 and isIdentChar(content[cur - 1])) cur -= 1;
    const prefix = content[cur..prefix_end];

    var dot_pos = cur;
    while (dot_pos > 0 and (content[dot_pos - 1] == ' ' or content[dot_pos - 1] == '\t')) dot_pos -= 1;

    // 注解上下文：`@` 之后补全内置注解与用户宏，不再返回普通符号。
    if (dot_pos > 0 and content[dot_pos - 1] == '@')
        return collectAnnotationCompletions(db, alloc, file, safe_off, prefix);

    // import 上下文：`import std.col` 补包路径，`import std.collection.` 之后补包内符号。
    if (importPathPrefix(content, safe_off)) |path_prefix|
        return collectImportCompletions(db, alloc, path_prefix);

    if (dot_pos > 0 and content[dot_pos - 1] == '.') {
        const before_dot = dot_pos - 1;
        if (before_dot > 0) {
            if (try symbolAt(db, file, before_dot - 1)) |recv_view| {
                if (recv_view.target == .pkg) {
                    return collectPackageMemberCompletions(db, alloc, file, recv_view.target.pkg, prefix);
                }
                return collectReceiverMemberCompletions(db, alloc, file, recv_view.type_view.id, prefix);
            }
        }
    }

    // 无限定作用域补全
    const sv_opt = try db.scopeAt(file, safe_off);
    var out: std.ArrayListUnmanaged(CompletionCandidate) = .empty;
    errdefer out.deinit(alloc);

    if (sv_opt) |sv| {
        const visible = try sv.collectVisibleSymbols(db.gpa, safe_off);
        defer db.gpa.free(visible);
        for (visible) |cand| {
            var scored = cand;
            if (prefix.len > 0) {
                if (!fuzzy.matches(prefix, cand.label)) continue;
                scored.fuzzy_score = fuzzy.score(prefix, cand.label) orelse 1;
            }
            try out.append(alloc, scored);
        }
    }

    // 为作用域内的符号补上签名与文档（限制数量，避免每次按键构造过多视图）。
    var filled: usize = 0;
    for (out.items) |*cand| {
        if (filled >= 200) break;
        if (cand.completion_kind != .symbol) continue;
        if (cand.target != .def) continue;
        if (cand.detail != null and cand.doc != null) continue;
        const view = symbol_view_mod.buildSymbolView(db, file, cand.target) catch continue;
        if (cand.detail == null)
            cand.detail = if (view.signature_view) |sig| sig.display else view.type_view.display;
        if (cand.doc == null) cand.doc = view.doc;
        filled += 1;
    }

    // 关键字只在语句/声明起始位置提供，并按所在作用域过滤：顶层不提示 `for` 等语句关键字。
    if (isStatementStart(content, cur)) {
        const group = keywordGroupAt(content, cur);
        for (keywordsFor(group)) |keyword| {
            if (prefix.len > 0 and !std.mem.startsWith(u8, keyword, prefix)) continue;
            try out.append(alloc, .{
                .target = .{ .prim = .unit },
                .kind = .variable,
                .completion_kind = .keyword,
                .label = keyword,
                .detail = "关键字",
            });
        }
    }

    // 若配置了外部预编译索引且输入了非空前缀，附带可自动导入的标准库符号候选。
    // 前缀精确检索之外，再用首字符检索一次并做模糊过滤，容忍拼写错误。
    if (prefix.len > 0) {
        const rd = try db.resolve(file);
        if (db.config.preload_provider) |prov| {
            var seen: std.StringHashMapUnmanaged(void) = .empty;
            defer seen.deinit(alloc);
            const searches: []const []const u8 = if (prefix.len > 1)
                &.{ prefix, prefix[0..1] }
            else
                &.{prefix};
            for (searches) |search_prefix| {
                const matches = try prov.vtable.searchExportedSymbols(prov.ptr, db, search_prefix, db.gpa);
                defer db.gpa.free(matches);
                for (matches) |m| {
                    const label = db.strings.get(m.name);
                    if (!fuzzy.matches(prefix, label)) continue;
                    // 已在作用域可见或已导入的符号不再作为自动导入候选，避免重复项与重复 import。
                    if (isAlreadyVisible(out.items, label)) continue;
                    if (rd.explicit_imports.contains(m.name)) continue;
                    if (isPackageGlobImported(rd, m.pkg)) continue;
                    const scored = fuzzy.score(prefix, label) orelse 1;
                    const key = try std.fmt.allocPrint(alloc, "{d}:{s}", .{ m.pkg.index(), label });
                    const gop = try seen.getOrPut(alloc, key);
                    if (gop.found_existing) continue;
                    var cand = CompletionCandidate{
                        .target = .{ .pkg = m.pkg },
                        .kind = m.kind,
                        .label = label,
                        .auto_import_pkg = m.pkg,
                        .auto_import_path = db.packageFullName(alloc, m.pkg) catch null,
                        .fuzzy_score = scored,
                    };
                    try fillPreloadCandidateDetails(db, alloc, file, &cand);
                    try out.append(alloc, cand);
                }
            }
        }
    }

    return out.toOwnedSlice(alloc);
}

/// 将内置目录顶层类型符号追加到补全列表。
///
/// 目录包 `$builtin` 含 `$` 无法被导入，其类型按逻辑包 `std.core` 的预导入暴露；
/// 可见性统一按 `db.builtinTypeVisible(def, file_pkg)` 判定（当前仅 `RawArray` 受
/// `opencj/global_embed_api` 门控）；`VArray` 是类型关键字，不作为补全名称出现。
/// `file_pkg` 是发起查询的文件所属包，`prefix` 为空时不过滤。
/// 与 `out` 中已有的同名候选去重：已在源码 `std.core` 声明中的同名类型优先。
pub fn appendBuiltinCatalogTypeCompletions(
    db: *Database,
    alloc: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(CompletionCandidate),
    file_pkg: PackageId,
    prefix: []const u8,
) PlatformError!void {
    var taken: std.StringHashMapUnmanaged(void) = .empty;
    defer taken.deinit(db.gpa);
    for (out.items) |cand| try taken.put(db.gpa, cand.label, {});

    const catalog_types = [_]?DefId{
        db.types.known.cpointer_type,
        db.types.known.cstring_type,
        db.types.known.cfunc_type,
        db.types.known.raw_array_type,
    };
    for (catalog_types) |maybe_def| {
        const def = maybe_def orelse continue;
        if (!try db.builtinTypeVisible(def, file_pkg)) continue;
        const entry = try db.getDef(def);
        const label = db.strings.get(entry.name);
        if (prefix.len > 0 and !std.mem.startsWith(u8, label, prefix)) continue;
        if (taken.contains(label)) continue;
        try taken.put(db.gpa, label, {});
        try out.append(alloc, .{
            .target = .{ .def = def },
            .kind = entry.kind,
            .label = label,
            .doc = if (entry.doc) |d| db.strings.get(d) else null,
        });
    }
}

/// 收集包限定路径 `pkg.` 后的直接导出符号与预编译子包补全候选。
fn collectPackageMemberCompletions(
    db: *Database,
    alloc: std.mem.Allocator,
    file: common.FileId,
    pkg_id: PackageId,
    prefix: []const u8,
) PlatformError![]CompletionCandidate {
    var out: std.ArrayListUnmanaged(CompletionCandidate) = .empty;
    errdefer out.deinit(alloc);

    const rd = try db.resolve(file);
    const rel = db.pkg_interner.relation(rd.pkg_id, pkg_id);

    if (db.packageState(pkg_id)) |ps| {
        var it = ps.top_exports.iterator();
        while (it.next()) |kv| {
            const label = db.strings.get(kv.key_ptr.*);
            if (prefix.len > 0 and !std.mem.startsWith(u8, label, prefix)) continue;
            for (kv.value_ptr.*) |exp| {
                if (!access_mod.isVisibleInRelation(exp.vis, rel)) continue;
                const de = db.getDef(exp.def) catch continue;
                try out.append(alloc, .{
                    .target = .{ .def = exp.def },
                    .kind = de.kind,
                    .label = label,
                    .doc = if (de.doc) |d| db.strings.get(d) else null,
                });
            }
        }
    } else |_| {}

    // 逻辑包 `std.core` 同时暴露内置目录类型；目录包 `$builtin` 不可导入，不作为真实包参与枚举。
    if (db.isStdCorePackage(pkg_id)) {
        try appendBuiltinCatalogTypeCompletions(db, alloc, &out, rd.pkg_id, prefix);
    }

    if (db.config.preload_provider) |prov| {
        const subpkgs = try prov.vtable.listSubpackages(prov.ptr, db, pkg_id, db.gpa);
        defer db.gpa.free(subpkgs);
        for (subpkgs) |sp| {
            const info = db.pkg_interner.getPackage(sp);
            if (info.segments.len == 0) continue;
            const seg = db.strings.get(info.segments[info.segments.len - 1]);
            if (prefix.len > 0 and !std.mem.startsWith(u8, seg, prefix)) continue;
            try out.append(alloc, .{
                .target = .{ .pkg = sp },
                .kind = .package,
                .label = seg,
            });
        }
    }
    return out.toOwnedSlice(alloc);
}

/// 将可见 `extend` 定义中目标类型匹配 `recv_ty` 的成员追加到补全列表（同一目标只取首个匹配的扩展记录）。
fn appendMatchingExtendMembers(
    db: *Database,
    alloc: std.mem.Allocator,
    file: common.FileId,
    recv_ty: ids.TypeId,
    ext_defs: []const DefId,
    out: *std.ArrayListUnmanaged(CompletionCandidate),
    seen: *std.AutoHashMapUnmanaged(DefId, void),
    ctx: ids.AccessContext,
    prefix: []const u8,
) PlatformError!void {
    for (ext_defs) |ext_def| {
        const eps = db.packageState(ext_def.pkg) catch continue;
        const ext = eps.findExtend(ext_def) orelse continue;
        const matched = (try subtype_mod.matchExtendTarget(db, db.gpa, file, recv_ty, ext.*)) orelse continue;
        defer db.gpa.free(matched);
        try appendMembersOfDef(db, alloc, out, seen, ext_def, ctx, prefix, true);
    }
}

/// 收集接收者类型 `recv_ty` 的成员与可见 `extend` 扩展方法补全候选。
fn collectReceiverMemberCompletions(
    db: *Database,
    alloc: std.mem.Allocator,
    file: common.FileId,
    recv_ty: ids.TypeId,
    prefix: []const u8,
) PlatformError![]CompletionCandidate {
    var out: std.ArrayListUnmanaged(CompletionCandidate) = .empty;
    errdefer out.deinit(alloc);
    var seen: std.AutoHashMapUnmanaged(DefId, void) = .empty;
    defer seen.deinit(db.gpa);

    const rd = try db.resolve(file);
    const unboxed = db.types.unboxOption(recv_ty);
    const ctx: ids.AccessContext = .{
        .module_id = rd.module_id,
        .pkg_id = rd.pkg_id,
        .file_id = file,
    };

    switch (db.types.get(unboxed)) {
        .nominal => |nom| {
            try appendMembersOfDef(db, alloc, &out, &seen, nom.def, ctx, prefix, false);
            const supers = try subtype_mod.collectAllSupertypes(db, db.gpa, file, unboxed);
            defer db.gpa.free(supers);
            for (supers) |st| {
                if (db.types.get(st) == .nominal) {
                    try appendMembersOfDef(db, alloc, &out, &seen, db.types.get(st).nominal.def, ctx, prefix, false);
                }
            }
            try appendMatchingExtendMembers(db, alloc, file, unboxed, rd.visible_extends.getForNominal(nom.def), &out, &seen, ctx, prefix);
        },
        .prim => |pk| {
            for (rd.visible_extends.getForPrim(pk)) |ext_def| {
                try appendMembersOfDef(db, alloc, &out, &seen, ext_def, ctx, prefix, true);
            }
        },
        .cpointer, .raw_array, .varray, .func => {
            const builtin_target = subtype_mod.builtinExtendTargetOf(db, unboxed) orelse return out.toOwnedSlice(alloc);
            try appendMatchingExtendMembers(db, alloc, file, unboxed, rd.visible_extends.getForBuiltin(builtin_target), &out, &seen, ctx, prefix);
        },
        else => {},
    }

    // 同一名字可能同时来自自身声明与父类型/接口实现，按名字去重（保留最先加入的自身成员）。
    var labels: std.StringHashMapUnmanaged(void) = .empty;
    defer labels.deinit(db.gpa);
    var write: usize = 0;
    for (out.items) |cand| {
        if (labels.contains(cand.label)) continue;
        try labels.put(db.gpa, cand.label, {});
        out.items[write] = cand;
        write += 1;
    }
    out.shrinkRetainingCapacity(write);

    return out.toOwnedSlice(alloc);
}

/// 将指定容器或扩展定义中的可访问成员追加到补全列表。
fn appendMembersOfDef(
    db: *Database,
    alloc: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(CompletionCandidate),
    seen: *std.AutoHashMapUnmanaged(DefId, void),
    owner_def: DefId,
    ctx: ids.AccessContext,
    prefix: []const u8,
    is_ext: bool,
) PlatformError!void {
    const oe = db.getDef(owner_def) catch return;
    for (oe.members) |m_def| {
        if (seen.contains(m_def)) continue;
        const me = db.getDef(m_def) catch continue;
        if (me.kind == .constructor or me.kind == .finalizer) continue;
        // 运算符方法只能以运算符形式调用，不出现在 `.` 补全里。
        if (me.flags.is_operator) continue;
        const label = db.strings.get(me.name);
        if (prefix.len > 0 and !std.mem.startsWith(u8, label, prefix)) continue;
        if (is_ext) {
            if (!try access_mod.isExtendMemberAccessible(db, ctx.file_id, owner_def, m_def)) continue;
        } else {
            if (!try access_mod.checkAccess(db, m_def, ctx)) continue;
        }
        try seen.put(db.gpa, m_def, {});
        try out.append(alloc, .{
            .target = .{ .def = m_def },
            .kind = me.kind,
            .label = label,
            .doc = if (me.doc) |d| db.strings.get(d) else null,
            .is_extension_member = is_ext,
        });
    }
}

/// 判断当前源文件是否为已登记工作区文件中的首个（用于全局入口缺失诊断只报一次）。
fn isFirstWorkspaceFile(db: *Database, file: common.FileId) bool {
    const entry_files = db.config.module.entry_files;
    if (entry_files.len > 0) {
        const cur = db.source.get(file) orelse return false;
        const path = cur.path orelse return false;
        return std.mem.eql(u8, path, entry_files[0]);
    }
    var it = db.source.iterator();
    while (it.next()) |entry| {
        const f = db.source.get(entry.id) orelse continue;
        if (f.kind != .workspace) continue;
        if (db.isPreloadViewFile(entry.id)) continue;
        return common.FileId.eql(entry.id, file);
    }
    return false;
}

/// 扫描全部工作区源码包，判断是否存在可执行入口 `main` 声明（含宏展开产物）。
fn workspaceHasEntryMain(db: *Database) PlatformError!bool {
    const entry_files = db.config.module.entry_files;
    var it = db.source.iterator();
    while (it.next()) |entry| {
        const f = db.source.get(entry.id) orelse continue;
        if (f.kind != .workspace) continue;
        if (db.isPreloadViewFile(entry.id)) continue;
        if (entry_files.len > 0) {
            const path = f.path orelse continue;
            var matched = false;
            for (entry_files) |ef| {
                if (std.mem.eql(u8, ef, path)) {
                    matched = true;
                    break;
                }
            }
            if (!matched) continue;
        }
        const pkg = db.packageOfFile(entry.id) catch continue;
        const ps = db.packageState(pkg) catch continue;
        for (ps.defs) |de| {
            if (!de.flags.is_entry_main) continue;
            if (entry_files.len == 0) return true;
            const sfile = de.source_file orelse continue;
            const s = db.source.get(sfile) orelse continue;
            const spath = s.path orelse continue;
            for (entry_files) |ef| {
                if (std.mem.eql(u8, ef, spath)) return true;
            }
        }
    }
    return false;
}

/// 判断文件是否显式导入了 `std.core.Object`（通配导入 `std.core.*` 或具名/别名导入 Object）。
fn fileImportsCoreObject(db: *Database, rd: *const scope_mod.FileResolveData) bool {
    const core_pkg = db.types.known.std_core_pkg orelse return false;
    for (rd.glob_import_pkgs) |gp| {
        if (gp == core_pkg) return true;
    }
    const object_name = db.strings.lookup("Object") orelse return false;
    var it = rd.explicit_imports.iterator();
    while (it.next()) |kv| {
        for (kv.value_ptr.*) |exp| {
            if (exp.def.pkg != core_pkg) continue;
            const de = db.getDef(exp.def) catch continue;
            if (de.name == object_name) return true;
        }
    }
    return false;
}

/// 聚合单文件全部阶段诊断（词法、语法、`lower`、包级、`resolve` 与本文件全部声明项 `typeck`），
/// 按文件内位置优先 `(range.start, range.end, severity, source_order)` 稳定排序。
///
/// 返回切片由调用者传入的 `alloc` 分配，结束后须由调用者通过 `alloc.free` 释放。
/// 每条诊断的 `message` 与 `related[].message` 都深拷贝进本文件的 `FileQueryState.diag_arena`，
/// 在以下两个事件中最先发生的那一个之前有效：再次对同一文件调用 `allDiagnostics`，
/// 或 `Database.removeFile(file)`。跨这两个事件持有返回值即为悬垂读取。
pub fn allDiagnostics(
    db: *Database,
    alloc: std.mem.Allocator,
    file: common.FileId,
) PlatformError![]common.Diagnostic {
    if (db.isPreloadViewFile(file)) return try alloc.alloc(common.Diagnostic, 0);
    const fs = db.file_states.get(file) orelse return error.InvalidFileId;
    // 进入查询即重置诊断文本池：上一次返回的诊断文本到这里全部失效。
    _ = fs.diag_arena.reset(.retain_capacity);
    const diag_alloc = fs.diag_arena.allocator();

    _ = try db.parse(file);
    const lowered = try db.lower(file);

    // 先触发本文件所有声明项的类型检查，确保可能出现的 sema_arena 阈值重置全部稳定完成后再收集诊断借用切片。
    for (0..lowered.lowered_items.len) |i| {
        _ = try db.typeCheckItem(.{ .file = file, .item = common.ItemId.fromIndex(@intCast(i)) });
    }

    const rd = try db.resolve(file);
    const ps = try db.packageState(rd.pkg_id);

    const DedupEntry = struct {
        diag: common.Diagnostic,
        origin_id: u64,
    };
    var entries: std.ArrayListUnmanaged(DedupEntry) = .empty;
    defer entries.deinit(db.gpa);

    try appendClonedEntries(&entries, db.gpa, diag_alloc, fs.parse_diagnostics, 0);
    try appendClonedEntries(&entries, db.gpa, diag_alloc, lowered.diagnostics, 0);
    for (lowered.lowered_items) |li| {
        try appendClonedEntries(&entries, db.gpa, diag_alloc, li.diagnostics, 0);
    }
    try appendClonedEntries(&entries, db.gpa, diag_alloc, try db.declCheck(file), 0);
    const is_first_pkg_file = ps.files.len > 0 and common.FileId.eql(ps.files[0], file);
    for (ps.diagnostics) |d| {
        const belongs = common.FileId.eql(d.file, file) or
            (is_first_pkg_file and db.source.get(d.file) == null);
        if (!belongs) continue;
        var cloned = try cloneDiagnostic(diag_alloc, d);
        if (is_first_pkg_file and db.source.get(d.file) == null) {
            cloned.file = file;
        }
        try entries.append(db.gpa, .{ .diag = cloned, .origin_id = 0 });
    }
    try appendClonedEntries(&entries, db.gpa, diag_alloc, rd.diagnostics, 0);

    // 可执行包入口 `main` 缺失与 `--no-prelude` 下 `std.core.Object` 可见性前置检查。
    const cur_src = db.source.get(file) orelse return error.InvalidFileId;
    if (cur_src.kind == .workspace) {
        if (!db.config.compile_macro and db.config.module.check_entry and db.config.module.output_kind == .exe and
            isFirstWorkspaceFile(db, file) and !try workspaceHasEntryMain(db))
        {
            const main_spec = diag_specs.get(.sema_main_missing);
            try entries.append(db.gpa, .{
                .diag = .{
                    .id = main_spec.name,
                    .file = file,
                    .range = .{ .start = 0, .end = 1 },
                    .severity = .err,
                    .source = .typeck,
                    .message = try diag_alloc.dupe(u8, main_spec.template),
                },
                .origin_id = 0,
            });
        }
        if (!db.config.target.implicit_prelude and !fileImportsCoreObject(db, rd)) {
            const obj_spec = diag_specs.get(.sema_core_object_not_found_when_no_prelude);
            try entries.append(db.gpa, .{
                .diag = .{
                    .id = obj_spec.name,
                    .file = file,
                    .range = .{ .start = 0, .end = 1 },
                    .severity = .err,
                    .source = .typeck,
                    .message = try diag_alloc.dupe(u8, obj_spec.template),
                },
                .origin_id = 0,
            });
        }
    }

    // 展开记录里的诊断（宏体上报、失败原因）位置已在调用点坐标系。
    for (fs.expansions) |maybe_record| {
        const record = maybe_record orelse continue;
        try appendClonedEntries(&entries, db.gpa, diag_alloc, record.diagnostics, 0);
    }

    for (0..lowered.lowered_items.len) |i| {
        const tc = try db.typeCheckItem(.{ .file = file, .item = common.ItemId.fromIndex(@intCast(i)) });
        try appendClonedEntries(&entries, db.gpa, diag_alloc, tc.diagnostics, 0);
    }

    // 合成源自身的各阶段诊断映射回调用点区间；原始产物位置保留在 `related` 里。
    try appendSyntheticEntries(db, db.gpa, diag_alloc, &entries, file);

    // 去重键为 `(id, file, range, origin)`，只对 `id != null` 生效。
    var out: std.ArrayListUnmanaged(common.Diagnostic) = .empty;
    errdefer out.deinit(alloc);
    const DedupKey = struct {
        id_ptr: usize,
        id_len: usize,
        file_idx: u32,
        file_gen: u32,
        start: u32,
        end: u32,
        origin: u64,
    };
    var seen_keys: std.AutoHashMapUnmanaged(DedupKey, void) = .empty;
    defer seen_keys.deinit(db.gpa);
    for (entries.items) |entry| {
        if (entry.diag.id) |id_str| {
            const key: DedupKey = .{
                .id_ptr = @intFromPtr(id_str.ptr),
                .id_len = id_str.len,
                .file_idx = entry.diag.file.index,
                .file_gen = entry.diag.file.generation,
                .start = entry.diag.range.start,
                .end = entry.diag.range.end,
                .origin = entry.origin_id,
            };
            const gop = try seen_keys.getOrPut(db.gpa, key);
            if (gop.found_existing) continue;
        }
        try out.append(alloc, entry.diag);
    }

    if (db.macro_terminated_cleanly) {
        out.clearRetainingCapacity();
        return out.toOwnedSlice(alloc);
    }
    std.mem.sort(common.Diagnostic, out.items, {}, diagnosticPosLessThan);
    return out.toOwnedSlice(alloc);
}

/// 包装带来源标识的诊断条目（仅 `allDiagnostics` 去重使用）。
const DedupDiagEntry = struct {
    diag: common.Diagnostic,
    origin_id: u64,
};

/// 把一组诊断逐条深拷贝并补齐 `id` 后追加进去重列表。
///
/// 指针内存约定：`out` 的条目数组由 `alloc` 分配，条目内的文本由 `text_alloc` 分配，
/// 随 `text_alloc` 所属内存池释放。
fn appendClonedEntries(
    out: anytype,
    alloc: std.mem.Allocator,
    text_alloc: std.mem.Allocator,
    items: []const common.Diagnostic,
    origin_id: u64,
) std.mem.Allocator.Error!void {
    for (items) |item| {
        try out.append(alloc, .{
            .diag = try cloneDiagnostic(text_alloc, item),
            .origin_id = origin_id,
        });
    }
}

/// 深拷贝一条诊断的 `message` 与 `related[].message` 到 `text_alloc`，并按 `Specs` 补齐缺失的 `id`。
///
/// `related` 里的文件与位置照抄；只有文本需要深拷贝。
fn cloneDiagnostic(text_alloc: std.mem.Allocator, item: common.Diagnostic) std.mem.Allocator.Error!common.Diagnostic {
    var cloned = item;
    if (cloned.id == null) {
        if (diag_specs.inferIdFromMessage(item.message)) |inferred| {
            const spec = diag_specs.get(inferred);
            cloned.id = spec.name;
            if (inferred == .sema_float_literal_too_large or inferred == .sema_float_literal_too_small) {
                cloned.severity = spec.severity;
            }
        }
    }
    cloned.message = try text_alloc.dupe(u8, item.message);
    if (item.related.len == 0) return cloned;
    const related = try text_alloc.alloc(common.RelatedInfo, item.related.len);
    for (item.related, related) |src, *dst| {
        dst.* = src;
        dst.message = try text_alloc.dupe(u8, src.message);
    }
    cloned.related = related;
    return cloned;
}

/// 把出现位置映射回调用点文件；无法用单个区间表示时保留原位置。
fn mappedLocation(db: *Database, file: common.FileId, range: common.TextRange) Location {
    if (db.mapToOrigin(file, range)) |mapped| return .{ .file = mapped.file, .range = mapped.range };
    return .{ .file = file, .range = range };
}

/// 收集调用点文件全部合成源的诊断，把主区间映射回调用点、原始产物位置放进 `related`。
///
/// 映射失败的诊断（产物区间与原文混在同一段内，无法用单个区间表示）丢弃：调用点一侧的
/// 诊断已经能解释该次展开；保留合成源坐标会让对外位置落在不存在的文件区间上。
///
/// 指针内存约定：重映射后的文本直接写入调用方传入的 `text_alloc`（`FileQueryState.diag_arena`），
/// 不再向合成源的 `expansion_arena` 追加，避免每次查询都让该内存池单调增长。
fn appendSyntheticEntries(
    db: *Database,
    alloc: std.mem.Allocator,
    text_alloc: std.mem.Allocator,
    out: anytype,
    caller: common.FileId,
) PlatformError!void {
    var synthetic: std.ArrayListUnmanaged(common.FileId) = .empty;
    defer synthetic.deinit(db.gpa);
    var it = db.expansion_index.iterator();
    while (it.next()) |kv| {
        if (!common.FileId.eql(kv.value_ptr.*.caller, caller)) continue;
        synthetic.append(db.gpa, kv.key_ptr.*) catch break;
    }

    for (synthetic.items) |sid| {
        const lowered = try db.lower(sid);
        const srd = try db.resolve(sid);
        const sfs = db.file_states.get(sid) orelse continue;

        var own: std.ArrayListUnmanaged(common.Diagnostic) = .empty;
        defer own.deinit(db.gpa);
        try own.appendSlice(db.gpa, sfs.parse_diagnostics);
        try own.appendSlice(db.gpa, lowered.diagnostics);
        for (lowered.lowered_items) |li| try own.appendSlice(db.gpa, li.diagnostics);
        try own.appendSlice(db.gpa, try db.declCheck(sid));
        try own.appendSlice(db.gpa, srd.diagnostics);
        const s_pkg = db.packageOfFile(sid) catch null;
        if (s_pkg) |pkg_id| {
            const sps = db.packageState(pkg_id) catch null;
            if (sps) |st| {
                for (st.diagnostics) |d| {
                    if (common.FileId.eql(d.file, sid)) try own.append(db.gpa, d);
                }
            }
        }
        for (0..lowered.lowered_items.len) |i| {
            const tc = try db.typeCheckItem(.{ .file = sid, .item = common.ItemId.fromIndex(@intCast(i)) });
            try own.appendSlice(db.gpa, tc.diagnostics);
        }

        const origin = db.source.expansionOrigin(sid) orelse continue;
        for (own.items) |diag| {
            const mapped: Location = if (db.mapToOrigin(sid, diag.range)) |m| .{ .file = m.file, .range = m.range } else .{ .file = caller, .range = origin.call_range };
            const inferred_id = diag.id orelse if (diag_specs.inferIdFromMessage(diag.message)) |id| diag_specs.get(id).name else null;
            const message = try std.fmt.allocPrint(text_alloc, "{s}（宏 {s} 的产物）", .{ diag.message, origin.macro_name });
            // `origin.macro_name` 借用合成源的 `File.arena`，与返回值寿命不一致，必须深拷贝。
            const related = try text_alloc.alloc(common.RelatedInfo, 1);
            related[0] = .{
                .file = sid,
                .range = diag.range,
                .message = try text_alloc.dupe(u8, origin.macro_name),
            };
            try out.append(alloc, .{
                .diag = .{
                    .id = inferred_id,
                    .file = mapped.file,
                    .range = mapped.range,
                    .severity = diag.severity,
                    .source = diag.source,
                    .message = message,
                    .related = related,
                },
                .origin_id = origin.expansion_id,
            });
        }
    }
}

/// 文件内诊断位置优先比较器：依次按 `range.start`、`range.end`、`severity`、来源阶段序号比较。
fn diagnosticPosLessThan(_: void, a: common.Diagnostic, b: common.Diagnostic) bool {
    if (a.range.start != b.range.start) return a.range.start < b.range.start;
    if (a.range.end != b.range.end) return a.range.end < b.range.end;
    if (@backingInt(a.severity) != @backingInt(b.severity)) {
        return @backingInt(a.severity) < @backingInt(b.severity);
    }
    return sourceOrder(a.source) < sourceOrder(b.source);
}

/// 将诊断来源阶段映射为稳定排序序号。
inline fn sourceOrder(src: common.DiagnosticSource) u8 {
    return switch (src) {
        .lexer => 0,
        .parser => 1,
        .name_res => 2,
        .typeck => 3,
        .linter => 4,
    };
}

/// 判定补全候选列表中是否存在指定标签（仅用于测试断言）。
fn hasCompletionLabel(candidates: []const CompletionCandidate, label: []const u8) bool {
    for (candidates) |cand| {
        if (std.mem.eql(u8, cand.label, label)) return true;
    }
    return false;
}

/// 统计补全候选列表中指定标签的出现次数（仅用于测试断言）。
fn countCompletionLabel(candidates: []const CompletionCandidate, label: []const u8) usize {
    var count: usize = 0;
    for (candidates) |cand| {
        if (std.mem.eql(u8, cand.label, label)) count += 1;
    }
    return count;
}

/// 将特性列表文本解析为 `FeatureSet`（仅用于构造带特性的测试 `Database`）。
fn testFeatureSet(text: []const u8) !common.features.FeatureSet {
    return switch (common.features.resolveList(text)) {
        .ok => |set| set,
        .invalid_ref, .failure => error.UnexpectedFeatureOutcome,
    };
}

test "无限定补全在 std.core 预导入中包含内置目录类型名并按特性控制 RawArray" {
    const gpa = std.testing.allocator;
    const src =
        \\func f(): Unit {
        \\    
        \\}
    ;
    const offset: u32 = @intCast(std.mem.indexOf(u8, src, "{\n").? + "{\n    ".len);

    var db = try Database.init(gpa, .{});
    defer db.deinit();
    const fid = try db.addWorkspaceFile("/builtin/view/completions.cj", src, .{});
    const candidates = try completionsAt(&db, gpa, fid, offset);
    defer gpa.free(candidates);
    try std.testing.expect(hasCompletionLabel(candidates, "CPointer"));
    try std.testing.expect(hasCompletionLabel(candidates, "CString"));
    try std.testing.expect(hasCompletionLabel(candidates, "CFunc"));
    // `VArray` 是类型关键字，不作为补全名称出现
    try std.testing.expect(!hasCompletionLabel(candidates, "VArray"));
    // 默认只在 `std.core` 包内可见 `RawArray`
    try std.testing.expect(!hasCompletionLabel(candidates, "RawArray"));

    var embedded_db = try Database.init(gpa, .{ .features = try testFeatureSet("opencj/global_embed_api") });
    defer embedded_db.deinit();
    const embedded_fid = try embedded_db.addWorkspaceFile("/builtin/view/completions.cj", src, .{});
    const embedded = try completionsAt(&embedded_db, gpa, embedded_fid, offset);
    defer gpa.free(embedded);
    try std.testing.expect(hasCompletionLabel(embedded, "RawArray"));
}

test "std.core 逻辑包的成员补全包含内置目录类型名且不重复" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const src =
        \\import std.core
        \\
        \\func f(): Unit {
        \\    let c: core.String
        \\}
    ;
    const fid = try db.addWorkspaceFile("/builtin/view/core_member.cj", src, .{});
    const offset: u32 = @intCast(std.mem.indexOf(u8, src, "core.String").? + "core.".len);
    const candidates = try completionsAt(&db, gpa, fid, offset);
    defer gpa.free(candidates);

    // 源码 `std.core` 导出类型照常枚举
    try std.testing.expect(hasCompletionLabel(candidates, "String"));
    // 内置目录类型按逻辑包 `std.core` 暴露
    try std.testing.expectEqual(@as(usize, 1), countCompletionLabel(candidates, "CPointer"));
    try std.testing.expectEqual(@as(usize, 1), countCompletionLabel(candidates, "CString"));
    try std.testing.expectEqual(@as(usize, 1), countCompletionLabel(candidates, "CFunc"));
    try std.testing.expect(!hasCompletionLabel(candidates, "RawArray"));
    try std.testing.expect(!hasCompletionLabel(candidates, "VArray"));
}

/// 判定字节是否属于 ASCII 标识符字符。
inline fn isIdentChar(ch: u8) bool {
    return (ch >= 'a' and ch <= 'z') or (ch >= 'A' and ch <= 'Z') or (ch >= '0' and ch <= '9') or ch == '_';
}

test "重载组查询返回全部同名可调用声明" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const text = "func pick(x: Int64): Int64 { x }\nfunc pick(x: Rune): Rune { x }\n\nmain() {\n    println(pick(1))\n}\n";
    const fid = try db.addWorkspaceFile("/overload/query/main.cj", text, .{});
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const call_offset = @as(u32, @intCast(std.mem.indexOf(u8, text, "pick(1)").?));
    const views = try overloadsAt(&db, arena_state.allocator(), fid, call_offset);
    try std.testing.expectEqual(@as(usize, 2), views.len);
    try std.testing.expect(std.mem.indexOf(u8, views[0].signature_view.?.display, "Int64") != null);
    try std.testing.expect(std.mem.indexOf(u8, views[1].signature_view.?.display, "Rune") != null);
}

test "补全：@ 上下文返回内置注解与宏，不返回普通符号" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();
    const text = "main() {\n    @Fr\n}\n";
    const fid = try db.addWorkspaceFile("/complete/annotation.cj", text, .{});
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const offset = @as(u32, @intCast(std.mem.indexOf(u8, text, "@Fr").? + 3));
    const candidates = try completionsAt(&db, arena_state.allocator(), fid, offset);
    var has_frozen = false;
    for (candidates) |cand| {
        try std.testing.expect(cand.completion_kind == .annotation or cand.completion_kind == .macro);
        if (std.mem.eql(u8, cand.label, "Frozen")) has_frozen = true;
    }
    try std.testing.expect(has_frozen);
}

test "补全：无限定作用域包含关键字" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();
    const text = "main() {\n    le\n}\n";
    const fid = try db.addWorkspaceFile("/complete/keyword.cj", text, .{});
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const offset = @as(u32, @intCast(std.mem.indexOf(u8, text, "le\n").? + 2));
    const candidates = try completionsAt(&db, arena_state.allocator(), fid, offset);
    var has_let = false;
    for (candidates) |cand| {
        if (cand.completion_kind == .keyword and std.mem.eql(u8, cand.label, "let")) has_let = true;
    }
    try std.testing.expect(has_let);
}

test "补全：import 上下文返回包路径" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();
    const text = "import std.c\n\nmain() {}\n";
    const fid = try db.addWorkspaceFile("/complete/import.cj", text, .{});
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const offset = @as(u32, @intCast(std.mem.indexOf(u8, text, "std.c").? + "std.c".len));
    const candidates = try completionsAt(&db, arena_state.allocator(), fid, offset);
    var has_core = false;
    for (candidates) |cand| {
        if (cand.completion_kind == .package and std.mem.eql(u8, cand.label, "std.core")) has_core = true;
    }
    try std.testing.expect(has_core);
}

test "补全：import 已选包后补全包内符号" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();

    const dep_text = "package std.collection\n\npublic class ArrayList<T> {}\n";
    const dep = try db.addWorkspaceFile("/dep/array_list.cj", dep_text, .{});
    _ = try db.packageState(try db.packageOfFile(dep));

    const text = "import std.collection.Arr\n\nmain() {}\n";
    const fid = try db.addWorkspaceFile("/complete/import_symbol.cj", text, .{});
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const offset = @as(u32, @intCast(std.mem.indexOf(u8, text, "Arr\n").? + 3));
    const candidates = try completionsAt(&db, arena_state.allocator(), fid, offset);
    var found = false;
    for (candidates) |cand| {
        if (cand.completion_kind == .symbol and std.mem.eql(u8, cand.label, "ArrayList")) {
            found = true;
            try std.testing.expectEqualStrings("std.collection", cand.detail.?);
        }
    }
    try std.testing.expect(found);
}

test "补全：字符串与注释内部不返回候选" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();
    const text = "main() {\n    let a = \"pri\"\n    // pri\n    /* pri */\n}\n";
    const fid = try db.addWorkspaceFile("/complete/lexical.cj", text, .{});
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const cases = [_][]const u8{ "\"pri", "// pri", "/* pri" };
    for (cases) |needle| {
        const base = std.mem.indexOf(u8, text, needle).?;
        const offset = @as(u32, @intCast(base + needle.len));
        const candidates = try completionsAt(&db, arena_state.allocator(), fid, offset);
        try std.testing.expectEqual(@as(usize, 0), candidates.len);
    }
}

test "补全：表达式中间与类型位置不提示关键字" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const cases = [_][]const u8{
        "main() {\n    let x = le\n}\n",
        "main() {\n    let x: In\n}\n",
    };
    for (cases, 0..) |text, case_index| {
        const path = try std.fmt.allocPrint(arena_state.allocator(), "/complete/keyword_position_{d}.cj", .{case_index});
        const fid = try db.addWorkspaceFile(path, text, .{});
        const offset = @as(u32, @intCast(text.len - 4));
        const candidates = try completionsAt(&db, arena_state.allocator(), fid, offset);
        for (candidates) |cand| {
            try std.testing.expect(cand.completion_kind != .keyword);
        }
    }
}

test "inlay hint 只为未标注类型的 let/var 绑定给出推断类型" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();
    const text = "main() {\n    let x = 1\n    let y: Int64 = 2\n    var s = \"abc\"\n}\n";
    const fid = try db.addWorkspaceFile("/inlay/hint/main.cj", text, .{});
    var arena_state = std.heap.ArenaAllocator.init(gpa);
    defer arena_state.deinit();
    const hints = try inlayHints(&db, arena_state.allocator(), fid, .{ .start = 0, .end = @intCast(text.len) });
    try std.testing.expectEqual(@as(usize, 2), hints.len);
    try std.testing.expectEqualStrings("Int64", hints[0].display);
    try std.testing.expectEqualStrings("String", hints[1].display);
    try std.testing.expectEqualStrings("x", text[hints[0].offset - 1 .. hints[0].offset]);
    try std.testing.expectEqualStrings("s", text[hints[1].offset - 1 .. hints[1].offset]);
}
