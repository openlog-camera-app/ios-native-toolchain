#!/bin/bash
# Swift includes "llvm/Config/config.h", which LLVM marks private and never installs, so it only exists in an LLVM
# build tree. When stage B ran in an earlier run there is no build tree, and a frontend build or the wrapper link
# then dies on "'llvm/Config/config.h' file not found". Configuring LLVM generates the Config headers without
# building anything, so regenerate them into the install and copy them in.
#
# Usage: ensure_llvm_config_headers.sh <llvm install prefix> <native tool dir>
set -uo pipefail
OUT=${1:?usage: ensure_llvm_config_headers.sh <install prefix> <native bin dir>}
NATIVE=${2:-$OUT/bin}
[ -e $OUT/include/llvm/Config/config.h ] && { echo "llvm/Config/config.h already present in $OUT"; exit 0; }
SRC=${LLVM_SOURCE:-$HOME/sw/llvm-project}
W=$(dirname "$OUT")/llvm-config-gen
echo "=== generating LLVM Config headers from $SRC (configure only, nothing is built)"
cmake -S "$SRC/llvm" -B "$W" -G Ninja -DCMAKE_BUILD_TYPE=Release \
  -DLLVM_TARGETS_TO_BUILD=AArch64 -DLLVM_ENABLE_PROJECTS=clang -DLLVM_INCLUDE_TESTS=OFF -DLLVM_INCLUDE_EXAMPLES=OFF \
  -DLLVM_INCLUDE_BENCHMARKS=OFF -DLLVM_INCLUDE_DOCS=OFF -DLLVM_ENABLE_ZLIB=OFF -DLLVM_ENABLE_ZSTD=OFF -DLLVM_ENABLE_LIBXML2=OFF \
  -DLLVM_ENABLE_LIBEDIT=OFF -DLLVM_ENABLE_TERMINFO=OFF -DLLVM_ENABLE_PLUGINS=OFF -DLLVM_ENABLE_BACKTRACES=OFF \
  -DLLVM_ENABLE_CRASH_OVERRIDES=OFF -DCLANG_ENABLE_ARCMT=OFF -DCLANG_ENABLE_STATIC_ANALYZER=OFF -DCLANGD_BUILD_XPC=OFF \
  -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT=iphoneos -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=15.0 \
  -DCMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY -DLLVM_TABLEGEN="$NATIVE/llvm-tblgen" -DCLANG_TABLEGEN="$NATIVE/clang-tblgen" \
  -DLLVM_NATIVE_TOOL_DIR="$NATIVE" -DLLVM_HOST_TRIPLE=arm64-apple-ios15.0 -DCMAKE_MACOSX_BUNDLE=OFF 2>&1 | tail -15
for d in llvm clang; do
  mkdir -p "$OUT/include/$d/Config"
  for h in "$W/include/$d/Config"/*.h; do
    [ -e "$h" ] || continue
    [ -e "$OUT/include/$d/Config/$(basename "$h")" ] || cp "$h" "$OUT/include/$d/Config/"
  done
done
ls "$OUT/include/llvm/Config" 2>/dev/null | head -10
[ -e "$OUT/include/llvm/Config/config.h" ] || { echo "FATAL still no llvm/Config/config.h after configuring LLVM"; exit 1; }
