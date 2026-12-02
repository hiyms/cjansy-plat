#!/bin/sh
# 比较临时生成的绑定与入库文件；不一致时打印 diff 并以非零退出。
#
# 用法：gen_check.sh <生成物> <入库文件>
# 由 `zig build gen-check` 调用，用于发现 schema 变更后忘记重新生成的情况。
set -eu
if cmp -s "$1" "$2"; then
    exit 0
fi

echo "入库的 $2 与按 schema 重新生成的结果不一致，运行 zig build gen-ast 更新：" >&2
diff -u "$2" "$1" >&2 || true
exit 1
