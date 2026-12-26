// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! lint 会话与 `analysis.Database` 集成测试：解析钩子、包级缓存命中与失效、诊断聚合、
//! 合成源映射、宏展开 lint、快速修复转发以及前端钩子适配器的真实规则输出。

const std = @import("std");
const common = @import("common");
const frontend = @import("frontend");
const analysis = @import("analysis");
const lint = @import("lint");

const Database = analysis.Database;
const Session = lint.Session;

/// 测试用宏展开提供方：返回固定产物文本与可选 token 坐标，按请求记录调用次数。
const MacroStub = struct {
    arena: *std.heap.ArenaAllocator,
    product_text: []const u8,
    product_tokens: []const analysis.macro_provider.ProductTokenOrigin = &.{},
    calls: usize = 0,

    /// 返回固定产物文本与 token 坐标，并把本次根调用名与区间写入调用结果。
    fn expand(
        ptr: *anyopaque,
        db: *Database,
        request: analysis.macro_provider.Request,
    ) analysis.macro_provider.Error!analysis.macro_provider.Product {
        _ = db;
        const self: *MacroStub = @ptrCast(@alignCast(ptr));
        _ = self.arena.reset(.retain_capacity);
        self.calls += 1;
        const a = self.arena.allocator();
        const text = try a.dupe(u8, self.product_text);
        const tokens = try a.dupe(analysis.macro_provider.ProductTokenOrigin, self.product_tokens);
        const calls = try a.alloc(analysis.macro_provider.CallOutcome, 1);
        calls[0] = .{
            .name = try a.dupe(u8, request.root.name),
            .range = request.root.range,
            .status = .expanded,
            .reason = null,
        };
        return .{
            .product_text = text,
            .product_tokens = tokens,
            .calls = calls,
        };
    }

    /// 虚表常量。
    const vtable: analysis.macro_provider.Provider.VTable = .{ .expand = expand };

    /// 返回指向本结构体的 `Provider` 接口；调用方保证结构体生命周期覆盖数据库。
    fn provider(self: *MacroStub) analysis.macro_provider.Provider {
        return .{ .ptr = self, .vtable = &vtable };
    }
};

test "Session 解析钩子把语法阶段诊断写入 lint_parse_diagnostics 并在缓存命中时复用" {
    const gpa = std.testing.allocator;
    const src = "let x = 1\n+ 2\n";

    {
        var db = try Database.init(gpa, .{});
        defer db.deinit();
        var session = Session.init(gpa, &db, .{});
        defer session.deinit();
        session.attach();
        const fid = try db.addWorkspaceFile("/app/lint_parse.cj", src, .{});
        _ = try db.parse(fid);
        const diags = db.file_states.get(fid).?.lint_parse_diagnostics;
        try std.testing.expectEqual(@as(usize, 1), diags.len);
        try std.testing.expectEqualStrings("opencj::style_confusing_newline", diags[0].id.?);
        try std.testing.expectEqual(common.TextRange{ .start = 9, .end = 10 }, diags[0].range);
        try std.testing.expectEqualStrings("possibly confusing line terminator", diags[0].message);
        try std.testing.expect(common.DiagnosticSource.eql(.{ .linter = "opencj::style_confusing_newline" }, diags[0].source));

        _ = try db.parse(fid);
        const cached = db.file_states.get(fid).?.lint_parse_diagnostics;
        try std.testing.expectEqual(@as(usize, 1), cached.len);
        try std.testing.expectEqual(diags.ptr, cached.ptr);
    }

    {
        var db = try Database.init(gpa, .{});
        defer db.deinit();
        var session = Session.init(gpa, &db, .{ .enabled = false });
        defer session.deinit();
        session.attach();
        const fid = try db.addWorkspaceFile("/app/lint_parse_disabled.cj", src, .{});
        _ = try db.parse(fid);
        try std.testing.expectEqual(@as(usize, 0), db.file_states.get(fid).?.lint_parse_diagnostics.len);
    }
}

