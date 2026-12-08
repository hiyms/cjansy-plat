// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

//! LSP 基础能力库入口。
//!
//! 库提供 JSON-RPC 2.0 消息解析与序列化（基于内嵌的 ZigJR 子集）、LSP Base Protocol
//! 帧读写与字节流通道，不包含任何 LSP 请求、通知或语言相关类型。模块不依赖宿主环境
//! 文件系统与进程接口，可编译到 `wasm32-freestanding`，由宿主提供读写缓冲区。

pub const jsonrpc = @import("jsonrpc.zig");
pub const base_protocol = @import("base_protocol.zig");
pub const connection = @import("connection.zig");

/// JSON-RPC 请求标识。
pub const RpcId = jsonrpc.RpcId;
/// JSON-RPC 与 LSP 预留错误码。
pub const ErrorCode = jsonrpc.ErrorCode;
/// 一条方向未知的消息解析结果。
pub const MessageResult = jsonrpc.MessageResult;
/// Base Protocol 解码器。
pub const Decoder = base_protocol.Decoder;
/// JSON-RPC 消息通道。
pub const Connection = connection.Connection;

test {
    _ = jsonrpc;
    _ = base_protocol;
    _ = connection;
}
