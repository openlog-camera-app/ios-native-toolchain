#!/bin/bash
# usage: build_llvm.sh mac|ios   (run from repo root on macos-15)
set -euo pipefail
MODE=$1
ROOT=$PWD
# The pin used to be "Xcode_16.4.app if present, otherwise the newest", silently. The newest Xcode is a
# different Swift frontend, which changes what a module is emitted with and makes the serialization tag
# a claim rather than a fact. Keep the pin, and say out loud when it is not the pinned one.
X=${XCODE_APP:-/Applications/Xcode_16.4.app}
if [ ! -d "$X" ]; then
  X=$(ls -d /Applications/Xcode_*.app 2>/dev/null | sort -V | tail -1)
  echo "WARN ${XCODE_APP:-/Applications/Xcode_16.4.app} is not installed; falling back to $X"
fi
if [ -z "$X" ] || [ ! -d "$X" ]; then echo "FATAL no Xcode under /Applications"; exit 1; fi
sudo xcode-select -s "$X"; xcodebuild -version
export CCACHE_DIR=${CCACHE_DIR/#\~/$HOME}
command -v ccache >/dev/null && { mkdir -p "$CCACHE_DIR"; ccache -M 5G || true; }
# Homebrew publishes no bottles for macOS Intel any more, so asking it for ccache compiles LLVM from source
# first: that is a three-and-a-half-hour detour for a compile cache. Use ccache when the machine has it and
# never install it here.
which ninja cmake >/dev/null || HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_INSTALL_UPGRADE=1 brew install --force-bottle ninja cmake || true
LAUNCH=""
command -v ccache >/dev/null && LAUNCH="-DCMAKE_C_COMPILER_LAUNCHER=ccache -DCMAKE_CXX_COMPILER_LAUNCHER=ccache"
echo "cpus: $(sysctl -n hw.ncpu)  mem: $(sysctl -n hw.memsize)"
W=$HOME/work; mkdir -p $W; cd $W
if [ ! -d llvm-project-$LLVM_VER.src ]; then
  curl -fsSL https://github.com/llvm/llvm-project/releases/download/llvmorg-$LLVM_VER/llvm-project-$LLVM_VER.src.tar.xz | tar xJ
fi
S=$W/llvm-project-$LLVM_VER.src
rm -rf $S/clang/tools/odcc; cp -R $ROOT/odcc $S/clang/tools/odcc
echo 'add_subdirectory(odcc)' >> $S/clang/tools/CMakeLists.txt
COMMON=(-G Ninja -DCMAKE_BUILD_TYPE=Release -DLLVM_ENABLE_ASSERTIONS=OFF -DLLVM_TARGETS_TO_BUILD=AArch64
  -DLLVM_ENABLE_PROJECTS="clang;lld" -DLLVM_INCLUDE_TESTS=OFF -DLLVM_INCLUDE_EXAMPLES=OFF -DLLVM_INCLUDE_BENCHMARKS=OFF
  -DLLVM_INCLUDE_DOCS=OFF -DCLANG_INCLUDE_TESTS=OFF -DCLANG_INCLUDE_DOCS=OFF -DLLVM_ENABLE_ZLIB=OFF -DLLVM_ENABLE_ZSTD=OFF
  -DLLVM_ENABLE_LIBXML2=OFF -DLLVM_ENABLE_LIBEDIT=OFF -DLLVM_ENABLE_TERMINFO=OFF -DCLANG_ENABLE_ARCMT=OFF
  -DCLANG_ENABLE_STATIC_ANALYZER=OFF -DLLVM_ENABLE_PLUGINS=OFF -DCLANG_PLUGIN_SUPPORT=OFF -DLLVM_ENABLE_BACKTRACES=OFF
  -DLLVM_ENABLE_CRASH_OVERRIDES=OFF)
OUT=$ROOT/out-$MODE; mkdir -p $OUT
if [ "$MODE" = mac ]; then
  cmake -S $S/llvm -B $W/b-mac "${COMMON[@]}" $LAUNCH -DCMAKE_OSX_ARCHITECTURES=$(uname -m) -DCMAKE_OSX_DEPLOYMENT_TARGET=14.0
  time ninja -C $W/b-mac odcc-test clang-resource-headers
  cp $W/b-mac/bin/odcc-test $OUT/
  mkdir -p $OUT/clang-resource && cp -R $W/b-mac/lib/clang/*/include $OUT/clang-resource/
  ls -la $OUT
else
  # 1. native tablegen tools
  cmake -S $S/llvm -B $W/b-nat -G Ninja -DCMAKE_BUILD_TYPE=Release -DLLVM_TARGETS_TO_BUILD=AArch64 -DLLVM_ENABLE_PROJECTS="clang" \
    -DLLVM_ENABLE_ZLIB=OFF -DLLVM_ENABLE_ZSTD=OFF -DLLVM_ENABLE_LIBXML2=OFF -DLLVM_INCLUDE_TESTS=OFF $LAUNCH
  time ninja -C $W/b-nat llvm-tblgen llvm-min-tblgen clang-tblgen
  ls $W/b-nat/bin
  # 2. cross build for iOS arm64
  SDK=$(xcrun --sdk iphoneos --show-sdk-path)
  cmake -S $S/llvm -B $W/b-ios "${COMMON[@]}" $LAUNCH -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT=iphoneos \
    -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=15.0 -DCMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY \
    -DLLVM_NATIVE_TOOL_DIR=$W/b-nat/bin -DLLVM_TABLEGEN=$W/b-nat/bin/llvm-tblgen -DCLANG_TABLEGEN=$W/b-nat/bin/clang-tblgen \
    -DLLVM_HOST_TRIPLE=arm64-apple-ios15.0 -DLLVM_INCLUDE_UTILS=OFF -DCMAKE_MACOSX_BUNDLE=OFF -DLLVM_BUILD_TOOLS=OFF \
    -DCMAKE_SHARED_LINKER_FLAGS="-Wl,-dead_strip" -DCMAKE_C_FLAGS="-include $ROOT/od_prelude.h" -DCMAKE_CXX_FLAGS="-include $ROOT/od_prelude.h"
  sed -i '' 's/-Wl,-z,defs//g; s/ -lrt / /g; s/ -lrt$//g' $W/b-ios/build.ninja
  time ninja -C $W/b-ios odcc clang-resource-headers
  ls -la $W/b-ios/lib/libodcc* || find $W/b-ios -name 'libodcc*'
  cp $W/b-ios/lib/libodcc.dylib $OUT/ || cp $(find $W/b-ios -name 'libodcc*.dylib' | head -1) $OUT/
  mkdir -p $OUT/clang-resource && cp -R $W/b-ios/lib/clang/*/include $OUT/clang-resource/
  vtool -show-build $OUT/libodcc.dylib | head -20; lipo -info $OUT/libodcc.dylib; ls -la $OUT
fi
command -v ccache >/dev/null && ccache -s | head -8 || true
