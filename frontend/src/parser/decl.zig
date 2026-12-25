// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 仓颉顶层结构、注解、宏调用与全部声明解析模块。
//!
//! 覆盖 `source_file`、`features_directive`、`package_header`、`import_spec`、内置注解、
//! 声明与参数位置宏调用，以及 `class`、`interface`、`struct`、`enum`、`extend`、`func`、
//! `main`、`macro`、`var`、`prop`、`type_alias`、`primary_ctor`、`init`、`finalizer`、`foreign`。
//! 各声明体的成员范围与文件头部顺序按 `cangjie_spec` 检查；声明出现在不允许的作用域或
//! 修饰符与声明类别不相容时，正常解析得到的声明节点会被包在 `error_node` 内并记录
//! `invalid_declaration_position`，使分析阶段能在限定范围内继续处理该声明。

const std = @import("std");
const common = @import("common");
const lint_hook = @import("../lint_hook.zig");
const TokenTag = common.TokenTag;
const SyntaxKind = common.SyntaxKind;
const parser_mod = @import("../parser.zig");
const modifier_mod = @import("../modifier.zig");
const Parser = parser_mod.Parser;
const expr = parser_mod.expr;
const type_parser = parser_mod.type_parser;
const pattern = parser_mod.pattern;

/// 声明所在作用域，用于区分顶层、类型体、扩展体、外部块与函数块内的允许成员。
pub const DeclScope = enum {
    top_level,
    class_body,
    struct_body,
    interface_body,
    enum_body,
    extend_body,
    foreign_block,
    local_block,
    /// 片段解析使用：不限定声明类别与修饰符，对应编译器的 `UNKNOWN_SCOPE`。
    unknown,
};

/// 解析整个源文件，构建最外层 `source_file` 节点并无损覆盖全部词法单元。
pub fn parseSourceFile(p: *Parser) std.mem.Allocator.Error!void {
    try p.startNode(.source_file);

    _ = try p.eatSemicolons();

    // 可选：`features { a.b, c.d }`
    if (isFeaturesDirectiveStart(p)) {
        try parseFeaturesDirective(p);
        _ = try p.eatSemicolons();
    }

    // 可选：`[public|protected|internal] [macro] package ...`
    if (isPackageHeaderStart(p)) {
        try parsePackageHeader(p);
        _ = try p.eatSemicolons();
    }

    // 零或多个 `import`（支持前置 `@When[...]` 注解与访问修饰符）
    while (!p.isAtEof() and isImportSpecStart(p)) {
        const before = p.cursor;
        try parseImportSpec(p);
        _ = try p.eatSemicolons();
        if (p.cursor == before) try p.bumpErrorToken(.expected_item);
    }

    // 顶层声明与 `main`；此后的 `import`、`package` 与 `features` 均处于非法位置，
    // 由 `parseDecl` 或 `parseMisplacedFeatures` 包在 `error_node` 内
    while (true) {
        _ = try p.eatSemicolons();
        const cur = p.peek();
        if (cur == .end) break;

        const before = p.cursor;
        if (isFeaturesDirectiveStart(p)) {
            try parseMisplacedFeatures(p);
        } else {
            try parseDecl(p, .top_level);
        }
        _ = try p.eatSemicolons();

        if (p.cursor == before) {
            try p.bumpErrorRun(.expected_item, false);
        }
    }

    try p.finishFile();
    try p.finishNode();
}

/// 只读判断从物理下标 `start_idx` 开始的修饰符序列之后是否紧跟明确声明关键字（用于新行声明边界判定）。
pub fn isModifierFollowedByDeclAt(p: *const Parser, start_idx: usize) bool {
    var idx = start_idx;
    if (idx >= p.tokens.len) return false;
    var count: usize = 0;
    while (idx < p.tokens.len and isModifierAtIndex(p, idx, .top_level)) {
        count += 1;
        idx = p.nextSignificantIndex(idx + 1, true);
    }
    if (count == 0 or idx >= p.tokens.len) return false;
    const tag = p.tokens[idx].tag;
    return Parser.isHardDeclKeyword(tag) or
        tag == .kw_let or
        tag == .kw_var or
        tag == .kw_const or
        tag == .kw_init;
}

/// 只读判断从物理下标 `start_idx` 开始的 `@`/`@!` 注解或宏头之后是否紧跟声明边界（用于新行声明边界判定）。
pub fn isAnnotationFollowedByDeclAt(p: *const Parser, start_idx: usize) bool {
    var idx = start_idx;
    while (idx < p.tokens.len) {
        const tag = p.tokens[idx].tag;
        if (tag != .at and tag != .at_excl) break;
        const after = skipMacroOrAnnotationHeaderIndex(p, idx);
        if (after == idx) break;
        idx = after;
    }
    if (idx == start_idx or idx >= p.tokens.len) return false;
    const tag = p.tokens[idx].tag;
    return Parser.isHardDeclKeyword(tag) or
        tag == .kw_let or
        tag == .kw_var or
        tag == .kw_const or
        tag == .kw_init or
        isModifierFollowedByDeclAt(p, idx);
}

/// 只读判断当前是否位于 `features { ... }` 特性声明头部，允许前置内置注解（如 `@NonProduct`）。
///
/// `features` 是词法阶段产出的上下文关键字（编译器 `LookupKeyword` 同样无条件产出
/// `TokenKind::FEATURES`），因此这里按标签判定，不再按标识符文本判定。
fn isFeaturesDirectiveStart(p: *const Parser) bool {
    const idx = skipLeadingBuiltinAnnotationsIndex(p, p.sig_idx);
    if (idx >= p.tokens.len or p.tokens[idx].tag != .kw_features) return false;
    const next = p.nextSignificantIndex(idx + 1, true);
    return next < p.tokens.len and p.tokens[next].tag == .l_curl;
}

/// 解析 `[@Annotation] features { a.b, c.d }` 特性声明。
fn parseFeaturesDirective(p: *Parser) std.mem.Allocator.Error!void {
    try p.startNode(.features_directive);
    try p.emitLeadingTrivia(false);
    try parseLeadingBuiltinAnnotations(p, true);
    try p.bumpAs(.kw_features);

    try p.startNode(.features_set);
    try p.emitLeadingTrivia(false);
    _ = try p.expect(.l_curl);

    while (!p.shouldStopList(.brace_list)) {
        const before = p.cursor;
        try p.startNode(.feature_id);
        try p.emitLeadingTrivia(false);
        _ = try p.expectIdent();
        while (p.at(.dot)) {
            try p.bump();
            if (p.isNewlineDeclBoundary()) {
                try p.emitError(.expected_identifier);
                break;
            }
            _ = try p.expectIdent();
        }
        try p.finishNode();

        if (try p.eat(.comma)) {
            if (p.shouldStopList(.brace_list)) break;
        } else if (p.peek().isIdentLike() and !p.shouldStopList(.brace_list)) {
            try p.emitError(.expected_token);
        } else {
            break;
        }
        if (p.cursor == before) try p.bumpErrorToken(.expected_identifier);
    }

    _ = try p.expectClosing(.r_curl);
    try p.finishNode(); // features_set
    try p.finishNode(); // features_directive
}

/// 解析出现在文件头部之外的 `features` 指令，把正常解析结果包在 `error_node` 内。
fn parseMisplacedFeatures(p: *Parser) std.mem.Allocator.Error!void {
    try p.emitError(.invalid_declaration_position);
    try p.startNode(.error_node);
    try parseFeaturesDirective(p);
    try p.finishNode();
}

/// 只读判断当前是否位于 `package` 包声明头部。
fn isPackageHeaderStart(p: *const Parser) bool {
    var idx = p.sig_idx;
    if (idx < p.tokens.len) {
        const t0 = p.tokens[idx].tag;
        if (t0 == .kw_public or t0 == .kw_protected or t0 == .kw_internal) {
            idx = p.nextSignificantIndex(idx + 1, true);
        }
    }
    if (idx < p.tokens.len and p.tokens[idx].tag == .kw_macro) {
        idx = p.nextSignificantIndex(idx + 1, true);
    }
    return idx < p.tokens.len and p.tokens[idx].tag == .kw_package;
}

/// 解析 `[modifier] [macro] package [org::]a.b.c` 包声明。
fn parsePackageHeader(p: *Parser) std.mem.Allocator.Error!void {
    try p.startNode(.package_header);
    try p.emitLeadingTrivia(true);

    const t0 = p.peek();
    if (t0 == .kw_public or t0 == .kw_protected or t0 == .kw_internal) {
        try p.bump();
    }
    _ = try p.eat(.kw_macro);
    _ = try p.expect(.kw_package);

    try p.startNode(.package_name);
    if (p.isNewlineDeclBoundary()) {
        try p.emitError(.expected_identifier);
    } else {
        try p.emitLeadingTrivia(false);
        if (p.peek().isPackageIdentLike() and p.peekNth(1) == .double_colon) {
            _ = try p.expectPackageIdent();
            try p.bump(); // ::
        }
        if (p.isNewlineDeclBoundary()) {
            try p.emitError(.expected_identifier);
        } else {
            _ = try p.expectPackageIdent();
            while (p.at(.dot)) {
                try p.bump();
                if (p.isNewlineDeclBoundary()) {
                    try p.emitError(.expected_identifier);
                    break;
                }
                _ = try p.expectPackageIdent();
            }
        }
    }
    try p.finishNode(); // package_name
    try p.finishNode(); // package_header
}

/// 只读线性跳过自物理下标 `start_idx` 起的单个方括号段 `[...]`（正确处理 `\[`、`\]` 转义），返回闭合 `]` 后的下一个有效词法单元下标。
fn skipBracketedIndex(p: *const Parser, start_idx: usize) usize {
    if (start_idx >= p.tokens.len or p.tokens[start_idx].tag != .l_square) return start_idx;
    var depth: u32 = 1;
    var idx = start_idx + 1;
    while (idx < p.tokens.len) {
        const tok = p.tokens[idx];
        if (tok.tag == .end) return idx;
        if (tok.tag == .illegal and std.mem.eql(u8, p.tokenText(tok), "\\") and idx + 1 < p.tokens.len) {
            const next = p.tokens[idx + 1];
            if (Parser.isAdjacent(tok, next) and
                (next.tag == .l_square or next.tag == .r_square or next.tag == .at or next.tag == .at_excl))
            {
                idx += 2;
                continue;
            }
        }
        if (tok.tag == .l_square) {
            depth += 1;
        } else if (tok.tag == .r_square) {
            depth -= 1;
            if (depth == 0) return p.nextSignificantIndex(idx + 1, true);
        }
        idx += 1;
    }
    return idx;
}

/// 只读线性跳过自物理下标 `start_idx` 起的配对圆括号 `(...)`，返回闭合 `)` 后的下一个有效词法单元下标；未闭合返回 `null`。
fn skipParenIndex(p: *const Parser, start_idx: usize) ?usize {
    if (start_idx >= p.tokens.len or p.tokens[start_idx].tag != .l_paren) return null;
    var depth: u32 = 1;
    var idx = start_idx + 1;
    while (idx < p.tokens.len) : (idx += 1) {
        const tag = p.tokens[idx].tag;
        if (tag == .end) return null;
        if (tag == .l_paren) {
            depth += 1;
        } else if (tag == .r_paren) {
            depth -= 1;
            if (depth == 0) return p.nextSignificantIndex(idx + 1, true);
        }
    }
    return null;
}

