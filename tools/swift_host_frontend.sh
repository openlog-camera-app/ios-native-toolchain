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
echo "=== LLVM build-tree Config headers (an installed prefix does not carry llvm/Config/config.h)"
if [ ! -f $LLVM/include/llvm/Config/config.h ]; then
  cmake -S $S/llvm-project/llvm -B $W/b-cfg -G Ninja -DCMAKE_BUILD_TYPE=Release -DLLVM_TARGETS_TO_BUILD=AArch64 \
    -DLLVM_ENABLE_PROJECTS=clang -DLLVM_ENABLE_ZLIB=OFF -DLLVM_ENABLE_ZSTD=OFF -DLLVM_ENABLE_LIBXML2=OFF \
    -DLLVM_INCLUDE_TESTS=OFF > /tmp/cfg.log 2>&1
  echo "CFG_RC=$?"; tail -3 /tmp/cfg.log
  for d in llvm clang; do
    mkdir -p $LLVM/include/$d/Config
    for src in $W/b-cfg/include/$d/Config/*.h $W/b-cfg/tools/$d/include/$d/Config/*.h; do
      [ -f "$src" ] && cp "$src" $LLVM/include/$d/Config/
    done
  done
  ls $LLVM/include/llvm/Config | head -10
fi
ls $LLVM/include/llvm/Config/config.h || { echo "still no llvm/Config/config.h"; exit 1; }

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
mkdir -p $W/nativeswift
# swift's cmake wants the build-tree variables, which an installed prefix does not export
cmake -S $S/swift -B $W/b-host -G Ninja -DCMAKE_BUILD_TYPE=Release "${LAUNCH[@]}" \
  -DLLVM_DIR=$LLVM/lib/cmake/llvm -DClang_DIR=$LLVM/lib/cmake/clang \
  -DLLVM_BUILD_LIBRARY_DIR=$LLVM/lib -DLLVM_BUILD_MAIN_SRC_DIR=$S/llvm-project/llvm \
  -DLLVM_BUILD_MAIN_INCLUDE_DIR=$S/llvm-project/llvm/include -DLLVM_BUILD_BINARY_DIR=$LLVM \
  -DLLVM_BUILD_INCLUDE_DIR=$LLVM/include -DLLVM_BUILD_ROOT=$LLVM \
  -DLLVM_NATIVE_TOOL_DIR=$LLVM/bin -DLLVM_TABLEGEN=$LLVM/bin/llvm-tblgen -DCLANG_TABLEGEN=$LLVM/bin/clang-tblgen \
  -DSWIFT_NATIVE_LLVM_TOOLS_PATH=$LLVM/bin -DSWIFT_NATIVE_CLANG_TOOLS_PATH=$LLVM/bin \
  -DSWIFT_NATIVE_SWIFT_TOOLS_PATH=$W/nativeswift \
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
# SwiftCompilerSources are compiled by the bootstrap swiftc with C++ interop, and it instantiates
# llvm::iterator_range<clang::DeclContext::all_lookups_iterator> while that nested iterator is only
# forward-declared in DeclBase.h (it is defined in a later header), which the importer rejects as an
# incomplete type. Shadow that one header for the Swift step only: drop the two range typedefs, leave
# the already-built C++ objects and the real header untouched.
SHADOW=$ROOT/shadow
mkdir -p $SHADOW/clang/AST
cp $LLVM/include/clang/AST/DeclBase.h $SHADOW/clang/AST/DeclBase.h
python3 - "$SHADOW/clang/AST/DeclBase.h" <<'PYEOF'
import sys
p = sys.argv[1]
s = open(p).read()
before = s.count('llvm::iterator_range<')
for line in ('  using lookups_range = llvm::iterator_range<all_lookups_iterator>;',
             '  using ddiag_range = llvm::iterator_range<DeclContext::ddiag_iterator>;'):
    s = s.replace(line, '  // patched out for the swift bootstrap importer: ' + line.strip())
open(p, 'w').write(s)
print('shadow DeclBase.h: iterator_range mentions before/after:', before, s.count('llvm::iterator_range<'))
PYEOF
sed -i '' "s#-Xcc -I -Xcc $LLVM/include#-Xcc -I -Xcc $SHADOW -Xcc -I -Xcc $LLVM/include#g" $W/b-host/build.ninja
echo "shadow include occurrences in build.ninja: $(grep -c "Xcc -I -Xcc $SHADOW" $W/b-host/build.ninja || true)"
ninja -C $W/b-host swift-frontend > $ROOT/build.log 2>&1
HOSTRC=$?
echo "HOST_RC=$HOSTRC HOST_SECS=$(( $(date +%s) - T1 ))"
if [ $HOSTRC -ne 0 ]; then
  echo "--- FAILED targets and first errors:"
  grep -nE '^FAILED:|error:|Error |undefined|No such file' $ROOT/build.log | head -30
  echo "--- last 40 lines of the build log:"
  tail -40 $ROOT/build.log
  exit 1
fi
HF=$W/b-host/bin/swift-frontend
$HF -version || exit 1
echo "=== frontend linkage (is the binary self-contained?)"
otool -L "$HF" | head -20
cp "$HF" $OUT/swift-frontend && ls -la $OUT/swift-frontend
for L in $(otool -L "$HF" | awk 'NR>1 && $1 ~ /\// {print $1}'); do
  case "$L" in /usr/lib/*|/System/*) ;; *) echo "BUNDLING dylib $L"; cp "$L" $OUT/ || true;; esac
done
ls -la $OUT


echo "=== emit and probe with our own frontend, in the shipping layout"
bash tools/swift_remit.sh "$OUT/swift-frontend" 2>&1 | tee remit.log
echo "REMIT_DONE rc=$?"
