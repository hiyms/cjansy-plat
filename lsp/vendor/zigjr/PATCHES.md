# ZigJR 内嵌子集

`vendor/zigjr` 取自 [williamw520/zigjr](https://github.com/williamw520/zigjr) 1.9.0（提交 `b4f2e1d`），MIT 许可证，许可文本见 `vendor/zigjr/LICENSE`。

## 引入范围

`lsp` 模块只需要 JSON-RPC 2.0 的消息模型、解析与序列化，因此只引入以下文件：

- `src/jsonrpc/request.zig`：请求消息解析、`RpcId`。
- `src/jsonrpc/response.zig`：响应消息解析。
- `src/jsonrpc/composer.zig`：请求、响应与错误响应的 JSON 序列化。
- `src/jsonrpc/errors.zig`：`ErrorCode` 与 `JrErrors`。
- `src/rpc/deiniter.zig`：`Owned` 生命周期辅助类型。
- `src/zigjr.zig`：本子集的导出入口。

上游的 `rpc/dispatcher.zig`、`rpc/json_call.zig`、`rpc/logger.zig`、`rpc/rpc_dispatcher.zig`、`rpc/rpc_pipeline.zig`、`streaming/*` 与 `src/tests/` 未引入：这些模块依赖 Zig 0.17 已经移除或改签名的接口（`@Type`、`Type.Fn.Param`、`std.fs.File`、`DebugAllocator.detectLeaks` 的返回值），并且不属于 `lsp` 的 JSON-RPC 基础能力。LSP Base Protocol 的帧读写由 `lsp/src/base_protocol.zig` 提供。

## 对上游文件的修改

- `src/jsonrpc/errors.zig`：`ErrorCode` 增加 LSP 预留错误码 `ServerNotInitialized`、`UnknownErrorCode`、`RequestFailed`、`ServerCancelled`、`ContentModified`、`RequestCancelled`。
- `src/jsonrpc/composer.zig`：请求方法名、字符串 id、错误说明改用 `std.json.Stringify.encodeJsonString` 输出，保证引号与反斜杠被转义；`writeErrorResponseJson` 与 `writeErrorDataResponseJson` 抽取 `writeResponseIdJson` 统一处理 id，缺失 id 与 `null` id 都写作 `null`。输出改为最小化 JSON。

其余文件与上游一致。全部内嵌文件已按 Zig 0.17 的 `zig fmt` 格式化。