/// 只读判断物理下标 `at_idx` 处的 `@...` 或 `@!Annotation` 是否命中当前 feature 总表下生效的内置注解名称表。
///
/// 编译器只取 `@` 后的第一个标识符（`ParseAnnotations.cpp` 的 `SeeingBuiltinAnnotation`）：
/// `@pkg.When` 是宏调用，不是内置注解。`@!Annotation` 与 `@Annotation` 等效，同样按内置注解解析。
/// 判定必须与 lowering 的 `lowerAnnotation` 保持一致。
pub fn isBuiltinAnnotationAtIndex(p: *const Parser, at_idx: usize) bool {
    if (at_idx >= p.tokens.len) return false;
    const at_tag = p.tokens[at_idx].tag;
    if (at_tag != .at and at_tag != .at_excl) return false;
    const name_idx = p.nextSignificantIndex(at_idx + 1, true);
    if (name_idx >= p.tokens.len or !p.tokens[name_idx].tag.isIdentLike()) return false;
    const after = p.nextSignificantIndex(name_idx + 1, true);
    if (after < p.tokens.len and p.tokens[after].tag == .dot) return false;
    const name = p.tokenText(p.tokens[name_idx]);
    if (at_tag == .at_excl) return std.mem.eql(u8, name, "Annotation");
    if (common.annotation.isBuiltinAnnotationNameWithFeatures(name, p.features)) return true;
    if (!p.parse_custom_annotations) return false;
    // 自定义注解：`@a.b.Name`（可带 `[...]` 参数）；带 `(...)` 的仍按宏调用处理。
    var cur = p.nextSignificantIndex(name_idx + 1, true);
    while (cur < p.tokens.len and p.tokens[cur].tag == .dot) {
        const next = p.nextSignificantIndex(cur + 1, true);
        if (next >= p.tokens.len or !p.tokens[next].tag.isIdentLike()) return false;
        cur = p.nextSignificantIndex(next + 1, true);
    }
    return !(cur < p.tokens.len and p.tokens[cur].tag == .l_paren);
}

/// 只读判断当前位置是否位于内置注解起始处。
pub inline fn isBuiltinAnnotation(p: *const Parser) bool {
    return (p.sig_tag == .at or p.sig_tag == .at_excl) and isBuiltinAnnotationAtIndex(p, p.sig_idx);
}

/// 只读线性跳过自物理下标 `start_idx` 起连续的内置注解，返回其后首个有效词法单元下标。
fn skipLeadingBuiltinAnnotationsIndex(p: *const Parser, start_idx: usize) usize {
    var idx = p.nextSignificantIndex(start_idx, true);
    while (idx < p.tokens.len and isBuiltinAnnotationAtIndex(p, idx)) {
        idx = p.nextSignificantIndex(idx + 1, true); // skip @
        if (idx < p.tokens.len and p.tokens[idx].tag.isIdentLike()) {
            idx = p.nextSignificantIndex(idx + 1, true);
        }
        while (idx < p.tokens.len and p.tokens[idx].tag == .dot) {
            idx = p.nextSignificantIndex(idx + 1, true);
            if (idx < p.tokens.len and p.tokens[idx].tag.isIdentLike()) {
                idx = p.nextSignificantIndex(idx + 1, true);
            }
        }
        if (idx < p.tokens.len and p.tokens[idx].tag == .l_square) {
            idx = skipBracketedIndex(p, idx);
        }
    }
    return idx;
}

/// 只读线性跳过自 `start_idx` 起的单个宏/注解头部（`@`/`@!` + 点分名 + 可选 `[...]`），返回其后首个有效词法单元下标。
fn skipMacroOrAnnotationHeaderIndex(p: *const Parser, start_idx: usize) usize {
    var idx = start_idx;
    if (idx >= p.tokens.len) return idx;
    const tag = p.tokens[idx].tag;
    if (tag != .at and tag != .at_excl) return idx;
    idx = p.nextSignificantIndex(idx + 1, true);
    if (idx < p.tokens.len and p.tokens[idx].tag.isIdentLike()) {
        idx = p.nextSignificantIndex(idx + 1, true);
    }
    while (idx < p.tokens.len and p.tokens[idx].tag == .dot) {
        idx = p.nextSignificantIndex(idx + 1, true);
        if (idx < p.tokens.len and p.tokens[idx].tag.isIdentLike()) {
            idx = p.nextSignificantIndex(idx + 1, true);
        }
    }
    if (idx < p.tokens.len and p.tokens[idx].tag == .l_square) {
        idx = skipBracketedIndex(p, idx);
    }
    return idx;
}

/// 只读判定 `start_idx` 处的无括号宏调用是否链接到下一个 `@`/`@!` 宏调用（`@A @B(...)`）。
fn isMacroCallChainAtIndex(p: *const Parser, start_idx: usize) bool {
    const after = skipMacroOrAnnotationHeaderIndex(p, start_idx);
    if (after >= p.tokens.len) return false;
    const tag = p.tokens[after].tag;
    return tag == .at or tag == .at_excl;
}

/// 只读判断当前是否位于 `import` 导入声明（允许前置内置注解如 `@When[...]` 与访问修饰符）。
fn isImportSpecStart(p: *const Parser) bool {
    var idx = skipLeadingBuiltinAnnotationsIndex(p, p.cursor);
    if (idx < p.tokens.len) {
        const t = p.tokens[idx].tag;
        if (t == .kw_public or t == .kw_private or t == .kw_protected or t == .kw_internal) {
            idx = p.nextSignificantIndex(idx + 1, true);
        }
    }
    return idx < p.tokens.len and p.tokens[idx].tag == .kw_import;
}

/// 解析单条 `import` 声明。
fn parseImportSpec(p: *Parser) std.mem.Allocator.Error!void {
    try p.startNode(.import_spec);
    try p.emitLeadingTrivia(true);

    try parseLeadingBuiltinAnnotations(p, true);
    const mod = p.peek();
    if (mod == .kw_public or mod == .kw_private or mod == .kw_protected or mod == .kw_internal) {
        try p.bump();
    }
    _ = try p.expect(.kw_import);
    try parseImportContent(p, true);

    try p.finishNode();
}

/// 解析 `import` 内容（支持可选 `org::`、点分路径、`*`、`as Alias` 与 `{ ... }` 组合集合，禁止嵌套分组）。
fn parseImportContent(p: *Parser, allow_org_and_group: bool) std.mem.Allocator.Error!void {
    if (!try p.enterDepth()) return;
    defer p.leaveDepth();

    try p.startNode(.import_content);
    if (p.isNewlineDeclBoundary()) {
        try p.emitError(.expected_identifier);
        try p.finishNode();
        return;
    }
    try p.emitLeadingTrivia(false);

    if (allow_org_and_group and p.peek().isPackageIdentLike() and p.peekNth(1) == .double_colon) {
        _ = try p.expectPackageIdent();
        try p.bump(); // ::
    }

    if (p.at(.l_curl)) {
        if (!allow_org_and_group) try p.emitError(.expected_identifier);
        try parseImportMultiGroup(p);
        try p.finishNode();
        return;
    }

    if (!p.isNewlineDeclBoundary() and p.peek().isPackageIdentLike()) {
        _ = try p.expectPackageIdent();
        while (p.at(.dot)) {
            try p.bump(); // .
            if (p.isNewlineDeclBoundary()) {
                try p.emitError(.expected_identifier);
                try p.finishNode();
                return;
            }
            if (p.at(.mul)) {
                try p.bump(); // *
                try p.finishNode();
                return;
            }
            if (p.at(.l_curl)) {
                if (!allow_org_and_group) try p.emitError(.expected_identifier);
                try parseImportMultiGroup(p);
                try p.finishNode();
                return;
            }
            if (p.peek().isPackageIdentLike()) {
                _ = try p.expectPackageIdent();
            } else {
                try p.emitError(.expected_identifier);
                break;
            }
        }
        if (try p.eat(.kw_as)) {
            if (p.isNewlineDeclBoundary()) {
                try p.emitError(.expected_identifier);
            } else {
                _ = try p.expectIdent();
            }
        }
    } else {
        try p.emitError(.expected_identifier);
    }

    try p.finishNode();
}

/// 解析 `import` 分组集合 `{ item1, item2 as Alias, sub.* }`（支持缺失逗号恢复与边界保护）。
fn parseImportMultiGroup(p: *Parser) std.mem.Allocator.Error!void {
    try p.bump(); // {
    if (p.at(.r_curl)) {
        // 分组至少包含一个导入项
        try p.emitError(.expected_identifier);
    }
    while (!p.shouldStopList(.brace_list)) {
        const before = p.cursor;
        try parseImportContent(p, false);
        if (try p.eat(.comma)) {
            if (p.shouldStopList(.brace_list)) break;
        } else if (p.peek().isPackageIdentLike() and !p.shouldStopList(.brace_list)) {
            try p.emitError(.expected_token);
        } else {
            break;
        }
        if (p.cursor == before) try p.bumpErrorToken(.expected_identifier);
    }
    _ = try p.expectClosing(.r_curl);
}

/// 连续解析零或多个前置内置注解节点（`SyntaxKind.annotation`）。
///
/// 当 `allow_doc_comment` 为真时，若注解之间或注解之后存在文档注释，在当前声明节点层发射，
/// 使文档注释归属声明对象，避免被 `annotation` 吞入或误判为悬空文档注释。
pub fn parseLeadingBuiltinAnnotations(p: *Parser, allow_doc_comment: bool) std.mem.Allocator.Error!void {
    while (isBuiltinAnnotation(p)) {
        if (allow_doc_comment) try p.emitPendingDocComments();
        const before = p.cursor;
        try parseAnnotation(p);
        if (p.cursor == before) break;
    }
    if (allow_doc_comment) try p.emitPendingDocComments();
}

/// 解析单个内置注解 `@Name` 或 `@a.b.Name[args]`。
pub fn parseAnnotation(p: *Parser) std.mem.Allocator.Error!void {
    if (!try p.enterDepth()) return;
    defer p.leaveDepth();

    try p.startNode(.annotation);
    try p.emitLeadingTrivia(false);
    if (p.at(.at_excl)) {
        try p.bump();
    } else {
        _ = try p.expect(.at);
    }
    _ = try p.expectIdent();
    while (p.at(.dot)) {
        try p.bump();
        _ = try p.expectIdent();
    }

    if (p.at(.l_square)) {
        try p.bump(); // [
        while (!p.shouldStopList(.square_expr_list)) {
            const before = p.cursor;
            try expr.parseFuncArg(p);
            if (try p.eat(.comma)) {
                if (p.shouldStopList(.square_expr_list)) break;
            } else if (p.canStartExpr() and !p.shouldStopList(.square_expr_list)) {
                try p.emitError(.expected_token);
            } else {
                break;
            }
            if (p.cursor == before) try p.bumpErrorToken(.expected_expression);
        }
        _ = try p.expectClosing(.r_square);
    }

    try p.finishNode();
}

