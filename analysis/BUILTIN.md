# 内置类型、数据结构与编译标记支持设计

本文对照 `cangjie_compiler`、`cangjie_runtime/stdlib` 与仓颉开发指南，整理 cjc 提供给仓颉源码的内置类型、内置数据结构与编译标记，并给出 `analysis` 子包补齐这些能力的完整方案。

## 状态标记

本文是设计文档。§一至§四描述参考实现与当前实现事实；§五至§八描述目标状态，其中以【未实现】标记的条目不属于当前代码行为，不得作为现状引用。当前实现与目标状态的差异清单集中在 §5.12。

## 一、参考实现与支持边界

参考实现的权威位置：

| 内容 | 位置 |
| :--- | :--- |
| 类型种类枚举 | `cangjie_compiler/include/cangjie/AST/TypeKind.inc` |
| 类型类定义 | `cangjie_compiler/include/cangjie/AST/Types.h` |
| 内置声明与内置类型枚举 | `cangjie_compiler/include/cangjie/AST/Node.h` |
| 内置声明创建 | `cangjie_compiler/src/Sema/TypeCheckBuiltinExpr.cpp` |
| 内置类型取类型 | `cangjie_compiler/src/Sema/PreCheck.cpp` |
| 内置注解名称 | `cangjie_compiler/src/Parse/Parser.cpp` |
| 内置注解解析 | `cangjie_compiler/src/Parse/ParseAnnotations.cpp` |
| 内置注解语义检查 | `cangjie_compiler/src/Sema/FFI/CFFICheck.cpp`、`TypeCheckAnnotation.cpp`、`Test/TestManager.cpp` |
| VArray 类型规则 | `cangjie_compiler/src/Sema/TypeCheckType.cpp` |
| 标准库核心包 | `cangjie_runtime/stdlib/libs/std/core` |
| VArray、C 互操作说明 | `cangjie_docs/docs/dev-guide/source_zh_cn/basic_data_type/array.md`、`FFI/cangjie-c.md` |
| 条件编译说明 | `cangjie_docs/docs/dev-guide/source_zh_cn/compile_and_build/conditional_compilation.md` |
| 内置编译标记说明 | `cangjie_docs/docs/dev-guide/source_zh_cn/Macro/builtin_compilation_flags.md`、`reflect_and_annotation/anno.md` |

`analysis` 的定位是静态分析平台。源码里出现的普通 `std.core` 声明由源码构建或 `PackageIndexProvider` 预编译索引提供；cjc 在编译器中直接创建、无法从普通 `.cjo` 声明中完整取得的部分，由本文设计的**内置目录**提供。两层共同构成完整的标准库视图。

内置目录覆盖以下内容：

1. 编译器直接创建的内置类型：`RawArray`、`VArray`、`CPointer`、`CString`、`CFunc`。
2. 这些类型的构造器、成员、下标运算符与编译器内部函数。
3. 编译器直接依赖的核心声明：`Any`、`Object`、`CType`、`ToString`、`Option`、`Array`、`String`、`Range`、`Collection`、`Copyable`、`AnnotationKind` 等锚点。
4. 编译器识别并按特殊规则处理的内置注解。
5. 内置宏 `@sourcePackage`、`@sourceFile`、`@sourceLine`。

普通 `std.core` API（`String` 的全部方法、`Array` 的集合方法、数值类型的扩展方法等）仍由源码或预编译索引提供。内置目录只固定语言语义需要直接依赖的声明，避免在静态表里复制整份标准库。

### 1.1 内置能力的 feature 门控

`common.features` 的注册表为三个新增 feature 提供规范文本、影响部分与默认状态。`DatabaseConfig.features` 为 `null` 时使用默认总表 `common.features.default_set`，它只启用 `hw/rune_literal`；非 `null` 时外部总表完全替代默认总表。

| feature | 规范文本 | 影响部分 | 默认 | 行为 |
| :--- | :--- | :--- | :--- | :--- |
| `opencj_global_embed_api` | `opencj/global_embed_api` | sema | 关闭 | 打开后 `RawArray` 等内建嵌入 API 在任意包可见；关闭时只在 `std.core` 包内按名称可见 |
| `cjmp_java_1_0` | `cjmp/java:1.0` | parser、sema | 关闭 | 打开后 `@Java`、`@JavaMirror`、`@JavaImpl`、`@JavaHasDefault` 按内置注解解析与分类；关闭时按声明位置宏调用处理 |
| `cjmp_objc_1_0` | `cjmp/objc:1.0` | parser、sema | 关闭 | 打开后 `@ObjC`、`@ObjCMirror`、`@ObjCImpl`、`@ObjCInit`、`@ObjCOptional` 按内置注解解析与分类；关闭时按声明位置宏调用处理 |

三个 feature 都是普通 feature，没有 `requires` 与 `incompatible` 约束；`opencj/global_embed_api` 不带版本，外部写出 `opencj/global_embed_api:1.0` 按版本不匹配报告，`cjmp/java`、`cjmp/objc` 省略版本同样报告版本不匹配。

`opencj/global_embed_api` 不改变内置注解识别；`cjmp/java:1.0` 与 `cjmp/objc:1.0` 不改变 `RawArray` 可见性。`@ForeignName`、`@ForeignGetterName`、`@ForeignSetterName` 与其余内置注解不受这三个 feature 影响。

## 二、类型与数据结构清单

### 2.1 类型种类全表

`TypeKind.inc` 列出的类型种类：

| 类型种类 | 源码名称 | 归类 | 说明 |
| :--- | :--- | :--- | :--- |
| `TYPE_INVALID` | `Invalid` | 内部 | 错误占位类型 |
| `TYPE_UNIT` | `Unit` | 基础类型 | 唯一值 `()` |
| `TYPE_INT8`、`TYPE_INT16`、`TYPE_INT32`、`TYPE_INT64` | `Int8` 至 `Int64` | 基础类型 | 有符号整数 |
| `TYPE_INT_NATIVE` | `IntNative` | 基础类型 | 目标平台指针位宽有符号整数 |
| `TYPE_IDEAL_INT` | `Int` | 内部 | 无后缀整数字面量的中间类型，不进入公开签名 |
| `TYPE_UINT8`、`TYPE_UINT16`、`TYPE_UINT32`、`TYPE_UINT64` | `UInt8` 至 `UInt64` | 基础类型 | 无符号整数 |
| `TYPE_UINT_NATIVE` | `UIntNative` | 基础类型 | 目标平台指针位宽无符号整数 |
| `TYPE_FLOAT16`、`TYPE_FLOAT32`、`TYPE_FLOAT64` | `Float16` 至 `Float64` | 基础类型 | 浮点数 |
| `TYPE_IDEAL_FLOAT` | `Float` | 内部 | 无后缀浮点字面量的中间类型，不进入公开签名 |
| `TYPE_RUNE` | `Rune` | 基础类型 | 单个 Unicode 码点 |
| `TYPE_NOTHING` | `Nothing` | 基础类型 | 底类型 |
| `TYPE_BOOLEAN` | `Bool` | 基础类型 | 布尔值 |
| `TYPE_TUPLE` | `Tuple` | 复合类型 | 元组 |
| `TYPE_ENUM` | `Enum` | 名义类型 | 枚举 |
| `TYPE_FUNC` | `Function` | 复合类型 | 函数类型，含 `CFunc` 标记 |
| `TYPE_STRUCT` | `Struct` | 名义类型 | 结构体 |
| `TYPE_ARRAY` | `RawArray` | 内置类型 | 连续内存原始数组 |
| `TYPE_VARRAY` | `VArray` | 内置类型 | 固定长度值数组 |
| `TYPE_POINTER` | `CPointer` | 内置类型 | C 指针 |
| `TYPE_CSTRING` | `CString` | 内置类型 | C 字符串 |
| `TYPE_CLASS` | `Class` | 名义类型 | 类 |
| `TYPE_INTERFACE` | `Interface` | 名义类型 | 接口 |
| `TYPE` | `TypeAlias` | 别名 | 类型别名 |
| `TYPE_GENERICS` | `Generic` | 泛型 | 泛型形参 |

只在语义分析阶段出现、不能由用户书写的类型种类：

| 类型种类 | 名称 | 说明 |
| :--- | :--- | :--- |
| `TYPE_ANY` | `Any` | 临时顶层类型，语义分析后替换为真实 `Any` 接口 |
| `TYPE_INTERSECTION` | 交集类型 | 泛型上界与约束求解中间结果 |
| `TYPE_UNION` | 联合类型 | 约束求解中间结果 |
| `TYPE_QUEST` | `Quest` | 待求解占位类型 |
| `TYPE_INITIAL` | 初始类型 | 指针初始化哨兵 |

`ClassThisTy` 复用 `TYPE_CLASS`，源码名称固定为 `This`。

### 2.2 编译器直接创建的内置类型

`Node.h` 的 `BuiltInType` 只有五项，`TypeCheckBuiltinExpr.cpp` 在核心包的第一个文件中创建对应声明：

| `BuiltInType` | 名称 | 类型参数 | 类型载荷 | 约束 |
| :--- | :--- | :--- | :--- | :--- |
| `ARRAY` | `RawArray` | `T` | `raw_array(T)` | 无 |
| `VARRAY` | `VArray` | `T` | `varray(T, N)` | 元素类型不得直接或间接包含引用类型、枚举、普通 Lambda、未实例化泛型；长度 `$N` 记录在类型载荷中 |
| `POINTER` | `CPointer` | `T` | `cpointer(T)` | `T <: CType` |
| `CSTRING` | `CString` | 无 | `cstring` | 无 |
| `CFUNC` | `CFunc` | 一个函数类型 | `func(..., is_cfunc = true)` | 形参与返回类型满足 `CType`；形参不能为 `Unit`，不能是局部类型；返回类型不得为 `VArray` |

`RawArray` 在参考实现中不带 `public` 属性，普通用户包不能按名称引用；它出现在 `std.core` 源码与编译器生成的代码里。分析平台按 `opencj/global_embed_api` 门控其名称可见性：默认只在 `std.core` 包内可见，启用后任意包可见，见 1.1 与 5.2。`VArray` 是词法关键字，按专用语法解析。`CString`、`CPointer`、`CFunc` 是普通标识符，能被用户声明遮蔽。

### 2.3 内置数据结构的构造器与成员

#### RawArray

`RawArray<T>` 由编译器直接创建声明，没有出现在 `std.core` 的源码声明中。构造形式按下列规则建模：

| 调用形式 | 参数规则 | 结果 |
| :--- | :--- | :--- |
| `RawArray<T>()` | 无参数 | 空原始数组 |
| `RawArray<T>(size, repeat: value)` | `size: Int64`；命名参数 `repeat` 的类型为 `T` 或 `(Int64) -> T` | 长度为 `size`，元素为重复值或按索引生成 |
| `RawArray<T>(size, valueOrInitFn)` | 第二个位置实参为 `T` 或 `(Int64) -> T`；分析平台为 `std.core` 源码兼容保留，部分 cjc 二进制要求使用 `repeat:` | 长度为 `size`，元素为重复值或按索引生成 |
| `RawArray<T>(elements)` | `elements: Collection<T>` | 由集合元素构造 |

分析平台按下列规则建模 `RawArray` 的下标与长度；对应的编译器内部函数只在 `std.core` 包内可见，`opencj/global_embed_api` 只放宽 `RawArray` 名称本身，不放宽这些包内内部函数：

| 能力 | 形式 | 说明 |
| :--- | :--- | :--- |
| 读取 | `raw[i]` | 下标类型 `Int64`，结果类型 `T` |
| 写入 | `raw[i] = value` | 下标类型 `Int64`，值类型 `T` |
| 长度 | `arraySize(raw)` | 编译器内部函数，`Int64` |
| 读取（不检查） | `arrayGetUnchecked(raw, i)` | 编译器内部函数 |
| 写入（不检查） | `arraySetUnchecked(raw, i, value)` | 编译器内部函数 |
| 复制 | `intrinsicBuiltInCopyTo(src, dst, ...)` | 编译器内部函数 |
| 克隆 | `arrayClone(raw)` | 编译器内部函数 |
| 取原始指针 | `acquireRawData(raw)` | 要求 `T <: CType` |
| 释放原始指针 | `releaseRawData(raw, ptr)` | 要求 `T <: CType` |

`RawArray` 本身不提供 `size` 属性，`std.core` 的 `Array` 通过 `arraySize(this.rawptr)` 取得长度。扩展通过 `extend<T> RawArray<T>` 声明，扩展目标归类为 `builtin.raw_array`。`arraySize`、`arrayGet`、`arraySet`、`arrayClone` 等内部函数没有 `public` 修饰，普通包不能调用；分析平台为 `RawArray` 显式提供下标规则，便于分析 `std.core` 源码与编译器生成的代码。

#### VArray

`VArray<T, $N>` 由词法关键字与专用类型语法构成，构造器来自 `TypeCheckBuiltinExpr.cpp` 与 `array.md`：

