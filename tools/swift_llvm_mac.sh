#!/bin/bash
# Native stage B: LLVM and Clang for the build host (macOS), from the Swift fork at the pinned tag.
#
# This is the first of the three stages that make an honest Swift 6.2.4 SDK possible: a host LLVM/Clang, then a
# host Swift frontend, then the iOS stdlib built by that frontend. The existing iOS stage B/C stay untouched:
# this builds for the machine doing the building, not for the phone.
set -uo pipefail
ROOT=$PWD
. "$(cd "$(dirname "$0")" && pwd)/ci_env.sh"
ci_header
X=$(pick_xcode) || { echo "FATAL no Xcode under $XCODE_ROOT"; exit 1; }
echo "xcode selected: $X"
sudo -n xcode-select -s "$X" 2>/dev/null || { export DEVELOPER_DIR=$X/Contents/Developer; echo "note: no passwordless sudo; DEVELOPER_DIR=$DEVELOPER_DIR"; }
xcodebuild -version
which ninja cmake >/dev/null || HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_INSTALL_UPGRADE=1 brew install --force-bottle ninja cmake || true
# ccache is optional, but a native build reuses object files between attempts far better than a cross build.
command -v ccache >/dev/null || HOMEBREW_NO_AUTO_UPDATE=1 HOMEBREW_NO_INSTALL_UPGRADE=1 brew install --force-bottle ccache >/dev/null 2>&1 || true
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
run_with_deadline "${NINJA_BUDGET_SEC:-0}" ninja -C $W/b-mac llvm-libraries clang-libraries clang-resource-headers > $ROOT/macB.log 2>&1
NINJA_RC=$?
grep -A12 "FAILED:" $ROOT/macB.log | grep -v warning | head -60; tail -5 $ROOT/macB.log
echo "NINJA_RC=$NINJA_RC"
[ "$NINJA_RC" -eq 0 ] || { echo "FATAL ninja failed"; exit 1; }
echo "=== install everything the LLVM/Clang build installs"
# The targeted install list kept leaving files out, one 2-hour stage C cycle at a time: first the binaries the
# export files name, and then share/clang/features.json, which stage C needs ("needed by share/swift/features.json,
# missing and no known rule to make it", run 49978073959). A complete install is what any other consumer of this
# toolchain expects, so run the project's own install target instead of enumerating components.
run_with_deadline "${NINJA_BUDGET_SEC:-0}" ninja -C $W/b-mac install 2>&1 | tail -15
[ -f $OUT/lib/cmake/llvm/LLVMConfig.cmake ] || { echo "FATAL LLVMConfig.cmake was not installed"; exit 1; }
[ -f $OUT/lib/cmake/clang/ClangConfig.cmake ] || { echo "FATAL ClangConfig.cmake was not installed"; exit 1; }
[ -f $OUT/share/clang/features.json ] || { echo "FATAL share/clang/features.json was not installed; stage C needs it"; exit 1; }
# LLVM deliberately does not install its generated private headers, but Swift's build includes them:
# run 50024775273 died on "llvm/Config/config.h file not found" from swift/include/swift/Basic/TaskQueue.h.
# Ship the build tree's generated include directory with the install, which is what a developer's LLVM build
# tree gives any consumer of it.
if [ -d $W/b-mac/include ]; then
  cp -R $W/b-mac/include/. $OUT/include/ && echo "=== merged the build tree's generated headers into the install"
fi
[ -f $OUT/include/llvm/Config/config.h ] || { echo "FATAL llvm/Config/config.h is not in the install"; exit 1; }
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
echo "=== binaries the export files expect"
# The per-configuration files are where CMake spells out IMPORTED_LOCATION_RELEASE: LLVMExports-release.cmake
# for LLVM and ClangTargets-release.cmake for Clang. Scanning only LLVMExports.cmake found nothing, produced an
# empty list, and made the check below pass while the artifact was still missing 84 binaries - so scan the
# release files and refuse an empty list.
EXPECTED=$(grep -hoE '\$\{_IMPORT_PREFIX\}/bin/[A-Za-z0-9_.+-]+' \
  $OUT/lib/cmake/llvm/LLVMExports*.cmake $OUT/lib/cmake/clang/ClangTargets*.cmake 2>/dev/null \
  | sed 's#.*/bin/##' | sort -u)
[ -n "$EXPECTED" ] || { echo "FATAL the export files name no binaries; the scan is wrong"; exit 1; }
echo "$(echo "$EXPECTED" | wc -l | tr -d ' ') binaries named by the export files"
MISSING=""
for f in $EXPECTED; do [ -e $OUT/bin/$f ] || MISSING="$MISSING $f"; done
if [ -n "$MISSING" ]; then
  echo "=== building the exported tools this install is missing:$(echo $MISSING | wc -w | tr -d ' ') of them"
  # An installed name is not always a ninja target: clang-19 is built as "clang" and renamed on install.
  ninja -C $W/b-mac -t targets all 2>/dev/null | cut -d: -f1 | sort -u > $ROOT/macB-targets.txt
  TOBUILD=""
  for f in $MISSING; do
    if grep -qx "$f" $ROOT/macB-targets.txt; then TOBUILD="$TOBUILD $f"; else
      base=$(echo "$f" | sed -E 's/-[0-9]+$//')
      grep -qx "$base" $ROOT/macB-targets.txt && TOBUILD="$TOBUILD $base"
    fi
  done
  echo "ninja targets to build:$TOBUILD"
  time ninja -C $W/b-mac $TOBUILD > $ROOT/macB-tools.log 2>&1 \
    || { grep -A12 "FAILED:" $ROOT/macB-tools.log | grep -v warning | head -60; tail -10 $ROOT/macB-tools.log; echo "FATAL could not build the exported tools"; exit 1; }
  for f in $MISSING; do
    base=$(echo "$f" | sed -E 's/-[0-9]+$//')
    if [ -e $W/b-mac/bin/$f ]; then cp $W/b-mac/bin/$f $OUT/bin/$f
    elif [ -e $W/b-mac/bin/$base ]; then cp $W/b-mac/bin/$base $OUT/bin/$f
    else echo "FATAL the export file names $f and there is no $f or $base in $W/b-mac/bin"; exit 1
    fi
  done
