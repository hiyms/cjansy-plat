// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 命令行工具共用的文件 I/O 辅助：独占临时文件 + 重命名实现原子写回。

const std = @import("std");

const Io = std.Io;

/// 原子写出文件：以独占临时文件写入内容后重命名到目标路径。
///
/// 临时路径按 `{path}.{attempt}.tmp` 依次尝试 1024 次，`PathAlreadyExists` 时换下一个序号，
/// 避免与其它进程或遗留临时文件冲突；写入或重命名任一环节失败都清理本次创建的临时文件，
/// 不留下半成品。`path` 所在目录必须可写，成功后目标文件内容整体替换为 `bytes`。
///
/// 错误直接向上返回（包括重命名失败与写失败），调用方按各自工具的错误处理约定映射退出码。
pub fn writeAtomic(io: Io, path: []const u8, bytes: []const u8) !void {
    const cwd = Io.Dir.cwd();
    var tmp_buf: [std.fs.max_path_bytes]u8 = undefined;
    var attempt: u32 = 0;
    while (attempt < 1024) : (attempt += 1) {
        const tmp_path = try std.fmt.bufPrint(&tmp_buf, "{s}.{d}.tmp", .{ path, attempt });
        var file = cwd.createFile(io, tmp_path, .{ .truncate = true, .exclusive = true }) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return err,
        };
        // 成功重命名前，任何错误退出都删除本次临时文件，避免残留 `.tmp`。
        var created = true;
        defer if (created) cwd.deleteFile(io, tmp_path) catch {};
        file.writeStreamingAll(io, bytes) catch |err| {
            file.close(io);
            return err;
        };
        file.close(io);
        try cwd.rename(tmp_path, cwd, path, io);
        created = false;
        return;
    }
    return error.PathAlreadyExists;
}

test "原子写出成功替换并在失败时清理临时文件" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var dir_buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir_len = try tmp.dir.realPath(std.testing.io, &dir_buf);
    const out_path = try std.fs.path.join(gpa, &.{ dir_buf[0..dir_len], "atomic_out.cj" });
    defer gpa.free(out_path);

    try writeAtomic(std.testing.io, out_path, "first");
    const first = try Io.Dir.cwd().readFileAlloc(std.testing.io, out_path, gpa, .limited(1024));
    defer gpa.free(first);
    try std.testing.expectEqualStrings("first", first);

    try writeAtomic(std.testing.io, out_path, "second");
    const second = try Io.Dir.cwd().readFileAlloc(std.testing.io, out_path, gpa, .limited(1024));
    defer gpa.free(second);
    try std.testing.expectEqualStrings("second", second);

    // 目标路径是目录时重命名失败，临时文件必须被清理。
    try tmp.dir.createDir(std.testing.io, "existing_dir", .default_dir);
    const dir_target = try std.fs.path.join(gpa, &.{ dir_buf[0..dir_len], "existing_dir" });
    defer gpa.free(dir_target);
    if (writeAtomic(std.testing.io, dir_target, "fail")) |_| {
        return error.TestUnexpectedResult;
    } else |_| {}
    const leftover = try std.fs.path.join(gpa, &.{ dir_buf[0..dir_len], "existing_dir.0.tmp" });
    defer gpa.free(leftover);
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().access(std.testing.io, leftover, .{}));
}