| 调用形式 | 参数规则 | 结果 |
| :--- | :--- | :--- |
| `VArray<T, $N>(initElement)` | 唯一位置参数 `(Int64) -> T`，也允许尾随闭包 | 按索引生成元素 |
| `VArray<T, $N>(repeat: value)` | 唯一命名参数 `repeat`，类型 `T` | 元素全部为 `value` |
| 数组字面量 `[e1, e2, ...]` | 期望类型为 `VArray<T, $N>` 时元素个数必须等于 `N` | 值数组 |

成员与运算符：

| 成员 | 类型 | 说明 |
| :--- | :--- | :--- |
| `size` | `Int64` | 固定长度 |
| `a[i]` | `T` | 下标必须为 `Int64` |
| `a[i] = value` | `Unit` | 值类型为 `T` |

元素限制按 `CheckVArrayWithRefType` 递归检查：`Struct` 类型检查全部实例成员变量，`Tuple` 逐元素检查；直接命中 `class`、`enum`、`Array`、`RawArray`、普通 `func`、未实例化泛型时报告错误；`CPointer<T>` 与 `CString` 始终允许。`CFunc` 允许。

#### CPointer

`CPointer<T>` 由编译器直接创建声明，构造器由 `ChkPointerCall` 与 `DesugarPointerCall` 处理：

| 调用形式 | 参数规则 | 结果 |
| :--- | :--- | :--- |
| `CPointer<T>()` | 无参数 | 空指针 |
| `CPointer<T>(ptr)` | `ptr: CPointer<U>`，`U <: CType` | 指针类型转换 |
| `CPointer<T>(f)` | `f: CFunc<...>` | C 函数指针转为指针 |

成员来自 `cangjie_runtime/stdlib/libs/std/core/c_pointer_resource.cj` 的 `extend<T> CPointer<T>`：

| 成员 | 签名 | unsafe |
| :--- | :--- | :--- |
| `isNull` | `(): Bool` | 否 |
| `isNotNull` | `(): Bool` | 否 |
| `toUIntNative` | `(): UIntNative` | 否 |
| `read` | `(): T` | 是 |
| `read` | `(Int64): T` | 是 |
| `write` | `(T): Unit` | 是 |
| `write` | `(Int64, T): Unit` | 是 |
| `+` | `(Int64): CPointer<T>` | 是 |
| `-` | `(Int64): CPointer<T>` | 是 |
| `asResource` | `(): CPointerResource<T>` | 否 |

`CPointer<T>` 满足 `CType`。扩展目标归类为 `builtin.cpointer`。

#### CString

`CString` 由编译器直接创建声明，构造器只有一个：

| 调用形式 | 参数规则 | 结果 |
| :--- | :--- | :--- |
| `CString(cString)` | `cString: CPointer<UInt8>` | C 字符串 |

成员来自 `cangjie_runtime/stdlib/libs/std/core/c_string_resource.cj` 的 `extend CString <: ToString`：

| 成员 | 签名 |
| :--- | :--- |
| `getChars` | `(): CPointer<UInt8>` |
| `isNull` | `(): Bool` |
| `size` | `(): Int64` |
| `isEmpty` | `(): Bool` |
| `isNotEmpty` | `(): Bool` |
| `startsWith` | `(CString): Bool` |
| `endsWith` | `(CString): Bool` |
| `equals` | `(CString): Bool` |
| `equalsLower` | `(CString): Bool` |
| `subCString` | `(UIntNative): CString` |
| `subCString` | `(UIntNative, UIntNative): CString` |
| `compare` | `(CString): Int32` |
| `toString` | `(): String` |
| `asResource` | `(): CStringResource` |

`CString` 满足 `CType`。扩展目标通过基础类型扩展索引归类为 `prim.cstring`。

#### CFunc

`CFunc<(P1, ..., Pn) -> R>` 由编译器直接创建声明。构造与调用规则：

| 形式 | 规则 |
| :--- | :--- |
| `CFunc<(P1, ..., Pn) -> R>(ptr)` | 唯一参数为 `CPointer<U>`，`U <: CType` |
| `@C func` 声明的函数 | 函数类型为 `CFunc<(P1, ..., Pn) -> R>` |
| `@C` 修饰的 `foreign func` | 函数类型为 `CFunc<(P1, ..., Pn) -> R>` |
| 期望类型为 `CFunc<F>` 的 Lambda | Lambda 不能捕获变量，形参与返回类型满足 `CType`；形参不能为 `Unit`，不能是局部类型 |
| `f(args)` | 调用处必须位于 `unsafe` 上下文 |

`CFunc` 的形参类型与返回类型必须满足 `CType`；形参不能为 `Unit`，不能是局部类型；返回类型可以为 `Unit`，不能是 `VArray`；形参不能使用命名参数与默认值；`foreign` 变长参数只允许出现在最后一个形参。`CFunc` 满足 `CType`。扩展目标归类为 `builtin.cfunc`。

#### Array、String、Option、Range

这四个类型是 `std.core` 的普通名义类型，编译器对它们有语法层面的专门处理：

| 类型 | 编译器专门处理 | 普通 API 来源 |
| :--- | :--- | :--- |
| `Array<T>` | 数组字面量、`for-in` 迭代 | `std.core/array.cj`、`array_common.cj` |
| `String` | 字符串字面量、插值 | `std.core/string.cj`、`string_common.cj` |
| `Option<T>` | `?T` 语法糖、`?.`、`??`、`if-let`、`while-let`、自动装箱 | `std.core/option.cj` |
| `Range<T>` | `a..b`、`a..=b`、`a..b:step` | `std.core/range.cj` |

`Array` 的关键构造器：

| 构造器 | 说明 |
| :--- | :--- |
| `init()` | 空数组 |
| `init(size: Int64, repeat!: T)` | 指定长度与重复值 |
| `init(size: Int64, initElement: (Int64) -> T)` | 指定长度与初始化函数 |
| `init(elements: Collection<T>)` | 由集合构造，`std.core` 内部使用 |
| `init(data: RawArray<T>, start: Int64, len: Int64)` | 由原始数组片段构造，`std.core` 内部使用 |

`Array` 的关键成员：

`size`、`first`、`last`、`slice`、`get`、`[]`（整数索引、`Range<Int64>`、带 `value!` 的写入）、`fill`、`reverse`、`clone`、`copyTo`、`concat`、`swap`、`splitAt`、`repeat`、`map`、`step`、`take`、`skip`、`filter`、`flatMap`、`filterMap`、`intersperse`、`forEach`、`all`、`any`、`none`、`fold`、`reduce`、`zip`、`enumerate`、`flatten`、`iterator`、`isEmpty`、`toArray`、`toString`、`contains`、`indexOf`、`lastIndexOf`、`trimStart`、`trimEnd`、`removePrefix`、`removeSuffix`。

`String` 的关键成员：

`size`、`isEmpty`、`isAscii`、`isAsciiBlank`、`clone`、`hashCode`、`fromUtf8`、`rawData`、`fromUtf8Unchecked`、`indexOf`、`lastIndexOf`、`count`、`split`、`lazySplit`、`replace`、`toAsciiLower`、`toAsciiUpper`、`toAsciiTitle`、`trimAscii`、`trimAsciiStart`、`trimAsciiEnd`、`trimStart`、`trimEnd`、`removePrefix`、`removeSuffix`、`contains`、`startsWith`、`endsWith`、`padStart`、`padEnd`、`get`、`toRuneArray`、`toArray`、`iterator`、`runes`、`lines`、`operator func [](Int64): Byte`、`operator func [](Range<Int64>): String`。

`Option<T>` 的枚举构造器为 `Some(T)` 与 `None`，成员包括 `getOrThrow`、`getOrDefault`、`isNone`、`isSome`、`map`、`filter`、`flatMap` 等。

`Range<T>` 的实例字段为 `start`、`end`、`step`、`hasStart`、`hasEnd`、`isClosed`，构造器为 `init(start, end, step, hasStart, hasEnd, isClosed)`，成员包括 `iterator`、`isEmpty`。

数组、字符串、区间与可选值的完整 API 由 `std.core` 源码或预编译索引提供。内置目录只提供编译器直接生成的构造器锚点与语法处理所需的少量成员。

### 2.4 编译器直接依赖的核心声明

`Sema` 各阶段通过 `importManager.GetCoreDecl` 或 `GetImportedDecl` 按名称查找以下 `std.core` 声明，典型位置包括 `TypeCheckBuiltinExpr.cpp`、`TypeCheckAnnotation.cpp`、`TypeCheckExpr/SpawnExpr.cpp`、`TypeCheckExpr/RangeExpr.cpp` 与 `TypeCheckExpr/LoopExprs.cpp`：

| 名称 | 种类 | 用途 |
| :--- | :--- | :--- |
| `Any` | 接口 | 顶层父接口 |
| `Object` | 类 | 所有类的根父类 |
| `CType` | 接口 | C 互操作类型约束 |
| `Copyable` | 接口 | 值复制类型标记；目标标准库提供时绑定，未提供时保留空句柄 |
| `ToString` | 接口 | 字符串转换 |
| `Equatable`、`Comparable`、`Countable` | 接口 | 比较与计数约束 |
| `Iterable`、`Collection` | 接口 | 迭代与集合 |
| `Iterator` | 抽象类 | `public abstract class Iterator<T> <: Iterable<T>` |
| `Resource` | 接口 | `try-with-resources` |
| `Exception`、`Error` | 类 | 异常基类 |
| `ThreadContext` | 接口 | `spawn` 上下文 |
| `Future` | 类 | `spawn` 结果 |
| `Array` | 结构体 | 数组字面量与下标 |
| `String` | 结构体 | 字符串字面量与插值 |
| `Option` | 枚举 | 可选值语法糖 |
| `Range` | 结构体 | 区间字面量 |
| `AnnotationKind` | 枚举 | `@Annotation` 的 `target` 参数 |
| `Lock` | 接口（`std.sync`） | `synchronized` |
| `Tokens` | 类（`std.ast`） | 宏 API |

`std.core` 的公开类型按用途归类如下：

| 类别 | 类型 |
| :--- | :--- |
| 顶层接口 | `Any`、`CType`、`ToString`、`Equal`、`NotEqual`、`Equatable`、`Less`、`Greater`、`LessOrEqual`、`GreaterOrEqual`、`Comparable`、`Countable`、`Hashable`、`Hasher`、`Iterable`、`Collection`、`Resource`、`ThreadContext` |
| 容器与字符串 | `Array`、`String`、`StringBuilder`、`Range`、`Box`、`Option` |
| C 互操作辅助 | `CPointerHandle`、`CPointerResource`、`CStringResource`、`LibC` |
| 迭代器实现 | `ArrayIterator`、`RangeIterator` |
| 并发与时序 | `Future`、`Thread`、`ThreadLocal`、`ThreadSnapshot`、`Duration`、`ThreadState`、`Endian`、`Ordering` |
| 注解 | `AnnotationKind` |
| 调试与哈希 | `StackTraceElement`、`DefaultHasher` |
| 异常与错误 | `Exception`、`Error`、`ArithmeticException`、`IllegalArgumentException`、`IllegalFormatException`、`IllegalMemoryException`、`IllegalStateException`、`IncompatiblePackageException`、`IndexOutOfBoundsException`、`NegativeArraySizeException`、`NoneValueException`、`OutOfMemoryError`、`OverflowException`、`SpawnException`、`StackOverflowError`、`TimeoutException`、`UnsupportedException`、`ExclusiveScopeException` |

这些类型由 `std.core` 源码或预编译索引提供。`Copyable` 在目标标准库没有公开声明时按可选锚点处理。编译器直接依赖的锚点由 `std.core` 引导包或源码提供；内置目录固定五个内置类型的构造器，`RawArray`、`VArray`、`CFunc` 另含内部成员。

`cangjie_runtime/stdlib/libs/std/core/type_alias.cj` 还提供三个公开别名：

| 别名 | 目标 |
| :--- | :--- |
| `Byte` | `UInt8` |
| `Int` | `Int64` |
| `UInt` | `UInt64` |

### 2.5 内置函数与 @Intrinsic

`@Intrinsic` 是通用声明标记。编译器允许特定包中的函数只写声明、不写函数体，并在调用处按普通泛型函数检查类型。允许的包集合来自 `src/Sema/Collector.cpp`：

`std.core`、`std.sync`、`std.math`、`std.overflow`、`std.runtime`、`std.net`、`std.reflect`、`std.unittest.mock.internal`、`stdx.effect`、`std.interop`、`ohos.ark_interop`。`@Intrinsic` 只能修饰允许包中的顶层函数。`getTypeForTypeParameter` 与 `isSubtypeTypes` 是 headless 内部函数，不受包限制。

`std.core` 中与内置数据结构直接相关的内部函数：

