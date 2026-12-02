// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! `macro-rt` 的内部实现模块，供主进程库与 worker 可执行文件共同导入。
//!
//! 主进程侧只使用线格式、AST 编码与 Engine；worker 侧另外使用钩子与片段解析。
//! 两者共享同一套词法、语法与 flatbuffers 编码，避免主进程与子进程各持一份实现。

pub const token_kind = @import("token_kind.zig");
pub const types = @import("types.zig");
pub const wire = @import("wire.zig");
pub const flatbuffers = @import("flatbuffers");
pub const ast_gen = @import("ast/gen/StdAstFormat.zig");
pub const ast = @import("ast/encode.zig");
pub const ast_ctx = @import("ast/ctx.zig");
pub const fragment = @import("fragment.zig");
pub const hooks = @import("hooks.zig");
pub const cj_runtime = @import("cj_runtime.zig");
pub const session = @import("session.zig");
pub const sync = @import("sync.zig");
pub const process = @import("process.zig");
pub const engine = @import("engine.zig");
pub const fixture_marker = @import("fixture_marker.zig");

test {
    _ = token_kind;
    _ = types;
    _ = wire;
    _ = flatbuffers;
    _ = ast_gen;
    _ = ast;
    _ = @import("ast/ctx.zig");
    _ = @import("ast/schema.zig");
    _ = @import("ast/token.zig");
    _ = @import("ast/type.zig");
    _ = @import("ast/pattern.zig");
    _ = @import("ast/expr.zig");
    _ = @import("ast/decl.zig");
    _ = @import("ast/file.zig");
    _ = @import("fragment.zig");
    _ = @import("hooks.zig");
    _ = @import("session.zig");
    _ = @import("cj_runtime.zig");
    _ = @import("sync.zig");
    _ = @import("process.zig");
    _ = @import("engine.zig");
    _ = @import("fixture_marker.zig");
}