test "Session 解析钩子对宏展开合成源运行词法与语法 lint" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();
    var session = Session.init(gpa, &db, .{});
    defer session.deinit();
    session.attach();
    const src = "// \u{202E}\nlet x = 1\n+ 2\n";

    const caller = try db.addWorkspaceFile("/app/lint_expansion_caller.cj", src, .{});
    _ = try db.parse(caller);
    var caller_linter_count: usize = 0;
    for (db.file_states.get(caller).?.lint_parse_diagnostics) |diag| {
        switch (diag.source) {
            .linter => caller_linter_count += 1,
            else => {},
        }
    }
    try std.testing.expectEqual(@as(usize, 2), caller_linter_count);

    const synthetic = try db.source.addExpansion(src, .{
        .file = caller,
        .call_range = .{ .start = 0, .end = 1 },
        .macro_name = "exp.M",
        .expansion_id = 0,
    }, .{});
    _ = try db.createFileState(synthetic);
    _ = try db.parse(synthetic);
    var synthetic_linter_count: usize = 0;
    for (db.file_states.get(synthetic).?.lint_parse_diagnostics) |diag| {
        switch (diag.source) {
            .linter => synthetic_linter_count += 1,
            else => {},
        }
    }
    try std.testing.expectEqual(@as(usize, 2), synthetic_linter_count);
}

test "Session.lintPackage 调度声明阶段、缓存命中并在声明变化后重建" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();
    var session = Session.init(gpa, &db, .{});
    defer session.deinit();
    session.attach();
    const src = "class Test {\n    open func f() {}\n}\nmain() {\n    Test().f()\n}\n";
    const file = try db.addWorkspaceFile("/lint/ignore_open.cj", src, .{});

    const cache1 = try session.lintPackage(file);
    const state = session.fileState(file) orelse return error.MissingLintState;
    try std.testing.expectEqual(@as(usize, 1), cache1.diagnostics.len);
    try std.testing.expectEqual(@as(usize, 1), state.diagnostics.len);
    const open_start: u32 = @intCast(std.mem.indexOf(u8, src, "open").?);
    try std.testing.expectEqual(common.TextRange{ .start = open_start, .end = open_start + 1 }, state.diagnostics[0].range);
    try std.testing.expectEqualStrings("opencj::suspicious_ignore_open", state.diagnostics[0].id.?);
    try std.testing.expect(state.view_key != null);

    const cache2 = try session.lintPackage(file);
    try std.testing.expectEqual(@as(*const lint.PackageLintCache, cache1), cache2);

    try db.updateFile(file, &.{.{
        .range = .{ .start = open_start, .end = open_start + 4 },
        .new_text = "    ",
    }});
    const cache3 = try session.lintPackage(file);
    try std.testing.expect(cache3 != cache1);
    try std.testing.expectEqual(@as(usize, 0), cache3.diagnostics.len);
    const state_after = session.fileState(file) orelse return error.MissingLintState;
    try std.testing.expectEqual(@as(usize, 0), state_after.diagnostics.len);
}

test "Session.lintPackage 禁用路径与同包多文件切换保持一致状态与缓存指针" {
    const gpa = std.testing.allocator;
    const src_a = "package app\nclass A {\n    open func f() {}\n}\n";
    const src_b = "package app\nclass B {}\n";

    {
        var db = try Database.init(gpa, .{});
        defer db.deinit();
        var session = Session.init(gpa, &db, .{});
        defer session.deinit();
        session.attach();
        const a = try db.addWorkspaceFile("/lint/pkg_a.cj", src_a, .{});
        const b = try db.addWorkspaceFile("/lint/pkg_b.cj", src_b, .{});
        const cache_a = try session.lintPackage(a);
        const state_b = session.fileState(b) orelse return error.MissingLintState;
        try std.testing.expect(state_b.view_key != null);
        try std.testing.expectEqual(@as(usize, 0), state_b.diagnostics.len);
        const cache_b = try session.lintPackage(b);
        try std.testing.expectEqual(@as(*const lint.PackageLintCache, cache_a), cache_b);
        const cache_a_again = try session.lintPackage(a);
        try std.testing.expectEqual(@as(*const lint.PackageLintCache, cache_a), cache_a_again);
    }

    {
        var db = try Database.init(gpa, .{});
        defer db.deinit();
        var session = Session.init(gpa, &db, .{ .enabled = false });
        defer session.deinit();
        session.attach();
        const a = try db.addWorkspaceFile("/lint/disabled_a.cj", src_a, .{});
        const b = try db.addWorkspaceFile("/lint/disabled_b.cj", src_b, .{});
        const cache_a = try session.lintPackage(a);
        try std.testing.expectEqual(@as(usize, 0), cache_a.diagnostics.len);
        const state_a = session.fileState(a) orelse return error.MissingLintState;
        try std.testing.expect(state_a.view_key != null);
        const state_b = session.fileState(b) orelse return error.MissingLintState;
        try std.testing.expect(state_b.view_key != null);
        try std.testing.expectEqual(@as(usize, 0), state_b.diagnostics.len);
        const cache_b = try session.lintPackage(b);
        try std.testing.expectEqual(@as(*const lint.PackageLintCache, cache_a), cache_b);
    }
}