| 函数 | 签名 |
| :--- | :--- |
| `acquireRawData` | `<T>(RawArray<T>): CPointer<T> where T <: CType` |
| `releaseRawData` | `<T>(RawArray<T>, CPointer<T>): Unit where T <: CType` |
| `intrinsicBuiltInCopyTo` | `<T>(RawArray<T>, RawArray<T>, Int64, Int64, Int64): Unit` |
| `arrayGet` | `<T>(RawArray<T>, Int64): T` |
| `arraySet` | `<T>(RawArray<T>, Int64, T): Unit` |
| `arrayGetUnchecked` | `<T>(RawArray<T>, Int64): T` |
| `arraySetUnchecked` | `<T>(RawArray<T>, Int64, T): Unit` |
| `arraySize` | `<T>(RawArray<T>): Int64` |
| `arrayClone` | `<T>(RawArray<T>): RawArray<T>` |
| `getPointerAddress` | `<T>(CPointer<T>): UIntNative where T <: CType` |
| `readPointer` | `<T>(CPointer<T>, Int64): T where T <: CType` |
| `writePointer` | `<T>(CPointer<T>, Int64, T): Unit where T <: CType` |
| `addPointer` | `<T>(CPointer<T>, Int64): CPointer<T> where T <: CType` |
| `convertCStr2Ptr` | `(CString): CPointer<UInt8>` |
| `sizeOfType` | `<T>(): UIntNative where T <: CType` |
| `alignOfType` | `<T>(): UIntNative where T <: CType` |
| `zeroValue` | `<T>(): T`，`unsafe` |
| `intrinsicRefEq` | `(Object, Object): Bool` |
| `intrinsicRefEqRawArray` | `<T>(RawArray<T>, RawArray<T>): Bool` |

除 `zeroValue` 为 `public unsafe` 外，上表中的 `array*`、指针、字符串转换与 `sizeOfType`、`alignOfType` 都是包内声明，普通包不能调用。分析平台在检查 `std.core` 源码时按包内可见规则绑定这些函数；`std.core` 包与启用 `opencj/global_embed_api` 的包只使用 `RawArray` 下标与 `zeroValue` 等公开入口。

`std.core/comparable.cj` 还为每个数值类型提供六个比较内部函数，例如 `Int64Less`、`Int64Greater`、`Int64LessOrEqual`、`Int64GreaterOrEqual`、`Int64Equal`、`Int64NotEqual`。

`std.sync`、`std.overflow`、`std.math`、`std.runtime`、`std.reflect` 的内部函数遵循同一条 `@Intrinsic` 规则，由各自源码或预编译索引提供。

## 三、编译标记清单

内置注解名称表位于 `src/Parse/Parser.cpp` 的 `NAME_TO_ANNO_KIND`。`@ConstSafe` 只在 `std` 模块中识别，其余内置注解在所有模块中识别。分析平台把名称表扩展为 `common.annotation.name_specs`，每项带 `kind` 与可选 `required_feature`：Java/ObjC 互操作组需要对应 `cjmp/*:1.0` feature、cjcj 方言组需要 `cjcj/cffi:1.0` 才按内置注解处理，其余注解（含 `@Foreign*Name` 组）无条件生效。自定义注解以 `@Annotation` 修饰的类表示，调用形式为 `@Name[args]`；`@!Name[args]` 表示编译期可见的自定义注解。

| 编译标记 | 可修饰位置 | 参数 | 语义 |
| :--- | :--- | :--- | :--- |
| `@When[cond]` | `import`、除 `package` 外的全部声明、局部声明、函数或构造器形参 | 条件表达式 | 条件编译过滤 |
| `@C` | 顶层非泛型函数、`struct` | 无；`cjcj/cffi:1.0` 下 `struct` 可带 `align: N`、`packed[: N]` | 标记 C ABI；函数获得 `CFunc` 类型，调用处需要 `unsafe`；结构体满足 `CType` |
| `@CallingConv[CDECL]` | `foreign` 块、`foreign` 函数、顶层 `@C` 函数 | 一个调用约定标识符 | 指定 C 调用约定，当前只支持 `CDECL`；同时把函数标记为 C ABI |
| `@FastNative` | 顶层 `foreign` 函数；`cjcj/cffi:1.0` 下也允许带 `@NoHeapAlloc` 的顶层函数 | 无 | 标记 C 快速调用优化 |
| `@Intrinsic` | 允许包中的顶层函数 | 无 | 声明由编译器实现，函数体可省略 |
| `@Frozen` | 除局部函数外的函数、成员属性 | 无 | 承诺签名与实现不再变化 |
| `@OverflowThrowing` | 函数、Lambda | 可带 `[strategy-identifier]` | 整数溢出时抛出异常 |
| `@OverflowWrapping` | 函数、Lambda | 可带 `[strategy-identifier]` | 整数溢出时截断高位 |
| `@OverflowSaturating` | 函数、Lambda | 可带 `[strategy-identifier]` | 整数溢出时取极值 |
| `@Deprecated[message, since, strict]` | 除 `import`、`main` 与形参外的声明；形参位置当前不限限定（与 `Annotations.zig` 的 `.param` 目标一致） | 字符串与布尔字面量 | 仅做位置与实参个数检查；引用处诊断尚未实现 |
| `@Attribute[attr, ...]` | 声明 | 标识符或字符串 | 为声明附加属性，供 `std.ast` 的 `getAttrs`、`hasAttr` 读取 |
| `@Annotation[target: [AnnotationKind...]]` | 类 | 可选命名参数 `target` | 定义自定义注解类；非 `public` 类产生警告，不能是 `abstract`、`open`、`sealed`，必须提供至少一个 `const init`；省略 `target` 表示允许全部位置 |
| `@EnsurePreparedToMock` | Lambda | 无 | 测试与 mock 模式下为静态与顶层声明生成 mock 准备代码 |
| `@ConstSafe` | `std` 模块中的声明 | 无 | 关闭常量求值检查 |
| `@NonProduct` | `features` 指令 | 无 | 标记特性声明不属于产品特性 |
| `@Java`、`@JavaMirror`、`@JavaImpl`、`@JavaHasDefault` | Java 互操作声明 | 视具体标记 | CJMP Java 互操作；需启用 `cjmp/java:1.0`，否则按声明位置宏调用处理 |
| `@ObjC`、`@ObjCMirror`、`@ObjCImpl`、`@ObjCInit`、`@ObjCOptional` | Objective-C 互操作声明 | 视具体标记 | CJMP Objective-C 互操作；需启用 `cjmp/objc:1.0`，否则按声明位置宏调用处理 |
| `@ForeignName`、`@ForeignGetterName`、`@ForeignSetterName` | 互操作声明 | 字符串 | 指定 C 侧名称；不受 feature 影响 |
| `@NoHeapAlloc`、`@NoWriteBarrier`、`@NoWriteBarrierRec`、`@NoStackGrow`、`@SystemStack` | 任意声明 | 无 | cjcj 方言标记；需启用 `cjcj/cffi:1.0`，否则按自定义注解或宏处理；本平台暂不校验修饰对象 |

`@Test`、`@TestCase`、`@Expect`、`@Derive` 等名称来自 `std.unittest` 与 `std.deriving` 的自定义注解或宏，不在编译器内置注解表中；它们按普通宏与自定义注解解析。

内置宏：

| 宏 | 位置 | 展开结果 |
| :--- | :--- | :--- |
| `@sourcePackage()` | 任意表达式位置 | 当前包全名的 `String` 字面量 |
| `@sourceFile()` | 任意表达式位置 | 当前文件路径的 `String` 字面量 |
| `@sourceLine()` | 任意表达式位置 | 当前源码行号的 `Int64` 字面量 |

### 3.1 @When 条件变量

| 条件变量 | 支持的操作符 | 取值 |
| :--- | :--- | :--- |
| `os` | `==`、`!=` | `Windows`、`Linux`、`macOS`、`iOS` |
| `arch` | `==`、`!=` | `x86_64`、`aarch64`、`arm` |
| `env` | `==`、`!=` | `ohos`、`gnu`、`simulator`、`android`、空字符串 |
| `backend` | `==`、`!=` | `cjnative` |
| `cjc_version` | `==`、`!=`、`>`、`<`、`>=`、`<=` | `x.y.z` 形式，版本段补位比较 |
| `debug` | `!` | 布尔值，对应 `-g` 编译选项 |
| `test` | `!` | 布尔值，对应 `--test` 编译选项 |
| 自定义键 | `==`、`!=` | 通过 `--cfg` 或 `cfg.toml` 提供的字符串值 |

条件表达式支持 `!`、`&&`、`||` 与括号组合。`@When` 不允许嵌套；宏展开产物中的 `@When` 产生错误并保留声明。`main` 只允许 `@When`、`@Overflow*` 与 `@C`。

## 四、本项目现状

`analysis` 已有以下基础：

| 能力 | 现状 |
| :--- | :--- |
| 类型载荷 | `TypeInterner.TypeData` 已包含 `prim`、`cpointer`、`raw_array`、`varray`、`func(is_cfunc)`、`tuple`、`nominal`、`type_param`、`class_this`、`ideal_int`、`ideal_float`、`quest`、`err` |
| 基础类型 | `PrimKind` 覆盖 `Int8` 至 `UIntNative`、`Float16` 至 `Float64`、`Rune`、`Bool`、`Unit`、`Nothing`、`CString` |
| 类型解析 | `resolvePathTypeSingleLayer` 识别基础类型关键字、`CPointer`、`RawArray`、`CFunc`、`This`；`resolveHirTypeInEnv` 识别 `VArray` 语法与路径类型 |
| 类型参数校验 | `RawArray`、`CPointer`、`CFunc` 有参数个数与基本形态检查；`VArray` 有长度合法性检查 |
| 内置扩展 | `BuiltinExtendTarget` 已区分 `cpointer`、`varray`、`raw_array`、`cfunc`；`VisibleExtendIndex` 支持按内置目标收集扩展成员 |
| 下标 | `checkIndexExpr` 已支持元组、`VArray`、`RawArray`、`CPointer`、`Array`、`String` |
| 分配与赋值 | `checkAssignableLValue` 已允许 `RawArray`、`CPointer`、`VArray`、`Array` 的下标赋值 |
| 内置成员 | `lookupMemberType` 对 `VArray.size` 与部分 `CPointer` 成员有直接分支 |
| 引导核心包 | `PreloadIndex.bootstrapBuiltinCore` 注册了 `Any`、`Object`、`CType`、`String`、`Array`、`Option`、`Range`、异常、`Future` 等名义类型，以及 `Array` 的 `size` 与一个构造器、`String` 的 `size`、类型别名、`println` 与 `print` |
| 内置宏 | `@sourcePackage`、`@sourceFile`、`@sourceLine` 已实现 |
| 条件编译 | `@When` 已实现 |
| 注解名称 | `common.annotation.names` 与参考编译器的内置注解名称表一致 |

具体缺口：

