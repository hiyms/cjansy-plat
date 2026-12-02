//! golden 测试：用 `generate.zig` 把 `golden.zon` 生成为 Zig 绑定，与入库的 `golden.zig` 逐字节比较。
//!
//! `golden.zon` 是 `parse.zig` 的产物格式（`types.Schema` 的 zon 序列化），`golden.zig` 是
//! `generate.zig` 未格式化的原始输出——入库的是什么就比什么，避免 `zig fmt` 抹平生成器差异。

const std = @import("std");

const flatbuffers = @import("flatbuffers");
const generate = @import("generate");

test "golden：generate.zig 的输出与入库绑定逐字节相同" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const allocator = arena.allocator();

    const source = try allocator.dupeSentinel(u8, @embedFile("golden.zon"), 0);
    var diagnostics: std.zon.parse.Diagnostics = undefined;
    const schema = try std.zon.parse.fromSlice(flatbuffers.types.Schema, .{
        .gpa = std.testing.allocator,
        .arena = allocator,
        .source = source,
        .diagnostics = &diagnostics,
        .ignore_unknown_fields = true,
    });

    var buffer: [8192]u8 = undefined;
    var writer = std.Io.Writer.fixed(&buffer);
    try generate.writeSchema(schema, allocator, "golden.zon", &writer);

    try std.testing.expectEqualStrings(@embedFile("golden.zig"), writer.buffered());
}
