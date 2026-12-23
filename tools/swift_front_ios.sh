#!/bin/bash
# Stage C: Swift frontend static libs for iOS arm64 (CMake standalone against the stage-B LLVM/Clang install).
set -uo pipefail
ROOT=$PWD
. "$(cd "$(dirname "$0")" && pwd)/ci_env.sh"
ci_header

if [ "${SKIP_STAGE_B:-0}" = "1" ]; then
  echo "=== stage B skipped: using the swllvm-ios install downloaded for this job"
else
  bash tools/swift_llvm_ios.sh > $ROOT/stageB.log 2>&1; echo "stageB rc=$?"; tail -3 $ROOT/stageB.log; sed -n '/FAILED\|error:\|No space\|ninja: /p' $ROOT/stageB.log | sed -n '1,20p' | cut -c1-250; df -h $HOME | tail -1; command -v ccache >/dev/null && ccache -s | head -6 || true
fi
W=$HOME/work; OUT=$ROOT/swllvm-ios; SW=$HOME/sw/swift; CM=$HOME/sw/cmark
[ -f $OUT/lib/cmake/llvm/LLVMConfig.cmake ] || { echo "stage B install missing"; exit 1; }
FRONT=$ROOT/swfront-ios; mkdir -p $FRONT
# Stage C on its own machine has no ~/work/b-nat: stage B copies the native table generators into the install,
# so that is where they are when stage B ran somewhere else.
NATIVE=$W/b-nat/bin
[ "${SKIP_STAGE_B:-0}" = "1" ] && NATIVE=$OUT/bin
IOSC=(-DCMAKE_SYSTEM_NAME=iOS -DCMAKE_OSX_SYSROOT=iphoneos -DCMAKE_OSX_ARCHITECTURES=arm64 -DCMAKE_OSX_DEPLOYMENT_TARGET=15.0
  -DCMAKE_TRY_COMPILE_TARGET_TYPE=STATIC_LIBRARY
  "-DCMAKE_C_FLAGS=-include $ROOT/od_prelude.h" "-DCMAKE_CXX_FLAGS=-include $ROOT/od_prelude.h")