1. `RawArray` 没有构造器模型。`RawArray<Int64>()` 在 `checkCallExpr` 中报告“未定义的标识符”，`analysis/src/root.zig` 的测试“RawArray 构造调用没有构造器模型”记录了这一限制。
2. `RawArray` 没有 `arraySize` 等内部函数，`ra.size` 报告“该类型不存在指定成员”。
3. `VArray` 构造器只接受部分形式，命名参数同时接受 `repeat` 与 `item`；参考编译器只接受 `repeat`，零参数与多参数都报告错误。
4. `VArray` 没有元素类型限制检查，`VArray<String, $3>` 与包含引用成员的 `struct` 不会被拒绝。
5. `CPointer<T>` 没有 `T <: CType` 校验；`CPointer<String>` 会被接受。
6. `CPointer` 成员只有 `isNull`、`isNotNull`、`read`、`write` 的少量形式，缺少 `toUIntNative`、`read(Int64)`、`write(Int64, T)`、`+`、`-`、`asResource`。
7. `CString` 只有构造调用，没有成员；`CString.size()`、`isEmpty()`、`startsWith()` 等全部缺失。
8. `CFunc` 没有形参与返回类型的 `CType` 校验，没有 `VArray` 返回限制，没有 Lambda 到 `CFunc` 的期望类型处理，没有调用处的 `unsafe` 校验。
9. `Array` 只有 `size` 与 `(size, repeat!)` 构造器；`Array()`、`Array(size, initElement)`、`first`、`last`、`get`、`fill`、`reverse`、`slice` 等缺失。
10. `String` 只有 `size`；`isEmpty`、`[]` 之外的成员缺失。
11. `Option` 只有 `Some` 与 `None`；`getOrThrow`、`isSome`、`isNone`、`map` 等缺失。
12. `Range` 没有字段与成员，区间表达式的结果只能作为整体使用。
13. `AnnotationKind` 没有引导声明，自定义注解无法检查 `target` 参数。
14. 内置类型名称没有对应的 `DefId` 符号。`symbolAt`、`references`、`completionsAt`、`hover` 无法把 `RawArray`、`CPointer`、`CString`、`CFunc` 当作可跳转、可补全的符号。
15. 内置成员没有进入统一重载决议。用户通过 `extend<T> CPointer<T>` 声明的同名成员与直接分支的成员不参与同一套可见性、重载与二义性检查。
16. 注解只对 `@When` 求值。其余内置注解只作为路径保存在 HIR 中，没有位置、参数、重复与语义检查；`@Deprecated` 不产生使用警告；`@Overflow*` 策略没有记录，常量折叠无法按策略判定；`@C` 的结构体约束没有检查；`@Annotation` 没有检查。
17. 没有 `unsafe` 上下文状态。`foreign` 函数、`@C` 函数、`CFunc` 调用、`unsafe func` 调用、`CPointer.read` 等都不检查调用位置。
18. 没有 `@C struct` 约束检查。`@C` 只写入 `NominalHeader.is_c_type`，未检查泛型参数、父接口、成员类型、枚举载荷与闭包捕获。
19. 没有 `inout` 的完整约束检查。已有 `inoutArgType` 与部分实参转换，未检查 `CType`、`CString` 禁止、可变左值、类成员来源与零尺寸类型。
20. 内置目录不存在。`bootstrapBuiltinCore` 的声明在源码版 `std.core` 接入时整体销毁，无法为内置类型提供稳定 `DefId`。
21. `CString` 通过 `PrimKind.fromKeyword` 直接绑定为 `.prim.cstring`，类型位置与表达式位置都绕过普通名称查找，用户声明无法遮蔽。
22. `isCType` 使用 `PrimKind.isNumeric()`，把 `Float16` 当成 `CType`；参考实现不把 `Float16` 包含在 `CType` 中。
23. `@When` 在宏展开产物中的诊断是警告，参考实现产生错误。
24. `main` 没有限制可用注解集合，参考实现只允许 `@When`、`@Overflow*` 与 `@C`。
25. `CPointer` 没有内建下标；项目当前在 `checkIndexExpr` 中接受 `p[i]`，参考编译器要求实现 `operator func []`。`RawArray` 的下标规则作为分析平台的显式建模保留。

## 五、目标架构

### 5.1 分层

```mermaid
flowchart TB
    A["源码与预编译索引<br/>std.core API"] --> D["PackageState<br/>普通包"]
    B["内置目录<br/>BuiltInCatalog"] --> D
    B --> E["TypeInterner<br/>规范化类型"]
    D --> F["resolve<br/>名称绑定与类型消解"]
    E --> F
    B --> G["typeck<br/>构造器、成员、下标、约束"]
    F --> G
    H["编译标记描述表<br/>BuiltInAnnotations"] --> F
    H --> G
    G --> I["视图层<br/>symbolAt / hover / completion / docs"]
```

内置目录是一个独立的、不可变的合成包状态，拥有一套固定 `DefId`。它提供编译器直接创建的五个内置类型声明；`RawArray`、`VArray`、`CFunc` 另含内部成员，`CPointer` 与 `CString` 的方法成员由 `std.core` 引导包或源码提供。构造器的登记与判定不在内置目录中，见 §5.5。源码版 `std.core` 与预编译索引提供普通 API，二者通过同一套 `PackageState` 与重载决议合并。

### 5.2 内置包与稳定句柄

新增内部包 `BuiltInCatalog`，使用保留的包身份与固定世代号：

```zig
pub const BuiltInCatalog = struct {
    state: *PackageState,
    pkg: PackageId,
    generation: u32,          // 固定值，重建时保持不变
    types: BuiltinTypeTable,  // BuiltinType -> DefId
};
```

安装位置：

- 内置目录通过 `PackageInterner.internPackage(null, &.{"$builtin"})` 取得保留的 `PackageId`。该路径包含 `$`，源码导入语法无法写出，因此不能被用户导入或补全。
- `PackageState.is_preloaded = true`，世代号固定为 `1`，并写入 `Database.packages`。`Database.packageState` 命中该表项后直接返回，不会进入源码构建路径。
- `Database.init` 在 `mountStdCore` 之后安装；安装顺序不依赖 `std.core` 是否来自源码或预编译索引。
- `Database.gcTypes` 销毁全部 `PackageState` 后，先执行 `mountStdCore` 重建 `KnownDefs`，再用相同 `PackageId`、相同世代号、相同 `DefId` 下标重新安装内置目录。`gcTypes` 对 `is_preloaded` 包不递增世代号，因此外部持有的内置类型 `DefId` 继续有效。
- `Database.deinit` 统一释放。
- `std.core` 由源码替换后，`Catalog.refreshSupertypes` 按新包句柄重建内置类型的 `CType` 父类型；`DefId` 保持不变，`TypeId` 重新驻留。

内置目录中的 `DefEntry` 只登记五个类型声明，不登记构造器成员：

| 字段 | 取值 |
| :--- | :--- |
| `kind` | `SymbolKind.builtin_type` |
| `origin` | `null` |
| `source_file` | `null` |
| `declared_vis` / `effective_vis` | `public` |
| `is_header_decl` | `true` |
| `builtin` | 对应的 `BuiltinType` |
| `doc` | 内置文档注释句柄 |

内置目录顶层导出 `RawArray`、`VArray`、`CPointer`、`CString`、`CFunc` 五个名称。`VArray` 是词法关键字，不参与路径、导入与补全查找，只登记类型声明供成员收集与文档使用。类型名称查找按下列优先级处理：

1. 当前词法作用域中的类型形参与局部类型。
2. 当前包顶层。
3. 显式导入。
4. 通配导入。
5. `std.core` 预导入。
6. 内置目录预导入。

值名称查找沿用既有九级词法作用域链，在 `std.core` 预导入之后追加内置目录。当前类型或扩展成员只参与值名称与成员查找，不参与顶层类型名称查找。

基础类型关键字（`Int8` 至 `Nothing`）是词法关键字，不能被遮蔽。`VArray` 是词法关键字，不能被遮蔽。`RawArray`、`CPointer`、`CString`、`CFunc` 是普通标识符，可以被用户声明遮蔽，行为与参考编译器一致。分析平台按 `opencj/global_embed_api` 门控 `RawArray` 的名称可见性：默认只在 `std.core` 包内参与内置目录预导入，用于分析 `std.core` 源码与编译器生成的代码；启用该 feature 后任意包可见，这一范围高于参考编译器对普通包的限制。`CPointer`、`CString`、`CFunc` 与关键字 `VArray` 不受该 feature 影响。`Database.rawArrayVisible(pkg)` 是判定入口。

内置目录还导出 `std.core` 包限定查找的逻辑成员：`import std.core.CPointer`、`std.core.CPointer<T>` 形式的限定路径在内置目录中查找。`import std.core.*` 同时包含内置目录导出；内置目录与源码或预编译索引存在同名符号时，源码或预编译索引优先。

`Database.builtinTypeDefByName(name) ?DefId` 是按内置类型名查稳定 `DefId` 的唯一入口，`resolve/package.zig` 的类型位置消解与补全共用它；可见性统一由 `Database.builtinTypeVisible(def, pkg)` 判定。`VArray` 是词法关键字，不经过该入口。

### 5.3 符号与元数据模型

扩展 `SymbolKind`：

```zig
pub const SymbolKind = enum(u8) {
    // 既有成员...
    builtin_type,
};
```

扩展 `DefEntry`：

```zig
// BuiltinType 与 BuiltinCtorRule 定义在 db/PackageState.zig。
pub const BuiltinType = enum(u8) {
    raw_array,
    varray,
    cpointer,
    cstring,
    cfunc,
};

pub const DefEntry = struct {
    // 既有字段...
    builtin: ?BuiltinType = null,
    annotation: AnnotationMeta = .{},
};
```

`AnnotationMeta` 保存编译标记产生的声明属性：

```zig
pub const CallingConvention = enum(u8) { none, cdecl };
pub const OverflowStrategy = enum(u8) { throwing, wrapping, saturating };

pub const DeprecatedInfo = struct {
    message: ?InternedId = null,
    since: ?InternedId = null,
    strict: bool = false,
};

pub const AnnotationMeta = struct {
    is_intrinsic: bool = false,
    is_fast_native: bool = false,
    is_frozen: bool = false,
    is_const_safe: bool = false,
    calling_conv: CallingConvention = .none,
    overflow: OverflowStrategy = .default,
    deprecated: ?DeprecatedInfo = null,
    attrs: []const InternedId = &.{},
    is_annotation_class: bool = false,
    annotation_targets: u16 = 0,
};
```

其中 `is_intrinsic` 与 `is_annotation_class` 有生产读者；其余字段是登记阶段捕获的预留数据，当前未被诊断或常量求值消费。
`DefFlags` 已有 `is_unsafe`、`is_foreign`、`is_c`，内置成员直接复用这些标志。`NominalHeader` 不另外保存内置类型归类：类型归类以 `DefEntry.builtin` 为唯一来源。

【未实现】内置构造器规则表：`BuiltinCtorRule` 与 `CallableHeaderSig.builtin_ctor` 曾经登记 13 个构造器签名，但没有生产消费者，且 `raw_array_positional` 把 `(size, T)` 记为合法，与检查器“第二个位置实参必须是 `(Int64) -> T` 初始化函数”的判定冲突，因此已删除。内置类型的构造判定只有一份真源：`typeck/checker.zig` 的 `checkCallExpr`，见 §5.5。

局部函数没有 `DefEntry`，`FileResolveData` 的 `LocalSymbol` 增加 `annotation: AnnotationMeta` 与 `is_unsafe: bool` 字段，供局部函数与 Lambda 的 `@Overflow*`、`@Frozen`、`@Deprecated` 与 unsafe 检查使用。

`KnownDefs` 增加内置句柄：

```zig
pub const KnownDefs = struct {
    // 既有字段...
    raw_array_type: ?DefId = null,
    varray_type: ?DefId = null,
    cpointer_type: ?DefId = null,
    cstring_type: ?DefId = null,
    cfunc_type: ?DefId = null,
    collection_iface: ?DefId = null,
};
```

`collection_iface` 加入 `KnownDefsField` 与 `std_core_known_field_by_name`，由 `bindKnownDefsFromPackage` 绑定；`clearStdCoreKnownDefs` 覆盖它。五个内置类型句柄由内置目录安装时写入，`gcTypes` 重装内置目录后重新写入。

`TypeInterner.TypeData` 保持不变。`RawArray`、`VArray`、`CPointer`、`CFunc` 仍使用专用载荷；`CString` 仍使用 `prim.cstring`。`DefId` 只承担符号、声明头、文档、可见性与跳转职责，类型相等仍由 `TypeData` 负责。

### 5.4 类型构造与约束

新增统一入口：

```zig
pub fn constructBuiltinType(
    db: *Database,
    def: DefId,
    type_args: []const TypeId,
    varray_len: ?u64,
    site: common.TextRange,
) PlatformError!TypeId;
```

各内置类型的规则：

| 类型 | 参数个数 | 约束 |
| :--- | :--- | :--- |
| `RawArray<T>` | 1 | 无 |
| `VArray<T, $N>` | 1 个类型实参 + 1 个常量长度 | `N >= 0` 且不超过 `Int64` 上限；元素类型通过值类型限制检查 |
| `CPointer<T>` | 1 | `isCType(T)` |
| `CString` | 0 | 无 |
| `CFunc<F>` | 1 个函数类型 | `F` 的每个形参与返回类型满足 `CType`；形参不能为 `Unit`，不能是局部类型；返回类型不能是 `VArray`；形参不能带命名参数或默认值 |

`isCType` 的判定集合：

- 基础类型：`Unit`、`Bool`、`Int8` 至 `UInt64`、`IntNative`、`UIntNative`、`Float32`、`Float64`。
- `Float16` 不属于 `CType`。
- `CPointer<T>`、`CString`、`CFunc` 属于 `CType`。
- `VArray<T, $N>` 在 `T` 属于 `CType` 时属于 `CType`。
- `@C` 修饰的结构体属于 `CType`。
- 上界包含 `CType` 的泛型形参属于 `CType`。

`VArray` 元素限制使用递归遍历：

```zig
fn checkVArrayElement(db: *Database, ty: TypeId, visited: *Set(TypeId)) !bool;
```

判定顺序：

1. `class`、`enum`、`Array`、`RawArray`、普通 `func`、未实例化泛型直接拒绝。
2. `CPointer`、`CString`、`CFunc` 接受。
3. `struct` 遍历全部非静态实例成员变量，逐个递归。
4. `tuple` 逐元素递归。
5. 其他基础类型接受。

`CFunc` 的 Lambda 处理：

- 期望类型为 `CFunc<F>` 时，`checkLambda` 按 `F` 检查形参与返回类型。
- Lambda 体内禁止引用非静态成员、`this`、`super` 与外部可变状态；只允许引用顶层声明、静态成员、局部常量与形参。
- Lambda 的类型设置为 `CFunc<F>`。

