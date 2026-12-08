# `lsp` 外部 API

入口模块为 `lsp`（对应 `lsp/src/root.zig`），提供 LSP 所需的 JSON-RPC 2.0 消息解析与序列化、Base Protocol 帧读写与字节流消息通道。库不包含任何 LSP 请求方法、通知方法或语言相关数据类型，不依赖仓库内其他子包，也不访问文件系统、进程与终端接口，因此可以编译到 `wasm32-freestanding`，由宿主提供读写缓冲区。

JSON-RPC 2.0 部分使用内嵌的 ZigJR 1.9.0 子集，位于 `lsp/vendor/zigjr`（MIT 许可证）。引入的文件、对上游的修改与 Zig 0.17 兼容情况见 `lsp/vendor/zigjr/PATCHES.md`。

## 模块导出

- `lsp.jsonrpc`：ZigJR 消息类型、解析与序列化的转发层，以及消息方向判定。
- `lsp.base_protocol`：`Content-Length` 帧的读写与增量解码。
- `lsp.connection`：把帧解码与 JSON-RPC 解析组合起来的字节流通道。

顶层同时导出常用类型：`lsp.RpcId`、`lsp.ErrorCode`、`lsp.MessageResult`、`lsp.Decoder`、`lsp.Connection`。

## 内存与所有权

- ZigJR 的 `parseRequest`、`parseResponse` 返回的结果引用传入的消息文本，调用方必须保证文本在结果使用期间有效；解析分配使用传入的分配器，可用 `result.deinit()` 释放，或改用 arena 并直接释放 arena。
- `Connection.read` 会把帧内容复制到调用方传入的 arena，因此返回结果不引用帧缓冲区，调用方释放 arena 即可回收整条消息。
- 结构错误（版本错误、参数类型错误、非法 JSON 等）不会作为 Zig 错误返回，而是记录在解析结果的 `_err`（请求）或 `error`（响应）字段中，便于按 JSON-RPC 约定回送错误响应。

---

## JSON-RPC（`lsp.jsonrpc`）

### 类型

```zig
pub const RpcId = union(enum) {
    none: void,          // id 缺失，通知消息
    null: void,          // id 显式为 null
    num: i64,
    str: []const u8,
};

pub const RpcRequest = struct {
    jsonrpc: [3]u8,
    method: []u8,
    params: std.json.Value,
    id: RpcId,
    // ...
};

pub const RpcRequestResult = struct {
    request_msg: RpcRequestMessage,   // .request 或 .batch
    // ...
    pub fn deinit(self: *RpcRequestResult) void;
    pub fn isRequest(self: RpcRequestResult) bool;
    pub fn isBatch(self: RpcRequestResult) bool;
    pub fn isMissingMethod(self: RpcRequestResult) bool;
    pub fn request(self: *RpcRequestResult) JrErrors!RpcRequest;
    pub fn batch(self: *RpcRequestResult) JrErrors![]const RpcRequest;
};

pub const RpcResponse = struct {
    jsonrpc: [3]u8,
    id: RpcId,
    result: std.json.Value,
    // error 字段保存解析错误或响应错误
    pub fn err(self: RpcResponse) RpcResponseError;
    pub fn hasResult(self: RpcResponse) bool;
    pub fn hasErr(self: RpcResponse) bool;
    pub fn resultEql(self: RpcResponse, value: anytype) bool;
};

pub const RpcResponseResult = struct {
    response_msg: RpcResponseMessage, // .response、.batch 或 .none
    // ...
    pub fn deinit(self: *RpcResponseResult) void;
    pub fn isResponse(self: RpcResponseResult) bool;
    pub fn isBatch(self: RpcResponseResult) bool;
    pub fn isNone(self: RpcResponseResult) bool;
    pub fn response(self: *RpcResponseResult) JrErrors!RpcResponse;
    pub fn batch(self: *RpcResponseResult) JrErrors![]const RpcResponse;
};
```

`RpcResponseError` 包含 `code: i32`、`message: []const u8` 与 `data: ?std.json.Value`。成功响应中 `result` 为 `null` 时 `hasResult()` 返回 `false`，但 `hasErr()` 仍为 `false`，据此区分空结果与错误响应。