/// 只读判断物理下标 `idx` 处的 `kw_const` 是否作为修饰符（如 `const func`、`const init`、`const Point(...) {}`），
/// 从而与 `const public = 1`、`const Box(x) = Box(1)` 等 `const` 变量声明精确消歧。
fn isConstModifierAtIndex(p: *const Parser, const_idx: usize, scope: DeclScope) bool {
    var idx = p.nextSignificantIndex(const_idx + 1, true);
    while (idx < p.tokens.len) {
        const tok = p.tokens[idx];
        switch (tok.tag) {
            .kw_func => return true,
            .kw_init => return scope == .class_body or scope == .struct_body,
            .kw_public,
            .kw_private,
            .kw_protected,
            .kw_internal,
            .kw_static,
            .kw_override,
            .kw_redef,
            .kw_abstract,
            .kw_sealed,
            .kw_open,
            .kw_mut,
            .kw_unsafe,
            .kw_operator,
            => {
                // 在类/结构体中若该上下文关键字直接后接 `(`，则是主构造器名
                if ((scope == .class_body or scope == .struct_body) and tok.tag.isContextKeyword()) {
                    const after_id = p.nextSignificantIndex(idx + 1, true);
                    if (after_id < p.tokens.len and p.tokens[after_id].tag == .l_paren) {
                        if (skipParenIndex(p, after_id)) |after_paren| {
                            return after_paren < p.tokens.len and p.tokens[after_paren].tag == .l_curl;
                        }
                        return false;
                    }
                }
                if (scope == .local_block and tok.tag != .kw_unsafe) return false;
                idx = p.nextSignificantIndex(idx + 1, true);
            },
            .identifier,
            .kw_common,
            .kw_specific,
            => {
                const text = p.tokenText(tok);
                if (scope != .local_block and
                    (std.mem.eql(u8, text, "common") or std.mem.eql(u8, text, "specific")))
                {
                    if (scope == .class_body or scope == .struct_body) {
                        const after_id = p.nextSignificantIndex(idx + 1, true);
                        if (after_id < p.tokens.len and p.tokens[after_id].tag == .l_paren) {
                            if (skipParenIndex(p, after_id)) |after_paren| {
                                return after_paren < p.tokens.len and p.tokens[after_paren].tag == .l_curl;
                            }
                            return false;
                        }
                    }
                    idx = p.nextSignificantIndex(idx + 1, true);
                    continue;
                }
                if (scope == .class_body or scope == .struct_body) {
                    const after_id = p.nextSignificantIndex(idx + 1, true);
                    if (after_id < p.tokens.len and p.tokens[after_id].tag == .l_paren) {
                        if (skipParenIndex(p, after_id)) |after_paren| {
                            return after_paren < p.tokens.len and p.tokens[after_paren].tag == .l_curl;
                        }
                    }
                }
                return false;
            },
            else => return false,
        }
    }
    return false;
}

/// 分类标识符文本是否为 `common`、`specific` 或 `late`。
inline fn classifyIdentModifier(text: []const u8) modifier_mod.IdentModifier {
    return modifier_mod.classifyIdent(text);
}

/// 单个已确认属于声明修饰符的词法单元分类结果。
const ClassifiedModifier = struct {
    /// 词法单元对应的修饰符。
    modifier: common.Modifier,
    /// 标识符形态上下文修饰符需要改写发射的 `SyntaxKind`；其余形态为 `null`。
    rewrite_kind: ?SyntaxKind = null,
};

/// 只读判定并分类物理下标 `idx` 处的词法单元在 `scope` 下作为声明修饰符的结果；
/// 不属于声明修饰符时返回 `null`。
fn classifyModifierAtIndex(p: *const Parser, idx: usize, scope: DeclScope) ?ClassifiedModifier {
    if (idx >= p.tokens.len) return null;
    const tok = p.tokens[idx];

    // 局部语句块中仅允许 `unsafe` 与修饰函数的 `const` 作为声明修饰符
    if (scope == .local_block) {
        return switch (tok.tag) {
            .kw_unsafe => blk: {
                const next = p.nextSignificantIndex(idx + 1, true);
                break :blk if (next < p.tokens.len and
                    (p.tokens[next].tag == .kw_func or p.tokens[next].tag == .kw_const))
                    .{ .modifier = .unsafe }
                else
                    null;
            },
            .kw_const => if (isConstModifierAtIndex(p, idx, scope)) .{ .modifier = .const_ } else null,
            else => null,
        };
    }

    const in_type_body = scope == .class_body or scope == .struct_body;
    return switch (tok.tag) {
        .kw_public,
        .kw_private,
        .kw_protected,
        .kw_internal,
        .kw_override,
        .kw_redef,
        .kw_abstract,
        .kw_sealed,
        .kw_open,
        => blk: {
            if (in_type_body) {
                const next = p.nextSignificantIndex(idx + 1, true);
                if (next < p.tokens.len and p.tokens[next].tag == .l_paren) break :blk null;
            }
            break :blk .{ .modifier = modifier_mod.fromTokenTag(tok.tag).? };
        },
        .kw_static,
        .kw_mut,
        .kw_unsafe,
        .kw_operator,
        => .{ .modifier = modifier_mod.fromTokenTag(tok.tag).? },
        .kw_const => if (isConstModifierAtIndex(p, idx, scope)) .{ .modifier = .const_ } else null,
        .identifier, .kw_common, .kw_specific => blk: {
            break :blk switch (classifyIdentModifier(p.tokenText(tok))) {
                .common => {
                    if (in_type_body) {
                        const next = p.nextSignificantIndex(idx + 1, true);
                        if (next < p.tokens.len and p.tokens[next].tag == .l_paren) break :blk null;
                    }
                    break :blk .{
                        .modifier = .common,
                        .rewrite_kind = if (tok.tag == .identifier) .kw_common else null,
                    };
                },
                .specific => {
                    if (in_type_body) {
                        const next = p.nextSignificantIndex(idx + 1, true);
                        if (next < p.tokens.len and p.tokens[next].tag == .l_paren) break :blk null;
                    }
                    break :blk .{
                        .modifier = .specific,
                        .rewrite_kind = if (tok.tag == .identifier) .kw_specific else null,
                    };
                },
                .late => {
                    const next = p.nextSignificantIndex(idx + 1, true);
                    break :blk if (next < p.tokens.len and p.tokens[next].tag == .kw_macro)
                        .{ .modifier = .late }
                    else
                        null;
                },
                .none => null,
            };
        },
        else => null,
    };
}

/// 统一只读判定物理下标 `idx` 处的词法单元在 `scope` 下是否属于声明修饰符。
inline fn isModifierAtIndex(p: *const Parser, idx: usize, scope: DeclScope) bool {
    return classifyModifierAtIndex(p, idx, scope) != null;
}

/// 将前端声明作用域映射为 lint 钩子的修饰符作用域。
fn toModifierScope(scope: DeclScope) lint_hook.ModifierScope {
    return switch (scope) {
        .top_level => .top_level,
        .class_body => .class_body,
        .interface_body => .interface_body,
        else => .other,
    };
}

/// 消费声明修饰符序列，并在启用 lint 时收集完整修饰符与 token 区间调用冗余修饰符检查。
///
/// `common`、`specific` 一般已由词法阶段带 `kw_common`、`kw_specific` 标签到达，`bump` 直接
/// 按该 `SyntaxKind` 发射；对外部传入的标识符形态（与 `late` 同形）仍统一改写为对应标签，
/// 使降低阶段只在一处识别这些上下文修饰符。`decl_kind` 为后续声明的 `common.SyntaxKind`。
/// `parse_scope` 只用于修饰符消费容错（局部函数/变量按类体成员形态保留节点），
/// `lint_scope` 保留原始声明作用域供 lint 语义与成员抽象性判定；
/// 所属类抽象性取 `p.owner_abstract`，仅真实 `class_body` 中的函数、变量与属性声明生效。
/// 返回本次修饰符序列中是否包含 `abstract`。
fn parseDeclModifiers(
    p: *Parser,
    parse_scope: DeclScope,
    lint_scope: DeclScope,
    decl_kind: SyntaxKind,
) std.mem.Allocator.Error!bool {
    const collect = p.lint_hook != null;
    var modifiers: std.ArrayListUnmanaged(common.Modifier) = .empty;
    defer if (collect) modifiers.deinit(p.allocator);
    var mod_ranges: std.ArrayListUnmanaged(common.TextRange) = .empty;
    defer if (collect) mod_ranges.deinit(p.allocator);
    var saw_abstract = false;

    while (true) {
        const idx = p.sig_idx;
        const classified = classifyModifierAtIndex(p, idx, parse_scope) orelse break;
        const tok = p.tokens[idx];
        const mod = classified.modifier;
        if (mod == .abstract) saw_abstract = true;
        if (collect) {
            try modifiers.append(p.allocator, mod);
            const range = p.safeRange(tok.span);
            try mod_ranges.append(p.allocator, .{
                .start = p.globalPos(range.start),
                .end = p.globalPos(range.end),
            });
        }
        // 标识符形态的 common/specific 在单次分类中已确定改写目标，避免重复字符串判定。
        if (classified.rewrite_kind) |kind| {
            try p.bumpAs(kind);
            continue;
        }
        try p.bump();
    }

    if (collect and modifiers.items.len > 0) {
        // 接口体成员固定关联外层 `interface` 关键字区间；其余声明取修饰符序列之后当前
        // 词法单元的区间（声明关键字，主构造器等以名称起始时为名称），与
        // `lint_hook.LintHook.check_redundant_modifier` 的 `decl_range` 约定一致。
        const related_decl_range = if (lint_scope == .interface_body)
            p.interface_decl_range orelse p.currentErrorRange()
        else
            p.currentErrorRange();
        // 仅类体中的成员函数、变量与属性声明按外层类抽象性判定冗余修饰符；其余声明与局部声明取 false。
        const owner_abstract = lint_scope == .class_body and p.owner_abstract and
            (decl_kind == .func_decl or decl_kind == .var_decl or decl_kind == .prop_decl);
        p.lint_hook.?.redundantModifier(
            p.file,
            decl_kind,
            toModifierScope(lint_scope),
            owner_abstract,
            modifiers.items,
            mod_ranges.items,
            related_decl_range,
        ) catch |err| return parser_mod.lintErrorToAllocatorError(err);
    }
    return saw_abstract;
}

/// 只读前瞻自 `start_idx` 跳过前置内置注解与作用域内修饰符后，判定声明体应构造的 `SyntaxKind`。
fn peekDeclKindAt(p: *const Parser, start_idx: usize, scope: DeclScope) ?SyntaxKind {
    var idx = if (start_idx < p.tokens.len and (p.tokens[start_idx].tag == .at or p.tokens[start_idx].tag == .at_excl))
        skipLeadingBuiltinAnnotationsIndex(p, start_idx)
    else
        p.nextSignificantIndex(start_idx, true);
    if (idx >= p.tokens.len) return null;

    // 遇到非内置注解的 `@` 或 `@!` 直接归为声明位置宏调用
    const first_after_anno = p.tokens[idx].tag;
    if (first_after_anno == .at or first_after_anno == .at_excl) {
        return .macro_expand_decl;
    }

    while (isModifierAtIndex(p, idx, scope)) {
        idx = p.nextSignificantIndex(idx + 1, true);
    }
    return declKindForToken(p, idx, scope);
}