### 5.5 构造器、成员与下标

【已实现】内置目录不登记构造器。`checkCallExpr` 在名称未被用户符号或重载组绑定时，用 `Database.builtinTypeDefByName` 取到 `$builtin` 声明的 `DefId`，再按 `DefEntry.builtin` 分派：

- `CPointer`：`CPointer<T>(...)`，`T` 来自显式类型实参、期望类型或实参的 `CPointer` 元素类型；实参支持 `inout`。
- `CFunc`：`CFunc<F>(p)`，必须恰好一个函数类型实参与一个 `CPointer` 实参。
- `RawArray`：交给 `checkRawArrayCtor`，按实参个数 0/1/2 分支。
- `CString`：在更前面的 `prim.cstring` 分支处理 `CString(cString)`。
- `VArray`：HIR 形态是 `.varray`，不经过 `.call`。

缺失的类型实参按期望类型与实参类型推断：

| 场景 | 推断来源 |
| :--- | :--- |
| `let a: RawArray<Int64> = RawArray()` | 期望类型 |
| `RawArray(3, repeat: 0)` | `repeat` 实参类型 |
| `RawArray([1, 2, 3])` | `Array` / `Collection<T>` 提升 |
| `CPointer()` | 期望类型 |
| `CPointer(p)` | `p` 的元素类型 |
| `CFunc<F>(p)` | 显式类型实参，缺失时报错 |

`RawArray<Int64>(size, value)` 按值重复不是合法的位置形式：第二个位置实参必须是 `(Int64) -> T` 初始化函数，按值重复必须写命名参数 `repeat:`；命名 `repeat:` 不接受初始化函数。实参位置的 `RawArray()` 需要外层形参提供元素类型，检查器按形参重检。

`VArray` 的构造检查在 `checker.zig` 的 `.varray` 分支：恰好一个实参（或尾随闭包），位置实参按 `(Int64) -> T` 检查，命名实参只接受 `repeat` 并按 `T` 检查，其他形式报告“VArray 构造器只接受一个实参”。

成员查找统一进入 `collectMemberCandidates`：

- `.nominal`：既有逻辑。
- `.prim`：收集基础类型扩展；`CString` 成员来自 `std.core` 引导包或源码的 `extend CString`。
- `.cpointer`：收集 `std.core` 引导包或源码的 `extend<T> CPointer<T>` 成员。
- `.raw_array`、`.varray`、`.func`：收集内置目录中的内部成员，再收集用户扩展成员。
- 去重键为 `DefId`。同名成员按来源优先级选择：源码版 `std.core` 高于引导包，引导包高于内置目录；同一来源内按既有重载规则处理。`CPointer` 与 `CString` 的成员只由 `std.core` 引导包或源码提供，内置目录不为它们登记方法成员。

下标表达式统一按候选运算符处理：

- 元组：保持现有字面量下标规则。
- `VArray`、`RawArray`：从内置目录收集 `[]`，按整数下标检查；写入形式收集第二个 `value!` 形参。`RawArray` 的下标规则是分析平台为源码分析显式提供的建模。
- `CPointer`：不提供内建下标，访问使用 `read` 与 `write` 成员。
- `Array`、`String`：优先使用源码或引导包中的 `[]`；没有声明时使用内置语法规则。
- 其他名义类型：既有 `operator func []` 查找。

写入检查保留并补齐：

- `VArray` 的 `[]` 写入要求左值可变；`RawArray` 的下标规则按分析平台的显式建模处理，不额外引入可写性诊断。
- `Array` 的 `[]` 写入使用源码或引导包中的 `value!` 形参。
- `String` 的 `[]` 只读。
- `RawArray` 的下标写入不检查越界，类型检查阶段只检查下标与值类型。

### 5.6 std.core 引导包

将 `PreloadIndex.bootstrapBuiltinCore` 重构为表驱动的 `builtin/Core.zig`，声明规格使用统一结构：

```zig
pub const DeclSpec = struct {
    kind: SymbolKind,
    name: []const u8,
    owner: ?DeclRef = null,
    vis: Visibility = .public,
    is_sealed: bool = false,
    is_abstract: bool = false,
    is_non_exhaustive: bool = false,
    type_params: []const []const u8 = &.{},
    supertypes: []const TypeRef = &.{},
    params: []const ParamSpec = &.{},
    ret: ?TypeRef = null,
    is_variadic: bool = false,
    is_unsafe: bool = false,
    is_ctor: bool = false,
    doc: []const u8 = "",
};
```

引导包扩充到以下内容：

| 类别 | 声明 |
| :--- | :--- |
| 顶层接口 | `Any`、`CType`、`ToString`、`Equatable`、`Comparable`、`Countable`、`Iterable`、`Collection`、`Resource`、`ThreadContext` |
| 顶层类 | `Object`、`Exception`、`Error`、`Future`、`Box`、`Iterator` |
| 顶层结构体 | `String`、`Array`、`Range`、`CPointerResource`、`CStringResource` |
| 顶层枚举 | `Option`、`AnnotationKind`、`Ordering` |
| 类型别名 | `Byte`、`Int`、`UInt` |
| 顶层函数 | `println`、`print`、`refEq`、`sizeOf`、`alignOf`、`zeroValue` |
| `Array` 构造器 | `init()`、`init(size, repeat!)`、`init(size, initElement)`、`init(elements: Collection<T>)`（包内） |
| `Array` 成员 | `size`、`first`、`last`、`slice`、`get`、`fill`、`reverse`、`clone`、`copyTo`、`concat`、`swap`、`splitAt`、`repeat`、`map`、`step`、`take`、`skip`、`filter`、`flatMap`、`filterMap`、`intersperse`、`forEach`、`all`、`any`、`none`、`fold`、`reduce`、`zip`、`enumerate`、`flatten`、`iterator`、`isEmpty`、`toArray`、`toString`、`contains`、`indexOf`、`lastIndexOf`、`trimStart`、`trimEnd`、`removePrefix`、`removeSuffix`、`[]` |
| `String` 成员 | `size`、`isEmpty`、`get`、`[]`、`toArray`、`toRuneArray`、`iterator`、`runes`、`lines`、`clone`、`contains`、`startsWith`、`endsWith`、`indexOf`、`lastIndexOf`、`split`、`replace`、`trimStart`、`trimEnd`、`removePrefix`、`removeSuffix`、`toString` |
| `Option` 成员 | `getOrThrow`、`getOrDefault`、`isNone`、`isSome`、`map`、`filter`、`flatMap` |
| `Range` 成员 | 字段 `start`、`end`、`step`、`hasStart`、`hasEnd`、`isClosed`；成员 `iterator`、`isEmpty` |
| `CPointer` 扩展 | `isNull`、`isNotNull`、`toUIntNative`、`read`、`write`、`+`、`-`、`asResource` |
| `CString` 扩展 | `getChars`、`isNull`、`size`、`isEmpty`、`isNotEmpty`、`startsWith`、`endsWith`、`equals`、`equalsLower`、`subCString`、`compare`、`toString`、`asResource` |

引导包与源码版 `std.core` 的关系：

- 引导包只在没有源码版 `std.core` 且没有预编译索引时提供引导视图。
- 源码版 `std.core` 出现后，既有 `replaceBootstrapFromSource` 用源码包替换引导包；内置目录独立存在，不随之销毁。
- 引导包中与源码同名的声明按 `DefId` 整体替换；内置目录中的五个内置类型 `DefId` 保持不变。
- 源码版 `std.core` 的 `extend<T> CPointer<T>`、`extend CString` 使用 `ExtendTargetKind.builtin = .cpointer` 与 `ExtendTargetKind.prim = .cstring`，`target_ty` 分别为 `cpointer(T)` 与 `prim.cstring`；`VisibleExtendIndex` 直接使用这两个分类。
- 源码版 `std.core` 缺少某个编译器直接依赖的声明时，解析阶段报告缺失，`KnownDefs` 对应句柄保持 `null`，不回退到其他包。

`Collection<T>` 与 `AnnotationKind` 是新增的关键锚点：

- `Collection<T>` 用于 `RawArray<T>(Collection<T>)` 与 `Array<T>(Collection<T>)` 的参数类型。
- `AnnotationKind` 的枚举成员为 `Type`、`Parameter`、`Init`、`MemberProperty`、`MemberFunction`、`MemberVariable`、`EnumConstructor`、`GlobalFunction`、`GlobalVariable`、`Extension`，最后带 `...` 非穷尽标记。
- `Copyable` 由目标标准库提供时绑定到 `KnownDefs.copyable_iface`；目标标准库没有公开该接口时保留空句柄，引导包不新增用户可见的 `Copyable` 符号。

### 5.7 编译标记处理

#### 描述表

`builtin/Annotations.zig` 为每个内置注解登记描述；`BuiltinAnnotation` 枚举本身放在 `common/src/annotation.zig`，`analysis` 侧重新导出，避免 `common` 依赖 `analysis`。`common/src/annotation.zig` 的 `names` 与 `name_specs` 由同一张声明生成：`name_specs` 为每个名称登记 `kind` 与可选 `required_feature`，编译期保证两张表逐项同名同序且每个枚举成员恰好有一个绑定项。`isBuiltinAnnotationName` 只做文本判定，不考虑 feature；`isBuiltinAnnotationNameWithFeatures(name, set)` 按总表 `set` 判定名称是否为生效的内置注解，`kindOf(name)` 返回种类，`requiredFeature(name)` 返回启用条件。解析与 lowering 阶段必须使用带 feature 的判定。

```zig
// BuiltinAnnotation 定义于 common/src/annotation.zig，此处只展示成员。
pub const BuiltinAnnotation = enum {
    when, c, calling_conv, fast_native, intrinsic, frozen,
    overflow_throwing, overflow_wrapping, overflow_saturating,
    deprecated, attribute, annotation, ensure_prepared_to_mock,
    const_safe, non_product,
    java, java_mirror, java_impl, java_has_default,
    objc, objc_mirror, objc_impl, objc_init, objc_optional,
    foreign_name, foreign_getter_name, foreign_setter_name,
};

pub const Target = enum {
    import_decl, features_directive,
    global_func, member_func, local_func, lambda,
    global_var, local_var, member_var, member_prop,
    type_decl, struct_decl, class_decl, enum_decl, interface_decl,
    enum_constructor, type_alias, extend_decl, macro_def,
    param, ctor, foreign_block, foreign_func, main_func,
};

pub const ArgRule = union(enum) {
    none,
    when_condition,
    attribute_list,
    overflow_strategy,
    deprecated_args,
    annotation_target,
    calling_conv,
    lambda,
    any,
};

pub const Spec = struct {
    kind: BuiltinAnnotation,
    name: []const u8,
    targets: TargetMask,
    args: ArgRule,
    duplicate: enum { reject, allow },
    module_scope: enum { any, std_only } = .any,
    phase: enum { parse, resolve, typeck, lint },
};
```

`common.Annotation` 增加内置种类字段：

```zig
pub const Annotation = struct {
    path: []const Name,
    args: []const HirCallArg = &.{},
    range: TextRange,
    builtin: ?BuiltinAnnotation = null,
    is_compile_time_visible: bool = false,
};
```

`lowerAnnotation` 按最后一个路径段的文本与 lowering 所用 feature 总表写入 `builtin`：`isBuiltinAnnotationNameWithFeatures` 通过时写入 `kindOf` 的结果，否则保持 `null`。`is_raw` 为 `true` 的原始标识符不匹配内置名称。`@Attribute` 的属性列表参数保留为路径或字符串字面量，不参与普通表达式类型检查。

`FeaturesDirective` 计划增加 `annotations` 字段保存 `@NonProduct`；当前 `common/src/hir.zig` 仍只有 `features` 与 `range`，因此 `@NonProduct` 的位置校验与包级属性写入尚未实现：

```zig
pub const FeaturesDirective = struct {
    // 待实现：annotations: []const Annotation = &.{},
    features: []const FeatureId,
    range: TextRange,
};
```

#### 位置与参数检查

在 `buildPackageState` 与 `resolveFile` 之间增加注解校验：

| 检查 | 规则 |
| :--- | :--- |
| 重复 | 同一内置注解在同一位置出现多次时报告错误 |
| 位置 | 按 `Spec.targets` 检查；不匹配时报告“注解不能修饰该声明” |
| 参数个数 | `none` 要求 0 个；`calling_conv` 要求 1 个；`annotation_target` 允许 0 个或 1 个命名参数 `target` |
| 参数形态 | `attribute_list` 只接受标识符或字符串；`calling_conv` 只接受标识符；`overflow_strategy` 只接受策略标识符；`deprecated_args` 只接受字符串与布尔字面量，命名参数只允许 `message`、`since`、`strict`，`since` 必须为非空 `x.y.z` 字符串 |
| 模块范围 | `module_scope == .std_only` 的注解只允许在 `std` 模块声明；其他模块报告错误。`@ConstSafe` 使用该规则 |
| 多个溢出标记 | 不同名称的 `@Overflow*` 可以同时出现，最后一个决定策略；同名重复按重复规则报告错误 |
| 条件 | `@When` 已有检查 |
| 宏展开 | 宏展开产物中的 `@When` 产生错误并保留；其他内置注解在展开产物中按普通注解处理 |

