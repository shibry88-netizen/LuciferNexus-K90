#!/usr/bin/env bash
# 编译 Zygisk 伴生 so（aarch64）。产物直接落到模块的 zygisk/ 目录。
set -euo pipefail
HERE=$(cd "$(dirname "$0")" && pwd)
NDK=${NDK:-/opt/ndk}
CXX="$NDK/toolchains/llvm/prebuilt/linux-x86_64/bin/aarch64-linux-android24-clang++"
OUT="$HERE/../zygisk/arm64-v8a.so"

[ -x "$CXX" ] || { echo "NDK not found: $CXX" >&2; exit 1; }
mkdir -p "$HERE/../zygisk"

"$CXX" -shared -fPIC -O2 -s \
    -fvisibility=hidden -fvisibility-inlines-hidden \
    -fno-exceptions -fno-rtti \
    -nostdlib++ \
    -Wl,--exclude-libs,ALL \
    -Wall -Wextra \
    -Wl,--gc-sections \
    -o "$OUT" \
    "$HERE/module.cpp" "$HERE/plthook.cpp" \
    -llog -ldl

echo "built: $OUT"
"$NDK/toolchains/llvm/prebuilt/linux-x86_64/bin/llvm-strip" --strip-unneeded "$OUT" 2>/dev/null || true
ls -lh "$OUT"
