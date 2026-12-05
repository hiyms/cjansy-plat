#!/usr/bin/env bash
# 用例驱动：按 `macro-rt/tests/ast_cases.txt` 用 ast-dump 生成缓冲区并交给调用方处理。
#
# 在仓库根目录执行。除 `CJ_SDK` 外的参数均为 `--case-file` 与 `--out-dir`。
set -euo pipefail

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
CASE_FILE="$REPO/macro-rt/tests/ast_cases.txt"
OUT_DIR="${1:-$REPO/scratch/astcases}"
AST_DUMP="$REPO/macro-rt/zig-out/bin/ast-dump"

if [[ ! -x "$AST_DUMP" ]]; then
    echo "缺少 $AST_DUMP，先执行 (cd macro-rt && zig build)" >&2
    exit 1
fi

rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR"

while IFS='|' read -r name kind source; do
    [[ -z "$name" ]] && continue
    # `\n` 代表真正的换行，用于多行字符串这类无法写在同一行里的片段。
    printf '%s\n' "${source//\\n/$'\n'}" >"$OUT_DIR/$name.cj"
    "$AST_DUMP" --kind "$kind" --source "$OUT_DIR/$name.cj" -o "$OUT_DIR/$name.bin" --features 'hw/effect:1.0,hw/rune_literal'
done <"$CASE_FILE"

echo "$OUT_DIR"
