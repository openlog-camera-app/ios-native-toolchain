#!/bin/bash
# Configures the iOS Swift frontend exactly as tools/swift_front_ios.sh does and then reads the result without
# building anything: the CMake cache values that decide assertion and optimisation levels, and the real command
# lines for one SwiftCompilerSources object and one swift-frontend object. A mixed build (C++ at -O2, the
# compiler's own Swift at -O0, or assertions on) is invisible in a binary and would explain a large slowdown.
set -uo pipefail
ROOT=$PWD
OUT=$ROOT/out-ios
SW=$HOME/sw/swift
CM=$HOME/sw/cmark
W=$HOME/work

echo "== sources"
if [ ! -d "$SW" ]; then
  mkdir -p "$HOME/sw" && cd "$HOME/sw"
  git clone --depth 1 https://github.com/swiftlang/swift.git -b swift-6.2.4-RELEASE swift || { echo "FATAL clone failed"; exit 1; }
  git clone --depth 1 https://github.com/swiftlang/swift-cmark.git -b release/6.2 cmark || git clone --depth 1 https://github.com/swiftlang/swift-cmark.git cmark
fi
[ -d "$SW" ] || { echo "FATAL no swift source"; exit 1; }
[ -d "$CM" ] || { echo "FATAL no cmark source"; exit 1; }
echo "swift: $(git -C "$SW" describe --tags --always 2>/dev/null || echo unknown)"
echo "cmark: $(git -C "$CM" describe --tags --always 2>/dev/null || echo unknown)"

echo "== stage B install"
mkdir -p "$OUT"
python3 - "$OUT" <<'PY'
import json, os, subprocess, sys
out = sys.argv[1]
tok = os.environ.get("GITHUB_TOKEN",""); repo = os.environ["GITHUB_REPOSITORY"]
run = os.environ.get("STAGE_B_RUN","48100523088")
r = subprocess.run(["curl","-sSL","-H","Authorization: Bearer "+tok,"-H","Accept: application/vnd.github+json",
                    "https://api.github.com/repos/%s/actions/runs/%s/artifacts" % (repo, run)], capture_output=True, text=True).stdout
ids = {a["name"]: a["id"] for a in json.loads(r).get("artifacts", [])}
name = "llvm-ios" if "llvm-ios" in ids else next(iter(ids), None)
print("artifact:", name, ids.get(name))
subprocess.run(["curl","-sSL","-H","Authorization: Bearer "+tok,"-H","Accept: application/vnd.github+json",
                "-o","/tmp/llvm.zip","https://api.github.com/repos/%s/actions/artifacts/%d/zip" % (repo, ids[name])], check=True)
subprocess.run(["unzip","-qo","/tmp/llvm.zip","-d",out], check=True)
PY
[ -f "$OUT/lib/cmake/llvm/LLVMConfig.cmake" ] || { echo "FATAL stage B install missing LLVMConfig.cmake"; ls "$OUT" | head; exit 1; }

echo "== cmark (needed by configure)"
IOSC=(-DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT=iphoneos -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=15.0
  -DCMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY "-DCMAKE_C_FLAGS=-include $ROOT/od_prelude.h" "-DCMAKE_CXX_FLAGS=-include $ROOT/od_prelude.h")
cmake -S "$CM" -B "$W/b-cmark" -G Ninja -DCMAKE_BUILD_TYPE=Release "${IOSC[@]}" -DCMARK_TESTS=OFF -DCMARK_SHARED=OFF -DCMAKE_MACOSX_BUNDLE=OFF -DCMAKE_INSTALL_PREFIX="$W/cmark-ios" > /tmp/cmarkconf.log 2>&1
echo "cmark configure rc=$? (see /tmp/cmarkconf.log)"

