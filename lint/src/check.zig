// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! `check` 步骤的强制分析入口：递归引用 `lint` 模块的全部公开声明与嵌套类型声明，
//! 使 Zig 惰性分析无法跳过未被 `root.zig` 直接引用的函数体、方法体与类型定义。

const std = @import("std");
const lint = @import("lint");

/// 递归取址 `T` 的全部声明，强制编译器分析对应函数体与类型方法；仅处理公开声明。
///
/// `depth` 为递归深度上限，避免互相引用的类型声明导致编译期无限递归；超过上限的嵌套声明
/// 不再继续展开，通常 8 层足以覆盖 `lint` 模块的命名空间层级。
fn refAllDecls(comptime T: type, comptime depth: u8) void {
    @setEvalBranchQuota(2_000_000);
    if (depth == 0) return;
    switch (@typeInfo(T)) {
        .@"struct", .@"enum", .@"union", .@"opaque" => {
            for (std.meta.declarations(T)) |decl_name| {
                _ = &@field(T, decl_name);
                const DeclValue = @TypeOf(@field(T, decl_name));
                if (DeclValue != type) continue;
                const Nested = @field(T, decl_name);
                switch (@typeInfo(Nested)) {
                    .@"struct", .@"enum", .@"union", .@"opaque" => refAllDecls(Nested, depth - 1),
                    else => {},
                }
            }
        },
        else => {},
    }
}

comptime {
    @setEvalBranchQuota(2_000_000);
    refAllDecls(lint, 8);
}