test "allDiagnostics 合并 Session.lintPackage 产出的声明阶段诊断" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();
    var session = Session.init(gpa, &db, .{});
    defer session.deinit();
    session.attach();
    const src = "class Test {\n    open func f() {}\n}\n";
    const file = try db.addWorkspaceFile("/lint/merge.cj", src, .{});
    const diags = try db.allDiagnostics(gpa, file);
    defer gpa.free(diags);
    const open_start: u32 = @intCast(std.mem.indexOf(u8, src, "open").?);
    var found = false;
    for (diags) |diag| {
        if (diag.id) |id| {
            if (std.mem.eql(u8, id, "opencj::suspicious_ignore_open")) {
                found = true;
                try std.testing.expectEqual(common.TextRange{ .start = open_start, .end = open_start + 1 }, diag.range);
                try std.testing.expectEqual(common.Severity.warning, diag.severity);
            }
        }
    }
    try std.testing.expect(found);
}

test "包状态重建后经 Session 产出宏废弃告警" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();
    var session = Session.init(gpa, &db, .{});
    defer session.deinit();
    session.attach();
    const def = try db.addWorkspaceFile(
        "/macros/deprecated_macro.cj",
        "macro package x\n\n@Deprecated[\"DONTUSE\", since: \"1990\", strict: false]\npublic macro Macro(input: Tokens): Tokens {\n    input\n}\n",
        .{},
    );
    const caller_src = "import x.Macro\n\n@Macro\nfunc foo() {}\n";
    const caller = try db.addWorkspaceFile("/app/deprecated_usage.cj", caller_src, .{});
    const def_pkg = try db.packageOfFile(def);
    const caller_pkg = try db.packageOfFile(caller);
    try db.invalidatePackageDecls(def_pkg);
    try db.invalidatePackageDecls(caller_pkg);
    _ = try db.packageState(def_pkg);

    const diags = try db.allDiagnostics(gpa, caller);
    defer gpa.free(diags);
    var saw_macro_warning = false;
    for (diags) |diag| {
        const id = diag.id orelse continue;
        if (std.mem.eql(u8, id, "opencj::deprecated_declaration_usage")) return error.UnexpectedSemanticDeprecated;
        if (std.mem.eql(u8, id, "opencj::unused_import")) return error.UnexpectedUnusedImport;
        if (std.mem.eql(u8, id, "opencj::deprecated_macro_usage")) {
            saw_macro_warning = true;
            const start: u32 = @intCast(std.mem.indexOf(u8, caller_src, "@Macro").?);
            try std.testing.expectEqual(common.TextRange{ .start = start, .end = start + @as(u32, "@Macro".len) }, diag.range);
            try std.testing.expectEqualStrings("macro 'Macro' is deprecated since 1990. DONTUSE.", diag.message);
        }
    }
    try std.testing.expect(saw_macro_warning);
}

