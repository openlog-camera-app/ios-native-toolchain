#!/bin/bash
# Stage B (host variant): builds a macOS host swift-frontend from the same 6.1.2 checkout as odswift,
# then emits the binary Swift.swiftmodule for arm64-apple-ios from the SDK's Swift.swiftinterface using
# the interface's own module flags. That module is what lets the on-device frontend skip the stdlib
# interface build, which is both the -O blocker and a 297-second memory-hungry compile on a phone.
set -uo pipefail
ROOT=$PWD
X=$(ls -d /Applications/Xcode_16.4.app 2>/dev/null || ls -d /Applications/Xcode_*.app | sort -V | tail -1)
sudo xcode-select -s "$X"; xcodebuild -version
export CCACHE_DIR=${CCACHE_DIR:-$HOME/ccache-sw}
mkdir -p "$CCACHE_DIR"; ccache -M 4G || true
which ninja cmake ccache >/dev/null || brew install ninja ccache cmake
S=$HOME/sw; W=$HOME/work; mkdir -p $W
OUT=$ROOT/swhost; mkdir -p $OUT/Swift.swiftmodule
LAUNCH=(-DCMAKE_C_COMPILER_LAUNCHER=ccache -DCMAKE_CXX_COMPILER_LAUNCHER=ccache)
SDK=$(xcrun --sdk iphoneos --show-sdk-path)
IF=$SDK/usr/lib/swift/Swift.swiftmodule/arm64-apple-ios.swiftinterface
echo "SDK=$SDK"; ls -la "$IF" || exit 1
git -C $S/swift log -1 --oneline | head -1
echo "swift source tag: $(git -C $S/swift describe --tags --always 2>/dev/null)"

echo "=== native LLVM + clang libs (macOS host)"
cmake -S $S/llvm-project/llvm -B $W/b-nat -G Ninja -DCMAKE_BUILD_TYPE=Release -DLLVM_TARGETS_TO_BUILD=AArch64 \
  -DLLVM_ENABLE_PROJECTS="clang" -DLLVM_ENABLE_ZLIB=OFF -DLLVM_ENABLE_ZSTD=OFF -DLLVM_ENABLE_LIBXML2=OFF \
  -DLLVM_INCLUDE_TESTS=OFF "${LAUNCH[@]}" 2>&1 | tail -5 || exit 1
T0=$(date +%s)
ninja -C $W/b-nat llvm-tblgen llvm-min-tblgen clang-tblgen llvm-libraries clang-libraries 2>&1 | tail -5
echo "NAT_RC=${PIPESTATUS[0]} NAT_SECS=$(( $(date +%s) - T0 ))"

echo "=== cmark (macOS host)"
cmake -S $S/cmark -B $W/b-cmark-host -G Ninja -DCMAKE_BUILD_TYPE=Release -DCMARK_TESTS=OFF -DCMARK_SHARED=OFF "${LAUNCH[@]}" 2>&1 | tail -3 || exit 1
ninja -C $W/b-cmark-host 2>&1 | tail -3

echo "=== host swift-frontend"
T1=$(date +%s)
cmake -S $S/swift -B $W/b-host -G Ninja -DCMAKE_BUILD_TYPE=Release "${LAUNCH[@]}" \
  -DLLVM_DIR=$W/b-nat/lib/cmake/llvm -DClang_DIR=$W/b-nat/lib/cmake/clang \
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

echo "=== emit the stdlib module at -Onone, with the interface's own recorded flags"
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

echo "=== decisive test 2 (control): same compile, no module available, expect the Int32 diagnostic"
$HF -c -module-cache-path /tmp/mc3 -target arm64-apple-ios15.0 -sdk "$SDK" -resource-dir $W/b-host/lib/swift \
  -module-name OptProbe2 -O -enable-objc-interop -swift-version 5 -runtime-compatibility-version none \
  -Xcc -isysroot -Xcc "$SDK" t/main.swift -o /tmp/probe2.o 2>&1 | tail -8
echo "CONTROL_RC=${PIPESTATUS[0]}"
ccache -s | head -5
du -sh $OUT
