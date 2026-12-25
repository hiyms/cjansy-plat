// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 解析器前端的库入口，供 `cjfrontend` 以及其它项目依赖。

const std = @import("std");

pub const lexer = @import("lexer.zig");
pub const lint_hook = @import("lint_hook.zig");
pub const parser = @import("parser.zig");
pub const tree = @import("tree.zig");
pub const lower = @import("lower.zig");

pub const LintHook = lint_hook.LintHook;
pub const LintHookError = lint_hook.Error;
pub const ModifierScope = lint_hook.ModifierScope;
pub const lintErrorToAllocatorError = parser.lintErrorToAllocatorError;

pub const GreenBuilder = tree.GreenBuilder;
pub const treeBuild = tree.treeBuild;
pub const Lowerer = lower.Lowerer;
pub const LoweredItem = lower.LoweredItem;
pub const LoweredFile = lower.LoweredFile;
pub const LoweredAnnotationArgs = lower.LoweredAnnotationArgs;
pub const lowerItem = lower.lowerItem;
pub const lowerFile = lower.lowerFile;
pub const lowerFileWithFeatures = lower.lowerFileWithFeatures;
pub const parseAndLowerAnnotationArgs = lower.parseAndLowerAnnotationArgs;

test "lintErrorToAllocatorError 从根模块重新导出" {
    const mapped = lintErrorToAllocatorError(error.OutOfMemory);
    try std.testing.expectEqual(error.OutOfMemory, mapped);
}

test {
    _ = @import("./lexer.zig");
    _ = @import("./lint_hook.zig");
    _ = @import("./modifier.zig");
    _ = @import("./parser.zig");
    _ = @import("./tree.zig");
    _ = @import("./lower.zig");
}
