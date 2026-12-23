#!/bin/bash
# Stage B: native tblgens + iOS arm64 LLVM/Clang static libs from the Swift fork (~/sw/llvm-project), installed to $OUT.
set -uo pipefail
ROOT=$PWD
# The pin used to be "Xcode_16.4.app if present, otherwise the newest", silently. The newest Xcode is a
# different Swift frontend, which changes what a module is emitted with and makes the serialization tag
# a claim rather than a fact. Keep the pin, and say out loud when it is not the pinned one.
# `sort -V` does not exist on macOS and `Xcode_*.app` does not match an app called Xcode.app or
# Xcode-27.2.app, so the old fallback produced an empty path and the build died before it started. Take the
# pin when it is there, otherwise the newest Xcode* under /Applications, otherwise whatever xcode-select
# already points at.
X=${XCODE_APP:-/Applications/Xcode_16.4.app}
if [ ! -d "$X" ]; then
  X=$(ls -d /Applications/Xcode*.app 2>/dev/null | sort | tail -1)
  echo "WARN ${XCODE_APP:-/Applications/Xcode_16.4.app} is not installed; falling back to ${X:-nothing}"
fi
if [ -z "$X" ] || [ ! -d "$X" ]; then
  P=$(xcode-select -p 2>/dev/null) && X=$(echo "$P" | sed 's#/Contents/Developer$##')
  echo "WARN falling back to the selected developer directory: ${X:-nothing}"
fi
if [ -z "$X" ] || [ ! -d "$X" ]; then echo "FATAL no Xcode under /Applications"; exit 1; fi
# A hosted machine may have no passwordless sudo; DEVELOPER_DIR does the same job for cmake and xcrun.
if ! sudo -n xcode-select -s "$X" 2>/dev/null; then
  export DEVELOPER_DIR=$X/Contents/Developer
  echo "note: no passwordless sudo; using DEVELOPER_DIR=$DEVELOPER_DIR"
fi
xcodebuild -version
export CCACHE_DIR=${CCACHE_DIR:-$HOME/ccache-sw}
command -v ccache >/dev/null && { mkdir -p "$CCACHE_DIR"; ccache -M "${CCACHE_MAXSIZE:-4G}" || true; }
# Homebrew stopped publishing bottles for macOS Intel, so asking it for ccache makes it compile LLVM from
# source: one run spent 3h35m on that alone and was killed at its step limit without reaching the Swift build.
# ccache is a speed-up, not a requirement, so use it only when the machine already has it. (macOS bash 3.2:
# an empty array cannot be expanded under `set -u`, hence the plain string.)
which ninja cmake >/dev/null || HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_INSTALL_UPGRADE=1 brew install --force-bottle ninja cmake || true
LAUNCH=""
if command -v ccache >/dev/null; then
  echo "ccache: $(ccache --version 2>/dev/null | head -1)"
  LAUNCH="-DCMAKE_C_COMPILER_LAUNCHER=ccache -DCMAKE_CXX_COMPILER_LAUNCHER=ccache"
else
  echo "ccache: not installed on this machine; building without it rather than compiling it from source"
fi
# A hosted build is capped (Codemagic kills at 120 minutes and then shows nothing), so the big ninja gets a
# deadline of its own: the script stops it while it can still print what finished, upload the log and let the
# cache save. NINJA_BUDGET_SEC=0 keeps the old behaviour.
run_with_deadline () {  # run_with_deadline <budget seconds> <cmd...>
  local budget=$1; shift
  if [ "$budget" -le 0 ]; then "$@"; return $?; fi
  local start=$SECONDS
  "$@" & local pid=$!
  while kill -0 "$pid" 2>/dev/null; do
    if [ $((SECONDS - start)) -ge "$budget" ]; then
      echo "DEADLINE_HIT after $((SECONDS - start))s: stopping pid $pid"
      kill -TERM "$pid" 2>/dev/null; sleep 3; kill -KILL "$pid" 2>/dev/null
      wait "$pid" 2>/dev/null
      return 124
    fi
    sleep 5
  done
  wait "$pid"
}

S=$HOME/sw/llvm-project
ls $S | head -30; git -C $S log -1 --oneline | head -2
W=$HOME/work; mkdir -p $W
OUT=$ROOT/swllvm-ios; mkdir -p $OUT
echo "=== native tblgens"
cmake -S $S/llvm -B $W/b-nat -G Ninja -DCMAKE_BUILD_TYPE=Release -DLLVM_TARGETS_TO_BUILD=AArch64 -DLLVM_ENABLE_PROJECTS="clang" \
  -DLLVM_ENABLE_ZLIB=OFF -DLLVM_ENABLE_ZSTD=OFF -DLLVM_ENABLE_LIBXML2=OFF -DLLVM_INCLUDE_TESTS=OFF $LAUNCH || exit 1