`RpcRequestResult.request_msg`、`RpcResponseResult.response_msg` 是公开字段，可直接 switch 访问解析后的消息。

### `RpcId`

- `RpcId.of(id: i64)`、`RpcId.ofStr(id: []const u8)`、`RpcId.ofNull()`、`RpcId.ofNone()` 构造 id。
- `isValid()`：整数或字符串 id 返回 `true`，`.none`、`.null` 返回 `false`。
- `isNotification()`：`isValid()` 的反面。
- `isNone()`、`isNull()`。
- `eql(value)`：与整数或字符串比较。

### 解析函数

```zig
pub const parseRequest = zigjr.parseRpcRequest;      // (Allocator, []const u8) RpcRequestResult
pub const parseResponse = zigjr.parseRpcResponse;    // (Allocator, []const u8) RpcResponseResult

pub fn parseMessage(arena: std.mem.Allocator, text: []const u8) MessageResult;
```

`parseMessage` 解析顶层 JSON 值：对象含 `method` 字段时按请求解析，否则按响应解析；数组按请求批量解析；非法 JSON 按请求解析并保留解析错误。请求与响应结果的判定不依赖文本子串搜索。

```zig
pub const MessageResult = union(enum) {
    request: RpcRequestResult,
    response: RpcResponseResult,

    pub fn deinit(self: *MessageResult) void;
    pub fn isBatch(self: MessageResult) bool;
};
```

ZigJR 校验以下请求规则并在结果中记录错误码：

- `jsonrpc` 必须等于 `"2.0"`，否则 `InvalidRequest`。
- `params` 必须是数组、对象或缺失，否则 `InvalidParams`。
- `method` 必须是非空字符串，否则 `InvalidRequest`。
- `id` 接受整数、字符串或 `null`；`null` 与缺失 id 都视为通知。

响应解析只校验 `jsonrpc` 版本；`result` 与 `error` 同时出现、缺少 `id` 等情况不会拒绝，调用方按 `hasErr()`、`id` 与 `result` 自行判定。请求解析使用 `ignore_unknown_fields`，未知字段被忽略。

### 错误码与说明

```zig
pub const ErrorCode = enum(i32) {
    None = 0,
    ParseError = -32700,
    InvalidRequest = -32600,
    MethodNotFound = -32601,
    InvalidParams = -32602,
    InternalError = -32603,
    ServerError = -32000,
    ServerNotInitialized = -32002,
    UnknownErrorCode = -32001,
    RequestFailed = -32803,
    ServerCancelled = -32802,
    ContentModified = -32801,
    RequestCancelled = -32800,
};

pub fn defaultMessage(code: ErrorCode) []const u8;
```

## Base Protocol（`lsp.base_protocol`）

### 常量

- `content_length_header = "Content-Length"`
- `content_type_header = "Content-Type"`
- `default_media_type = "application/vscode-jsonrpc"`
- `default_charset = "utf-8"`
- `default_max_header_bytes = 8 * 1024`
- `default_max_content_bytes = 64 * 1024 * 1024`

### `writeFrame`

```zig
pub fn writeFrame(writer: *std.Io.Writer, content: []const u8) std.Io.Writer.Error!void
```

写出 `Content-Length: <字节数>\r\n\r\n` 与内容，不写 `Content-Type`。

### `Decoder`

```zig
pub const Decoder = struct {
    allocator: std.mem.Allocator,
    max_header_bytes: usize = default_max_header_bytes,
    max_content_bytes: usize = default_max_content_bytes,

    pub fn init(allocator: std.mem.Allocator) Decoder;
    pub fn next(self: *Decoder, reader: *std.Io.Reader) ReadError!?[]u8;
};
```

解码器只保存分配器与上限，不保存流状态，可以在同一 reader 上连续调用。`next` 的约定：

