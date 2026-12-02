#!/usr/bin/env bash
# `macro-rt` AST 编码产物的独立校验：用 flatc 按 `schema/StdAstFormat.fbs` 转换每个产物。
#
# flatc 是与我们无关的第二套实现；它解析失败或崩溃说明编码产物本身不合法。
# 用例表只有 `tests/ast_cases.txt` 一份，缓冲区由 `ast_cases.sh` 生成。
# 在仓库根目录执行。`CJ_SDK` 不参与本脚本。
set -euo pipefail

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
SCHEMA="$REPO/macro-rt/schema/StdAstFormat.fbs"
CASES="$REPO/scratch/astcases"
OUT="$REPO/scratch/astcheck"

if ! command -v flatc >/dev/null; then
    echo "缺少 flatc" >&2
    exit 1
fi

rm -rf "$OUT"
mkdir -p "$OUT"
bash "$REPO/macro-rt/tests/ast_cases.sh" "$CASES" >/dev/null

fail=0
for bin in "$CASES"/*.bin; do
    name="$(basename "$bin" .bin)"
    log="$OUT/$name.log"
    # flatc 对 schema 的字段名大小写有告警，成功时也写 stderr；失败时再打印。
    if ! flatc -t --raw-binary --size-prefixed --strict-json -o "$OUT" "$SCHEMA" -- "$bin" >"$log" 2>&1; then
        echo "失败 $name：flatc 退出码非零"
        sed -n 1,5p "$log"
        fail=1
        continue
    fi
    echo "通过 $name"
done

if [[ "$fail" -ne 0 ]]; then
    echo "flatc 校验未全部通过"
    exit 1
fi
echo "flatc 校验通过"