#### 语义效果

| 注解 | 语义效果 |
| :--- | :--- |
| `@When` | 既有条件过滤 |
| `@C` | `DefFlags.is_c = true`；函数类型按 `CFunc` 处理；结构体 `NominalHeader.is_c_type = true`；调用处要求 `unsafe` |
| `@CallingConv` | `AnnotationMeta.calling_conv = .cdecl`；`DefFlags.is_c = true`；只允许 `CDECL` |
| `@FastNative` | `AnnotationMeta.is_fast_native = true` |
| `@Intrinsic` | `AnnotationMeta.is_intrinsic = true`；允许无函数体；返回类型必须显式书写 |
| `@Frozen` | `AnnotationMeta.is_frozen = true` |
| `@Overflow*` | `AnnotationMeta.overflow` 设置为对应策略；作用域覆盖函数体与嵌套 Lambda |
| `@Deprecated` | 声明登记时检查位置与实参个数；`message`、`since`、`strict` 的提取尚未被引用诊断消费（`AnnotationMeta.deprecated` 为预留数据） |
| `@Attribute` | `AnnotationMeta.attrs` 保存属性名；宏运行时继续从 token 流读取属性 |
| `@Annotation` | `NominalHeader.is_annotation_class = true`；保存 `annotation_targets`；空 `target` 表示全部位置；自定义注解调用按类的 `const init` 检查 |
| `@EnsurePreparedToMock` | 只在 `DatabaseConfig.test_mode` 且 `mock_mode != .off` 时接受；只允许 Lambda，Lambda 最后一个表达式按参考规则检查；`mock_mode == .runtime_error` 时接受注解但不生成 mock 准备代码，也不执行 Lambda 最后表达式检查 |
| `@ConstSafe` | `AnnotationMeta.is_const_safe = true`；常量求值阶段跳过检查 |
| `@NonProduct` | `FeaturesDirective` 的非产品标记；当前 HIR 尚未保存 `features` 指令注解，位置校验与包级属性写入待实现 |
| `@Java*`、`@ObjC*`、`@Foreign*Name` | 识别名称、检查重复与参数形态；当前分析模型不实现 CJMP 语义，不产生额外类型效果。Java/ObjC 组只在对应 feature 启用时才按内置注解处理，`@Foreign*Name` 无条件生效 |

Java 与 Objective-C 互操作组受 feature 门控：未启用 `cjmp/java:1.0` / `cjmp/objc:1.0` 时，名称仍在 `common.annotation.names` 中但不是生效的内置注解，parser 按声明位置宏调用解析，lowering 的 `Annotation.builtin` 保持 `null`；启用后对应组才进入上表的内置注解校验与语义效果。`@ForeignName`、`@ForeignGetterName`、`@ForeignSetterName` 无条件生效。

`@Deprecated` 的声明元数据与参数检查：

- `resolve` 阶段按 `annotation.builtin` 识别 `@Deprecated`，解析 `message`、`since` 与 `strict` 并写入 `DefEntry.annotation.deprecated`。
- 注解位置、重复与实参个数由内置注解预校验检查；实参形态由 `deprecatedInfoOf` 尽力解析。
- 当前类型检查阶段不产生 `@Deprecated` 使用诊断；使用诊断计划由 lint 阶段的 `lint/rules/deprecated.zig` 提供，读取声明事实与引用数据后产生 `.linter` 诊断。
- 【未实现】当前对废弃 API 的引用不产生警告或错误；`AnnotationMeta.deprecated` 只是登记阶段捕获的数据，尚无消费者。

`@Annotation` 与自定义注解：

- `@Annotation` 类必须是 `public class`，不能带 `abstract`、`open`、`sealed`，必须提供至少一个 `const init`。
- `target` 参数解析为 `Array<AnnotationKind>` 字面量，写入 `annotation_targets` 位掩码；省略 `target` 时写入全部位置掩码。
- 自定义注解 `@Name[args]` 按类的 `const init` 重载检查参数，并要求使用位置出现在 `annotation_targets` 允许的范围内。
- 自定义注解只能用于非局部声明，函数形参除外；局部 `let`、局部 `var`、局部函数与 Lambda 不允许附加自定义注解。
- `@!Name[args]` 自定义注解的编译期可见标志保存在 `MacroCall.has_bang`；文件 lowering 的 `Annotation.is_compile_time_visible` 对内置注解恒为 `false`。

`@Overflow*` 与数值诊断：

- 检查器维护 `overflow_strategy` 上下文，进入函数、构造器、Lambda 时按注解设置，默认 `throwing`；多个不同标记按最后一个生效。
- 字面量自身超出目标类型范围时始终报告错误，例如 `let x: Int8 = 1000`。
- 算术、负号与数值转换的常量折叠读取当前策略：`throwing` 报告溢出，`wrapping` 与 `saturating` 按对应规则求值。
- 复合赋值与自增自减的常量折叠遵循同一策略。

### 5.8 unsafe、CType 与 C 互操作

#### unsafe 上下文

检查器增加 `unsafe_depth`：

- 进入 `unsafe { ... }` 块时递增。
- 进入 `unsafe func` 的函数体时递增；`@C func` 与 `foreign func` 的函数体按普通上下文处理，`foreign func` 没有函数体。
- 进入普通 Lambda 时保持当前深度；`CFunc` Lambda 也保持当前深度。
- 调用以下目标时，如果 `unsafe_depth == 0`，报告“必须在 unsafe 上下文中调用”：
  - `DefFlags.is_unsafe` 为真的函数或成员。
  - `DefFlags.is_foreign` 为真的函数。
  - `DefFlags.is_c` 为真的函数。
  - 类型为 `CFunc` 的函数值调用。
  - 来自 `std.core` 引导包或源码的 unsafe 成员与函数：`CPointer.read`、`CPointer.write`、`CPointer.+`、`CPointer.-`、`zeroValue`。
- `@FastNative` 本身不增加 unsafe 要求，`foreign` 已覆盖。
- `unsafe` 修饰的 Lambda 与 `@Overflow*` 一样作为 Lambda 的注解处理。
- `unsafe` 或 `@Intrinsic` 函数只能被调用，不能作为函数值引用。

#### CType 约束

- `CPointer<T>` 构造与类型标注：`T <: CType`。
- `CFunc<F>`：`F` 的形参与返回类型满足 `CType`；形参不能为 `Unit`，不能是局部类型；返回类型不能是 `VArray`。
- `VArray<T, $N>`：`T` 满足 `CType` 时整体满足 `CType`。
- `inout` 实参：被修饰表达式类型满足 `CType`，不能是 `CString`，不能是零尺寸类型；`VArray` 实参传给 `CFunc`、`foreign` 或 `@C` 函数时必须使用 `inout`。
- `@C struct`：自动满足 `CType`。
- `sizeOf<T>`、`alignOf<T>`：`T <: CType`。

#### @C struct 约束

在 `buildPackageState` 与 `typeCheckItem` 中检查：

| 约束 | 诊断 |
| :--- | :--- |
| 不能带泛型参数 | “@C 结构体不能带泛型参数” |
| 不能实现或扩展接口 | “@C 结构体不能实现接口” |
| 实例成员与静态成员变量类型必须满足 `CType` | “@C 结构体成员类型必须满足 CType 约束” |
| 成员变量不能是 `Unit` | “@C 结构体成员类型不能为 Unit” |
| 不能作为枚举关联值类型 | “@C 结构体不能作为枚举关联值类型” |
| 不能作为元组成员类型 | “@C 结构体不能作为元组成员类型” |
| 不能被闭包捕获 | “@C 结构体实例不能被闭包捕获” |
| 不能自动装箱为接口 | “@C 结构体不能自动装箱” |

#### inout 约束

在现有 `inoutArgType` 基础上补充：

- 被修饰表达式必须是可写左值：局部 `var`、顶层 `var`、`struct` 成员变量；不能是 `let`、字面量、形参、临时表达式。
- 不能直接或间接来源于 `class` 实例成员变量。
- 类型满足 `CType`，不能是 `CString`。
- 不能是零尺寸类型。
- 只在 `CFunc`、`foreign` 与 `@C` 函数调用处允许。

### 5.9 名称解析与符号

#### 类型名称

`resolvePathTypeSingleLayer` 按统一名称查找：

1. 单段路径且 `!name.is_raw` 时，先排除基础类型关键字与 `This`、`VArray`。
2. 在当前词法作用域查找用户类型、类型形参与局部符号。
3. 在当前包顶层查找用户类型。
4. 在显式导入与通配导入中查找。
5. 在 `std.core` 预导入中查找。
6. 在内置目录中查找 `RawArray`、`CPointer`、`CString`、`CFunc`。`RawArray` 仅当 `Database.rawArrayVisible(pkg)` 为真时进入该步。
7. 都未命中时报告未声明类型。

`RawArray` 在普通包内不可见时不绑定内置声明，按普通名称查找（可命中用户声明，否则报告“未找到指定的类型名称”）；启用 `opencj/global_embed_api` 后与其余内置类型一致。

`CString` 先按内置目录绑定到 `DefId`，再由 `constructBuiltinType` 生成 `prim.cstring`。`PrimKind.fromKeyword` 不再包含 `CString`，`resolve/file.zig` 的早绑定与 `checker.zig` 的 `CString(cPointer)` 分支改为识别 `.def` 目标。`symbolAt`、`definition` 与 `hover` 因此能返回内置声明。

`resolvePathTypeSingleLayer` 中 `CPointer`、`RawArray`、`CFunc`、`CString` 的分支移到用户词法作用域、包顶层、显式导入、通配导入与 `std.core` 预导入之后；`RawArray` 分支额外要求 `rawArrayVisible`。用户声明 `class CPointer`、`class RawArray`、`class CString`、`class CFunc` 时，类型位置与表达式位置都使用用户声明。`VArray` 按关键字解析，不进入名称查找。

#### 表达式路径

`walkExpr` 与 `resolvePathExpr` 对首段为 `CPointer`、`RawArray`、`CString`、`CFunc` 且未命中用户符号的路径：

- 绑定到内置目录 `DefId`，记录 `ResolvedIdentOccurrence`，引用性质为 `type_ref` 或 `call`。`RawArray` 只在 `rawArrayVisible(pkg)` 为真时绑定内置声明；不可见时按普通名称查找或报告未定义标识符。
- 作为构造调用时，`checkCallExpr` 按 `.builtin_type` 分支处理。
- 作为值使用时报告“类型不能作为值使用”，仅允许静态成员访问与构造调用。

`This`、`super`、`this` 的既有处理保持不变。【部分实现】`SymbolKind.builtin_type` 在类型位置等判定中已按内置目录声明处理；`isTypeDefKind` 与 `isTypeOrPkgSymbol` 尚未把 `.builtin_type` 纳入，内置类型名称依赖 `Database.builtinTypeDefByName` 的独立入口。

#### 类型别名

`type Ptr = CPointer<Int64>`：

- `resolveHirTypeInEnv` 展开别名目标时保留 `alias_def`，用于跳转与文档。
- 调用 `Ptr()` 时按目标类型 `CPointer<Int64>` 的构造器规则处理；`checkTypeAliasCall` 的 `.cpointer` 分支复用内置构造器规则。
- `type Raw = RawArray<Int64>` 与 `type VArr = VArray<Int64, $3>` 同样复用。
- `type CS = CString; CS(p)` 在 `checkTypeAliasCall` 的 `.prim == .cstring` 分支复用 `cstring_from_cpointer` 规则，不进入基础类型转换路径。

#### 视图

- `SymbolView.kind` 支持 `.builtin_type`。
- `SymbolView.qualified_name` 对内置目录声明显示逻辑包名 `std.core`，成员显示为 `std.core.CPointer.read` 等。
- `def_location` 对内置声明返回 `null`；`docs` 从 `DefEntry.doc` 读取。
- `TypeView.doc` 对内建类型继续读取 `TypeInterner.builtinDocOf`；`CFunc` 增加文档槽位。
- `completionsAt` 在成员补全中枚举内置目录成员与可见扩展成员，按名称去重。
- `references` 对内置类型与内置成员返回源码中的使用位置；声明位置不返回。
- `symbolAt` 在内置类型名称与成员名称上返回对应 `DefId`。

### 5.10 增量、内存与目标平台