fi
for f in $EXPECTED; do
  [ -e $OUT/bin/$f ] || { echo "FATAL the export file names $f and it is not in $OUT/bin"; exit 1; }
done
echo "=== every binary the export file names is present"
ls $OUT/bin
echo "=== the install's headers compile the way Swift's build includes them"
cat > $ROOT/probe-hdr.cpp <<'EOC'
#include "llvm/Config/config.h"
#include "llvm/Config/llvm-config.h"
#include "llvm/Support/CommandLine.h"
#include "llvm/Support/TargetSelect.h"
int main() { return 0; }
EOC
if /usr/bin/c++ -std=c++17 -I$OUT/include -c $ROOT/probe-hdr.cpp -o $ROOT/probe-hdr.o 2> $ROOT/macB-hdr.log; then
  echo "HEADER_PROBE_RC=0"
else
  head -20 $ROOT/macB-hdr.log
  echo "FATAL a translation unit that includes LLVM's config and Support headers does not compile against this install"
  exit 1
fi
echo "=== Swift's own C++ compiles against this install"
# The header probe above proves one include works. This compiles a slice of the real consumer: the swiftBasic
# sources whose include chain killed stage C in run 50024775273 (ParseableOutput.cpp -> TaskQueue.h ->
# llvm/Config/config.h), plus two more that pull LLVM's Support and JSON headers. A stage B artifact that cannot
# compile these is not ready for stage C, and finding that out here costs seconds instead of two hours.
SW=$HOME/sw/swift
if [ -d "$SW/lib/Basic" ]; then
  SLICE="lib/Basic/ParseableOutput.cpp lib/Basic/JSONSerialization.cpp lib/Basic/FileSystem.cpp"
  SLICE_RC=0
  for src in $SLICE; do
    [ -f "$SW/$src" ] || { echo "MISSING $SW/$src"; SLICE_RC=1; continue; }
    if /usr/bin/c++ -std=c++17 -fno-rtti -fno-exceptions -DNDEBUG -DSWIFT_THREADING_DARWIN \
        -D__STDC_CONSTANT_MACROS -D__STDC_FORMAT_MACROS -D__STDC_LIMIT_MACROS \
        -I$SW/lib/Basic -I$SW/stdlib/public/SwiftShims -I$SW/include -I$OUT/include \
        -c "$SW/$src" -o "$ROOT/probe-$(basename $src).o" 2> "$ROOT/macB-slice-$(basename $src).log"; then
      echo "compiled $src"
    else
      echo "FAILED $src"; head -15 "$ROOT/macB-slice-$(basename $src).log"; SLICE_RC=1
    fi
  done
  echo "SWIFT_SLICE_RC=$SLICE_RC"
  [ "$SLICE_RC" -eq 0 ] || { echo "FATAL Swift's own sources do not compile against this install"; exit 1; }
else
  echo "WARN no swift source checkout at $SW, so the Swift slice was not compiled"
fi
echo "=== find_package(LLVM) and find_package(Clang) against this install"
# The same call stage C makes. If it fails here, the artifact is not shippable, and I find out in stage B
# instead of two hours later.
mkdir -p $ROOT/probe-find && cat > $ROOT/probe-find/CMakeLists.txt <<'EOC'
cmake_minimum_required(VERSION 3.20)
project(probe C CXX)
find_package(LLVM REQUIRED CONFIG)
find_package(Clang REQUIRED CONFIG)
message(STATUS "probe: LLVM ${LLVM_PACKAGE_VERSION}, clang dir ${Clang_DIR}")
EOC
if cmake -S $ROOT/probe-find -B $ROOT/probe-find/build -DCMAKE_PREFIX_PATH=$OUT -DLLVM_DIR=$OUT/lib/cmake/llvm -DClang_DIR=$OUT/lib/cmake/clang > $ROOT/macB-find.log 2>&1; then
  grep -E "probe: LLVM|^-- Configuring done" $ROOT/macB-find.log | head -3
  echo "FIND_PACKAGE_RC=0"
else
  grep -E "does not exist|CMake Error" -A3 $ROOT/macB-find.log | head -30
  echo "FATAL find_package(LLVM/Clang) rejects this install"; exit 1
fi
echo "=== install size"; du -sh $OUT; ls $OUT/lib | wc -l; du -sh $OUT/lib; ls $OUT/bin | wc -l
command -v ccache >/dev/null && ccache -s | head -6 || true
