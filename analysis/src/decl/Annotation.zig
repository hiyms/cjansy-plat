// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 声明注解的逐实参 schema 校验与重复注解检查。
//!
//! 复用 `builtin/Annotations.zig` 的内置注解描述表，在此基础上对 `@Deprecated`、
//! `@CallingConv`、`@C` 等注解进行逐实参名称与形态校验，并按每次重复出现逐次报告。

const std = @import("std");
const common = @import("common");
const builtin_annos = @import("../builtin/Annotations.zig");
const emitter = @import("../diag/Emitter.zig");

const BuiltinAnnotation = builtin_annos.BuiltinAnnotation;
const Target = builtin_annos.Target;

/// 检查一条声明上的注解列表：位置合法性、重复注解与内置注解逐实参 schema。
///
/// 指针内存约定：`out` 与 `alloc` 由调用方传入，诊断文本分配在 `alloc` 中。
pub fn checkAnnotations(
    alloc: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(common.Diagnostic),
    file: common.FileId,
    annotations: []const common.Annotation,
    target: Target,
    features: common.features.FeatureSet,
) std.mem.Allocator.Error!void {
    if (annotations.len == 0) return;

    var seen: std.EnumSet(BuiltinAnnotation) = .empty;

    for (annotations) |anno| {
        // 仅检查单段内置注解名；多段路径或用户自定义注解交由名称解析与类型检查处理
        if (anno.path.len != 1) continue;
        const name = anno.path[0].text;
        if (!common.annotation.isBuiltinAnnotationNameWithFeatures(name, features)) continue;
        const kind = common.annotation.kindOf(name) orelse continue;
        const spec = builtin_annos.specOf(kind);

        // 1. 重复注解逐次报告（按该次出现区间上报）
        if (spec.duplicate == .reject and seen.contains(kind)) {
            try emitter.emitFmt(
                out,
                alloc,
                file,
                anno.range,
                .typeck,
                .sema_duplicated_annotation,
                "重复的内置注解 '@{s}'",
                .{name},
            );
        }
        seen.insert(kind);

        // 2. 逐实参 schema 校验（`@Deprecated`、`@CallingConv` 等；位置与 `@C`/`@Annotation`/`@FastNative` 门控由 `resolve/package` 统一处理）
        switch (kind) {
            .deprecated => try checkDeprecatedArgs(alloc, out, file, anno),
            .calling_conv => {
                if (!spec.targets.contains(target)) {
                    try emitter.emitFmt(
                        out,
                        alloc,
                        file,
                        anno.range,
                        .typeck,
                        .sema_calling_conv_scope,
                        "注解 '@{s}' 不能修饰当前声明位置",
                        .{name},
                    );
                }
                try checkCallingConvArgs(alloc, out, file, anno);
            },
            else => {},
        }
    }
}

/// 校验 `@Deprecated` 的逐实参 schema：仅允许 `message: String`、`since: String`、`strict: Bool`，
/// 且位置实参仅允许首参数为字符串字面量，禁止重复实参名与未知实参名。
fn checkDeprecatedArgs(
    alloc: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(common.Diagnostic),
    file: common.FileId,
    anno: common.Annotation,
) std.mem.Allocator.Error!void {
    if (anno.args.len > 3) {
        try emitter.emit(out, alloc, file, anno.range, .typeck, .sema_annotation_arg);
        return;
    }

    var seen_message = false;
    var seen_since = false;
    var seen_strict = false;

    for (anno.args, 0..) |arg, idx| {
        if (arg.name) |aname| {
            if (std.mem.eql(u8, aname.text, "message")) {
                if (seen_message or !isStringLiteralExpr(arg.value)) {
                    try emitter.emit(out, alloc, file, arg.range, .typeck, .sema_annotation_arg);
                }
                seen_message = true;
            } else if (std.mem.eql(u8, aname.text, "since")) {
                if (seen_since or !isStringLiteralExpr(arg.value)) {
                    try emitter.emit(out, alloc, file, arg.range, .typeck, .sema_annotation_arg);
                }
                seen_since = true;
            } else if (std.mem.eql(u8, aname.text, "strict")) {
                if (seen_strict or !isBoolLiteralExpr(arg.value)) {
                    try emitter.emit(out, alloc, file, arg.range, .typeck, .sema_annotation_arg);
                }
                seen_strict = true;
            } else {
                try emitter.emitFmt(
                    out,
                    alloc,
                    file,
                    arg.range,
                    .typeck,
                    .sema_annotation_arg,
                    "'@Deprecated' 不支持实参 '{s}'",
                    .{aname.text},
                );
            }
        } else {
            // 仅首个位置实参可作为 `message` 字符串字面量
            if (idx != 0 or seen_message or !isStringLiteralExpr(arg.value)) {
                try emitter.emit(out, alloc, file, arg.range, .typeck, .sema_annotation_arg);
            }
            seen_message = true;
        }
    }
}