test "合成源 lint 诊断按 token 原始区间映射回调用点且不重复" {
    const gpa = std.testing.allocator;
    var provider_arena = std.heap.ArenaAllocator.init(gpa);
    defer provider_arena.deinit();
    const product_text = "public interface I1 {\n    public func foo(): Int64\n}\n";
    const product_public: u32 = @intCast(std.mem.indexOf(u8, product_text, "\n    public").? + 5);
    const caller_src = "package app\n\nimport demo.macros.*\n\n@Derive(public interface I1 {\n    public func foo(): Int64\n})\n";
    const caller_public: u32 = @intCast(std.mem.indexOf(u8, caller_src, "\n    public").? + 5);
    var stub = MacroStub{
        .arena = &provider_arena,
        .product_text = product_text,
        .product_tokens = &.{.{
            .product_range = .{ .start = product_public, .end = product_public + 6 },
            .tag = .kw_public,
            .line = 6,
            .column = 5,
        }},
    };
    var db = try Database.init(gpa, .{ .macro = stub.provider() });
    defer db.deinit();
    var session = Session.init(gpa, &db, .{});
    defer session.deinit();
    session.attach();
    _ = try db.addWorkspaceFile(
        "/macros/derive.cj",
        "macro package demo.macros\n\npublic macro Derive(input: Tokens): Tokens {\n    input\n}\n",
        .{},
    );
    const caller = try db.addWorkspaceFile("/app/synthetic_lint.cj", caller_src, .{});
    const diags = try db.allDiagnostics(gpa, caller);
    defer gpa.free(diags);
    var modifier_count: usize = 0;
    for (diags) |diag| {
        const id = diag.id orelse continue;
        if (!std.mem.eql(u8, id, "opencj::style_redundant_modifier")) continue;
        modifier_count += 1;
        try std.testing.expect(common.FileId.eql(diag.file, caller));
        try std.testing.expectEqual(common.TextRange{ .start = caller_public, .end = caller_public + 6 }, diag.range);
        try std.testing.expectEqualStrings("redundant modifier: 'public'", diag.message);
    }
    try std.testing.expectEqual(@as(usize, 1), modifier_count);
}

test "allDiagnostics 宏替换项不在调用点重复报告未使用局部变量" {
    const gpa = std.testing.allocator;
    var provider_arena = std.heap.ArenaAllocator.init(gpa);
    defer provider_arena.deinit();
    var stub = MacroStub{
        .arena = &provider_arena,
        .product_text = "func f(): Int64 { return 1 }",
    };
    var db = try Database.init(gpa, .{ .macro = stub.provider() });
    defer db.deinit();
    var session = Session.init(gpa, &db, .{});
    defer session.deinit();
    session.attach();
    _ = try db.addWorkspaceFile(
        "/macros/derive.cj",
        "macro package demo.macros\n\npublic macro Derive(input: Tokens): Tokens {\n    input\n}\n",
        .{},
    );
    const caller = try db.addWorkspaceFile(
        "/app/macro_unused_local.cj",
        \\package app
        \\import demo.macros.*
        \\
        \\@Derive
        \\func f(): Int64 {
        \\    var a = 1
        \\    return 0
        \\}
        \\
        \\main(): Int64 { return f() }
    ,
        .{},
    );
    const diags = try db.allDiagnostics(gpa, caller);
    defer gpa.free(diags);
    var unused_local_count: usize = 0;
    for (diags) |diag| {
        const id = diag.id orelse continue;
        if (std.mem.eql(u8, id, "opencj::unused_variable")) unused_local_count += 1;
    }
    try std.testing.expectEqual(@as(usize, 0), unused_local_count);
}

test "analysis.quickFix 经桥接转发 lint 规则修复" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();
    var session = Session.init(gpa, &db, .{});
    defer session.deinit();
    session.attach();
    _ = try db.addWorkspaceFile("/p/dep.cj", "package p\npublic func f(): Unit {}\n", .{});
    const src = "package app\nimport p.f\nfunc b(): Unit {}\n";
    const file = try db.addWorkspaceFile("/app/quickfix_lint.cj", src, .{});
    const diags = try db.allDiagnostics(gpa, file);
    defer gpa.free(diags);
    var target: ?common.Diagnostic = null;
    for (diags) |diag| {
        const id = diag.id orelse continue;
        if (std.mem.eql(u8, id, "opencj::unused_import")) {
            target = diag;
            break;
        }
    }
    try std.testing.expect(target != null);

    const fixes = try db.quickFix(gpa, target.?);
    defer {
        for (fixes) |fix| {
            gpa.free(fix.description);
            for (fix.edits) |edit| gpa.free(edit.new_text);
            gpa.free(fix.edits);
        }
        gpa.free(fixes);
    }
    try std.testing.expectEqual(@as(usize, 1), fixes.len);
    try std.testing.expectEqualStrings("delete unused import", fixes[0].description);
    try std.testing.expectEqual(@as(usize, 1), fixes[0].edits.len);
    try std.testing.expectEqual(@as(usize, 0), fixes[0].edits[0].new_text.len);
}

