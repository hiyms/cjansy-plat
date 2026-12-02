#!/bin/sh
# 把 `sha256sum` 的输出转成 `src/ast/gen/schema_digest.zig` 的源码，写到标准输出。
#
# 用法：schema_digest.sh <sha256sum 输出文件>
# 输出形如 `pub const sha256 = "<hex>";`，供单元测试与编译期计算的摘要比对。
set -eu
printf 'pub const sha256 = "%s";\n' "$(cut -d' ' -f1 "$1")"