- 每个头行必须以 `\r\n` 结束，头名称大小写不敏感，未知头被忽略。
- `Content-Length` 必须存在且只出现一次，只接受十进制数字；`Content-Type` 只出现一次，媒体类型部分不能为空，`charset` 参数存在时必须等于 `utf-8`（忽略大小写，允许双引号包裹）。
- 头块总字节数超过 `max_header_bytes` 返回 `error.HeadersTooLong`；单个头行超出 reader 缓冲区容量返回 `error.HeaderLineTooLong`。
- 内容长度超过 `max_content_bytes` 或无法表示为 `usize` 返回 `error.ContentTooLarge`。
- 在帧边界处遇到流结尾返回 `null`；在头块或内容中途遇到结尾返回 `error.UnexpectedEndOfStream`。
- 返回的内容是内容副本：非空内容由 `allocator` 分配，调用方负责释放；零长度内容返回空切片。

### `ReadError`

```zig
pub const ReadError = error{
    ReadFailed,
    UnexpectedEndOfStream,
    HeadersTooLong,
    HeaderLineTooLong,
    InvalidHeaderLine,
    MissingContentLength,
    DuplicateContentLength,
    InvalidContentLength,
    ContentTooLarge,
    DuplicateContentType,
    InvalidContentType,
    UnsupportedCharset,
    OutOfMemory,
};
```

## 连接（`lsp.connection`）

```zig
pub const Connection = struct {
    allocator: std.mem.Allocator,
    reader: *std.Io.Reader,
    writer: *std.Io.Writer,
    decoder: lsp.base_protocol.Decoder,
    next_id: i64 = 1,

    pub const ReadError = base_protocol.ReadError || error{ OutOfMemory, BatchNotSupported };
    pub const WriteError = std.Io.Writer.Error || error{ OutOfMemory, InvalidResponseId };

    pub fn init(allocator: std.mem.Allocator, reader: *std.Io.Reader, writer: *std.Io.Writer) Connection;
    pub fn read(self: *Connection, arena: std.mem.Allocator) ReadError!?jsonrpc.MessageResult;
    pub fn writeJson(self: *Connection, text: []const u8) WriteError!void;
    pub fn allocateId(self: *Connection) jsonrpc.RpcId;
    pub fn sendRequest(self: *Connection, method: []const u8, params: ?std.json.Value) WriteError!jsonrpc.RpcId;
    pub fn sendNotification(self: *Connection, method: []const u8, params: ?std.json.Value) WriteError!void;
    pub fn sendResult(self: *Connection, id: jsonrpc.RpcId, result: std.json.Value) WriteError!void;
    pub fn sendError(
        self: *Connection,
        id: jsonrpc.RpcId,
        code: jsonrpc.ErrorCode,
        message: []const u8,
        data: ?std.json.Value,
    ) WriteError!void;
};
```

- `read` 读取一帧，把内容复制到 arena，再调用 `jsonrpc.parseMessage`。流在帧边界处结束时返回 `null`；收到批量消息返回 `error.BatchNotSupported`（LSP 禁止批量消息）；JSON 结构错误记录在解析结果中。
- `writeJson` 直接为一段 JSON 文本加帧写出，不做结构校验。
- `sendRequest`、`sendNotification`、`sendResult`、`sendError` 使用 ZigJR 的 composer 序列化，再一次写出完整帧，因此头部长度与内容始终一致。
- `sendResult` 拒绝 `.none`、`.null` 形式的 id，返回 `error.InvalidResponseId`；`sendError` 接受它们并写出 `"id": null`。
- `allocateId` 从 `1` 开始分配整数 id，达到 `i64` 上限后回到 `1`。
- 上限通过 `connection.decoder.max_header_bytes` 与 `connection.decoder.max_content_bytes` 调整。

### 与宿主集成

读写端由调用方提供：Linux 下可以接标准输入输出或任意文件描述符对应的 `std.Io.Reader`/`std.Io.Writer`，wasm 下可以接宿主传入的缓冲区。库本身不创建 reader/writer，也不执行刷新，写出后是否 `flush` 由调用方决定。

## 构建与测试

在 `lsp/` 目录下：

```
zig build test
zig build check -Dtarget=wasm32-freestanding
zig fmt --check .
```
