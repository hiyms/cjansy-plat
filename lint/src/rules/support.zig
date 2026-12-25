// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 规则模块共享的测试与错误映射辅助，集中收纳各规则文件重复定义的小型基础设施。

const std = @import("std");
const common = @import("common");
const api = @import("../api.zig");
const config_mod = @import("../config.zig");
const directive_mod = @import("../directive.zig");
const registry_mod = @import("../registry.zig");
const sink_mod = @import("../sink.zig");

const Config = config_mod.Config;
const DirectiveStore = directive_mod.DirectiveStore;
const LintError = api.LintError;
const RuleRegistry = registry_mod.RuleRegistry;
const Sink = sink_mod.Sink;

/// 把分析平台错误映射为规则允许的失败集合；除内存耗尽外统一记为规则状态错误。
pub fn mapPlatformError(err: anyerror) LintError {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidRuleState,
    };
}

/// 把平台查询错误映射为快速修复允许的失败集合；保留 `InvalidRange`，其余非内存错误记为规则状态错误。
pub fn mapFixPlatformError(err: anyerror) LintError {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.InvalidRange => error.InvalidRange,
        else => error.InvalidRuleState,
    };
}

/// 测试用诊断发射器状态；内部对象由 `arena` 持有。
pub const TestSink = struct {
    arena: std.heap.ArenaAllocator,
    config: Config = .{},
    directives: DirectiveStore = .{},
    registry: RuleRegistry,
    out: std.ArrayListUnmanaged(common.Diagnostic) = .empty,

    /// 初始化测试用诊断发射器状态。
    pub fn init(self: *TestSink) void {
        self.* = .{
            .arena = std.heap.ArenaAllocator.init(std.testing.allocator),
            .registry = RuleRegistry.init(registry_mod.builtinRules()),
        };
    }

    /// 释放测试用 arena。
    pub fn deinit(self: *TestSink) void {
        self.arena.deinit();
    }

    /// 构造指向当前测试状态的 `Sink`。
    pub fn sink(self: *TestSink) Sink {
        return .{
            .alloc = self.arena.allocator(),
            .config = &self.config,
            .directives = &self.directives,
            .rules = &self.registry,
            .out = &self.out,
        };
    }
};

test "mapPlatformError 与 mapFixPlatformError 保留指定错误集合" {
    try std.testing.expectEqual(@as(LintError, error.OutOfMemory), mapPlatformError(error.OutOfMemory));
    try std.testing.expectEqual(@as(LintError, error.InvalidRuleState), mapPlatformError(error.InvalidRange));
    try std.testing.expectEqual(@as(LintError, error.InvalidRange), mapFixPlatformError(error.InvalidRange));
    try std.testing.expectEqual(@as(LintError, error.InvalidRuleState), mapFixPlatformError(error.InvalidFileId));
}