/// 校验 `@CallingConv[...]`：必须恰好 1 个无名标识符实参，且取值为 `CDECL` 或 `STDCALL`。
fn checkCallingConvArgs(
    alloc: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(common.Diagnostic),
    file: common.FileId,
    anno: common.Annotation,
) std.mem.Allocator.Error!void {
    if (anno.args.len != 1) {
        try emitter.emit(out, alloc, file, anno.range, .typeck, .sema_annotation_calling_conv);
        return;
    }
    const arg = anno.args[0];
    if (arg.name != null) {
        try emitter.emit(out, alloc, file, arg.range, .typeck, .sema_annotation_calling_conv);
        return;
    }
    const ident = switch (arg.value.*) {
        .path => |p| if (p.segments.len == 1) p.segments[0].name.text else {
            try emitter.emit(out, alloc, file, arg.range, .typeck, .sema_annotation_calling_conv);
            return;
        },
        else => {
            try emitter.emit(out, alloc, file, arg.range, .typeck, .sema_annotation_calling_conv);
            return;
        },
    };
    if (!std.mem.eql(u8, ident, "CDECL") and !std.mem.eql(u8, ident, "STDCALL")) {
        try emitter.emitFmt(
            out,
            alloc,
            file,
            arg.range,
            .typeck,
            .sema_annotation_calling_conv,
            "未知的调用约定 '{s}'",
            .{ident},
        );
    }
}

/// 校验 `@C` 实参：未开启 `cjcj/cffi` 特性时不允许带实参；开启时允许 `align`（整数字面量）与 `packed`（布尔字面量）。
fn checkCArgs(
    alloc: std.mem.Allocator,
    out: *std.ArrayListUnmanaged(common.Diagnostic),
    file: common.FileId,
    anno: common.Annotation,
    features: common.features.FeatureSet,
) std.mem.Allocator.Error!void {
    if (anno.args.len == 0) return;

    const cffi_enabled = features.contains(.cjcj_cffi_1_0);
    if (!cffi_enabled) {
        try emitter.emit(out, alloc, file, anno.range, .typeck, .sema_annotation_arg);
        return;
    }

    var seen_align = false;
    var seen_packed = false;
    for (anno.args) |arg| {
        const aname = arg.name orelse {
            try emitter.emit(out, alloc, file, arg.range, .typeck, .sema_annotation_arg);
            continue;
        };
        if (std.mem.eql(u8, aname.text, "align")) {
            if (seen_align or arg.value.* != .int_lit) {
                try emitter.emit(out, alloc, file, arg.range, .typeck, .sema_annotation_arg);
            }
            seen_align = true;
        } else if (std.mem.eql(u8, aname.text, "packed")) {
            if (seen_packed or !isBoolLiteralExpr(arg.value)) {
                try emitter.emit(out, alloc, file, arg.range, .typeck, .sema_annotation_arg);
            }
            seen_packed = true;
        } else {
            try emitter.emit(out, alloc, file, arg.range, .typeck, .sema_annotation_arg);
        }
    }
}

/// 判定表达式是否为字符串字面量。
inline fn isStringLiteralExpr(expr: *const common.HirExpr) bool {
    return expr.* == .string_lit;
}

/// 判定表达式是否为布尔字面量。
inline fn isBoolLiteralExpr(expr: *const common.HirExpr) bool {
    return expr.* == .bool_lit;
}