# ccache only when the machine already has it; see the note in swift_llvm_ios.sh. A missing launcher would fail
# the configure step, so it must be left out entirely rather than pointed at a binary that is not there.
command -v ccache >/dev/null && IOSC+=(-DCMAKE_C_COMPILER_LAUNCHER=ccache -DCMAKE_CXX_COMPILER_LAUNCHER=ccache) || true
echo "=== cmark (iOS)"
sed -i.bak 's#add_subdirectory(api_test)#if(NOT CMAKE_CROSSCOMPILING)\n add_subdirectory(api_test)\nendif()#' $CM/CMakeLists.txt || true
cmake -S $CM -B $W/b-cmark -G Ninja -DCMAKE_BUILD_TYPE=Release "${IOSC[@]}" -DCMARK_TESTS=OFF -DCMARK_SHARED=OFF -DCMAKE_MACOSX_BUNDLE=OFF -DCMAKE_INSTALL_PREFIX=$W/cmark-ios 2>&1 | tail -15
ninja -C $W/b-cmark libcmark-gfm.a libcmark-gfm-extensions.a 2>&1 | tail -3
ls $W/b-cmark/src/*.a $W/b-cmark/extensions/*.a
mkdir -p $W/nativeswift   # no host swift tools (diagnostic DB not needed for swiftFrontendTool)
if [ "${SKIP_STAGE_B:-0}" != "1" ]; then
mkdir -p $OUT/bin; for f in llvm-tblgen llvm-min-tblgen clang-tblgen llvm-config llvm-ar llvm-nm llvm-ranlib clang clang-tblgen; do [ -e $OUT/bin/$f ] || cp $W/b-nat/bin/$f $OUT/bin/$f 2>/dev/null || { printf "#!/bin/sh\nexit 0\n" > $OUT/bin/$f; chmod +x $OUT/bin/$f; }; done; for f in $(grep -rhoE "/bin/[A-Za-z0-9_.+-]+" $OUT/lib/cmake/llvm/LLVMExports*.cmake $OUT/lib/cmake/clang 2>/dev/null | sed "s#.*/bin/##" | sort -u); do [ -e $OUT/bin/$f ] || { printf "#!/bin/sh\nexit 0\n" > $OUT/bin/$f; chmod +x $OUT/bin/$f; }; done; fi; ls $OUT/bin | head -20
echo "=== swift configure (iOS arm64, standalone)"
cmake -S $SW -B $W/b-sw -G Ninja -DCMAKE_BUILD_TYPE=Release "${IOSC[@]}" \
  -DUUID_LIBRARY=$(xcrun --sdk iphoneos --show-sdk-path)/usr/lib/libSystem.tbd -DUUID_INCLUDE_DIR=$(xcrun --sdk iphoneos --show-sdk-path)/usr/include -DLLVM_BUILD_LIBRARY_DIR=$OUT/lib -DLLVM_BUILD_MAIN_SRC_DIR=$HOME/sw/llvm-project/llvm -DLLVM_BUILD_MAIN_INCLUDE_DIR=$HOME/sw/llvm-project/llvm/include -DLLVM_BUILD_BINARY_DIR=$OUT -DLLVM_BUILD_INCLUDE_DIR=$OUT/include -DLLVM_BUILD_ROOT=$OUT -DLLVM_DIR=$OUT/lib/cmake/llvm -DClang_DIR=$OUT/lib/cmake/clang \
  -DLLVM_NATIVE_TOOL_DIR=$NATIVE -DLLVM_TABLEGEN=$NATIVE/llvm-tblgen -DCLANG_TABLEGEN=$NATIVE/clang-tblgen \
  -DSWIFT_NATIVE_LLVM_TOOLS_PATH=$NATIVE -DSWIFT_NATIVE_CLANG_TOOLS_PATH=$NATIVE -DSWIFT_NATIVE_SWIFT_TOOLS_PATH=$W/nativeswift \
  -DSWIFT_PATH_TO_CMARK_SOURCE=$CM -DSWIFT_PATH_TO_CMARK_BUILD=$W/b-cmark -DSWIFT_PATH_TO_LIBDISPATCH_SOURCE=$HOME/sw/swift-corelibs-libdispatch \
  -DSWIFT_INCLUDE_TOOLS=ON -DSWIFT_BUILD_STDLIB=OFF -DSWIFT_BUILD_SDK_OVERLAY=OFF -DSWIFT_BUILD_DYNAMIC_STDLIB=OFF -DSWIFT_BUILD_STATIC_STDLIB=OFF \
  -DSWIFT_BUILD_DYNAMIC_SDK_OVERLAY=OFF -DSWIFT_BUILD_STATIC_SDK_OVERLAY=OFF -DSWIFT_BUILD_REMOTE_MIRROR=OFF -DSWIFT_BUILD_SOURCEKIT=OFF \
  -DSWIFT_INCLUDE_TESTS=OFF -DSWIFT_INCLUDE_DOCS=OFF -DSWIFT_BUILD_SWIFT_SYNTAX=OFF -DSWIFT_BUILD_EXAMPLES=OFF \
  -DSWIFT_HOST_VARIANT_SDK=IOS -DSWIFT_HOST_VARIANT_ARCH=arm64 -DSWIFT_HOST_TRIPLE=arm64-apple-ios15.0 -DSWIFT_PRIMARY_VARIANT_SDK=IOS -DSWIFT_PRIMARY_VARIANT_ARCH=arm64 \
  -DSWIFT_SDKS=IOS -DSWIFT_ENABLE_BACKTRACING=OFF -DSWIFT_ENABLE_DISPATCH=OFF -DSWIFT_ENABLE_REFLECTION=OFF -DSWIFT_ENABLE_EXPERIMENTAL_CONCURRENCY=OFF \
  -DBOOTSTRAPPING_MODE=HOSTTOOLS -DCMAKE_MACOSX_BUNDLE=OFF -DCMAKE_Swift_COMPILER_TARGET=arm64-apple-ios15.0 2>&1 | tail -80
