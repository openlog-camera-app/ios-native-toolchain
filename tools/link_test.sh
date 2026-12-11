#!/bin/bash
# Link test only: stage B (ccache warm) + prebuilt swfront-ios libs (downloaded) + wrapper.
set -uo pipefail
ROOT=$PWD; W=$HOME/work; OUT=$ROOT/swllvm-ios; SW=$HOME/sw/swift; FRONT=$ROOT/swfront-ios
# Symbols stay in the shipped framework: without them a device .ips only resolves to _odswift_run + N.
# Set KEEP_SYMBOLS=0 for a stripped build.
KEEP_SYMBOLS=${KEEP_SYMBOLS:-1}
if [ "${SKIP_STAGE_B:-0}" = 1 ]; then
  echo "stageB skipped (SKIP_STAGE_B=1): using the downloaded llvm-ios libs in $OUT"
  ls $OUT/lib | wc -l
else
  bash tools/swift_llvm_ios.sh > $ROOT/stageB.log 2>&1; echo "stageB rc=$?"; tail -2 $ROOT/stageB.log
fi
for d in llvm clang; do mkdir -p $OUT/include/$d/Config; for h in $W/b-ios/include/$d/Config/*.h; do [ -e $OUT/include/$d/Config/$(basename $h) ] || cp $h $OUT/include/$d/Config/; done; done
ls $FRONT/lib | wc -l
SDKP=$(xcrun --sdk iphoneos --show-sdk-path)
mkdir -p $ROOT/lt && cd $ROOT/lt
clang++ -std=c++17 -target arm64-apple-ios15.0 -isysroot $SDKP -DODSWIFT_TEST_MAIN -fno-rtti -include $ROOT/od_prelude.h \
  -I$SW/include -I$OUT/include -I$HOME/sw/llvm-project/clang/include -I$HOME/sw/cmark/src \
  -c $ROOT/tools/wrapper/odswift.cpp -o odswift.o > compile.log 2>&1
COMPILE_RC=$?
grep -E "error" compile.log | head -20
echo "COMPILE_RC=$COMPILE_RC"
if [ "$COMPILE_RC" -ne 0 ]; then echo "FATAL wrapper compile failed"; exit 1; fi
ls -la odswift.o
clang++ -target arm64-apple-ios15.0 -isysroot $SDKP odswift.o $FRONT/lib/*.a $OUT/lib/libclang*.a $OUT/lib/libLLVM*.a -lz -lncurses -lc++ \
  -framework Foundation -o odswift_test > link.log 2>&1
LINK_RC=$?
echo "LINK_RC=$LINK_RC"
if [ "$LINK_RC" -ne 0 ]; then echo "FATAL wrapper link failed"; exit 1; fi
grep -E "Undefined symbols" -A12 link.log | head -50; grep -c "^  \"" link.log
ls -la odswift_test 2>/dev/null; file odswift_test 2>/dev/null
mkdir -p $ROOT/lt_out && cp odswift.o link.log $ROOT/lt_out/ 2>/dev/null
echo "=== dylib: odswift.framework"
cd $ROOT/lt
clang++ -std=c++17 -target arm64-apple-ios15.0 -isysroot $SDKP -fno-rtti -include $ROOT/od_prelude.h \
  -I$SW/include -I$OUT/include -I$HOME/sw/llvm-project/clang/include -I$HOME/sw/cmark/src -c $ROOT/tools/wrapper/odswift.cpp -o odswift_lib.o 2>&1 | grep error | head
mkdir -p odswift.framework
clang++ -target arm64-apple-ios15.0 -isysroot $SDKP -dynamiclib -install_name @rpath/odswift.framework/odswift odswift_lib.o $FRONT/lib/*.a $OUT/lib/libclang*.a $OUT/lib/libLLVM*.a \
  -lz -lncurses -lc++ -framework Foundation -Wl,-exported_symbol,_odswift_main -Wl,-exported_symbol,_odswift_run -Wl,-dead_strip $([ "${KEEP_SYMBOLS:-0}" = 1 ] || echo -Wl,-x) -Wl,-map=$ROOT/lt_out/odswift.map -o odswift.framework/odswift > dylink.log 2>&1
DYLIB_RC=$?
echo "DYLIB_RC=$DYLIB_RC"; head -5 dylink.log
if [ "$DYLIB_RC" -ne 0 ]; then echo "FATAL dylib link failed"; exit 1; fi
cat > odswift.framework/Info.plist <<'PL'
<?xml version="1.0" encoding="UTF-8"?><!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd"><plist version="1.0"><dict><key>CFBundleExecutable</key><string>odswift</string><key>CFBundleIdentifier</key><string>app.odswift</string><key>CFBundlePackageType</key><string>FMWK</string><key>CFBundleName</key><string>odswift</string><key>CFBundleVersion</key><string>1</string><key>CFBundleShortVersionString</key><string>1.0</string><key>MinimumOSVersion</key><string>15.0</string></dict></plist>
PL
ls -la odswift.framework; [ "${KEEP_SYMBOLS:-0}" = 1 ] || strip -x odswift.framework/odswift 2>/dev/null; ls -la odswift.framework/odswift; zip -qry $ROOT/lt_out/odswift.framework.zip odswift.framework; ls -la $ROOT/lt_out
