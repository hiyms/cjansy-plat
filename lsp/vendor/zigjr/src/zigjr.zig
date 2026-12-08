// Zig JR
// A Zig based JSON-RPC 2.0 library.
// Copyright (C) 2025 William W. Wong. All rights reserved.
// (williamw520@gmail.com)
//
// MIT License. See the LICENSE file.
//
// Vendored subset of ZigJR 1.9.0, see ../PATCHES.md. The subset contains the
// JSON-RPC message model, parsers, and composers used by the `lsp` module.

const request = @import("jsonrpc/request.zig");
const response = @import("jsonrpc/response.zig");

pub const errors = @import("jsonrpc/errors.zig");
pub const composer = @import("jsonrpc/composer.zig");

pub const parseRpcRequest = request.parseRpcRequest;
pub const parseRpcRequestOpts = request.parseRpcRequestOpts;
pub const parseRpcRequestOwned = request.parseRpcRequestOwned;
pub const RpcRequestResult = request.RpcRequestResult;
pub const RpcRequestMessage = request.RpcRequestMessage;
pub const RpcRequest = request.RpcRequest;
pub const RpcId = request.RpcId;
pub const RpcRequestError = request.RpcRequestError;

pub const parseRpcResponse = response.parseRpcResponse;
pub const parseRpcResponseOwned = response.parseRpcResponseOwned;
pub const RpcResponseResult = response.RpcResponseResult;
pub const RpcResponseMessage = response.RpcResponseMessage;
pub const RpcResponse = response.RpcResponse;
pub const RpcResponseError = response.RpcResponseError;

pub const ErrorCode = errors.ErrorCode;
pub const JrErrors = errors.JrErrors;
