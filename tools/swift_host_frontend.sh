#!/bin/bash
# Job B: macOS host swift-frontend from the same 6.1.2 checkout as odswift, then emit the iOS stdlib
# module from the *patched* interface that sdk.zip ships (macros stripped, -O dropped) and prove it
# with a -O client compile against the module plus a control that sees the interface instead.
set -uo pipefail
ROOT=$PWD
X=$(ls -d /Applications/Xcode_16.4.app 2>/dev/null || ls -d /Applications/Xcode_*.app | sort -V | tail -1)
sudo xcode-select -s "$X"; xcodebuild -version
# Never brew install here: on this image brew builds llvm from source as a ccache dependency and eats
# the whole job. ninja/cmake ship with the runner; ccache is optional.
which ninja cmake >/dev/null || { echo "ninja/cmake missing from the runner image"; exit 1; }
LAUNCH=(-DCMAKE_EXPORT_COMPILE_COMMANDS=OFF)  # never empty: bash 3.2 + set -u chokes on "${LAUNCH[@]}"
if command -v ccache >/dev/null; then
  export CCACHE_DIR=${CCACHE_DIR:-$HOME/ccache-sw}; mkdir -p "$CCACHE_DIR"; ccache -M 4G || true
  LAUNCH+=(-DCMAKE_C_COMPILER_LAUNCHER=ccache -DCMAKE_CXX_COMPILER_LAUNCHER=ccache)
  echo "ccache: $(ccache --version | head -1)"
else
  echo "ccache: not on the image, building without a compiler cache"
fi
S=$HOME/sw; W=$HOME/work; LLVM=$ROOT/swhost-llvm; OUT=$ROOT/swhost
mkdir -p $W $OUT/Swift.swiftmodule
TC=$(dirname "$(xcrun --find swift-frontend)")/..
RES=$TC/lib/swift
SDK=$(xcrun --sdk iphoneos --show-sdk-path)
IF=$SDK/usr/lib/swift/Swift.swiftmodule/arm64-apple-ios.swiftinterface
echo "SDK=$SDK"; echo "RES=$RES"; echo "swift source: $(git -C $S/swift describe --tags --always 2>/dev/null)"
ls -la "$IF" || exit 1
ls $LLVM/lib/cmake/llvm/LLVMConfig.cmake || { echo "no LLVM install from the llvm job"; exit 1; }

echo "=== patched interface + Xcode cross-check"
bash tools/swift_xcheck.sh 2>&1 | tee xcheck.log
PIF=$ROOT/patched/usr/lib/swift/Swift.swiftmodule/arm64-apple-ios.swiftinterface
PFLAGS=$(grep -m1 '^// swift-module-flags:' "$PIF" | sed 's#^// swift-module-flags: ##')
[ -s "$PIF" ] || { echo "no patched interface, stopping"; exit 1; }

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
echo "=== frontend linkage (is the binary self-contained?)"
otool -L "$HF" | head -20
cp "$HF" $OUT/swift-frontend && ls -la $OUT/swift-frontend
for L in $(otool -L "$HF" | awk 'NR>1 && $1 ~ /\// {print $1}'); do
  case "$L" in /usr/lib/*|/System/*) ;; *) echo "BUNDLING dylib $L"; cp "$L" $OUT/ || true;; esac
done
ls -la $OUT


echo "=== emit the stdlib module from the patched interface, with our own host frontend"
# The cross-check found the interface build traps (SIGILL in runSILDiagnosticPasses) when
# -sil-debug-serialization is in the recorded flags, so emit without it and try it only as evidence.
FLAGS=$(printf '%s' "$PFLAGS" | sed 's/ -sil-debug-serialization//')
echo "FLAGS=$FLAGS"
T2=$(date +%s)
# shellcheck disable=SC2086
$HF -emit-module -parse-as-library -emit-module-path $OUT/Swift.swiftmodule/arm64-apple-ios.swiftmodule \
  -module-cache-path /tmp/mc -sdk "$SDK" -resource-dir "$RES" $FLAGS "$PIF" 2>&1 | tail -10
echo "MOD_RC=${PIPESTATUS[0]} MOD_SECS=$(( $(date +%s) - T2 ))"
ls -la $OUT/Swift.swiftmodule/ 2>/dev/null; du -h $OUT/Swift.swiftmodule/arm64-apple-ios.swiftmodule 2>/dev/null
MODSZ=$(stat -f%z $OUT/Swift.swiftmodule/arm64-apple-ios.swiftmodule 2>/dev/null || echo 0)
echo "MODULE_BYTES=$MODSZ"
[ "$MODSZ" -ge 5000000 ] || { echo "module missing or too small ($MODSZ bytes, need >= 5 MB): not running the probes, a compile without a real module would prove nothing"; exit 1; }

echo "=== control search path: the same patched interface, no binary module"
ID=$ROOT/iface/Swift.swiftmodule; mkdir -p $ID; cp "$PIF" $ID/
# swift-frontend invoked directly does not add the SDK's Swift module path the way the driver does.
COMPILE=(-c -target arm64-apple-ios15.0 -sdk "$SDK" -resource-dir "$RES" -O -enable-objc-interop
         -swift-version 5 -runtime-compatibility-version none -Xcc -isysroot -Xcc "$SDK"
         -I "$SDK/usr/lib/swift" -F "$SDK/System/Library/Frameworks" -Rmodule-loading t/main.swift)

echo "=== test 1: client at -O, WITH the prebuilt binary module (-I swhost)"
$HF "${COMPILE[@]}" -module-cache-path /tmp/mc2 -module-name OptProbe -I $OUT -o /tmp/probe.o 2>&1 | tail -20
echo "PROBE_RC=${PIPESTATUS[0]}"
ls -la /tmp/probe.o 2>/dev/null

echo "=== test 2 (control): identical compile, interface instead of binary module (-I iface)"
$HF "${COMPILE[@]}" -module-cache-path /tmp/mc3 -module-name OptProbe2 -I $ID -o /tmp/probe2.o 2>&1 | tail -20
echo "CONTROL_RC=${PIPESTATUS[0]}"
ls -la /tmp/probe2.o 2>/dev/null
echo "=== control failure must be the performance/availability diagnostic:"
$HF "${COMPILE[@]}" -module-cache-path /tmp/mc4 -module-name OptProbe3 -I $ID -o /tmp/probe3.o 2>&1 | grep -iE 'Int32|metadata|availability|error:' | head -10
command -v ccache >/dev/null && ccache -s | head -5