- 内置目录在 `Database` 生命周期内保持不可变。`FileDeclFingerprint` 不包含内置目录内容，编辑源码不会触发内置目录重建。
- `gcTypes` 重新安装内置目录时复用固定世代号与 `DefId` 下标，`TypeInterner.resetKeepingBuiltins` 保留基础类型槽位，内置类型的内置文档句柄字段继续保留。`DefId` 保持稳定；复合类型（`RawArray<T>`、`VArray<T, N>`、`CPointer<T>`、`CFunc<F>`）的 `TypeId` 允许重新驻留，调用方通过 `constructBuiltinType` 重新取得。
- 内置目录中引用 `std.core` 名义类型的签名表在 `replaceBootstrapFromSource` 与 `gcTypes` 之后按固定 `DefId` 重建，避免持有失效的 `TypeId`。
- 内置目录的 `PackageState.arena` 由 `Database` 统一释放；`DefEntry`、`CallableHeaderSig`、`NominalHeader` 中的切片全部借用自该 `arena` 或 `StringInterner`。
- `wasm32-freestanding` 不加载任何宿主文件；内置目录是编译期数据，宏调用保持未展开，编译标记只做静态检查。
- `@EnsurePreparedToMock` 依赖 `DatabaseConfig.test_mode` 与 `mock_mode`，默认关闭；关闭时该注解报告“仅测试与 mock 模式可用”。
- `@Deprecated` 诊断可通过 `DatabaseConfig.diagnostics` 的警告过滤关闭；默认产生警告。

### 5.11 诊断

新增诊断来源保持 `.name_res` 与 `.typeck`：

- 类型与构造器约束在 `.typeck`。
- 注解位置与参数在 `.name_res`。
- `@Deprecated` 使用在 `.name_res` 或 `.typeck`，按引用解析阶段选择。
- 所有内置目录声明没有源码区间，诊断位置使用使用处的 `TextRange`；`related` 指向内置声明的逻辑名称。

诊断消息使用完整中文词汇，例如：

- “CPointer 的元素类型必须满足 CType 约束”
- “VArray 元素类型不能包含引用类型、枚举、Lambda 或未实例化泛型”
- “CFunc 的形参不能为 Unit 或局部类型”
- “CFunc 的形参与返回类型必须满足 CType 约束”
- “CFunc 的返回类型不能为 VArray”
- “CString 构造调用必须提供 1 个 CPointer<UInt8> 实参”
- “RawArray 构造器实参不匹配”
- “foreign 函数与 @C 函数必须在 unsafe 上下文中调用”
- “@C 结构体不能实现接口”
- “@Deprecated 声明在当前上下文中不可用”

## 六、文件与接口变更

新增文件：

| 文件 | 内容 |
| :--- | :--- |
| `analysis/src/builtin/BuiltinType.zig` | 【未实现】内置类型元数据、显示名称、参数个数与文档；当前这些信息在 `Catalog.type_specs`、`DefEntry.doc` 与 `SymbolView` |
| `analysis/src/builtin/Catalog.zig` | 【已实现】内置类型声明、`DefId` 分配、`NominalHeader`、导出条目、安装与重建 |
| `analysis/src/builtin/Core.zig` | 【未实现】引导 `std.core` 的表驱动声明；当前为 `PreloadIndex.bootstrapBuiltinCore` 直接登记 |
| `analysis/src/builtin/Annotations.zig` | 【已实现】内置注解描述表、位置与参数检查、模块范围与重复策略 |
| `analysis/src/builtin/Intrinsics.zig` | 【未实现】内部函数签名与专用规则 |
| `analysis/src/builtin/TypeCheck.zig` | 【未实现】统一构造入口；当前在 `typeck/checker.zig` 分派 |

修改文件：

| 文件 | 变更 |
| :--- | :--- |
| `common/src/hir.zig` | `Annotation.builtin`、`Annotation.is_compile_time_visible`；`FeaturesDirective.annotations` 待实现 |
| `common/src/features.zig` | `Part.sema`、`opencj/global_embed_api`、`cjmp/java:1.0`、`cjmp/objc:1.0` 注册项与 `default_parser_table`/`default_sema_table` |
| `common/src/annotation.zig` | `BuiltinAnnotation` 枚举、`NameSpec` 与 `name_specs`、按 feature 生效的判定入口 |
| `common/src/root.zig` | 导出 `BuiltinAnnotation` 与 `isBuiltinAnnotationNameWithFeatures` |
| `frontend/src/parser.zig` | `Parser.features`，按 feature 总表区分内置注解与声明位置宏调用 |
| `frontend/src/lower.zig` | 按 feature 总表填充 `Annotation.builtin`，新增 `lowerFileWithFeatures`；`FeaturesDirective.annotations` 待实现 |
| `analysis/src/ids.zig` | `SymbolKind.builtin_type`；`PrimKind.fromKeyword` 不再包含 `CString`，保留 `.cstring` 载荷与 `displayName` |
| `analysis/src/db/FileState.zig` | 注解指纹包含 `Annotation.builtin` 与 `Annotation.is_compile_time_visible` |
| `analysis/src/db/PackageState.zig` | `BuiltinType` 与 `BuiltinCtorRule` 枚举、`DefEntry.builtin`、`DefEntry.annotation`、`NominalHeader.builtin`、`CallableHeaderSig.builtin_ctor` |
| `analysis/src/db/PreloadIndex.zig` | 引导核心包声明（尚未抽为 `builtin/Core.zig`） |
| `analysis/src/db/Database.zig` | 注册保留 `$builtin` 包并写入 `Database.packages`、`is_preloaded` 与固定世代号、安装/重建内置目录、`builtinTypeDefByName`/`builtinTypeVisible`、`sema_features`/`feature_set`/`isStdCorePackage`/`rawArrayVisible`、扩展 `KnownDefsField` 与 `clearStdCoreKnownDefs` |
| `analysis/src/interner/TypeInterner.zig` | `CFunc` 文档槽位、`CString` 文档槽位、内置类型构造快捷函数、`KnownDefs` 新字段 |
| `analysis/src/resolve/package.zig` | 注解校验、`@C struct` 约束、内置目录导出、`RawArray` 类型的 `rawArrayVisible` 门控（`.builtin_type` 尚未接入 `isTypeDefKind`） |
| `analysis/src/resolve/file.zig` | `CString` 早绑定改为内置符号、内置类型分支移到用户查找之后、预导入顺序调整 |
| `analysis/src/typeck/checker.zig` | 内置构造、成员、下标、`CString` 目标判定、unsafe 检查（`DefFlags.is_unsafe`）、`@Overflow*` 上下文、移除 `CPointer` 内建下标 |
| `analysis/src/typeck/overload.zig` | 内置构造器候选与 `CType` 变长实参规则 |
| `analysis/src/typeck/lambda.zig` | `CFunc` Lambda 检查 |
| `analysis/src/typeck/subtype.zig` | `isCType` 判定集合、`Copyable` 与 `VArray` 约束 |
| `analysis/src/view/SymbolView.zig` | `.builtin_type` 展示、逻辑包名、内置成员签名、符号类型分支 |
| `analysis/src/view/Queries.zig` | 内置类型与成员的补全、引用、跳转 |
| `analysis/src/root.zig` | 集成测试 |

接口约定：

```zig
/// 安装不可变内置目录；返回指针借用自 `Database.packages`，在 `gcTypes` 或 `deinit` 前有效，调用者不得释放。
pub fn install(db: *Database) PlatformError!*PackageState;

/// 按内置类型源码名称查找目录声明的稳定 `DefId`；非内置名称返回 `null`。
pub fn typeDefByName(db: *Database, name: []const u8) ?DefId;

/// 按名称返回内置类型种类；只查 `type_specs`，不访问 `Database`。
pub fn typeKindByName(name: []const u8) ?BuiltinType;

/// 重新计算依赖 `std.core` 句柄的 `CType` 父类型；`std.core` 由源码替换后调用。
pub fn refreshSupertypes(db: *Database) PlatformError!void;
```

【未实现】`constructBuiltinType`、`builtinOf`、`lookupBuiltinByName`、`ctorCandidates`、`memberCandidates` 都不存在：构造与成员查找在 `typeck/checker.zig` 与 `collectMemberCandidates` 中完成。

## 七、测试

### 7.1 类型与构造器

| 用例 | 期望 |
| :--- | :--- |
| `RawArray<Int64>()`、`RawArray<Int64>(3, repeat: 0)`、`RawArray<Int64>(3, repeat: { i => i })`、`RawArray<Int64>([1, 2, 3])` | 无错误，结果类型正确 |
| `RawArray<Int64, Int64>` | 报告最多提供 1 个类型实参 |
| `func f(x: RawArray<Int64>): Unit {}` 位于普通包、默认总表 | 报告“未找到指定的类型名称”，不绑定内置声明 |
| 同一片段位于 `package std.core` | 无错误 |
| 同一片段位于普通包、启用 `opencj/global_embed_api` | 无错误 |
| 默认总表下用户 `class RawArray<T>` 与 `RawArray<Int64>` | 用户声明生效，不产生内置类型相关错误 |
| `RawArray<Int64>(3, 0)` | 报告“第二个位置实参必须为初始化函数 (Int64) -> T；按值重复请使用命名参数 repeat” |
| `RawArray<Int64>(3, { i => i })` | 无错误：第二个位置实参是初始化函数 |
| `RawArray<Int64>(3, repeat: { i => i })` | 报告“命名参数 repeat 不接受初始化函数” |
| `RawArray<Int64>(3, initElement: { i => i })` | 报告第二个实参必须使用命名参数 `repeat` 或第二个位置实参 |
| `VArray<Int64, $3>(repeat: 0)`、`VArray<Int64, $3>({ i => i })` | 无错误 |
| `VArray<Int64, $3>()`、`VArray<Int64, $3>(0)`、`VArray<Int64, $3>(item: 0)` | 报告错误 |
| `VArray<String, $3>`、`VArray<结构体含 String 成员, $3>` | 报告元素限制错误 |
| `VArray<CPointer<Int64>, $3>`、`VArray<CString, $3>` | 无错误 |
| `CPointer<String>`、`CPointer<Float16>` | 报告 `CType` 约束错误；`CPointer<Float32>` 无错误 |
| `CPointer<Int64>(CPointer<UInt8>())` | 无错误 |
| `CPointer<Int64>(CFunc<() -> Unit>(CPointer<UInt8>()))` | 无错误 |
| `CFunc<() -> Unit>()` | 缺少参数错误 |
| `CFunc<(Unit) -> Unit>` | 报告形参不能为 `Unit` |
| `CFunc<(局部类型) -> Unit>` | 报告形参不能为局部类型 |
| `CFunc<() -> VArray<Int32, $3>>` | 报告返回类型不能为 `VArray` |
| `CFunc<(VArray<Int32, $3>) -> Unit>` | 无错误；调用处传入 `VArray` 实参时必须加 `inout` |
| `CFunc<(String) -> Unit>` | 报告 `CType` 参数错误 |
| 期望类型为 `CFunc<(Int64) -> Int64>` 的 Lambda | 无错误；捕获局部 `var`、`this`、`super` 时报告错误 |
| `VArray<Int64, $0x4>`、`VArray<Int64, $1_0>` | 无错误 |
| `VArray<Int64, $-1>` | 报告长度错误 |
| `CString()` | 缺少参数错误 |
| `CString(cString: CPointer<UInt8>())` | 无错误 |
| `CString(CPointer<Int64>())` | 报告参数类型错误 |
| `CString(p: CPointer<UInt8>())` | 报告未知命名参数或参数个数错误 |
| `sizeOf<String>()`、`alignOf<String>()` | 报告 `CType` 约束错误 |
| `acquireRawData(RawArray<String>)` | 报告 `CType` 约束错误；该用例放在 `package std.core` 片段 |
| `foreign func f(a: Int64, b: ...): Unit` 之外的变长参数位置 | 报告变长参数必须在最后 |

### 7.2 成员与下标

| 用例 | 期望 |
| :--- | :--- |
| `ra.size` | 报告不存在成员（RawArray 无该属性） |
| `ra[0]`、`ra[0] = 1` | 返回 `T` 或接受赋值；这是分析平台显式建模 |
| `arraySize(ra)` 位于 `package std.core` | 返回 `Int64`；普通包调用报告不可访问 |
| `arrayGet`、`arraySet`、`arrayGetUnchecked`、`arraySetUnchecked`、`arrayClone`、`intrinsicBuiltInCopyTo`、`getPointerAddress`、`readPointer`、`writePointer`、`addPointer`、`convertCStr2Ptr` 在 `package std.core` 中各一个正例 | 返回声明类型；普通包调用报告不可访问 |
| `va.size` | 返回 `Int64` |
| `p.isNull()`、`p.isNotNull()`、`p.toUIntNative()` | 返回 `Bool`、`Bool`、`UIntNative` |
| `unsafe { p.read() }`、`unsafe { p.read(0) }` | 返回元素类型 |
| `unsafe { p.write(0) }`、`unsafe { p.write(0, 1) }` | 返回 `Unit` |
| `unsafe { p + 1 }`、`unsafe { p - 1 }` | 返回 `CPointer<T>` |
| `p[0]`、`p[0] = 1` | 报告 `CPointer` 没有内建下标 |
| `p.asResource()` | 返回 `CPointerResource<T>`，由 `std.core` 引导包或源码提供 |
| `s.getChars()`、`s.size()`、`s.isEmpty()`、`s.startsWith(s)`、`s.subCString(0)`、`s.compare(s)`、`s.toString()` | 返回声明类型 |
| `a.size`、`a.first`、`a.get(0)`、`a.fill(1)`、`a.reverse()`、`a.slice(0, 1)` | 无错误 |
| `o.getOrThrow()`、`o.isSome()`、`o.isNone()`、`o.map { x => x }` | 无错误 |
| `r.start`、`r.end`、`r.step`、`r.hasStart`、`r.hasEnd`、`r.isClosed` | 返回字段类型 |

