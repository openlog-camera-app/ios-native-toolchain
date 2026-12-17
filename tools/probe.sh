set +e
# Focused survey for the lift: does Xcode 26.3 ship arm64 (device) Swift 6.2.4 modules, and where?
X=/Applications/Xcode_26.3.app
export DEVELOPER_DIR=$X/Contents/Developer
echo "== swiftc"; xcrun swiftc --version 2>&1 | head -2
SDK=$(xcrun --sdk iphoneos --show-sdk-path); echo "== sdk: $SDK"
TC=$X/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift
echo "== toolchain iphoneos dir:"; ls "$TC/iphoneos" 2>/dev/null | head -20
echo "== toolchain iphoneos count: $(ls "$TC/iphoneos" 2>/dev/null | wc -l | tr -d ' ')"
for T in arm64-apple-ios arm64e-apple-ios; do
  F="$TC/iphoneos/$T.swiftinterface"
  if [ -f "$F" ]; then
    echo "== toolchain $T interface:"; grep -m1 'swift-compiler-version' "$F"
  else
    echo "== toolchain has no $T.swiftinterface"
  fi
  D="$TC/iphoneos/Swift.swiftmodule/$T.swiftmodule"
  echo "== toolchain Swift.swiftmodule/$T.swiftmodule: $(ls -l "$D" 2>/dev/null | awk '{print $5}') bytes"
done
echo "== toolchain Swift.swiftmodule dir:"; ls "$TC/iphoneos/Swift.swiftmodule" 2>/dev/null | head -12
echo "== sdk usr/lib/swift/iphoneos:"; ls "$SDK/usr/lib/swift/iphoneos" 2>/dev/null | head -20
echo "== sdk usr/lib/swift top:"; ls "$SDK/usr/lib/swift" 2>/dev/null | head -20
echo "== arm64 interfaces anywhere in the SDK: $(find "$SDK/usr/lib/swift" -name 'arm64-apple-ios.swiftinterface' 2>/dev/null | wc -l | tr -d ' ')"
echo "== arm64e interfaces anywhere in the SDK: $(find "$SDK/usr/lib/swift" -name 'arm64e-apple-ios.swiftinterface' 2>/dev/null | wc -l | tr -d ' ')"
echo "== binary .swiftmodule files in the SDK: $(find "$SDK/usr/lib/swift" -name '*.swiftmodule' -type f 2>/dev/null | wc -l | tr -d ' ')"
echo "== binary .swiftmodule files in the toolchain iphoneos dir: $(find "$TC/iphoneos" -name '*.swiftmodule' -type f 2>/dev/null | wc -l | tr -d ' ')"
echo "== libswiftCore stubs:"; ls "$SDK/usr/lib/swift/libswiftCore."* 2>/dev/null | head -5
echo "== libswiftCore.tbd in SDK usr/lib/swift/iphoneos: $(ls "$SDK/usr/lib/swift/iphoneos/libswiftCore.tbd" 2>/dev/null)"
echo "== clang resource dir: $(xcrun clang -print-resource-dir)"
echo "== compiler-rt ios: $(ls "$(xcrun clang -print-resource-dir)/lib/darwin/libclang_rt.ios.a" 2>/dev/null)"
echo "== done"