/// 只读判定给定作用域是否允许出现主构造器（主构造器名是普通标识符）。
fn isPrimaryCtorScope(scope: DeclScope) bool {
    return switch (scope) {
        .class_body, .struct_body, .interface_body, .extend_body, .foreign_block => true,
        else => false,
    };
}

/// 只读判断标签是否可以起始一条声明（用于把上下文标识符识别为修饰符）。
fn isDeclStartTag(tag: TokenTag) bool {
    return switch (tag) {
        .kw_class,
        .kw_interface,
        .kw_struct,
        .kw_enum,
        .kw_extend,
        .kw_func,
        .kw_main,
        .kw_macro,
        .kw_let,
        .kw_var,
        .kw_const,
        .kw_prop,
        .kw_type,
        .kw_init,
        .kw_foreign,
        .kw_import,
        .kw_package,
        .bit_not,
        => true,
        else => false,
    };
}

/// 只读判断物理下标 `idx` 处的标识符是否作为 `common`、`specific` 或 `late` 修饰符使用。
///
/// 这三个词是上下文关键字：`common`、`specific` 由词法阶段产出对应标签，`late` 仍是普通
/// 标识符；三者只有后面紧跟声明时才视为修饰符，避免把同名变量当成修饰符。
fn isContextModifierAt(p: *const Parser, idx: usize) bool {
    if (idx >= p.tokens.len) return false;
    switch (p.tokens[idx].tag) {
        .identifier, .kw_common, .kw_specific => {},
        else => return false,
    }
    const text = p.tokenText(p.tokens[idx]);
    const next = p.nextSignificantIndex(idx + 1, true);
    if (next >= p.tokens.len) return false;
    if (std.mem.eql(u8, text, "late")) {
        return p.tokens[next].tag == .kw_macro;
    }
    if (std.mem.eql(u8, text, "common") or std.mem.eql(u8, text, "specific")) {
        const tag = p.tokens[next].tag;
        if (isDeclStartTag(tag)) return true;
        if (tag.isIdentLike()) {
            const after_id = p.nextSignificantIndex(next + 1, true);
            return after_id < p.tokens.len and p.tokens[after_id].tag == .l_paren;
        }
        return false;
    }
    return false;
}

/// 只读判断标签是否属于关键字修饰符（不含上下文标识符与 `const`）。
fn isKeywordModifierTag(tag: TokenTag) bool {
    return switch (tag) {
        .kw_public,
        .kw_private,
        .kw_protected,
        .kw_internal,
        .kw_static,
        .kw_open,
        .kw_override,
        .kw_redef,
        .kw_abstract,
        .kw_sealed,
        .kw_mut,
        .kw_unsafe,
        .kw_operator,
        => true,
        else => false,
    };
}

/// 只读判断物理下标区间 `[start, end)` 内是否包含换行。
fn newlineBetween(p: *const Parser, start: usize, end: usize) bool {
    var idx = start;
    while (idx < end and idx < p.tokens.len) : (idx += 1) {
        if (p.tokens[idx].tag == .nl) return true;
    }
    return false;
}

/// 只读判断物理下标 `idx` 处是否属于任意作用域的声明修饰符。
fn isModifierTokenAt(p: *const Parser, idx: usize) bool {
    if (idx >= p.tokens.len) return false;
    // 主构造器名与上下文关键字修饰符同名，后接 `(` 时按名字处理（如 `open() {}`）
    if (p.tokens[idx].tag.isIdentLike()) {
        const next = p.nextSignificantIndex(idx + 1, true);
        if (next < p.tokens.len and p.tokens[next].tag == .l_paren) return false;
    }
    return switch (p.tokens[idx].tag) {
        .kw_public,
        .kw_private,
        .kw_protected,
        .kw_internal,
        .kw_static,
        .kw_open,
        .kw_override,
        .kw_redef,
        .kw_abstract,
        .kw_sealed,
        .kw_mut,
        .kw_unsafe,
        .kw_operator,
        => true,
        .kw_const => blk: {
            // `const` 后面可能还隔着其它修饰符，如 `const common func`
            var next = p.nextSignificantIndex(idx + 1, true);
            var guard: usize = 0;
            while (next < p.tokens.len and guard < 32) : (guard += 1) {
                const tag = p.tokens[next].tag;
                if (tag == .kw_func or tag == .kw_init) break;
                if (!isKeywordModifierTag(tag) and !isContextModifierAt(p, next)) break :blk false;
                next = p.nextSignificantIndex(next + 1, true);
            }
            break :blk next < p.tokens.len and
                (p.tokens[next].tag == .kw_func or p.tokens[next].tag == .kw_init);
        },
        .identifier, .kw_common, .kw_specific => isContextModifierAt(p, idx),
        else => false,
    };
}

/// 只读前瞻自 `start_idx` 跳过前置内置注解与任意作用域的修饰符后，判定声明类别。
///
/// 用于局部语句块：先按声明形态识别整条声明，再由 `declAllowedInScope` 判定是否允许。
/// 上下文关键字（`public`、`open` 等）可作为表达式单独成句，因此它与后续声明之间出现换行时
/// 不再视为修饰符，交由表达式解析。
fn peekDeclKindIgnoringScopeAt(p: *const Parser, start_idx: usize, scope: DeclScope) ?SyntaxKind {
    var idx = p.nextSignificantIndex(start_idx, true);
    if (idx < p.tokens.len and isBuiltinAnnotationAtIndex(p, idx)) {
        idx = skipLeadingBuiltinAnnotationsIndex(p, idx);
    }
    if (idx < p.tokens.len and (p.tokens[idx].tag == .at or p.tokens[idx].tag == .at_excl)) {
        return .macro_expand_decl;
    }
    while (idx < p.tokens.len and isModifierTokenAt(p, idx)) {
        const next = p.nextSignificantIndex(idx + 1, true);
        if (p.tokens[idx].tag.isIdentLike() and newlineBetween(p, idx + 1, next)) return null;
        idx = next;
    }
    return declKindForToken(p, idx, scope);
}

/// 只读把声明起始词法单元映射为声明类别。
fn declKindForToken(p: *const Parser, idx: usize, scope: DeclScope) ?SyntaxKind {
    if (idx >= p.tokens.len) return null;
    return switch (p.tokens[idx].tag) {
        .kw_class => .class_decl,
        .kw_interface => .interface_decl,
        .kw_struct => .struct_decl,
        .kw_enum => .enum_decl,
        .kw_extend => .extend_decl,
        .kw_func => .func_decl,
        .kw_main => .main_decl,
        .kw_macro => .macro_decl,
        .kw_let, .kw_var, .kw_const => .var_decl,
        .kw_prop => .prop_decl,
        .kw_type => .type_alias_decl,
        .kw_init => .init_decl,
        .kw_import => .import_spec,
        .kw_package => .package_header,
        .bit_not => blk: {
            const next = p.nextSignificantIndex(idx + 1, true);
            break :blk if (next < p.tokens.len and p.tokens[next].tag == .kw_init) .finalizer_decl else null;
        },
        .kw_foreign => .foreign_decl,
        else => |tag| blk: {
            if (isPrimaryCtorScope(scope) and tag.isIdentLike()) {
                const next = p.nextSignificantIndex(idx + 1, true);
                if (next < p.tokens.len and p.tokens[next].tag == .l_paren) break :blk .primary_ctor_decl;
            }
            break :blk null;
        },
    };
}

/// 只读判断当前游标处的声明类型。
inline fn peekDeclKind(p: *const Parser, scope: DeclScope) ?SyntaxKind {
    return peekDeclKindAt(p, p.sig_idx, scope);
}

/// 只读判断局部语句块中当前词法位置对应的声明类型；若非声明起始返回 `null`。
///
/// 这里只识别声明形态，是否允许出现在局部语句块由 `declAllowedInScope` 判定。
pub fn peekLocalDeclKind(p: *const Parser) ?SyntaxKind {
    const first = p.sig_tag;
    if (first == .kw_unsafe) {
        // `unsafe { ... }` 属于 `unsafe_expr`
        const next = p.nextSignificantIndex(p.sig_idx + 1, true);
        if (next < p.tokens.len and p.tokens[next].tag == .l_curl) return null;
    }
    if (first == .at) {
        if (expr.isIfAvailableStart(p)) return null;
        if (isBuiltinAnnotationAtIndex(p, p.sig_idx)) {
            const after_anno = skipLeadingBuiltinAnnotationsIndex(p, p.sig_idx);
            if (after_anno < p.tokens.len and p.tokens[after_anno].tag == .l_curl) return null;
        } else if (!isMacroWithoutParensAtIndex(p, p.sig_idx) or isMacroCallChainAtIndex(p, p.sig_idx)) {
            // 语句位置带括号或链到下一个 `@` 宏调用的非内置宏调用按表达式解析；
            // 无括号且直接修饰声明的宏调用按声明解析（对应编译器 `ParseExprOrDecl`
            // 在 `enableCustomAnno` 下直接走 `ParseDecl`，链式调用则按表达式续接后缀）。
            return null;
        }
    }
    return peekDeclKindIgnoringScopeAt(p, p.sig_idx, .local_block);
}

/// 只读判断局部语句块中当前词法位置是否为局部声明起始。
pub inline fn isLocalDeclStart(p: *const Parser) bool {
    return peekLocalDeclKind(p) != null;
}

/// 只读判定声明类别是否允许出现在给定作用域，依据 `cangjie_spec` 中各声明体的成员列表；
/// `foreign` 块按 `Chapter_13_Interop.md` 只接受函数声明。
fn declAllowedInScope(kind: SyntaxKind, scope: DeclScope) bool {
    if (scope == .unknown) return switch (kind) {
        .import_spec, .package_header => false,
        else => true,
    };
    return switch (kind) {
        .class_decl, .interface_decl => scope == .top_level,
        .struct_decl, .enum_decl, .type_alias_decl, .extend_decl => scope == .top_level,
        .func_decl => true,
        .main_decl, .macro_decl, .foreign_decl => scope == .top_level,
        .var_decl => switch (scope) {
            .top_level, .class_body, .struct_body, .local_block => true,
            else => false,
        },
        .prop_decl => switch (scope) {
            .class_body, .struct_body, .interface_body, .enum_body, .extend_body => true,
            else => false,
        },
        .init_decl, .primary_ctor_decl => scope == .class_body or scope == .struct_body,
        .finalizer_decl => scope == .class_body,
        .macro_expand_decl => true,
        .import_spec, .package_header => false,
        else => false,
    };
}

/// 只读判定声明起始处的修饰符对指定声明类别是否可用。
///
/// `const` 在函数、`init` 与主构造器上属于修饰符，即使它后面还隔着其它修饰符
/// （如 `const static C()`），以免漏检后续修饰符。
fn isModifierForKind(p: *const Parser, idx: usize, kind: SyntaxKind) bool {
    if (p.tokens[idx].tag == .kw_const and
        (kind == .func_decl or kind == .init_decl or kind == .primary_ctor_decl)) return true;
    return isModifierTokenAt(p, idx);
}

/// 返回节点解析阶段用于消费修饰符的容错作用域：局部函数与局部变量带修饰符时按成员位置解析，
/// 以保留完整声明节点；该作用域不参与 lint 语义作用域与成员抽象性判定。
fn declParseScope(scope: DeclScope, kind: SyntaxKind) DeclScope {
    if (scope == .local_block and (kind == .func_decl or kind == .var_decl)) return .class_body;
    return scope;
}

