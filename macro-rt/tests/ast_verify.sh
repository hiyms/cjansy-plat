#!/usr/bin/env bash
# 用 flatbuffers 官方 verifier 校验 `macro-rt` 的 AST 产物，并用 `astverify dump` 检查根节点。
#
# 首先生成 C++ 绑定（flatc --cpp），再编译 `tests/astverify/astverify.cpp`，然后逐个用例校验。
# 用例表只有 `tests/ast_cases.txt` 一份，缓冲区由 `ast_cases.sh` 生成；dump 输出存到
# `scratch/astverify/<case>.dump.txt` 便于排查。
# 需要 flatc 与 C++ 编译器；在仓库根目录执行。
set -euo pipefail

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
SCHEMA="$REPO/macro-rt/schema/StdAstFormat.fbs"
WORK="$REPO/scratch/astverify"
GEN="$WORK/gen"
BIN="$WORK/astverify"
CASES="$REPO/scratch/astcases"
CASE_FILE="$REPO/macro-rt/tests/ast_cases.txt"

# 由用例表的 kind 推导根 `root_type` 名称（schema 的 `AnyNode` 联合分支）。
# 根 `ast_kind` 的具体取值随源码而定，脚本只断言它非空。
root_type_of() {
    case "$1" in
        expr) printf 'EXPR' ;;
        decl) printf 'DECL' ;;
        type) printf 'TYPE' ;;
        pattern) printf 'PATTERN' ;;
        file) printf 'FILE' ;;
        annotation) printf 'ANNOTATION' ;;
        *) return 1 ;;
    esac
}

rm -rf "$WORK"
mkdir -p "$GEN"
if ! flatc --cpp -o "$GEN" "$SCHEMA" >"$WORK/flatc-cpp.log" 2>&1; then
    echo "flatc --cpp 失败" >&2
    sed -n 1,5p "$WORK/flatc-cpp.log" >&2
    exit 1
fi
g++ -O0 -g -std=c++17 -fno-inline -rdynamic -DFLATBUFFERS_DEBUG_VERIFICATION_FAILURE -I/usr/include -I"$GEN" -o "$BIN" "$REPO/macro-rt/tests/astverify/astverify.cpp"

bash "$REPO/macro-rt/tests/ast_cases.sh" "$CASES" >/dev/null

fail=0
while IFS='|' read -r name kind _source; do
    [[ -z "$name" ]] && continue
    bin="$CASES/$name.bin"
    if ! "$BIN" verify "$bin" >"$WORK/$name.verify.txt"; then
        echo "失败 $name：verifier 拒绝"
        cat "$WORK/$name.verify.txt"
        fail=1
        continue
    fi
    dump="$WORK/$name.dump.txt"
    if ! "$BIN" dump "$bin" >"$dump"; then
        echo "失败 $name：astverify dump 退出码非零"
        fail=1
        continue
    fi
    if ! grep -Eq '^ast_kind=.+$' "$dump"; then
        echo "失败 $name：dump 输出缺少根 ast_kind"
        fail=1
        continue
    fi
    if ! expected="$(root_type_of "$kind")"; then
        echo "失败 $name：未知 kind $kind"
        fail=1
        continue
    fi
    if ! grep -qxF "root_type=$expected" "$dump"; then
        echo "失败 $name：dump 根类型不是 $expected"
        grep -m1 '^root_type=' "$dump" || true
        fail=1
        continue
    fi
    echo "通过 $name"
done <"$CASE_FILE"

if [[ "$fail" -ne 0 ]]; then
    echo "verifier 校验未全部通过"
    exit 1
fi
echo "verifier 校验通过"
