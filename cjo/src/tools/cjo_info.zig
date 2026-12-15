// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! `.cjo` 查看工具：打印包元信息、匹配修订、声明与类型概要。

const std = @import("std");
const cjo = @import("cjo");

const Io = std.Io;

const usage =
    \\用法: cjo_info <文件.cjo>...
    \\
;

/// 返回声明种类的可读名称；未知追加取值返回 `unknown`。
fn declKindName(kind: cjo.Format.DeclKind) []const u8 {
    return switch (kind) {
        .invalid => "invalid",
        .class_ => "class_",
        .interface_ => "interface_",
        .func_ => "func_",
        .prop_ => "prop_",
        .var_ => "var_",
        .var_with_pattern => "var_with_pattern",
        .func_param => "func_param",
        .struct_ => "struct_",
        .enum_ => "enum_",
        .extend_ => "extend_",
        .type_alias => "type_alias",
        .generic_param => "generic_param",
        .built_in => "built_in",
        .this_param => "this_param",
        else => "unknown",
    };
}

/// 返回包种类的可读名称；未知追加取值返回 `unknown`。
fn packageKindName(kind: cjo.Format.PackageKind) []const u8 {
    return switch (kind) {
        .normal => "normal",
        .macro => "macro",
        .foreign => "foreign",
        .mock => "mock",
        else => "unknown",
    };
}

/// 程序主入口。
pub fn main(init: std.process.Init) !u8 {
    const gpa = init.gpa;
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 2) {
        var err_buf: [256]u8 = undefined;
        var err_writer = Io.File.stderr().writer(io, &err_buf);
        try err_writer.interface.writeAll(usage);
        try err_writer.interface.flush();
        return 1;
    }

    var out_buf: [4096]u8 = undefined;
    var out_writer = Io.File.stdout().writer(io, &out_buf);
    const writer = &out_writer.interface;
    var err_buf: [1024]u8 = undefined;
    var err_writer = Io.File.stderr().writer(io, &err_buf);
    const errw = &err_writer.interface;

    var any_failed = false;
    for (args[1..]) |path| {
        const bytes = Io.Dir.cwd().readFileAlloc(io, path, gpa, .limited(std.math.maxInt(u32))) catch |err| {
            try errw.print("读取失败 {s}: {s}\n", .{ path, @errorName(err) });
            try errw.flush();
            any_failed = true;
            continue;
        };
        defer gpa.free(bytes);
        var file = cjo.File.parse(gpa, bytes) catch |err| {
            try errw.print("解析失败 {s}: {s}\n", .{ path, @errorName(err) });
            try errw.flush();
            any_failed = true;
            continue;
        };
        defer file.deinit(gpa);

        try writer.print("包 {s} (cjc {s}, cjo {d}.{d}.{d}, 修订 {s}, 类型 {s}, 访问 {s})\n", .{
            file.package_name,
            file.compiler_version,
            file.version.major,
            file.version.minor,
            file.version.patch,
            file.revision.label,
            packageKindName(file.kind),
            @tagName(file.access),
        });
        try writer.print("文件 {d}，声明 {d}，类型 {d}\n", .{ file.files.len, file.decl_count, file.type_count });
        var i: u32 = 0;
        while (i < file.decl_count) : (i += 1) {
            const decl = try file.decl(i);
            try writer.print("  [{d}] {s} {s} {s} export={s} mangled={s}\n", .{
                i,
                declKindName(decl.kind()),
                @tagName(decl.visibility()),
                decl.name(),
                decl.exportId(),
                decl.mangledName(),
            });
        }
    }
    try writer.flush();
    return if (any_failed) 1 else 0;
}