/// 按已确定的声明类别解析声明节点本身；成员所属类抽象性取自 `p.owner_abstract`。
///
/// `lint_scope` 保留真实声明作用域（未知片段作用域按声明类别退到最宽松的具体作用域），
/// `parse_scope` 仅用于节点解析时的修饰符容错，二者分开避免局部声明被当作类体成员。
fn parseDeclNode(p: *Parser, scope: DeclScope, kind: SyntaxKind) std.mem.Allocator.Error!void {
    // 片段解析的未知作用域按声明类别退到最宽松的具体作用域：顶层声明按 `top_level`
    //（包裹的宏调用因此能接受类声明），其余成员性质声明按类体 `class_body`；因此
    // `ModifierScope.class_body` 也包含未知片段中的成员性质声明，而不只真实类体成员。
    const lint_scope: DeclScope = if (scope == .unknown) switch (kind) {
        .class_decl, .struct_decl, .enum_decl, .interface_decl, .type_alias_decl, .extend_decl, .macro_decl, .foreign_decl, .main_decl, .macro_expand_decl => .top_level,
        else => .class_body,
    } else scope;
    const parse_scope = declParseScope(lint_scope, kind);
    switch (kind) {
        .macro_expand_decl => try parseMacroExpandDecl(p, parse_scope),
        .class_decl => try parseClassDecl(p),
        .interface_decl => try parseInterfaceDecl(p),
        .struct_decl => try parseStructDecl(p),
        .enum_decl => try parseEnumDecl(p),
        .extend_decl => try parseExtendDecl(p),
        .func_decl => try parseFuncDecl(p, parse_scope, lint_scope),
        .main_decl => try parseMainDecl(p),
        .macro_decl => try parseMacroDecl(p),
        .var_decl => try parseVarDecl(p, parse_scope, lint_scope),
        .prop_decl => try parsePropDecl(p, parse_scope, lint_scope),
        .type_alias_decl => try parseTypeAliasDecl(p),
        .init_decl => try parseInitDecl(p),
        .finalizer_decl => try parseFinalizerDecl(p),
        .primary_ctor_decl => try parsePrimaryCtorDecl(p),
        .foreign_decl => try parseForeignDecl(p),
        .import_spec => try parseImportSpec(p),
        .package_header => try parsePackageHeader(p),
        else => try p.bumpErrorToken(.expected_item),
    }
}

/// 根据已前瞻确定的声明类型 `kind` 解析单条声明。
///
/// 声明类别不允许出现在当前作用域时，先记录 `invalid_declaration_position`，
/// 再把正常解析得到的声明节点包在 `error_node` 内；修饰符组合与上下文合法性交由 `analysis` 的 `declCheck` 判定。
pub fn parseDeclWithKind(p: *Parser, scope: DeclScope, kind: SyntaxKind) std.mem.Allocator.Error!void {
    if (!try p.enterDepth()) return;
    defer p.leaveDepth();

    if (!declAllowedInScope(kind, scope)) {
        try p.emitError(.invalid_declaration_position);
        try p.startNode(.error_node);
        try parseDeclNode(p, scope, kind);
        try p.finishNode();
        return;
    }
    try parseDeclNode(p, scope, kind);
}

/// 根据作用域解析单条声明（或声明位置宏调用）。
pub fn parseDecl(p: *Parser, scope: DeclScope) std.mem.Allocator.Error!void {
    // 非语句块位置不存在尾随闭包表达式，`features { ... }` 只能是错位的特性指令
    if (scope != .local_block and isFeaturesDirectiveStart(p)) {
        try parseMisplacedFeatures(p);
        return;
    }
    const kind = peekDeclKind(p, scope) orelse {
        if (!try p.enterDepth()) return;
        defer p.leaveDepth();
        try p.bumpErrorToken(.expected_item);
        return;
    };
    try parseDeclWithKind(p, scope, kind);
}

/// 解析 `class` 声明。
fn parseClassDecl(p: *Parser) std.mem.Allocator.Error!void {
    try p.startNode(.class_decl);
    try p.emitLeadingTrivia(true);
    try parseLeadingBuiltinAnnotations(p, true);
    const owner_abstract = try parseDeclModifiers(p, .top_level, .top_level, .class_decl);
    _ = try p.expect(.kw_class);
    _ = try p.expectIdent();
    if (p.at(.less)) try parseTypeParameterList(p);
    try parseOptionalSuperTypes(p);
    if (p.at(.kw_where)) try parseWhereClause(p);
    if (p.at(.l_curl)) {
        const saved_owner_abstract = p.owner_abstract;
        p.owner_abstract = owner_abstract;
        defer p.owner_abstract = saved_owner_abstract;
        try parseMemberBody(p, .class_body, .class_body);
    } else {
        try p.emitError(.expected_block);
    }
    try p.finishNode();
}

/// 解析 `interface` 声明。
fn parseInterfaceDecl(p: *Parser) std.mem.Allocator.Error!void {
    try p.startNode(.interface_decl);
    try p.emitLeadingTrivia(true);
    try parseLeadingBuiltinAnnotations(p, true);
    _ = try parseDeclModifiers(p, .top_level, .top_level, .interface_decl);
    const interface_keyword_range = p.currentErrorRange();
    _ = try p.expect(.kw_interface);
    _ = try p.expectIdent();
    if (p.at(.less)) try parseTypeParameterList(p);
    try parseOptionalSuperTypes(p);
    if (p.at(.kw_where)) try parseWhereClause(p);
    if (p.at(.l_curl)) {
        const saved_interface_range = p.interface_decl_range;
        p.interface_decl_range = interface_keyword_range;
        defer p.interface_decl_range = saved_interface_range;
        try parseMemberBody(p, .interface_body, .interface_body);
    } else {
        try p.emitError(.expected_block);
    }
    try p.finishNode();
}

/// 解析 `struct` 声明。
fn parseStructDecl(p: *Parser) std.mem.Allocator.Error!void {
    try p.startNode(.struct_decl);
    try p.emitLeadingTrivia(true);
    try parseLeadingBuiltinAnnotations(p, true);
    _ = try parseDeclModifiers(p, .top_level, .top_level, .struct_decl);
    _ = try p.expect(.kw_struct);
    _ = try p.expectIdent();
    if (p.at(.less)) try parseTypeParameterList(p);
    try parseOptionalSuperTypes(p);
    if (p.at(.kw_where)) try parseWhereClause(p);
    if (p.at(.l_curl)) {
        try parseMemberBody(p, .struct_body, .struct_body);
    } else {
        try p.emitError(.expected_block);
    }
    try p.finishNode();
}

/// 解析 `enum` 声明及其包含构造器、可选非详尽 `...` 与成员声明的 `enum_body`。
fn parseEnumDecl(p: *Parser) std.mem.Allocator.Error!void {
    try p.startNode(.enum_decl);
    try p.emitLeadingTrivia(true);
    try parseLeadingBuiltinAnnotations(p, true);
    _ = try parseDeclModifiers(p, .top_level, .top_level, .enum_decl);
    _ = try p.expect(.kw_enum);
    _ = try p.expectIdent();
    if (p.at(.less)) try parseTypeParameterList(p);
    try parseOptionalSuperTypes(p);
    if (p.at(.kw_where)) try parseWhereClause(p);

    if (p.at(.l_curl)) {
        try p.startNode(.enum_body);
        try p.emitLeadingTrivia(false);
        try p.bump(); // {
        _ = try p.eatSemicolons();

        // 枚举构造器部分：`[|] Ctor1 | @Anno Ctor2(T) [| ...]`
        var first_ctor = true;
        var has_ctor = false;
        while (!p.isAtEof() and !p.at(.r_curl)) {
            const sig_idx = p.nextSignificantIndex(p.cursor, true);
            if (sig_idx >= p.tokens.len) break;

            if (p.tokens[sig_idx].tag == .bit_or) {
                const after_bar = p.nextSignificantIndex(sig_idx + 1, true);
                if (after_bar < p.tokens.len and p.tokens[after_bar].tag == .ellipsis) {
                    try p.bump(); // |
                    try p.bump(); // ...
                    has_ctor = true;
                    _ = try p.eatSemicolons();
                    break;
                }
                if (isEnumConstructorStartAt(p, after_bar)) {
                    try parseEnumConstructorOrMacro(p, true);
                    first_ctor = false;
                    has_ctor = true;
                    _ = try p.eatSemicolons();
                    if (p.at(.bit_or)) continue;
                    break;
                }
                try p.bump(); // |
                try p.emitError(.expected_identifier);
                _ = try p.eatSemicolons();
                break;
            }

            if (first_ctor) {
                if (p.tokens[sig_idx].tag == .ellipsis) {
                    try p.bump(); // ...
                    has_ctor = true;
                    _ = try p.eatSemicolons();
                    break;
                }
                if (isEnumConstructorStartAt(p, sig_idx)) {
                    try parseEnumConstructorOrMacro(p, false);
                    first_ctor = false;
                    has_ctor = true;
                    _ = try p.eatSemicolons();
                    if (p.at(.bit_or)) continue;
                    break;
                }
            }
            break;
        }

        if (!has_ctor) try p.emitError(.expected_identifier);

        // 枚举成员函数、属性与宏调用；构造器部分之后的构造器属于非法位置
        while (!p.isAtEof() and !p.at(.r_curl)) {
            _ = try p.eatSemicolons();
            if (p.at(.r_curl) or p.isAtEof()) break;
            const before = p.cursor;
            if (isMisplacedEnumCaseStart(p)) {
                try p.emitError(.invalid_declaration_position);
                try p.startNode(.error_node);
                try parseEnumConstructorOrMacro(p, p.at(.bit_or));
                try p.finishNode();
            } else {
                try parseDecl(p, .enum_body);
            }
            _ = try p.eatSemicolons();
            if (p.cursor == before) try p.bumpErrorRun(.expected_item, true);
        }

        _ = try p.expectClosing(.r_curl);
        try p.finishNode(); // enum_body
    } else {
        try p.emitError(.expected_block);
    }
    try p.finishNode();
}

/// 只读判断当前位置是否是出现在枚举成员区域（构造器部分之后）的构造器起始，
/// 即带可选 `|` 的枚举构造器（含注解或无括号宏修饰）。
fn isMisplacedEnumCaseStart(p: *const Parser) bool {
    var idx = p.sig_idx;
    if (idx >= p.tokens.len) return false;
    if (p.tokens[idx].tag == .bit_or) {
        idx = p.nextSignificantIndex(idx + 1, true);
        if (idx >= p.tokens.len) return false;
    }
    if (p.tokens[idx].tag.isIdentLike() or p.tokens[idx].tag == .at or p.tokens[idx].tag == .at_excl) {
        return isEnumConstructorStartAt(p, idx);
    }
    return false;
}