test "前端词法与语法钩子经适配器产出真实规则诊断" {
    const gpa = std.testing.allocator;
    const config: lint.Config = .{};
    const directives: lint.directive.DirectiveStore = .{};
    var registry = lint.registry.RuleRegistry.init(lint.registry.builtinRules());
    var out: std.ArrayListUnmanaged(common.Diagnostic) = .empty;
    defer out.deinit(gpa);
    var sink = lint.Sink{
        .alloc = gpa,
        .config = &config,
        .directives = &directives,
        .rules = &registry,
        .out = &out,
    };
    defer {
        for (out.items) |diag| {
            gpa.free(diag.message);
            for (diag.related) |related| gpa.free(related.message);
            if (diag.related.len > 0) gpa.free(diag.related);
        }
        if (sink.seen) |map| {
            map.deinit(gpa);
            gpa.destroy(map);
        }
    }
    const file = common.FileId{ .index = 0, .generation = 0 };
    const hook = lint.hook.fromSink(&sink);

    const lex_src = "// \u{FFFD}\n";
    var lex = try frontend.lexer.Lexer.newWithTableAndLint(lex_src, common.features.default_lexer_table, hook, file);
    while (true) {
        const token = try lex.gen();
        if (token.tag == .end) break;
    }
    try std.testing.expectEqual(@as(usize, 1), out.items.len);
    try std.testing.expectEqualStrings("opencj::style_unsecure_unicode", out.items[0].id.?);
    try std.testing.expectEqualStrings("unsecure character:\\u{FFFD}", out.items[0].message);

    const parse_src = "open interface A {\n    public func f()\n}\n";
    var tokens: std.ArrayListUnmanaged(common.Token) = .empty;
    defer tokens.deinit(gpa);
    var lexer = try frontend.lexer.Lexer.newWithFeatures(parse_src, common.features.default_set);
    while (true) {
        const token = try lexer.gen();
        try tokens.append(gpa, token);
        if (token.tag == .end) break;
    }
    var parser = frontend.parser.Parser.newWithFeaturesAndLint(
        gpa,
        parse_src,
        tokens.items,
        common.features.default_set,
        hook,
        file,
    );
    defer parser.deinit();
    try parser.parse();
    var modifier_count: usize = 0;
    for (out.items) |diag| {
        if (diag.id) |id| {
            if (std.mem.eql(u8, id, "opencj::style_redundant_modifier")) modifier_count += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 2), modifier_count);
}

test "Session 包缓存失效回调移除 PackageLintState 条目并在查询时重建" {
    const gpa = std.testing.allocator;
    var db = try Database.init(gpa, .{});
    defer db.deinit();
    var session = Session.init(gpa, &db, .{});
    defer session.deinit();
    session.attach();
    const src = "class Test {\n    open func f() {}\n}\nmain() {\n    Test().f()\n}\n";
    const file = try db.addWorkspaceFile("/lint/pkg_cleanup.cj", src, .{});
    const pkg = try db.packageOfFile(file);

    const cache = try session.lintPackage(file);
    try std.testing.expectEqual(@as(usize, 1), session.packages.count());
    try std.testing.expectEqual(@as(usize, 0), cache.failures.len);

    try db.invalidatePackageDecls(pkg);
    try std.testing.expectEqual(@as(usize, 0), session.packages.count());

    const rebuilt = try session.lintPackage(file);
    try std.testing.expectEqual(@as(usize, 1), rebuilt.diagnostics.len);
    try std.testing.expectEqual(@as(usize, 0), rebuilt.failures.len);
    try std.testing.expectEqual(@as(usize, 1), session.packages.count());
}
