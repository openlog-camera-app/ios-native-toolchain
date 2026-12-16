#!/bin/bash
# Native stage B: LLVM and Clang for the build host (macOS), from the Swift fork at the pinned tag.
#
# This is the first of the three stages that make an honest Swift 6.2.4 SDK possible: a host LLVM/Clang, then a
# host Swift frontend, then the iOS stdlib built by that frontend. The existing iOS stage B/C stay untouched:
# this builds for the machine doing the building, not for the phone.
set -uo pipefail
ROOT=$PWD
X=${XCODE_APP:-/Applications/Xcode_16.4.app}
if [ ! -d "$X" ]; then
  X=$(ls -d /Applications/Xcode_*.app 2>/dev/null | sort -V | tail -1)
  echo "WARN ${XCODE_APP:-/Applications/Xcode_16.4.app} is not installed; falling back to $X"
fi
[ -d "$X" ] || { echo "FATAL no Xcode under /Applications"; exit 1; }
sudo xcode-select -s "$X"; xcodebuild -version
which ninja cmake >/dev/null || HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_INSTALL_UPGRADE=1 brew install --force-bottle ninja cmake || true
S=$HOME/sw/llvm-project
[ -d $S ] || { echo "FATAL no llvm-project checkout at $S"; exit 1; }
echo "=== llvm-project at: $(git -C $S log -1 --oneline | head -1)"
LAUNCH=""
if command -v ccache >/dev/null; then
  # A native build reuses object files between attempts far better than a cross build, so ccache earns its
  # place here; it is still optional, and an Intel runner without a bottle must not compile it from source.
  LAUNCH="-DCMAKE_C_COMPILER_LAUNCHER=ccache -DCMAKE_CXX_COMPILER_LAUNCHER=ccache"
  echo "ccache: $(ccache --version 2>/dev/null | head -1)"
else
  echo "ccache: not installed on this machine; building without it"
fi
W=$HOME/work; mkdir -p $W
OUT=$ROOT/swllvm-mac; mkdir -p $OUT
echo "=== configure (native Release)"
cmake -S $S/llvm -B $W/b-mac -G Ninja -DCMAKE_BUILD_TYPE=Release -DLLVM_ENABLE_ASSERTIONS=OFF \
  -DLLVM_TARGETS_TO_BUILD="X86;AArch64" -DLLVM_ENABLE_PROJECTS="clang" \
  -DLLVM_INCLUDE_TESTS=OFF -DLLVM_INCLUDE_EXAMPLES=OFF -DLLVM_INCLUDE_BENCHMARKS=OFF -DLLVM_INCLUDE_DOCS=OFF \
  -DCLANG_INCLUDE_TESTS=OFF -DCLANG_INCLUDE_DOCS=OFF \
  -DLLVM_ENABLE_ZLIB=OFF -DLLVM_ENABLE_ZSTD=OFF -DLLVM_ENABLE_LIBXML2=OFF -DLLVM_ENABLE_LIBEDIT=OFF \
  -DLLVM_ENABLE_TERMINFO=OFF -DLLVM_ENABLE_PLUGINS=OFF -DCLANG_PLUGIN_SUPPORT=OFF -DCLANG_ENABLE_ARCMT=OFF \
  -DCLANG_ENABLE_STATIC_ANALYZER=OFF -DCLANGD_BUILD_XPC=OFF -DLLVM_BUILD_LLVM_DYLIB=OFF -DLLVM_LINK_LLVM_DYLIB=OFF \
  -DLLVM_ENABLE_BACKTRACES=OFF -DLLVM_ENABLE_CRASH_OVERRIDES=OFF -DCMAKE_INSTALL_PREFIX=$OUT $LAUNCH 2>&1 | tail -20
CONF_RC=${PIPESTATUS[0]}
echo "CONFIGURE_RC=$CONF_RC"
[ -f $W/b-mac/build.ninja ] || { echo "FATAL no build.ninja"; exit 1; }
echo "=== build the libraries the Swift frontend links"
time ninja -C $W/b-mac llvm-libraries clang-libraries clang-resource-headers > $ROOT/macB.log 2>&1
NINJA_RC=$?
grep -A12 "FAILED:" $ROOT/macB.log | grep -v warning | head -60; tail -5 $ROOT/macB.log
echo "NINJA_RC=$NINJA_RC"
[ "$NINJA_RC" -eq 0 ] || { echo "FATAL ninja failed"; exit 1; }
echo "=== install headers, cmake exports and libraries"
time ninja -C $W/b-mac install-llvm-libraries install-clang-libraries install-llvm-headers install-clang-headers \
  install-cmake-exports install-clang-cmake-exports 2>&1 | tail -10
[ -f $OUT/lib/cmake/llvm/LLVMConfig.cmake ] || { echo "FATAL LLVMConfig.cmake was not installed"; exit 1; }
[ -f $OUT/lib/cmake/clang/ClangConfig.cmake ] || { echo "FATAL ClangConfig.cmake was not installed"; exit 1; }
# The Swift build needs the table generators and llvm-config from the same tree it links against.
mkdir -p $OUT/bin
for f in llvm-tblgen llvm-min-tblgen clang-tblgen llvm-config llvm-ar llvm-nm llvm-ranlib clang; do
  [ -e $W/b-mac/bin/$f ] && cp $W/b-mac/bin/$f $OUT/bin/$f
done
# The install exports imported targets for every tool LLVM's cmake config names, and find_package(LLVM) refuses
# the whole config if one of those files is missing: stage C died on exactly that with
#   The imported target "cache-build-session" references the file ".../swllvm-mac/bin/cache-build-session"
#   but this file does not exist.
# So: read the binaries the export file names, build the ones this install does not have, copy them in, and fail
# here if any is still missing. A toolchain artifact that cannot be found by find_package is not an artifact.
echo "=== binaries the LLVM export file expects"
EXPECTED=$(grep -oE '\$\{_IMPORT_PREFIX\}/bin/[A-Za-z0-9_.+-]+' $OUT/lib/cmake/llvm/LLVMExports.cmake 2>/dev/null | sed 's#.*/bin/##' | sort -u)
echo "$EXPECTED" | tr '\n' ' '; echo
MISSING=""
for f in $EXPECTED; do [ -e $OUT/bin/$f ] || MISSING="$MISSING $f"; done
if [ -n "$MISSING" ]; then
  echo "=== building the exported tools this install is missing:$MISSING"
  ninja -C $W/b-mac $MISSING > $ROOT/macB-tools.log 2>&1 || { tail -20 $ROOT/macB-tools.log; echo "FATAL could not build:$MISSING"; exit 1; }
  for f in $MISSING; do
    [ -e $W/b-mac/bin/$f ] || { echo "FATAL $f was built but is not in $W/b-mac/bin"; exit 1; }
    cp $W/b-mac/bin/$f $OUT/bin/$f; echo "copied $f"
  done
fi
for f in $EXPECTED; do
  [ -e $OUT/bin/$f ] || { echo "FATAL the export file names $f and it is not in $OUT/bin"; exit 1; }
done
echo "=== every binary the export file names is present"
ls $OUT/bin
echo "=== install size"; du -sh $OUT; ls $OUT/lib | wc -l; du -sh $OUT/lib
command -v ccache >/dev/null && ccache -s | head -6 || true
