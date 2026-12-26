// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! 宏展开运行时库入口。
//!
//! 主进程通过 `Engine` 提交展开会话，worker 进程执行宏体。线格式与 AST 编码由
//! `macro-rt-core` 提供，此处只重导出对外类型。

const core = @import("macro-rt-core");

pub const token_kind = core.token_kind;

pub const Error = core.types.Error;
pub const ExpandMode = core.types.ExpandMode;
pub const Config = core.types.Config;
pub const MacroLibEntry = core.types.MacroLibEntry;
pub const CallPosition = core.types.CallPosition;
pub const CallScope = core.types.CallScope;
pub const WireToken = core.types.WireToken;
pub const CallSite = core.types.CallSite;
pub const SessionRequest = core.types.SessionRequest;
pub const Stats = core.types.Stats;
pub const MacroDiagnostic = core.types.MacroDiagnostic;
pub const CallOutcome = core.types.CallOutcome;
pub const SessionResult = core.types.SessionResult;
pub const Ticket = core.types.Ticket;

pub const Engine = core.engine.Engine;
pub const freeResult = core.engine.freeResult;

/// 片段布局结果：产物文本与每个 token 的输出区间。
pub const Layout = core.fragment.Layout;

/// 把产物 token 序列拼接为片段文本与每个 token 的输出区间；返回的 `Layout` 由调用方执行 `deinit`。
pub const layoutText = core.fragment.layoutText;

test {
    _ = @import("macro-rt-core");
}
