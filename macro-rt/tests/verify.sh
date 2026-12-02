#!/usr/bin/env bash
# 宏展开实现的整体验证脚本。
#
# 需要：/home/yms/work/ci_sdk/cangjie 中的 cjc 1.3.0-alpha；在仓库根目录执行。
# 运行时输出关键结论：engine integration ok、归档断言通过、product_text=[class Generated { }]、
# product_text=[inject_ var a_gen_var = 1]、product_text=[J"a{b}c"]、cjc 基线的 ClassDecl: Generated。
set -euo pipefail

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
SDK="${CJ_SDK:-/home/yms/work/ci_sdk/cangjie}"
OUT="$REPO/scratch/macroprobe/out_probe"
SHIM_LIB="$REPO/macro-shim/zig-out/lib"
RUNTIME_LIB="$SDK/runtime/lib/linux_x86_64_cjnative"
SDK_LIB="$SDK/lib/linux_x86_64_cjnative"

cd "$REPO"

echo "[1/10] common 单元测试"
(cd common && zig build test)

echo "[2/10] frontend 单元测试"
(cd frontend && zig build test)

echo "[3/10] analysis 单元测试与两种目标的检查"
(cd analysis && zig build test && zig build check && zig build check -Dtarget=wasm32-freestanding)

echo "[4/10] macro-shim 单元测试与归档断言"
(cd macro-shim && zig build test)

echo "[5/10] macro-rt 单元测试、检查与构建"
(cd macro-rt && zig build test && zig build check && zig build)

echo "[6/10] 五个模块的格式检查"
for module in common frontend analysis macro-rt macro-shim; do
    (cd "$module" && zig fmt --check src build.zig)
done

echo "[7/10] 生成的绑定与 schema 摘要一致"
(cd macro-rt && sha256sum -c src/ast/gen/schema.sha256)

echo "[8/10] 重链接 libcangjie-std-ast.so 并编译探针宏包"
(cd macro-shim && zig build relink -Dcangjie-sdk="$SDK")
mkdir -p "$OUT"
(
    cd macro-rt/tests/macroprobe
    LD_LIBRARY_PATH="$SHIM_LIB:$RUNTIME_LIB:$SDK_LIB" \
        "$SDK/bin/cjc" --compile-macro define/define.cj --output-dir "$OUT" -L "$SHIM_LIB"
)

echo "[9/10] worker 端到端展开与 cjc 基线"
export LD_LIBRARY_PATH="$SHIM_LIB:$RUNTIME_LIB:$SDK_LIB"
"$REPO/macro-rt/zig-out/bin/expand-probe" \
    --worker "$REPO/macro-rt/zig-out/bin/macro-rt-worker" \
    --runtime-lib "$RUNTIME_LIB/libcangjie-runtime.so" \
    --macro-lib "define=$OUT/lib-macro_define.so" \
    --name GenClass --package define
"$REPO/macro-rt/zig-out/bin/expand-probe" \
    --worker "$REPO/macro-rt/zig-out/bin/macro-rt-worker" \
    --runtime-lib "$RUNTIME_LIB/libcangjie-runtime.so" \
    --macro-lib "define=$OUT/lib-macro_define.so" \
    --name Outer --package define --input "@GenVar" --binding GenVar=define
# 恒等宏 `M` 把输入原样交回：`J"..."` 必须端到端保持单个 `JSTRING_LITERAL`。
# 它同时验证输入侧取值（`common.token.value`）、线格式数值 148 与产物重新渲染。
JSTRING_OUT="$REPO/scratch/macroprobe/jstring.txt"
"$REPO/macro-rt/zig-out/bin/expand-probe" \
    --worker "$REPO/macro-rt/zig-out/bin/macro-rt-worker" \
    --runtime-lib "$RUNTIME_LIB/libcangjie-runtime.so" \
    --macro-lib "define=$OUT/lib-macro_define.so" \
    --name M --package define --input 'J"a{b}c"' >"$JSTRING_OUT" 2>&1
grep -q 'product_text=\[J"a{b}c"\]' "$JSTRING_OUT"
grep -q 'jstring_literal a{b}c' "$JSTRING_OUT"
unset LD_LIBRARY_PATH
BASELINE_DUMP="$REPO/scratch/macroprobe/baseline_dump.txt"
LD_LIBRARY_PATH="$RUNTIME_LIB:$SDK_LIB" \
    "$SDK/bin/cjc" macro-rt/tests/macroprobe/consumer/app.cj \
    --import-path "$OUT" -L "$OUT" --output-dir "$REPO/scratch/macroprobe/baseline" \
    --dump-ast --dump-to-screen >"$BASELINE_DUMP" 2>/dev/null
grep -m1 "ClassDecl: Generated" "$BASELINE_DUMP"

echo "[10/10] std.deriving 的 @Derive[ToString] 经 worker 展开"
# 宏包由 cjc 链接时按 SONAME 查找 libcangjie-std-ast.so，必须用 shim 的同名动态库顶替。
DERIVE_LIB="$RUNTIME_LIB/libcangjie-std-deriving.so"
DERIVE_INPUT='public class Point {
    public Point(public var x: Int64, public var y: Int64) {}
}'
DERIVE_OUT="$REPO/scratch/deriving/derive.txt"
mkdir -p "$REPO/scratch/deriving"
LD_LIBRARY_PATH="$SHIM_LIB:$RUNTIME_LIB:$SDK_LIB" \
    LD_PRELOAD="$SHIM_LIB/libcangjie-std-ast.so" \
    "$REPO/macro-rt/zig-out/bin/expand-probe" \
    --worker "$REPO/macro-rt/zig-out/bin/macro-rt-worker" \
    --runtime-lib "$RUNTIME_LIB/libcangjie-runtime.so" \
    --macro-lib "std.deriving=$DERIVE_LIB" \
    --name Derive --package std.deriving --attr ToString \
    --input "$DERIVE_INPUT" >"$DERIVE_OUT" 2>&1
grep -q "call Derive \[0\.\." "$DERIVE_OUT"
grep -q "expand" "$DERIVE_OUT"
grep -q "extend Point <: ToString" "$DERIVE_OUT"
grep -q "public func toString(): String" "$DERIVE_OUT"
grep -q 'sb.append("Point")' "$DERIVE_OUT"
sed -n '/^product_text=/,/^root_tokens/p' "$DERIVE_OUT" | head -12
echo "verify ok"
