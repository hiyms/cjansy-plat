# 本地补丁

基准：`nDimensional/zig-flatbuffers` 标签 `v0.4.0`（见 `VERSION`）。除下列说明外，`src/` 与上游逐字节一致；`src/` 里新增的 `test` 声明是本地回归覆盖，不改变库的行为。

## 联合成员命名（`src/parse.zig`、`src/types.zig`、`src/generate.zig`）

上游要求联合的枚举成员名与成员表名相同：

```zig
if (!std.mem.eql(u8, enum_val_name, pop(object.name())))
    return error.InvalidUnion;
```

`macro-rt/schema/StdAstFormat.fbs` 取自仓颉编译器，联合成员使用全大写名字（`union AnyExpr { BINARY_EXPR: BinaryExpr, ... }`），两者按上游要求并不相同。

处理方式：保留成员的声明名。`types.Union.Option` 增加 `name` 字段，由 `src/parse.zig` 用 `EnumVal.name()` 填充，`src/generate.zig` 用它生成 union 的 tag 名：

```zig
pub const AnyExpr = union(enum(u8)) {
    NONE: void = 0,
    @"BINARY_EXPR": ASTFormat.BinaryExpr = 1,
    ...
};
```

与官方 flatc 的命名一致（`AnyExpr_BINARY_EXPR` ↔ `AnyExpr.BINARY_EXPR`），线格式只依赖成员序号，编码字节不变。上游的等值比较换成「同一联合内成员名互不相同」（`types.Union.duplicateOptionName`，重名返回 `error.InvalidUnion`）：重名会让生成的 Zig union 出现重复 tag，这是保留成员名之后唯一还需要检查的条件。

`src/generate.zig` 里上游遗留的 `const reflection = @import("reflection.zig").reflection;` 没有任何使用点，已删除——`parse` 与 `generate` 各自作为模块根时，同一个 `reflection.zig` 不能同时属于两个模块。

## 校验器（`src/flatbuffers.zig`、`src/parse.zig`）

上游 `decodeRoot` 只接受 `[]align(8) const u8`，长度用 `u32` 截断，字符串与向量长度按 `u32` 相加，`validateStruct` 是空实现，且校验没有深度与节点预算。本仓库把校验器补成可对任意 `[]const u8` 输入安全工作：

- `Ref.ptr` 改为 `[*]const u8`，`Ref.len` 改为 `usize`；`decodeRoot` / `validateRoot` / `parse.Parser` 接受 `[]const u8`（标量统一用 `std.mem.readInt` 读取，不需要对齐），长度超出 `u32` 上限返回 `error.BufferTooLarge`。
- 字符串与向量的长度运算改用 `usize` 并与 `ref.len` 比较；`element_size * vec_len` 做乘法溢出检查；校验路径使用不 panic 的 `tryAdd`，越界一律返回 `error.InvalidOffset`。
- `decodeString` 的偏移与长度同样按 `usize` 运算，越界时显式 panic 而不是返回越界切片。
- 实现 `validateStruct`：先确认整个结构体落在缓冲区内，再逐字段校验标量、定长数组与内嵌结构。
- 深度上限 `max_depth = 64`、节点预算 `nodes_per_kilobyte = 256`（每 KiB 输入允许的节点数），超限返回 `error.TooDeep` / `error.TooManyNodes`。

## `Builder` 的块清零（`src/flatbuffers.zig`）

上游的块来自 `alignedAlloc` 且不清零，`alignBackward` 留下的对齐空洞处于 `write()` 的输出区间内，会以未初始化堆内容进入序列化结果。现在块在分配时清零，结构体向量与结构体字段的临时缓冲在 `resize` 后清零（结构体内的 padding 不会被 `writeStruct` 写入）。

## 联合体扩展成员与开放枚举（`src/types.zig`、`src/parse.zig`、`src/generate.zig`、`src/flatbuffers.zig`）

仓颉编译器 `CjoFormat.fbs` 包含两类上游 `v0.4.0` 不支持的形态：

- 联合成员可以是 `string` 或内联 `struct`（`ConstValue` 含 `StringValue:string` 与 `CompositeValue:CompositeValueIndex`）。`types.Union.Option` 增加可选的 `kind` 与 `struct_ref` 字段（`null` 表示 table，兼容既有 zon）；`parse.zig` 按反射的 `base_type` 记录成员种类，`generate.zig` 生成对应的 `flatbuffers.String` 或结构体成员，`decodeUnionField` 按成员类型构造值，校验器按成员种类分派字符串、结构体与表校验。
- 联合向量（`[ConstValue]` 等）在 FlatBuffers 中编码为两个连续字段（标签向量与偏移向量）。`types.Vector.Element` 增加联合分支；`parse.zig` 合并两个字段并生成 `u32` 偏移向量访问器，校验器新增 `validateUnionVector` 逐元素按标签校验成员，表字段位计数把联合向量按两个字段位处理。

`CjoFormat.fbs` 通过 FlatBuffers 自定义属性 `(open)` 标记追加兼容的枚举（`DeclKind`、`TypeKind`、`ExprKind`、`PackageKind`）。`types.Enum` 增加可选的 `open` 字段：`parse.zig` 读取 `(open)` 属性，`generate.zig` 为非开放枚举保持原输出、为开放枚举追加 `_`，`validateEnumValue` 对开放枚举接受未登记取值。

## 测试

`zig build test` 覆盖上述改动，不需要 `flatc`：

- `tests/golden_test.zig`：`tests/golden.zon` 经 `generate.zig` 生成，与入库的 `tests/golden.zig` 逐字节比较（含联合成员命名）。
- `src/flatbuffers.zig`：`Builder` 的确定性与对齐空洞清零、未对齐输入、回绕的字符串长度、`element_size * vec_len` 回绕、超深嵌套、共享 DAG 放大。
- `src/types.zig`、`src/generate.zig`：重名成员检查与联合 tag 命名。