/// 只读判断从物理下标 `start_idx` 起是否为枚举构造器（含前置内置注解、自定义注解或无括号宏修饰的构造器）。
fn isEnumConstructorStartAt(p: *const Parser, start_idx: usize) bool {
    var idx = p.nextSignificantIndex(start_idx, true);
    while (idx < p.tokens.len) {
        if (isBuiltinAnnotationAtIndex(p, idx)) {
            idx = skipLeadingBuiltinAnnotationsIndex(p, idx);
            continue;
        }
        const tag = p.tokens[idx].tag;
        if (tag == .at or tag == .at_excl) {
            if (!isMacroWithoutParensAtIndex(p, idx)) return false;
            idx = skipMacroOrAnnotationHeaderIndex(p, idx);
            continue;
        }
        break;
    }
    if (idx >= p.tokens.len) return false;
    if (!p.tokens[idx].tag.isIdentLike()) return false;
    // 若跳过注解与宏头后构成合法枚举成员声明（如 `public func` / `prop`），则非构造器
    if (peekDeclKindAt(p, idx, .enum_body) != null) return false;
    return true;
}

/// 解析枚举构造器或带前置自定义注解/宏修饰的枚举构造器（`has_leading_bar` 为真时先消费前置 `|`）。
fn parseEnumConstructorOrMacro(p: *Parser, has_leading_bar: bool) std.mem.Allocator.Error!void {
    if (!try p.enterDepth()) return;
    defer p.leaveDepth();

    var idx = p.nextSignificantIndex(p.cursor, true);
    if (has_leading_bar and idx < p.tokens.len and p.tokens[idx].tag == .bit_or) {
        idx = p.nextSignificantIndex(idx + 1, true);
    }
    const after_builtin = skipLeadingBuiltinAnnotationsIndex(p, idx);
    if (after_builtin < p.tokens.len and
        (p.tokens[after_builtin].tag == .at or p.tokens[after_builtin].tag == .at_excl))
    {
        try p.startNode(.macro_expand_decl);
        try p.emitLeadingTrivia(true);
        if (has_leading_bar) _ = try p.eat(.bit_or);
        try p.emitPendingDocComments();
        try parseLeadingBuiltinAnnotations(p, true);
        try parseMacroHeader(p, true);
        if (!p.isAtEof() and !p.at(.r_curl) and !p.at(.bit_or)) {
            try parseEnumConstructorOrMacro(p, false);
        }
        try p.finishNode();
        return;
    }

    try parseEnumConstructor(p, has_leading_bar);
}

/// 解析宏产物里的枚举构造器或带前置宏修饰的枚举构造器。
///
/// 对应编译器 `ParseNodes` 在 `ScopeKind::ENUM_CONSTRUCTOR` 下解析单个枚举成员：允许
/// `[|] Ident [(Type, ...)]`，也允许前置 `@M` 宏修饰链。供 `macro-rt` 的枚举构造器位置
/// 产物重解析复用。
pub fn parseEnumVariant(p: *Parser) std.mem.Allocator.Error!void {
    try parseEnumConstructorOrMacro(p, false);
}

/// 解析单个枚举构造器 `[|] Ident [( Type, ... )]`。
fn parseEnumConstructor(p: *Parser, has_leading_bar: bool) std.mem.Allocator.Error!void {
    try p.startNode(.enum_constructor);
    try p.emitLeadingTrivia(true);
    if (has_leading_bar) _ = try p.eat(.bit_or);
    try p.emitPendingDocComments();
    try parseLeadingBuiltinAnnotations(p, true);
    _ = try p.expectIdent();
    if (p.at(.l_paren)) {
        try p.bump(); // (
        while (!p.shouldStopList(.paren_type_list)) {
            const before = p.cursor;
            const after_builtin = skipLeadingBuiltinAnnotationsIndex(p, p.cursor);
            if (after_builtin < p.tokens.len and
                (p.tokens[after_builtin].tag == .at or p.tokens[after_builtin].tag == .at_excl))
            {
                try parseMacroExpandParam(p, false);
            } else {
                try parseLeadingBuiltinAnnotations(p, false);
                try type_parser.parseType(p);
            }
            if (try p.eat(.comma)) {
                if (p.shouldStopList(.paren_type_list)) break;
            } else if ((type_parser.canStartType(p) or p.at(.at) or p.at(.at_excl)) and !p.shouldStopList(.paren_type_list)) {
                try p.emitError(.expected_token);
            } else {
                break;
            }
            if (p.cursor == before) try p.bumpErrorToken(.expected_type);
        }
        _ = try p.expectClosing(.r_paren);
    }
    try p.finishNode();
}

/// 只读判断当前词法单元是否可以起始 `extend` 的被扩展类型。
///
/// `extendType` 只允许点分标识符（末段可带类型实参）或基础类型关键字，
/// 元组、可选、函数、`VArray` 与 `This` 均不是合法形态。
fn canStartExtendType(p: *const Parser) bool {
    const tag = p.peek();
    return tag.isIdentLike() or tag.isPrimitiveType() or tag == .quest;
}

/// 解析 `extend` 扩展声明（支持前置泛型参数表、基础类型或复合类型及接口实现列表）。
fn parseExtendDecl(p: *Parser) std.mem.Allocator.Error!void {
    try p.startNode(.extend_decl);
    try p.emitLeadingTrivia(true);
    try parseLeadingBuiltinAnnotations(p, true);
    _ = try parseDeclModifiers(p, .top_level, .top_level, .extend_decl);
    _ = try p.expect(.kw_extend);
    if (p.at(.less)) try parseTypeParameterList(p);
    if (!canStartExtendType(p)) try p.emitError(.expected_type);
    try type_parser.parseType(p);
    try parseOptionalSuperTypes(p);
    if (p.at(.kw_where)) try parseWhereClause(p);
    if (p.at(.l_curl)) {
        try parseMemberBody(p, .extend_body, .extend_body);
    } else {
        try p.emitError(.expected_block);
    }
    try p.finishNode();
}

/// 解析 `class_body`、`interface_body`、`struct_body`、`extend_body` 或 `foreign_block`。
/// 成员所属类抽象性由 `p.owner_abstract` 提供。
fn parseMemberBody(p: *Parser, node_kind: SyntaxKind, scope: DeclScope) std.mem.Allocator.Error!void {
    try p.startNode(node_kind);
    try p.emitLeadingTrivia(false);
    try p.bump(); // {
    while (true) {
        _ = try p.eatSemicolons();
        const cur = p.peek();
        if (cur == .r_curl or cur == .end) break;
        const before = p.cursor;
        try parseDecl(p, scope);
        _ = try p.eatSemicolons();
        if (p.cursor == before) try p.bumpErrorRun(.expected_item, true);
    }
    _ = try p.expectClosing(.r_curl);
    try p.finishNode();
}

/// 解析 `func` 与 `operator func` 声明（含可选泛型参数表、返回类型、`where` 约束与函数体）。
///
/// `parse_scope` 用于修饰符容错消费，`lint_scope` 保留真实声明作用域供 lint 判定。
fn parseFuncDecl(p: *Parser, parse_scope: DeclScope, lint_scope: DeclScope) std.mem.Allocator.Error!void {
    try p.startNode(.func_decl);
    try p.emitLeadingTrivia(true);
    try parseLeadingBuiltinAnnotations(p, true);
    _ = try parseDeclModifiers(p, parse_scope, lint_scope, .func_decl);
    _ = try p.expect(.kw_func);

    // `operator func` 必须紧跟运算符符号或运算符名称；拿不到符号时与编译器
    // `ExpectOperatorIdentifier`（`ParseDecl.cpp`）一致，报 `expected_identifier`。
    if (p.peek().isIdentLike()) {
        try p.bumpAs(.identifier);
    } else if (!try eatOverloadableOperator(p)) {
        try p.emitError(.expected_identifier);
    }

    if (p.at(.less)) try parseTypeParameterList(p);
    try parseFuncParamList(p, false);
    if (try p.eat(.colon)) {
        try parseRetType(p);
    }
    if (p.at(.kw_where)) try parseWhereClause(p);
    if (p.at(.l_curl)) {
        try expr.parseBlock(p);
    }
    try p.finishNode();
}

/// 尝试消费全部 20 种仓颉可重载运算符名称（含 `()`、`[]` 及组合符号 `>>`、`>=`）。
fn eatOverloadableOperator(p: *Parser) std.mem.Allocator.Error!bool {
    if (p.peekCombinedOp(true)) |comb| {
        if (comb.kind == .rshift or comb.kind == .greater_equal) {
            try p.bumpCombined(comb, true);
            return true;
        }
    }
    switch (p.peek()) {
        .l_paren => {
            if (p.peekNth(1) == .r_paren) {
                try p.bump();
                try p.bump();
                return true;
            }
            return false;
        },
        .l_square => {
            if (p.peekNth(1) == .r_square) {
                try p.bump();
                try p.bump();
                return true;
            }
            return false;
        },
        .not,
        .add,
        .sub,
        .exp,
        .mul,
        .div,
        .mod,
        .lshift,
        .less,
        .greater,
        .less_equal,
        .equal,
        .not_equal,
        .bit_and,
        .bit_xor,
        .bit_or,
        => {
            try p.bump();
            return true;
        },
        else => return false,
    }
}

/// 解析程序入口 `[modifiers] main(...) [: Type] { ... }`；前置修饰符会被 `parseDeclWithKind` 判为非法位置。
fn parseMainDecl(p: *Parser) std.mem.Allocator.Error!void {
    try p.startNode(.main_decl);
    try p.emitLeadingTrivia(true);
    try parseLeadingBuiltinAnnotations(p, true);
    _ = try parseDeclModifiers(p, .top_level, .top_level, .main_decl);
    _ = try p.expect(.kw_main);
    try parseFuncParamList(p, false);
    if (try p.eat(.colon)) {
        try parseRetType(p);
    }
    if (p.at(.l_curl)) {
        try expr.parseBlock(p);
    } else {
        try p.emitError(.expected_block);
    }
    try p.finishNode();
}

/// 解析宏定义 `public [late] macro Name(params) [: RetType] (= expr | { ... })`。
///
/// 宏定义必须带 `public` 修饰符；缺失时在 `macro` 关键字位置发射
/// `expected_public_before_macro_decl`（对应编译器 `ParseMacro.cpp:ParseMacroDecl`）。
fn parseMacroDecl(p: *Parser) std.mem.Allocator.Error!void {
    try p.startNode(.macro_decl);
    try p.emitLeadingTrivia(true);
    try parseLeadingBuiltinAnnotations(p, true);
    const modifiers_start = p.sig_idx;
    _ = try parseDeclModifiers(p, .top_level, .top_level, .macro_decl);
    var has_public = false;
    if (modifiers_start <= p.sig_idx and p.sig_idx <= p.tokens.len) {
        for (p.tokens[modifiers_start..p.sig_idx]) |tok| {
            if (tok.tag == .kw_public) {
                has_public = true;
                break;
            }
        }
    }
    if (!has_public) {
        try p.emitErrorAt(.expected_public_before_macro_decl, p.currentErrorRange());
    }
    _ = try p.expect(.kw_macro);
    _ = try p.expectIdent();
    try parseFuncParamList(p, false);
    if (try p.eat(.colon)) {
        try parseRetType(p);
    }
    if (try p.eat(.assign)) {
        try expr.parseExpr(p);
    } else if (p.at(.l_curl)) {
        try expr.parseBlock(p);
    } else {
        try p.emitError(.expected_block);
    }
    try p.finishNode();
}

