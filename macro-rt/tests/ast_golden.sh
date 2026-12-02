#!/usr/bin/env bash
# 字段级对照：把每个用例经 flatc 解出的 JSON 与 `tests/golden/<case>.json` 逐字节比较。
#
# 用例表只有 `tests/ast_cases.txt` 一份，缓冲区由 `ast_cases.sh` 生成。两套结构校验
# （官方 verifier、flatc 退出码）只能证明缓冲区能被 schema 解析，本脚本才是字段值的回归。
# `--update` 重新生成 golden，仅用于维护：更新后必须人工核对关键字段再提交，不得用它
# 掩盖编码器的字段错误。
# 在仓库根目录执行。
set -euo pipefail

REPO="$(cd "$(dirname "$0")/../.." && pwd)"
SCHEMA="$REPO/macro-rt/schema/StdAstFormat.fbs"
GOLDEN="$REPO/macro-rt/tests/golden"
WORK="$REPO/scratch/astgolden"
CASES="$REPO/scratch/astcases"
CASE_FILE="$REPO/macro-rt/tests/ast_cases.txt"

update=0
for arg in "$@"; do
    case "$arg" in
        --update) update=1 ;;
        *)
            echo "未知参数 $arg（只支持 --update）" >&2
            exit 2
            ;;
    esac
done

if ! command -v flatc >/dev/null; then
    echo "缺少 flatc" >&2
    exit 1
fi

rm -rf "$WORK"
mkdir -p "$WORK/actual"
bash "$REPO/macro-rt/tests/ast_cases.sh" "$CASES" >/dev/null

if [[ "$update" -eq 1 ]]; then
    rm -rf "$GOLDEN"
    mkdir -p "$GOLDEN"
fi

fail=0
count=0
while IFS='|' read -r name _kind _source; do
    [[ -z "$name" ]] && continue
    count=$((count + 1))
    bin="$CASES/$name.bin"
    log="$WORK/$name.log"
    # flatc 对 schema 的字段名大小写有告警，成功时也写 stderr；失败时再打印。
    if ! flatc -t --raw-binary --size-prefixed --strict-json -o "$WORK/actual" "$SCHEMA" -- "$bin" >"$log" 2>&1; then
        echo "失败 $name：flatc 退出码非零"
        sed -n 1,5p "$log"
        fail=1
        continue
    fi
    actual="$WORK/actual/$name.json"
    expected="$GOLDEN/$name.json"
    if [[ "$update" -eq 1 ]]; then
        cp "$actual" "$expected"
        continue
    fi
    if [[ ! -f "$expected" ]]; then
        echo "失败 $name：缺少 $expected（用 --update 生成后人工核对）"
        fail=1
        continue
    fi
    if ! diff -u "$expected" "$actual"; then
        echo "失败 $name：与 golden 不一致"
        fail=1
        continue
    fi
    echo "通过 $name"
done <"$CASE_FILE"

if [[ "$update" -eq 1 ]]; then
    echo "已重新生成 $GOLDEN（$count 个用例）；请人工核对关键字段后再提交"
    exit 0
fi

if [[ "$fail" -ne 0 ]]; then
    echo "golden 对照未全部通过"
    exit 1
fi

# 用例被删除后残留的 golden 会让「数量一致」这一约束悄悄失效，这里一并报告。
declare -A case_names=()
while IFS='|' read -r name _kind _source; do
    [[ -n "$name" ]] && case_names["$name"]=1
done <"$CASE_FILE"
for expected in "$GOLDEN"/*.json; do
    [[ -e "$expected" ]] || continue
    name="$(basename "$expected" .json)"
    if [[ -z "${case_names[$name]:-}" ]]; then
        echo "失败 $name：golden 存在但用例表里没有"
        fail=1
    fi
done

if [[ "$fail" -ne 0 ]]; then
    echo "golden 对照未全部通过"
    exit 1
fi
echo "golden 对照通过：$count 个用例"
