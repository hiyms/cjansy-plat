// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! `cjo` 模块集成测试：真实 SDK 夹具解析、修订识别、候选选择与声明视图。

const std = @import("std");
const cjo = @import("cjo");

const math_old = @embedFile("fixtures/demo.math.old.cjo");
const math_new = @embedFile("fixtures/demo.math.new.cjo");
const demo_a = @embedFile("fixtures/demo.a.cjo");
const demo_d = @embedFile("fixtures/demo.d.cjo");
const demo_e = @embedFile("fixtures/demo.e.cjo");
const demo_f = @embedFile("fixtures/demo.f.cjo");
const demo_rich = @embedFile("fixtures/demo.rich.cjo");
const std_core_min = @embedFile("fixtures/std.core.min.cjo");

test "解析真实 cjo 文件并识别版本与修订" {
    const gpa = std.testing.allocator;
    var file = try cjo.File.parse(gpa, math_old);
    defer file.deinit(gpa);
    try std.testing.expectEqualStrings("demo.math", file.package_name);
    try std.testing.expectEqual(@as(u8, 0), file.version.major);
    try std.testing.expectEqual(@as(u8, 1), file.version.minor);
    try std.testing.expectEqualStrings("0.1-legacy", file.revision.label);
    try std.testing.expectEqual(@as(u32, 8), file.decl_count);
    try std.testing.expectEqual(@as(u32, 4), file.type_count);

    var file_new = try cjo.File.parse(gpa, math_new);
    defer file_new.deinit(gpa);
    try std.testing.expectEqualStrings("0.1-modern", file_new.revision.label);
}

test "声明视图导出函数、泛型函数与变量类型" {
    const gpa = std.testing.allocator;
    var file = try cjo.File.parse(gpa, math_old);
    defer file.deinit(gpa);

    const add = try file.decl(0);
    try std.testing.expectEqual(cjo.Format.DeclKind.func_, add.kind());
    try std.testing.expectEqualStrings("add", add.name());
    try std.testing.expect(add.isTopLevel());
    try std.testing.expectEqual(cjo.Format.Visibility.public, add.visibility());
    try std.testing.expect(add.exportId().len > 0);
    try std.testing.expect(add.typeIndex() != null);
    switch (add.detail()) {
        .func_ => |func| {
            try std.testing.expectEqual(@as(usize, 2), func.params.len);
            try std.testing.expect(!func.has_exported_body);
            try std.testing.expect(func.ret_type != null);
        },
        else => return error.TestUnexpectedResult,
    }

    var pick: ?cjo.Decl = null;
    var version_var: ?cjo.Decl = null;
    var i: u32 = 0;
    while (i < file.decl_count) : (i += 1) {
        const decl = try file.decl(i);
        if (std.mem.eql(u8, decl.name(), "pick")) pick = decl;
        if (std.mem.eql(u8, decl.name(), "version")) version_var = decl;
    }
    const pick_decl = pick orelse return error.TestUnexpectedResult;
    const generic = pick_decl.generic() orelse return error.TestUnexpectedResult;
    try std.testing.expectEqual(@as(usize, 1), generic.type_params.len);

    const version_decl = version_var orelse return error.TestUnexpectedResult;
    const ty = try file.typeAt(version_decl.typeIndex().?);
    try std.testing.expectEqual(cjo.Format.TypeKind.int64, ty.kind());
}

test "多候选同名包由选择器按 SDK 版本选定" {
    const gpa = std.testing.allocator;
    const State = struct {
        var picked: ?u32 = null;
    };
    State.picked = null;
    const ctx = struct {
        fn choose(_: *anyopaque, full_name: []const u8, candidates: []const cjo.Set.Candidate) ?u32 {
            if (!std.mem.eql(u8, full_name, "demo.math")) return null;
            for (candidates) |candidate| {
                if (std.mem.indexOf(u8, candidate.file.compiler_version, "20261103001050") != null) {
                    return candidate.file_index;
                }
            }
            return candidates[0].file_index;
        }
    };
    const bytes = [_][]const u8{ math_old, math_new };
    var set = try cjo.Set.init(gpa, &bytes, .{
        .selector = .{ .ctx = &State.picked, .choose = ctx.choose },
    });
    defer set.deinit();

    const file = set.findPackage("demo.math") orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("0.1-modern", file.revision.label);
    const candidates = try set.candidatesOf("demo.math", gpa);
    defer gpa.free(candidates);
    try std.testing.expectEqual(@as(usize, 2), candidates.len);

    const export_id = file.decl_meta[0].export_id;
    try std.testing.expect(file.declByExportId(export_id) != null);
    const resolved = try set.resolveExport("demo.math", export_id);
    try std.testing.expectEqual(@as(u32, 0), resolved.decl_index);
}

test "重复包未提供选择器时报错" {
    const gpa = std.testing.allocator;
    const bytes = [_][]const u8{ math_old, math_new };
    try std.testing.expectError(error.DuplicatePackage, cjo.Set.init(gpa, &bytes, .{}));
}

