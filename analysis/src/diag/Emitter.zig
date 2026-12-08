// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 诊断发射器（`Emitter`）：按 `Specs` 统一写入 `id` 与 `severity`，将格式化文本写入承载结果的内存池。

const std = @import("std");
const common = @import("common");
const Ids = @import("Ids.zig");
const Specs = @import("Specs.zig");

pub const Id = Ids.Id;

/// 使用规则默认文案发射一条诊断。
///
/// 指针内存约定：`list` 扩容使用 `arena`，诊断文本为静态字符串切片，不分配额外内存。
pub fn emit(
    list: *std.ArrayListUnmanaged(common.Diagnostic),
    arena: std.mem.Allocator,
    file: common.FileId,
    range: common.TextRange,
    source: common.DiagnosticSource,
    id: Id,
) std.mem.Allocator.Error!void {
    const spec = Specs.get(id);
    try list.append(arena, .{
        .id = spec.name,
        .file = file,
        .range = range,
        .severity = spec.severity,
        .source = source,
        .message = spec.template,
    });
}

/// 使用自定义格式化文本发射一条诊断，文本分配进 `arena`（不得传入 `diag_arena`）。
///
/// 指针内存约定：`list` 扩容与格式化文本均分配于 `arena`，随该池统一释放。
pub fn emitFmt(
    list: *std.ArrayListUnmanaged(common.Diagnostic),
    arena: std.mem.Allocator,
    file: common.FileId,
    range: common.TextRange,
    source: common.DiagnosticSource,
    id: Id,
    comptime fmt: []const u8,
    args: anytype,
) std.mem.Allocator.Error!void {
    const spec = Specs.get(id);
    const msg = try std.fmt.allocPrint(arena, fmt, args);
    try list.append(arena, .{
        .id = spec.name,
        .file = file,
        .range = range,
        .severity = spec.severity,
        .source = source,
        .message = msg,
    });
}

/// 使用静态或已托管文案与关联位置切片发射一条诊断。
///
/// 指针内存约定：`message` 与 `related` 由调用方保证存活于 `arena` 生命周期内。
pub fn emitWithRelated(
    list: *std.ArrayListUnmanaged(common.Diagnostic),
    arena: std.mem.Allocator,
    file: common.FileId,
    range: common.TextRange,
    source: common.DiagnosticSource,
    id: Id,
    message: []const u8,
    related: []const common.RelatedInfo,
) std.mem.Allocator.Error!void {
    const spec = Specs.get(id);
    try list.append(arena, .{
        .id = spec.name,
        .file = file,
        .range = range,
        .severity = spec.severity,
        .source = source,
        .message = message,
        .related = related,
    });
}