echo "CONFIGURE_RC=${PIPESTATUS[0]}"
[ -f $W/b-sw/build.ninja ] || { echo "no build.ninja"; exit 1; }
sed -i '' 's/-Wl,-z,defs//g; s/-Wl,--gc-sections//g; s/ --gc-sections//g' $W/b-sw/build.ninja
for d in llvm clang; do mkdir -p $OUT/include/$d/Config; for h in $W/b-ios/include/$d/Config/*.h; do [ -e $OUT/include/$d/Config/$(basename $h) ] || cp $h $OUT/include/$d/Config/; done; done; ls $OUT/include/llvm/Config
mkdir -p $OUT/share/clang; [ -e $OUT/share/clang/features.json ] || echo "{\"features\":[]}" > $OUT/share/clang/features.json
time ninja -C $W/b-sw -k 0 swiftFrontendTool > $ROOT/ninja.log 2>&1
NINJA_RC=$?
sed -n '/FAILED:/,+12p' $ROOT/ninja.log | grep -v warning | sed -n '1,90p'; tail -3 $ROOT/ninja.log
echo "NINJA_RC=$NINJA_RC"
# This used to read PIPESTATUS after a grep pipeline, so it reported the grep's status and the job stayed
# green through a failed frontend build. Fail here instead.
if [ "$NINJA_RC" -ne 0 ]; then echo "FATAL ninja failed"; exit 1; fi
find $W/b-sw -name 'libswift*.a' | head -80; find $W/b-sw -name 'libswift*.a' | wc -l
mkdir -p $FRONT/lib && find $W/b-sw -name 'libswift*.a' -exec cp {} $FRONT/lib/ \; ; cp $W/b-cmark/src/*.a $W/b-cmark/extensions/*.a $FRONT/lib/ 2>/dev/null
du -sh $FRONT; command -v ccache >/dev/null && ccache -s | head -5 || true
echo "=== link test: odswift wrapper + all libs, iOS arm64"
SDKP=$(xcrun --sdk iphoneos --show-sdk-path)
mkdir -p $ROOT/lt && cd $ROOT/lt
clang++ -std=c++17 -target arm64-apple-ios15.0 -isysroot $SDKP -DODSWIFT_TEST_MAIN -fno-rtti -include $ROOT/od_prelude.h \
  -I$SW/include -I$W/b-sw/include -I$OUT/include -I$HOME/sw/llvm-project/clang/include -I$HOME/sw/cmark/src -I$W/b-cmark/src \
  -c $ROOT/tools/wrapper/odswift.cpp -o odswift.o > compile.log 2>&1
COMPILE_RC=$?
grep -E "error|Error" compile.log | head -20
echo "COMPILE_RC=$COMPILE_RC"
if [ "$COMPILE_RC" -ne 0 ]; then echo "FATAL wrapper compile failed"; exit 1; fi
ls -la odswift.o
clang++ -target arm64-apple-ios15.0 -isysroot $SDKP odswift.o $FRONT/lib/*.a $OUT/lib/libclang*.a $OUT/lib/libLLVM*.a -lz -lncurses -lc++ \
  -framework Foundation -o odswift_test > link.log 2>&1
LINK_RC=$?
echo "LINK_RC=$LINK_RC"
if [ "$LINK_RC" -ne 0 ]; then echo "FATAL wrapper link failed"; exit 1; fi
grep -E "Undefined symbols|undefined" -A3 link.log | head -40; grep -c "Undefined" link.log
ls -la odswift_test 2>/dev/null; mkdir -p $ROOT/swfront-ios/wrapper && cp odswift.o $ROOT/swfront-ios/wrapper/ 2>/dev/null; cp link.log $ROOT/swfront-ios/wrapper/