/// 解析变量与常量声明 `[modifiers] (let | var | const) Pattern [: Type] [= Expr]`。
///
/// `parse_scope` 用于修饰符容错消费，`lint_scope` 保留真实声明作用域供 lint 判定。
fn parseVarDecl(p: *Parser, parse_scope: DeclScope, lint_scope: DeclScope) std.mem.Allocator.Error!void {
    try p.startNode(.var_decl);
    try p.emitLeadingTrivia(true);
    try parseLeadingBuiltinAnnotations(p, true);
    _ = try parseDeclModifiers(p, parse_scope, lint_scope, .var_decl);

    switch (p.peek()) {
        .kw_let, .kw_var, .kw_const => try p.bump(),
        else => try p.emitError(.expected_token),
    }

    try pattern.parseMaybeIrrefutablePattern(p, false);
    var has_type = false;
    var has_init = false;
    if (try p.eat(.colon)) {
        has_type = true;
        try type_parser.parseType(p);
    }
    if (try p.eat(.assign)) {
        has_init = true;
        try expr.parseExpr(p);
    }
    if (p.in_macro_call_input and !has_type and !has_init and lint_scope != .top_level) {
        try p.emitErrorAt(.expected_one_of_type_or_initializer, p.currentErrorRange());
    }
    try p.finishNode();
}

/// 解析属性声明 `[modifiers] prop Ident : Type [{ get() {...} set(v) {...} }]`。
///
/// `parse_scope` 用于修饰符容错消费，`lint_scope` 保留真实声明作用域供 lint 判定。
fn parsePropDecl(p: *Parser, parse_scope: DeclScope, lint_scope: DeclScope) std.mem.Allocator.Error!void {
    try p.startNode(.prop_decl);
    try p.emitLeadingTrivia(true);
    try parseLeadingBuiltinAnnotations(p, true);
    _ = try parseDeclModifiers(p, parse_scope, lint_scope, .prop_decl);
    _ = try p.expect(.kw_prop);
    _ = try p.expectIdent();
    if (try p.expect(.colon)) {
        try type_parser.parseType(p);
    }
    if (p.at(.l_curl)) {
        try p.bump(); // {
        while (!p.isAtEof() and !p.at(.r_curl)) {
            _ = try p.eatSemicolons();
            if (p.at(.r_curl) or p.isAtEof()) break;
            const before = p.cursor;
            if (p.atIdentText("get")) {
                try parsePropGetter(p);
            } else if (p.atIdentText("set")) {
                try parsePropSetter(p);
            } else {
                try p.bumpErrorToken(.expected_item);
            }
            _ = try p.eatSemicolons();
            if (p.cursor == before) try p.bumpErrorToken(.expected_item);
        }
        _ = try p.expectClosing(.r_curl);
    }
    try p.finishNode();
}

/// 解析属性访问器 `get() { ... }`。
fn parsePropGetter(p: *Parser) std.mem.Allocator.Error!void {
    try p.startNode(.prop_getter);
    try p.emitLeadingTrivia(true);
    try p.bumpAs(.identifier); // get
    if (try p.expect(.l_paren)) {
        _ = try p.expectClosing(.r_paren);
    }
    if (p.at(.l_curl)) {
        try expr.parseBlock(p);
    } else {
        try p.emitError(.expected_block);
    }
    try p.finishNode();
}

/// 解析属性修改器 `set(value) { ... }`；参数按普通函数形参解析，使 `_` 合法。
fn parsePropSetter(p: *Parser) std.mem.Allocator.Error!void {
    try p.startNode(.prop_setter);
    try p.emitLeadingTrivia(true);
    try p.bumpAs(.identifier); // set
    if (try p.expect(.l_paren)) {
        if (!p.at(.r_paren)) {
            const cur_tag = p.peek();
            if (cur_tag == .at or cur_tag == .at_excl) {
                const after_builtin = skipLeadingBuiltinAnnotationsIndex(p, p.sig_idx);
                if (after_builtin < p.tokens.len and
                    (p.tokens[after_builtin].tag == .at or p.tokens[after_builtin].tag == .at_excl))
                {
                    try parseMacroExpandParam(p, false);
                } else {
                    try parseFuncParam(p, .function);
                }
            } else {
                try parseFuncParam(p, .function);
            }
        }
        _ = try p.expectClosing(.r_paren);
    }
    if (p.at(.l_curl)) {
        try expr.parseBlock(p);
    } else {
        try p.emitError(.expected_block);
    }
    try p.finishNode();
}

/// 解析类型别名 `type Alias[<T>] = Type`。
fn parseTypeAliasDecl(p: *Parser) std.mem.Allocator.Error!void {
    try p.startNode(.type_alias_decl);
    try p.emitLeadingTrivia(true);
    try parseLeadingBuiltinAnnotations(p, true);
    _ = try parseDeclModifiers(p, .top_level, .top_level, .type_alias_decl);
    _ = try p.expect(.kw_type);
    _ = try p.expectIdent();
    if (p.at(.less)) try parseTypeParameterList(p);
    if (try p.expect(.assign)) {
        try type_parser.parseType(p);
    }
    try p.finishNode();
}

/// 解析构造函数与静态初始化器 `[modifiers] init(...) { ... }`。
///
/// 修饰符检查固定按 `class_body` 作用域上报（与 cjc 允许 `struct` 使用 init/主构造器/终结器
/// 修饰符的规则一致）；该作用域类别因此不只代表真实类体成员。
fn parseInitDecl(p: *Parser) std.mem.Allocator.Error!void {
    try p.startNode(.init_decl);
    try p.emitLeadingTrivia(true);
    try parseLeadingBuiltinAnnotations(p, true);
    _ = try parseDeclModifiers(p, .class_body, .class_body, .init_decl);
    _ = try p.expect(.kw_init);
    try parseFuncParamList(p, false);
    if (p.at(.l_curl)) {
        try expr.parseBlock(p);
    } else {
        try p.emitError(.expected_block);
    }
    try p.finishNode();
}

/// 解析类终结器 `[modifiers] ~init() { ... }`；前置修饰符会被 `parseDeclWithKind` 判为非法位置。
fn parseFinalizerDecl(p: *Parser) std.mem.Allocator.Error!void {
    try p.startNode(.finalizer_decl);
    try p.emitLeadingTrivia(true);
    try parseLeadingBuiltinAnnotations(p, true);
    _ = try parseDeclModifiers(p, .class_body, .class_body, .finalizer_decl);
    _ = try p.expect(.bit_not);
    _ = try p.expect(.kw_init);
    try parseFuncParamList(p, false);
    if (p.at(.l_curl)) {
        try expr.parseBlock(p);
    } else {
        try p.emitError(.expected_block);
    }
    try p.finishNode();
}

/// 解析类或结构体的主构造器 `[modifiers] TypeName(...) { ... }`。
fn parsePrimaryCtorDecl(p: *Parser) std.mem.Allocator.Error!void {
    try p.startNode(.primary_ctor_decl);
    try p.emitLeadingTrivia(true);
    try parseLeadingBuiltinAnnotations(p, true);
    _ = try parseDeclModifiers(p, .class_body, .class_body, .primary_ctor_decl);
    _ = try p.expectIdent();
    try parseFuncParamList(p, true);
    if (p.at(.l_curl)) {
        try expr.parseBlock(p);
    } else {
        try p.emitError(.expected_block);
    }
    try p.finishNode();
}

/// 解析 `foreign` 外部声明；内层声明按 `foreign` 块作用域检查成员范围，`foreign` 自身的前置修饰符会被判为非法位置。
fn parseForeignDecl(p: *Parser) std.mem.Allocator.Error!void {
    try p.startNode(.foreign_decl);
    try p.emitLeadingTrivia(true);
    try parseLeadingBuiltinAnnotations(p, true);
    _ = try parseDeclModifiers(p, .top_level, .top_level, .foreign_decl);
    if (try p.expect(.kw_foreign)) {
        if (p.at(.l_curl)) {
            try parseMemberBody(p, .foreign_block, .foreign_block);
        } else {
            try parseDecl(p, .foreign_block);
        }
    }
    try p.finishNode();
}

/// 解析声明侧类型参数表 `<T, U>`（支持缺失逗号恢复与外层边界保护，空 `<>` 报 `.expected_identifier`）。
fn parseTypeParameterList(p: *Parser) std.mem.Allocator.Error!void {
    try p.startNode(.type_parameter_list);
    try p.emitLeadingTrivia(false);
    _ = try p.expect(.less);
    var count: usize = 0;
    while (!p.shouldStopList(.type_param_list)) {
        const before = p.cursor;
        try p.startNode(.type_parameter);
        try p.emitLeadingTrivia(false);
        _ = try p.expectIdent();
        try p.finishNode();
        count += 1;
        if (try p.eat(.comma)) {
            continue;
        } else if (p.shouldStopList(.type_param_list)) {
            break;
        } else if (p.peek().isIdentLike()) {
            try p.emitError(.expected_token);
        } else {
            break;
        }
        if (p.cursor == before) try p.bumpErrorToken(.expected_identifier);
    }
    if (count == 0) {
        try p.emitError(.expected_identifier);
    }
    _ = try p.expectClosing(.greater);
    try p.finishNode();
}

/// 解析可选的父类与接口实现列表 `<: Super1 & Super2`。
fn parseOptionalSuperTypes(p: *Parser) std.mem.Allocator.Error!void {
    if (!try p.eat(.upperbound)) return;
    try type_parser.parseType(p);
    while (try p.eat(.bit_and)) {
        try type_parser.parseType(p);
    }
}

/// 解析泛型约束子句 `where T <: A & B, This <: C`。
fn parseWhereClause(p: *Parser) std.mem.Allocator.Error!void {
    try p.startNode(.where_clause);
    try p.emitLeadingTrivia(false);
    _ = try p.expect(.kw_where);

    while (!p.isAtEof() and !p.at(.l_curl) and !p.at(.r_curl) and !p.isNewlineDeclBoundary()) {
        const before = p.cursor;
        try p.startNode(.generic_constraint);
        try p.emitLeadingTrivia(false);
        try type_parser.parseType(p);
        if (try p.expect(.upperbound)) {
            try type_parser.parseType(p);
            while (try p.eat(.bit_and)) {
                try type_parser.parseType(p);
            }
        }
        try p.finishNode();

        if (try p.eat(.comma)) {
            if (p.at(.l_curl) or p.at(.r_curl) or p.isNewlineDeclBoundary()) break;
        } else if (type_parser.canStartType(p) and !p.at(.l_curl) and !p.at(.r_curl)) {
            try p.emitError(.expected_token);
        } else {
            break;
        }
        if (p.cursor == before) try p.bumpErrorToken(.expected_type);
    }

    try p.finishNode();
}

/// 解析返回类型包装节点 `ret_type`。
fn parseRetType(p: *Parser) std.mem.Allocator.Error!void {
    try p.startNode(.ret_type);
    if (!p.isNewlineDeclBoundary()) {
        try p.emitLeadingTrivia(false);
    }
    try type_parser.parseType(p);
    try p.finishNode();
}