### 7.3 unsafe 与 CType

| 用例 | 期望 |
| :--- | :--- |
| `p.read()`、`p + 1`、`foreign()`、`@C func()` 调用位于普通上下文 | 报告 unsafe 错误 |
| 同上位于 `unsafe { ... }` 或 `unsafe func` 体 | 无错误；`@C func` 函数体按普通上下文处理 |
| `CFunc` 值调用位于普通上下文 | 报告 unsafe 错误 |
| `unsafe` 或 `@Intrinsic` 函数作为值引用 | 报告只能调用 |
| `@C struct` 带泛型、实现接口、实例成员为 `String`、实例成员为 `Unit`、静态成员为 `String` | 报告对应错误 |
| `@C struct` 作为元组成员、作为枚举关联值、被闭包捕获、自动装箱为接口 | 报告对应错误 |
| `@C struct` 成员为 `Int64`、`CPointer<Int64>`、`VArray<Int32, $4>` | 无错误 |
| `inout` 修饰 `let`、字面量、形参、`CString`、类成员派生值、零尺寸值 | 报告对应错误 |
| `inout` 修饰局部 `var`、顶层 `var`、`struct` 成员 | 无错误 |
| `VArray` 实参传给 `CFunc`、`foreign` 或 `@C` 函数但未加 `inout` | 报告 `inout` 缺失 |
| `inout` 出现在普通函数调用 | 报告只能用于 CFunc 调用 |

### 7.4 编译标记

| 用例 | 期望 |
| :--- | :--- |
| `@C` 修饰类、接口、枚举、局部函数、泛型函数 | 报告位置错误 |
| `@CallingConv[CDECL]` 修饰 `foreign` 函数与 `foreign` 块 | 无错误；函数类型按 `CFunc` 处理，调用处需要 `unsafe` |
| `@CallingConv[STDCALL]`、`@CallingConv` 无参数 | 报告错误 |
| `@FastNative` 修饰普通函数 | 报告位置错误；启用 `cjcj/cffi:1.0` 且同一注解列表带 `@NoHeapAlloc` 的顶层函数除外 |
| `@Intrinsic` 修饰普通包函数、成员函数、局部函数 | 报告包限制或位置错误 |
| `@Intrinsic` 声明无函数体、返回类型显式 | 无错误 |
| headless 内部函数 `getTypeForTypeParameter`、`isSubtypeTypes` | 不受包限制 |
| `@Frozen` 修饰局部函数 | 报告位置错误 |
| `@Frozen` 修饰成员函数与属性 | 无错误 |
| `@OverflowWrapping` 修饰函数内的 `let x: Int8 = 1000` 字面量绑定 | 仍报告字面量范围错误 |
| `@OverflowWrapping` 后接 `@OverflowSaturating` | 允许，最后一个策略生效 |
| 常量折叠中的算术、负号与数值转换 | `throwing` 报告溢出；`wrapping` 与 `saturating` 按策略求值 |
| `@OverflowWrapping` 与 `@OverflowWrapping` 重复 | 报告重复注解错误 |
| `@Deprecated["old"]` 声明在另一包调用 | 产生警告 |
| `@Deprecated["old", strict: true]` 声明在另一包调用 | 产生错误 |
| 同一包中普通函数调用废弃函数 | 产生警告；只有位于同包 `@Deprecated` 声明内部才跳过 |
| 调用废弃宏 | 产生警告或错误，按宏声明的 `strict` 决定 |
| `DatabaseConfig.diagnostics` 关闭 deprecated 警告 | 不产生警告，`strict` 错误仍然产生 |
| 子类覆盖 `strict` 废弃函数但未标注 `@Deprecated` | 产生错误 |
| `@Deprecated` 参数为整数、`since` 为空串、`since` 不是 `x.y.z`、未知命名参数 | 报告参数错误 |
| `@Deprecated` 修饰非命名形参或没有默认值的命名形参 | 报告位置错误 |
| `@Attribute[State]`、`@Attribute["Binding"]` | HIR 与 `AnnotationMeta.attrs` 保存属性；宏 `getAttrs` 的读取放到 7.7 对照测试 |
| `@Annotation[target: [MemberFunction]]` 修饰 `public class` | 无错误 |
| `@Annotation` 无参数 | 允许全部位置 |
| `@Annotation` 修饰非 `class`、`abstract class`、`open class`、无 `const init` 类 | 报告错误 |
| `@Annotation` 修饰非 `public class` | 产生警告，类仍是合法注解 |
| 自定义注解 `@Marked` 用于允许位置 | 无错误 |
| 自定义注解 `@Marked` 用于 `target` 不允许的位置、局部变量、局部函数 | 报告位置错误 |
| `@EnsurePreparedToMock` 在普通模式 | 报告仅测试与 mock 模式可用 |
| `@EnsurePreparedToMock` 在 `--mock=runtime-error` | 接受注解，不生成准备代码 |
| `@ConstSafe` 在非 `std` 模块 | 报告仅 `std` 模块可用 |
| `@NonProduct` 修饰 `features` | 无错误；修饰其他声明报告错误 |
| `@When` 重复、嵌套、宏展开产物 | 重复与嵌套报告错误；宏展开产物报告错误 |
| `main` 上使用 `@Deprecated`、`@Frozen`、`@Annotation` | 报告位置错误 |
| `@Java*`、`@ObjC*`、`@Foreign*Name` 重复或参数形态错误 | 报告对应错误 |
| 默认总表下 `@Java[Pack: "p"]`、`@ObjC` 修饰类 | 不作为内置注解，按声明位置宏调用处理并报未定义宏（`name_res` 错误） |
| 启用 `cjmp/java:1.0` 后 `@Java*` 组 | 按内置注解解析，`Annotation.builtin` 为对应种类，无注解相关错误；`@ObjC*` 组仍不生效 |
| 启用 `cjmp/objc:1.0` 后 `@ObjC*` 组 | 按内置注解解析，`Annotation.builtin` 为对应种类，无注解相关错误；`@Java*` 组仍不生效 |
| 默认总表下 `@ForeignName`、`@ForeignGetterName`、`@ForeignSetterName` | 仍按内置注解处理，不受 feature 影响 |
| `opencj/global_embed_api` 下的 `@Java*`、`@ObjC*` | 不改变注解识别结果，仍按未生效处理 |

### 7.5 符号与视图

| 用例 | 期望 |
| :--- | :--- |
| `symbolAt` 位于 `CPointer`、`CString`、`CFunc`，或位于 `std.core` 包（或启用 `opencj/global_embed_api` 的普通包）的 `RawArray` | 返回 `.builtin_type` 符号 |
| 默认总表下普通包中的 `RawArray` | 不返回内置声明；启用 `opencj/global_embed_api` 后返回 `.builtin_type` |
| `definition` 位于内置类型与 `std.core.CPointer.read` | 类型返回逻辑声明；成员返回 `std.core` 扩展声明 |
| `hover` 位于内置类型与内置成员 | 显示类型与成员文档 |
| `completionsAt` 位于 `CPointer` 成员位置 | 包含 `isNull`、`read`、`write` 等，源码扩展与引导扩展按名称去重 |
| `references` 位于内置类型 | 返回源码中使用位置，不返回声明位置 |
| 用户声明 `class CPointer`、`class RawArray`、`class CString`、`class CFunc` | 类型位置与表达式位置都遮蔽内置名称 |
| 用户声明 `class VArray`、`class Int64` | 词法关键字不能被遮蔽，报告语法错误 |
| `VArray` 不出现在补全标签与导入路径中 | 只作为关键字与类型载荷存在 |

### 7.6 增量与重建

| 用例 | 期望 |
| :--- | :--- |
| 编辑普通源码后内置类型 `DefId` | 保持不变 |
| `gcTypes` 之后内置类型 `DefId` | 保持不变；复合类型 `TypeId` 由 `constructBuiltinType` 重新取得 |
| `gcTypes` 之后内置目录签名表引用的 `std.core` 类型 | 按固定 `DefId` 重建，不持有失效 `TypeId` |
| 源码版 `std.core` 替换引导包 | 内置类型句柄保持不变，源码扩展成员可见，签名表重建 |
| 目标标准库不提供 `Copyable` | `KnownDefs.copyable_iface` 保持 `null`，引导包不导出 `Copyable` |
| `@When` 条件变化 | 触发声明结构重建，内置目录不重建 |
| `wasm32-freestanding` 构建 | 不加载宿主文件，内置目录与注解静态检查可用 |
| `Database.deinit` | 内置目录内存全部释放 |

### 7.7 对照测试

对每个内置类型与注解建立正例、反例片段，使用 `/opt/cangjie` 或 `/home/yms/work/ci_sdk/cangjie` 的 `cjc` 编译，比较“是否报错”和“诊断类别”。错误文本允许不同，接受与拒绝的判定必须一致。`RawArray` 的可见性按 `opencj/global_embed_api` 对照：默认总表只比较 `std.core` 包内片段，启用后比较普通包片段；第二个位置实参形式按本设计放宽，只比较 `repeat:` 命名形式。对照用例额外覆盖：`@Attribute` 的 `getAttrs`/`hasAttr` 宏读取、`@Intrinsic` headless 函数、`@C struct` 静态成员与元组成员、`inout` 的 `VArray` 要求、`CPointer` 无内建下标、`@When` 宏展开错误，以及 `cjmp/java:1.0`/`cjmp/objc:1.0` 开关前后 Java/ObjC 注解组的解析差异。

## 八、实施顺序

1. `common` 与 `frontend`：`BuiltinAnnotation` 枚举与 `name_specs`、`Annotation.builtin`、`Annotation.is_compile_time_visible`、`lowerAnnotation` 填充；`common.features` 的内置 feature 注册、`Part.sema` 与 `default_parser_table`/`default_sema_table` 派生，`Parser.features` 与 `lowerFileWithFeatures`。`FeaturesDirective.annotations` 待实现。
2. 【已实现】`analysis/src/builtin/Catalog.zig`（`Core.zig` 为【未实现】）：不可变内置包、保留 `$builtin` 包身份、`is_preloaded`、固定 `DefId`、`KnownDefs` 句柄、安装与重建；`Database` 注册 `Database.packages`，派生 `sema_features`/`feature_set` 并扩展 `KnownDefsField` 与 `clearStdCoreKnownDefs`。
3. 【部分实现】`analysis/src/resolve` 与 `view/SymbolView.zig`：内置类型名称绑定、`RawArray` 的 `rawArrayVisible` 门控、类型位置遮蔽顺序与符号位置记录；`isTypeDefKind`/`isTypeOrPkgSymbol` 的 `.builtin_type` 分支【未实现】。
4. 【部分实现】`BuiltinType.zig` 与 `TypeCheck.zig`【未实现】；`CType` 判定、`VArray` 元素限制、`CFunc` 签名限制已在 `typeck/builtin_type.zig` 实现，构造入口在 `checker.zig`。
5. 【未实现】`analysis/src/builtin/Core.zig`：引导 `std.core` 表驱动声明；当前为 `PreloadIndex.bootstrapBuiltinCore`。
6. `analysis/src/typeck`：构造器重载、成员候选、下标候选、`RawArray` 与 `VArray` 构造形式、`CPointer` 与 `CString` 成员、`CFunc` Lambda 与调用。
7. `analysis/src/builtin/Annotations.zig`：描述表、位置与参数检查、`@C`、`@CallingConv`、`@FastNative`、`@Intrinsic`、`@Frozen`、`@Overflow*`、`@Deprecated`、`@Attribute`、`@Annotation`、`@EnsurePreparedToMock`、`@ConstSafe`、`@NonProduct`。
8. `analysis/src/typeck` 与 `subtype`：unsafe 上下文、`@C struct` 约束、`inout` 约束。
9. `analysis/src/view`：内置类型与成员的 hover、definition、completion、references、文档去重。
10. 测试与文档：单元测试、集成测试、对照测试、`analysis/APIs.md` 与 `结构设计草案.txt` 同步。

每一步完成后运行对应模块测试与 `zig fmt --check`，全部完成后运行 `common`、`frontend`、`analysis` 的完整测试和 `analysis build check`。