echo "== swift configure (no build)"
mkdir -p "$W/nativeswift"
cmake -S "$SW" -B "$W/b-sw" -G Ninja -DCMAKE_BUILD_TYPE=Release "${IOSC[@]}" \
  -DUUID_LIBRARY=$(xcrun --sdk iphoneos --show-sdk-path)/usr/lib/libSystem.tbd -DUUID_INCLUDE_DIR=$(xcrun --sdk iphoneos --show-sdk-path)/usr/include -DLLVM_BUILD_LIBRARY_DIR="$OUT/lib" -DLLVM_BUILD_MAIN_SRC_DIR="$HOME/sw/llvm-project/llvm" -DLLVM_BUILD_MAIN_INCLUDE_DIR="$HOME/sw/llvm-project/llvm/include" -DLLVM_BUILD_BINARY_DIR="$OUT" -DLLVM_BUILD_INCLUDE_DIR="$OUT/include" -DLLVM_BUILD_ROOT="$OUT" -DLLVM_DIR="$OUT/lib/cmake/llvm" -DClang_DIR="$OUT/lib/cmake/clang" \
  -DLLVM_NATIVE_TOOL_DIR="$OUT/bin" -DLLVM_TABLEGEN="$OUT/bin/llvm-tblgen" -DCLANG_TABLEGEN="$OUT/bin/clang-tblgen" \
  -DSWIFT_NATIVE_LLVM_TOOLS_PATH="$OUT/bin" -DSWIFT_NATIVE_CLANG_TOOLS_PATH="$OUT/bin" -DSWIFT_NATIVE_SWIFT_TOOLS_PATH="$W/nativeswift" \
  -DSWIFT_PATH_TO_CMARK_SOURCE="$CM" -DSWIFT_PATH_TO_CMARK_BUILD="$W/b-cmark" -DSWIFT_PATH_TO_LIBDISPATCH_SOURCE="$HOME/sw/swift-corelibs-libdispatch" \
  -DSWIFT_INCLUDE_TOOLS=ON -DSWIFT_BUILD_STDLIB=OFF -DSWIFT_BUILD_SDK_OVERLAY=OFF -DSWIFT_BUILD_DYNAMIC_STDLIB=OFF -DSWIFT_BUILD_STATIC_STDLIB=OFF \
  -DSWIFT_BUILD_DYNAMIC_SDK_OVERLAY=OFF -DSWIFT_BUILD_STATIC_SDK_OVERLAY=OFF -DSWIFT_BUILD_REMOTE_MIRROR=OFF -DSWIFT_BUILD_SOURCEKIT=OFF \
  -DSWIFT_INCLUDE_TESTS=OFF -DSWIFT_INCLUDE_DOCS=OFF -DSWIFT_BUILD_SWIFT_SYNTAX=OFF -DSWIFT_BUILD_EXAMPLES=OFF \
  -DSWIFT_HOST_VARIANT_SDK=IOS -DSWIFT_HOST_VARIANT_ARCH=arm64 -DSWIFT_HOST_TRIPLE=arm64-apple-ios15.0 -DSWIFT_PRIMARY_VARIANT_SDK=IOS -DSWIFT_PRIMARY_VARIANT_ARCH=arm64 \
  -DSWIFT_SDKS=IOS -DSWIFT_ENABLE_BACKTRACING=OFF -DSWIFT_ENABLE_DISPATCH=OFF -DSWIFT_ENABLE_REFLECTION=OFF -DSWIFT_ENABLE_EXPERIMENTAL_CONCURRENCY=OFF \
  -DBOOTSTRAPPING_MODE=HOSTTOOLS -DCMAKE_MACOSX_BUNDLE=OFF -DCMAKE_Swift_COMPILER_TARGET=arm64-apple-ios15.0 > /tmp/swiftconf.log 2>&1
echo "CONFIGURE_RC=$?"
tail -20 /tmp/swiftconf.log
[ -f "$W/b-sw/build.ninja" ] || { echo "FATAL no build.ninja"; exit 1; }

echo "== the values that decide speed"
for k in SWIFT_ENABLE_ASSERTIONS SWIFT_ASSERTIONS LLVM_ENABLE_ASSERTIONS CMAKE_BUILD_TYPE SWIFT_BUILD_TYPE SWIFT_ENABLE_SWIFT_IN_SWIFT SWIFT_STDLIB_ASSERTIONS; do
  v=$(grep -m1 "^$k:" "$W/b-sw/CMakeCache.txt" 2>/dev/null)
  echo "  ${v:-$k: <absent from cache>}"
done
echo "== subproject build types"
grep -E '^CMAKE_BUILD_TYPE:' "$W/b-sw/CMakeCache.txt"

echo "== real compile command for one swift-frontend object"
ninja -C "$W/b-sw" -t commands 2>/dev/null | grep -m2 'libswiftAST\|libswiftFrontend' | cut -c1-600
echo "== real compile command for one SwiftCompilerSources object"
ninja -C "$W/b-sw" -t commands 2>/dev/null | grep -m2 'SwiftCompilerSources\|swiftCompilerSources' | cut -c1-600
echo "== how many commands carry -O0 vs -O2"
ninja -C "$W/b-sw" -t commands 2>/dev/null | grep -c -- ' -O0 ' || true
ninja -C "$W/b-sw" -t commands 2>/dev/null | grep -c -- ' -O2' || true
echo "== assertion defines on a real line"
ninja -C "$W/b-sw" -t commands 2>/dev/null | grep -m3 -oE 'SWIFT_ASSERTIONS[^ ]*|NDEBUG|-DSWIFT_ENABLE_ASSERTIONS[^ ]*' | sort -u
