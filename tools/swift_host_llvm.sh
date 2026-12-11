#!/bin/bash
# Job A: native LLVM + clang libraries for the macOS host, installed to swhost-llvm so the next job
# can configure swift against them. Split out so a long frontend build cannot eat the LLVM build's time.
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
S=$HOME/sw; W=$HOME/work; OUT=$ROOT/swhost-llvm
mkdir -p $W
git -C $S/swift describe --tags --always 2>/dev/null || true
echo "=== configure + build native LLVM/clang libs"
T0=$(date +%s)
cmake -S $S/llvm-project/llvm -B $W/b-nat -G Ninja -DCMAKE_BUILD_TYPE=Release -DLLVM_TARGETS_TO_BUILD=AArch64 \
  -DLLVM_ENABLE_PROJECTS="clang" -DLLVM_ENABLE_ZLIB=OFF -DLLVM_ENABLE_ZSTD=OFF -DLLVM_ENABLE_LIBXML2=OFF \
  -DLLVM_INCLUDE_TESTS=OFF "${LAUNCH[@]}" 2>&1 | tail -6 || exit 1
# full default target set: an install of a partially built tree fails on the unbuilt executables
ninja -C $W/b-nat 2>&1 | tail -6
echo "NAT_RC=${PIPESTATUS[0]} NAT_SECS=$(( $(date +%s) - T0 ))"
echo "=== install to swhost-llvm"
# the build-tree Config headers are not installed, and swift's sources include llvm/Config/config.h
for d in llvm clang; do
  mkdir -p $OUT/include/$d/Config
  cp $W/b-nat/include/$d/Config/*.h $OUT/include/$d/Config/ 2>/dev/null
  cp $W/b-nat/tools/$d/include/$d/Config/*.h $OUT/include/$d/Config/ 2>/dev/null
done
cmake --install $W/b-nat --prefix $OUT > install.log 2>&1; echo "INSTALL_RC=$?"
tail -25 install.log; du -sh $OUT
ls $OUT/lib/cmake/llvm/LLVMConfig.cmake $OUT/lib/cmake/clang/ClangConfig.cmake || { echo "cmake configs missing, the front job cannot configure"; exit 1; }
if command -v ccache >/dev/null; then ccache -s | head -5; fi
# the script must end 0: with no ccache on the image the line above would otherwise leave status 1
exit 0
