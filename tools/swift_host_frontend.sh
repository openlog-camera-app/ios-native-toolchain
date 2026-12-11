#!/bin/bash
# Job B: macOS host swift-frontend from the same 6.1.2 checkout as odswift, then emit the iOS stdlib
# module from the interface and prove it with a -O probe plus a control compile with no module.
set -uo pipefail
ROOT=$PWD
X=$(ls -d /Applications/Xcode_16.4.app 2>/dev/null || ls -d /Applications/Xcode_*.app | sort -V | tail -1)
sudo xcode-select -s "$X"; xcodebuild -version
# Do NOT brew install anything here: on this image brew decides to build llvm and python from
# source as ccache dependencies and eats the whole job. ninja/cmake ship with the runner; ccache
# is optional and only used when the image already provides it.
which ninja cmake >/dev/null || { echo "ninja/cmake missing from the runner image"; exit 1; }
LAUNCH=(-DCMAKE_EXPORT_COMPILE_COMMANDS=OFF)  # never empty: bash 3.2 + set -u chokes on "${LAUNCH[@]}"
if command -v ccache >/dev/null; then
  export CCACHE_DIR=${CCACHE_DIR:-$HOME/ccache-sw}; mkdir -p "$CCACHE_DIR"; ccache -M 4G || true
  echo "ccache: $(ccache --version | head -1)"
else
  echo "ccache: not on the image, building without a compiler cache"
fi
S=$HOME/sw; W=$HOME/work; LLVM=$ROOT/swhost-llvm; OUT=$ROOT/swhost
mkdir -p $W $OUT/Swift.swiftmodule
SDK=$(xcrun --sdk iphoneos --show-sdk-path)
IF=$SDK/usr/lib/swift/Swift.swiftmodule/arm64-apple-ios.swiftinterface
echo "SDK=$SDK"; echo "swift source tag: $(git -C $S/swift describe --tags --always 2>/dev/null)"
ls -la "$IF" || exit 1
ls $LLVM/lib/cmake/llvm/LLVMConfig.cmake || { echo "no LLVM install from job A"; exit 1; }

echo "=== cmark (macOS host)"
cmake -S $S/cmark -B $W/b-cmark-host -G Ninja -DCMAKE_BUILD_TYPE=Release -DCMARK_TESTS=OFF -DCMARK_SHARED=OFF "${LAUNCH[@]}" 2>&1 | tail -3 || exit 1
ninja -C $W/b-cmark-host 2>&1 | tail -3

echo "=== host swift-frontend"
T1=$(date +%s)
cmake -S $S/swift -B $W/b-host -G Ninja -DCMAKE_BUILD_TYPE=Release "${LAUNCH[@]}" \
  -DLLVM_DIR=$LLVM/lib/cmake/llvm -DClang_DIR=$LLVM/lib/cmake/clang \
  -DSWIFT_PATH_TO_CMARK_SOURCE=$S/cmark -DSWIFT_PATH_TO_CMARK_BUILD=$W/b-cmark-host \
  -DSWIFT_PATH_TO_LIBDISPATCH_SOURCE=$S/swift-corelibs-libdispatch \
  -DSWIFT_INCLUDE_TOOLS=ON -DSWIFT_BUILD_STDLIB=OFF -DSWIFT_BUILD_SDK_OVERLAY=OFF \
  -DSWIFT_BUILD_DYNAMIC_STDLIB=OFF -DSWIFT_BUILD_STATIC_STDLIB=OFF \
  -DSWIFT_BUILD_DYNAMIC_SDK_OVERLAY=OFF -DSWIFT_BUILD_STATIC_SDK_OVERLAY=OFF \
  -DSWIFT_BUILD_REMOTE_MIRROR=OFF -DSWIFT_BUILD_SOURCEKIT=OFF -DSWIFT_INCLUDE_TESTS=OFF \
  -DSWIFT_INCLUDE_DOCS=OFF -DSWIFT_BUILD_SWIFT_SYNTAX=OFF -DSWIFT_BUILD_EXAMPLES=OFF \
  -DSWIFT_ENABLE_BACKTRACING=OFF -DSWIFT_ENABLE_REFLECTION=OFF 2>&1 | tail -25
echo "CONFIGURE_RC=${PIPESTATUS[0]}"
[ -f $W/b-host/build.ninja ] || { echo "no build.ninja for the host frontend"; exit 1; }
ninja -C $W/b-host swift-frontend 2>&1 | tail -25
echo "HOST_RC=${PIPESTATUS[0]} HOST_SECS=$(( $(date +%s) - T1 ))"
HF=$W/b-host/bin/swift-frontend
$HF -version || exit 1

echo "=== emit the stdlib module at -Onone with the interface's own recorded flags"
FLAGS=$(grep -m1 '^// swift-module-flags:' "$IF" | sed 's#^// swift-module-flags: ##' | sed 's/ -O / /; s/ -O$//')
echo "FLAGS=$FLAGS"
T2=$(date +%s)
# shellcheck disable=SC2086
$HF -emit-module -parse-as-library -emit-module-path $OUT/Swift.swiftmodule/arm64-apple-ios.swiftmodule \
  -module-cache-path /tmp/mc -sdk "$SDK" -resource-dir $W/b-host/lib/swift $FLAGS "$IF" 2>&1 | tail -8
echo "MOD_RC=${PIPESTATUS[0]} MOD_SECS=$(( $(date +%s) - T2 ))"
ls -la $OUT/Swift.swiftmodule/ 2>/dev/null; du -h $OUT/Swift.swiftmodule/arm64-apple-ios.swiftmodule 2>/dev/null

echo "=== decisive test 1: our frontend at -O WITH our module"
mkdir -p t && cat > t/main.swift <<'SW'
public func probe() -> String {
  if #available(iOS 16.0, *) { return "new" }
  return "old"
}
SW
$HF -c -module-cache-path /tmp/mc2 -target arm64-apple-ios15.0 -sdk "$SDK" -resource-dir $W/b-host/lib/swift \
  -module-name OptProbe -O -enable-objc-interop -swift-version 5 -runtime-compatibility-version none \
  -I $OUT -Xcc -isysroot -Xcc "$SDK" t/main.swift -o /tmp/probe.o 2>&1 | tail -10
echo "PROBE_RC=${PIPESTATUS[0]}"
ls -la /tmp/probe.o 2>/dev/null

echo "=== decisive test 2 (control): same compile, no module, expect the Int32 diagnostic"
$HF -c -module-cache-path /tmp/mc3 -target arm64-apple-ios15.0 -sdk "$SDK" -resource-dir $W/b-host/lib/swift \
  -module-name OptProbe2 -O -enable-objc-interop -swift-version 5 -runtime-compatibility-version none \
  -Xcc -isysroot -Xcc "$SDK" t/main.swift -o /tmp/probe2.o 2>&1 | tail -8
echo "CONTROL_RC=${PIPESTATUS[0]}"
command -v ccache >/dev/null && ccache -s | head -5