test "解析包含类、接口、枚举、扩展与别名的夹具" {
    const gpa = std.testing.allocator;
    var file = try cjo.File.parse(gpa, demo_a);
    defer file.deinit(gpa);
    var class_count: usize = 0;
    var interface_count: usize = 0;
    var enum_count: usize = 0;
    var extend_count: usize = 0;
    var alias_count: usize = 0;
    var i: u32 = 0;
    while (i < file.decl_count) : (i += 1) {
        const decl = try file.decl(i);
        switch (decl.kind()) {
            .class_ => {
                class_count += 1;
                switch (decl.detail()) {
                    .nominal => |nominal| try std.testing.expect(nominal.inherited.len >= 1),
                    else => return error.TestUnexpectedResult,
                }
            },
            .interface_ => interface_count += 1,
            .enum_ => {
                enum_count += 1;
                switch (decl.detail()) {
                    .nominal => |nominal| try std.testing.expect(nominal.enum_has_arguments orelse false),
                    else => return error.TestUnexpectedResult,
                }
            },
            .extend_ => {
                extend_count += 1;
                switch (decl.detail()) {
                    .extend_ => |ext| {
                        try std.testing.expect(ext.target != null);
                        try std.testing.expect(ext.implemented.len == 1);
                    },
                    else => return error.TestUnexpectedResult,
                }
            },
            .type_alias => alias_count += 1,
            else => {},
        }
    }
    try std.testing.expectEqual(@as(usize, 1), class_count);
    try std.testing.expectEqual(@as(usize, 1), interface_count);
    try std.testing.expectEqual(@as(usize, 1), enum_count);
    try std.testing.expectEqual(@as(usize, 1), extend_count);
    try std.testing.expectEqual(@as(usize, 1), alias_count);
}

test "解析类型别名、继承与 C 函数夹具" {
    const gpa = std.testing.allocator;
    var alias_file = try cjo.File.parse(gpa, demo_f);
    defer alias_file.deinit(gpa);
    var alias_targets: usize = 0;
    var i: u32 = 0;
    while (i < alias_file.decl_count) : (i += 1) {
        const decl = try alias_file.decl(i);
        if (decl.kind() == .type_alias) {
            switch (decl.detail()) {
                .type_alias => |ta| try std.testing.expect(ta.target != null),
                else => return error.TestUnexpectedResult,
            }
            alias_targets += 1;
        }
    }
    try std.testing.expectEqual(@as(usize, 2), alias_targets);

    var inherit_file = try cjo.File.parse(gpa, demo_e);
    defer inherit_file.deinit(gpa);
    const c_decl = try inherit_file.decl(5);
    switch (c_decl.detail()) {
        .nominal => |nominal| try std.testing.expectEqual(@as(usize, 2), nominal.inherited.len),
        else => return error.TestUnexpectedResult,
    }

    var cfunc_file = try cjo.File.parse(gpa, demo_d);
    defer cfunc_file.deinit(gpa);
    const printf_decl = try cfunc_file.decl(0);
    try std.testing.expectEqual(cjo.Format.DeclKind.func_, printf_decl.kind());
    try std.testing.expect(printf_decl.attributes().is_foreign);
}

test "显式修订覆盖与选择器非法结果校验" {
    const gpa = std.testing.allocator;
    var file = try cjo.File.parseWithOptions(gpa, math_old, .{ .revision = &cjo.Format.revisions[3] });
    defer file.deinit(gpa);
    try std.testing.expectEqualStrings("0.3", file.revision.label);

    const State = struct {
        fn choose(_: *anyopaque, _: []const u8, _: []const cjo.Set.Candidate) ?u32 {
            return 99;
        }
    };
    var dummy: u8 = 0;
    const bytes = [_][]const u8{ math_old, math_new };
    try std.testing.expectError(error.InvalidSelectorResult, cjo.Set.init(gpa, &bytes, .{
        .selector = .{ .ctx = &dummy, .choose = State.choose },
    }));
}

test "开放枚举保留未知原始取值" {
    const unknown_decl = cjo.Format.DeclKind.fromRaw(999);
    try std.testing.expectEqual(@as(u16, 999), @backingInt(unknown_decl));
    const unknown_type = cjo.Format.TypeKind.fromRaw(999);
    try std.testing.expectEqual(@as(u16, 999), @backingInt(unknown_type));
    const unknown_pkg = cjo.Format.PackageKind.fromRaw(250);
    try std.testing.expectEqual(@as(u8, 250), @backingInt(unknown_pkg));
}

test "声明 owner_index 指向封闭容器" {
    const gpa = std.testing.allocator;
    var file = try cjo.File.parse(gpa, demo_rich);
    defer file.deinit(gpa);

    var age_decl: ?cjo.Decl = null;
    var blue_decl: ?cjo.Decl = null;
    var i: u32 = 0;
    while (i < file.decl_count) : (i += 1) {
        const decl = try file.decl(i);
        if (std.mem.eql(u8, decl.name(), "age") and decl.kind() == .var_ and age_decl == null) age_decl = decl;
        if (std.mem.eql(u8, decl.name(), "Blue")) blue_decl = decl;
    }
    const age = age_decl orelse return error.TestUnexpectedResult;
    const age_owner = age.meta.owner_index orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("Animal", file.decl_meta[age_owner].name);
    const blue = blue_decl orelse return error.TestUnexpectedResult;
    const blue_owner = blue.meta.owner_index orelse return error.TestUnexpectedResult;
    try std.testing.expectEqualStrings("Color", file.decl_meta[blue_owner].name);
}

test "解析最小 std.core 夹具" {
    const gpa = std.testing.allocator;
    var file = try cjo.File.parse(gpa, std_core_min);
    defer file.deinit(gpa);
    try std.testing.expectEqualStrings("std.core", file.package_name);
    try std.testing.expect(file.decl_count >= 2);
}