/// 解析函数、构造器或宏参数表 `(...)`，支持缺失逗号恢复、外层边界保护、主构造器成员参数、参数宏与 `...`。
fn parseFuncParamList(p: *Parser, is_primary_ctor: bool) std.mem.Allocator.Error!void {
    try p.startNode(.func_param_list);
    try p.emitLeadingTrivia(false);
    if (!try p.expect(.l_paren)) {
        try p.finishNode();
        return;
    }

    const param_kind: ParamKind = if (is_primary_ctor) .primary_ctor else .function;
    const list_ctx: parser_mod.ListContext = if (is_primary_ctor) .primary_ctor_param_list else .func_param_list;
    while (!p.shouldStopList(list_ctx)) {
        const before = p.cursor;
        if (p.at(.ellipsis)) {
            try p.bump();
            _ = try p.eat(.comma);
            break;
        }
        const cur_tag = p.peek();
        if (cur_tag == .at or cur_tag == .at_excl) {
            const after_builtin = skipLeadingBuiltinAnnotationsIndex(p, p.sig_idx);
            if (after_builtin < p.tokens.len and
                (p.tokens[after_builtin].tag == .at or p.tokens[after_builtin].tag == .at_excl))
            {
                try parseMacroExpandParam(p, is_primary_ctor);
            } else {
                try parseFuncParam(p, param_kind);
            }
        } else {
            try parseFuncParam(p, param_kind);
        }
        if (try p.eat(.comma)) {
            continue;
        } else if (p.shouldStopList(list_ctx)) {
            break;
        } else if (canStartFuncParam(p, is_primary_ctor)) {
            try p.emitError(.expected_token);
        } else {
            break;
        }
        if (p.cursor == before) try p.bumpErrorToken(.expected_identifier);
    }

    _ = try p.expectClosing(.r_paren);
    try p.finishNode();
}

/// 只读判断当前词法单元是否可以作为函数或主构造器参数的起始符（用于漏逗号恢复判定）。
fn canStartFuncParam(p: *const Parser, is_primary_ctor: bool) bool {
    if (is_primary_ctor and p.isPrimaryCtorMemberParamStart()) return true;
    if (p.isNewlineDeclBoundary()) return false;
    const tag = p.peek();
    if (tag == .wildcard or tag == .ellipsis or tag == .at or tag == .at_excl) return true;
    return tag.isIdentLike();
}

/// 参数位置类别，决定参数能使用的注解、修饰符、`!` 与默认值。
pub const ParamKind = enum {
    /// 普通函数、`main`、宏与构造函数参数。
    function,
    /// 主构造器成员参数，允许访问修饰符与 `let`/`var`。
    primary_ctor,
    /// lambda 形参，只允许名称或 `_` 加可选类型。
    lambda,
};

/// 解析单个函数、主构造器或 lambda 参数（按 `kind` 限制注解、修饰符、`!` 与默认值）。
pub fn parseFuncParam(p: *Parser, kind: ParamKind) std.mem.Allocator.Error!void {
    try p.startNode(.func_param);
    try p.emitLeadingTrivia(true);
    if (kind != .lambda) try parseLeadingBuiltinAnnotations(p, true);

    if (kind == .primary_ctor) {
        const mod = p.peek();
        if (mod == .kw_public or mod == .kw_private or mod == .kw_protected or mod == .kw_internal) {
            const next = p.peekNth(1);
            if (next == .kw_let or next == .kw_var) {
                try p.bump();
            }
        }
        if (p.at(.kw_let) or p.at(.kw_var)) {
            try p.bump();
        }
    }

    if (p.at(.wildcard)) {
        try p.bump();
    } else {
        _ = try p.expectIdent();
    }

    if (p.at(.not)) {
        if (kind == .lambda) try p.emitError(.expected_token);
        try p.bump();
    }
    if (try p.eat(.colon)) {
        try type_parser.parseType(p);
    }
    if (p.at(.assign)) {
        if (kind == .lambda) try p.emitError(.expected_token);
        try p.bump(); // =
        try expr.parseExpr(p);
    }

    try p.finishNode();
}

/// 只读线性判断从物理下标 `start_idx` 开始的宏调用是否不带括号（即修饰后续声明或参数）。
pub fn isMacroWithoutParensAtIndex(p: *const Parser, start_idx: usize) bool {
    if (start_idx >= p.tokens.len) return false;
    const first = p.tokens[start_idx].tag;
    if (first != .at and first != .at_excl) return false;
    const after_header = skipMacroOrAnnotationHeaderIndex(p, start_idx);
    if (after_header >= p.tokens.len) return true;
    return p.tokens[after_header].tag != .l_paren;
}

/// 解析无括号宏调用的声明输入（对应编译器 `ParseMacro.cpp:ParseMacroCallDeclInput`）。
///
/// `ParseMacroCallDeclInput` 使用 `UNKNOWN_SCOPE` 解析被修饰声明；`macro` 声明不在合法输入列表中，
/// 遇到时记录 `illegal_macro_expand_input_args_without_paren`，随后仍交由 `parseDecl` 解析以便
/// 一并得到宏声明自身的错误（如缺少 `public`）。
pub fn parseMacroCallDeclInput(p: *Parser, scope: DeclScope) std.mem.Allocator.Error!void {
    if (peekDeclKind(p, scope)) |kind| {
        if (kind == .macro_decl) {
            try p.emitErrorAt(.illegal_macro_expand_input_args_without_paren, p.currentErrorRange());
        }
    }
    const saved = p.in_macro_call_input;
    p.in_macro_call_input = true;
    defer p.in_macro_call_input = saved;
    try parseDecl(p, scope);
}

/// 解析声明位置的宏调用或自定义注解（`@M[attr](input)`、`@!M[attr] decl`）。
fn parseMacroExpandDecl(p: *Parser, scope: DeclScope) std.mem.Allocator.Error!void {
    if (!try p.enterDepth()) return;
    defer p.leaveDepth();

    try p.startNode(.macro_expand_decl);
    try p.emitLeadingTrivia(true);
    try parseLeadingBuiltinAnnotations(p, true);
    try parseMacroHeader(p, true);

    if (p.at(.l_paren)) {
        try parseMacroInputParens(p);
    } else if (!p.isAtEof() and !p.at(.r_curl)) {
        try parseMacroCallDeclInput(p, scope);
    }

    try p.finishNode();
}

/// 解析函数/主构造器参数位置的宏调用或自定义注解（`func f(@M x: Int64)`）。
fn parseMacroExpandParam(p: *Parser, is_primary_ctor: bool) std.mem.Allocator.Error!void {
    if (!try p.enterDepth()) return;
    defer p.leaveDepth();

    try p.startNode(.macro_expand_param);
    try p.emitLeadingTrivia(true);
    try parseLeadingBuiltinAnnotations(p, true);
    try parseMacroHeader(p, true);

    if (p.at(.l_paren)) {
        try parseMacroInputParens(p);
    } else if (!p.isAtEof() and !p.at(.r_paren) and !p.at(.comma)) {
        const after_builtin = skipLeadingBuiltinAnnotationsIndex(p, p.cursor);
        if (after_builtin < p.tokens.len and
            (p.tokens[after_builtin].tag == .at or p.tokens[after_builtin].tag == .at_excl))
        {
            try parseMacroExpandParam(p, is_primary_ctor);
        } else {
            try parseFuncParam(p, if (is_primary_ctor) .primary_ctor else .function);
        }
    }

    try p.finishNode();
}

/// 解析宏调用头部：`@`/`@!`、点分宏名与可选 `[...]` 属性片段（`macro_attributes`）。
pub fn parseMacroHeader(p: *Parser, allow_at_excl: bool) std.mem.Allocator.Error!void {
    if (p.at(.at)) {
        try p.bump();
    } else if (p.at(.at_excl)) {
        if (!allow_at_excl) try p.emitError(.unexpected_token);
        try p.bump();
    } else {
        try p.emitError(.expected_token);
    }

    if (p.hasNewlineBefore()) {
        try p.emitError(.expected_identifier);
    }
    _ = try p.expectIdent();
    while (p.at(.dot)) {
        try p.bump();
        _ = try p.expectIdent();
    }

    if (p.at(.l_square)) {
        try parseMacroAttributes(p);
    }
}

/// 解析宏属性 `[...]`（`macro_attributes`），追踪中括号配对并支持 `\[`、`\]`、`\@` 转义。
fn parseMacroAttributes(p: *Parser) std.mem.Allocator.Error!void {
    try p.startNode(.macro_attributes);
    try p.emitLeadingTrivia(false);
    try p.bump(); // [

    var depth: u32 = 1;

    while (p.cursor < p.tokens.len) {
        const sig_idx = p.nextSignificantIndex(p.cursor, true);
        if (sig_idx >= p.tokens.len) break;
        const tok = p.tokens[sig_idx];
        if (tok.tag == .end) break;

        if (tok.tag == .illegal and std.mem.eql(u8, p.tokenText(tok), "\\") and sig_idx + 1 < p.tokens.len) {
            const next = p.tokens[sig_idx + 1];
            if (Parser.isAdjacent(tok, next) and
                (next.tag == .l_square or next.tag == .r_square or next.tag == .at or next.tag == .at_excl))
            {
                try p.bumpAllowDoc();
                try p.bumpAllowDoc();
                continue;
            }
        }

        if (tok.tag == .l_square) {
            depth += 1;
            try p.bumpAllowDoc();
        } else if (tok.tag == .r_square) {
            depth -= 1;
            try p.bumpAllowDoc();
            if (depth == 0) break;
        } else {
            if (tok.tag == .illegal) try p.emitError(.illegal_token);
            if (p.combinedOpAt(sig_idx)) |comb| {
                try p.bumpCombinedAllowDoc(comb, true);
            } else {
                try p.bumpAllowDoc();
            }
        }
    }

    if (depth > 0) {
        try p.emitError(.unclosed_delimiter);
    }
    try p.finishNode();
}

/// 解析宏调用括号输入 `(...)`（`macro_input`），追踪小括号配对并支持 `\(`、`\)`、`\@` 转义。
pub fn parseMacroInputParens(p: *Parser) std.mem.Allocator.Error!void {
    try p.startNode(.macro_input);
    try p.emitLeadingTrivia(false);
    _ = try p.expect(.l_paren);

    var depth: u32 = 1;
    while (p.cursor < p.tokens.len) {
        const sig_idx = p.nextSignificantIndex(p.cursor, true);
        if (sig_idx >= p.tokens.len) break;
        const tok = p.tokens[sig_idx];
        if (tok.tag == .end) break;

        if (tok.tag == .illegal and std.mem.eql(u8, p.tokenText(tok), "\\") and sig_idx + 1 < p.tokens.len) {
            const next = p.tokens[sig_idx + 1];
            if (Parser.isAdjacent(tok, next) and
                (next.tag == .l_paren or next.tag == .r_paren or next.tag == .at or next.tag == .at_excl))
            {
                try p.bumpAllowDoc();
                try p.bumpAllowDoc();
                continue;
            }
        }

        if (tok.tag == .l_paren) {
            depth += 1;
            try p.bumpAllowDoc();
        } else if (tok.tag == .r_paren) {
            depth -= 1;
            try p.bumpAllowDoc();
            if (depth == 0) break;
        } else {
            if (tok.tag == .illegal) try p.emitError(.illegal_token);
            if (p.combinedOpAt(sig_idx)) |comb| {
                try p.bumpCombinedAllowDoc(comb, true);
            } else {
                try p.bumpAllowDoc();
            }
        }
    }

    if (depth > 0) {
        try p.emitError(.unclosed_delimiter);
    }
    try p.finishNode();
}
