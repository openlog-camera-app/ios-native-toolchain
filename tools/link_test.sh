#!/bin/bash
# Link test only: stage B (ccache warm) + prebuilt swfront-ios libs (downloaded) + wrapper.
set -uo pipefail
ROOT=$PWD; W=$HOME/work; OUT=$ROOT/swllvm-ios; SW=$HOME/sw/swift; FRONT=$ROOT/swfront-ios
bash tools/swift_llvm_ios.sh > $ROOT/stageB.log 2>&1; echo "stageB rc=$?"; tail -2 $ROOT/stageB.log
for d in llvm clang; do mkdir -p $OUT/include/$d/Config; for h in $W/b-ios/include/$d/Config/*.h; do [ -e $OUT/include/$d/Config/$(basename $h) ] || cp $h $OUT/include/$d/Config/; done; done
ls $FRONT/lib | wc -l
SDKP=$(xcrun --sdk iphoneos --show-sdk-path)
mkdir -p $ROOT/lt && cd $ROOT/lt
clang++ -std=c++17 -target arm64-apple-ios15.0 -isysroot $SDKP -DODSWIFT_TEST_MAIN -fno-rtti -include $ROOT/od_prelude.h \
  -I$SW/include -I$OUT/include -I$HOME/sw/llvm-project/clang/include -I$HOME/sw/cmark/src \
  -c $ROOT/tools/wrapper/odswift.cpp -o odswift.o 2>&1 | grep -E "error" | head -20
ls -la odswift.o
clang++ -target arm64-apple-ios15.0 -isysroot $SDKP odswift.o $FRONT/lib/*.a $OUT/lib/libclang*.a $OUT/lib/libLLVM*.a -lz -lncurses -lc++ \
  -framework Foundation -o odswift_test > link.log 2>&1; echo "LINK_RC=$?"
grep -E "Undefined symbols" -A12 link.log | head -50; grep -c "^  \"" link.log
ls -la odswift_test 2>/dev/null; file odswift_test 2>/dev/null
mkdir -p $ROOT/lt_out && cp odswift.o link.log $ROOT/lt_out/ 2>/dev/null