time ninja -C $W/b-nat llvm-tblgen llvm-min-tblgen clang-tblgen || exit 1
ls $W/b-nat/bin
echo "=== iOS arm64 libs"
cmake -S $S/llvm -B $W/b-ios -G Ninja -DCMAKE_BUILD_TYPE=Release -DLLVM_ENABLE_ASSERTIONS=OFF -DLLVM_TARGETS_TO_BUILD=AArch64 \
  -DLLVM_ENABLE_PROJECTS="clang" -DLLVM_INCLUDE_TESTS=OFF -DLLVM_INCLUDE_EXAMPLES=OFF -DLLVM_INCLUDE_BENCHMARKS=OFF -DLLVM_INCLUDE_DOCS=OFF \
  -DCLANG_INCLUDE_TESTS=OFF -DCLANG_INCLUDE_DOCS=OFF -DLLVM_ENABLE_ZLIB=OFF -DLLVM_ENABLE_ZSTD=OFF -DLLVM_ENABLE_LIBXML2=OFF \
  -DLLVM_ENABLE_LIBEDIT=OFF -DLLVM_ENABLE_TERMINFO=OFF -DCLANG_ENABLE_ARCMT=OFF -DCLANG_ENABLE_STATIC_ANALYZER=OFF -DLLVM_ENABLE_PLUGINS=OFF \
  -DCLANG_PLUGIN_SUPPORT=OFF -DLLVM_ENABLE_BACKTRACES=OFF -DLLVM_ENABLE_CRASH_OVERRIDES=OFF -DCLANGD_BUILD_XPC=OFF -DLLVM_TOOL_LTO_BUILD=OFF -DLLVM_TOOL_REMARKS_SHLIB_BUILD=OFF -DLLVM_BUILD_LLVM_DYLIB=OFF -DLLVM_LINK_LLVM_DYLIB=OFF \
  $LAUNCH -DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT=iphoneos -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=15.0 \
  -DCMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY -DLLVM_NATIVE_TOOL_DIR=$W/b-nat/bin -DLLVM_TABLEGEN=$W/b-nat/bin/llvm-tblgen \
  -DCLANG_TABLEGEN=$W/b-nat/bin/clang-tblgen -DLLVM_HOST_TRIPLE=arm64-apple-ios15.0 -DLLVM_INCLUDE_UTILS=OFF -DCMAKE_MACOSX_BUNDLE=OFF \
  -DLLVM_BUILD_TOOLS=OFF -DCMAKE_INSTALL_PREFIX=$OUT -DCMAKE_C_FLAGS="-include $ROOT/od_prelude.h" -DCMAKE_CXX_FLAGS="-include $ROOT/od_prelude.h" || exit 1
sed -i '' 's/-Wl,-z,defs//g; s/ -lrt / /g; s/ -lrt$//g; s/-Wl,--gc-sections//g; s/ --gc-sections//g' $W/b-ios/build.ninja
NINJA_START=$SECONDS
run_with_deadline "${NINJA_BUDGET_SEC:-0}" ninja -C $W/b-ios llvm-libraries clang-libraries clang-resource-headers > ninja.log 2>&1
NINJA_RC=$?
NINJA_SECS=$((SECONDS - NINJA_START))
tail -40 ninja.log
echo "NINJA_RC=$NINJA_RC NINJA_SECS=$NINJA_SECS"
if [ "$NINJA_RC" -ne 0 ]; then
  echo "FATAL ninja failed or ran out of its budget (rc=$NINJA_RC) after ${NINJA_SECS}s"
  grep -c '^\[' ninja.log 2>/dev/null || true
  exit 1
fi
echo "== install phase"
ninja -C $W/b-ios -t targets all | grep -E "^install-(llvm|clang)(-libraries|-headers|-cmake-exports)|^install-cmake-exports|^install-clang-resource" | head -20
time ninja -C $W/b-ios install-llvm-libraries install-clang-libraries install-llvm-headers install-clang-headers install-cmake-exports install-clang-cmake-exports 2>&1 | tail -15
find $OUT -maxdepth 3 | head -40; du -sh $OUT; ls $OUT/lib | wc -l
mkdir -p $OUT/native && cp $W/b-nat/bin/*tblgen $OUT/native/
command -v ccache >/dev/null && ccache -s | head -6 || true
