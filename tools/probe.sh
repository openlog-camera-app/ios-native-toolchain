set +e
# Where are the arm64 (device) Swift 6.2.4 modules in Xcode 26.3? The SDK ships arm64e interfaces only and no
# binary modules; the toolchain has 234 binary .swiftmodule files. Print that tree so the lift copies the right one.
X=/Applications/Xcode_26.3.app
export DEVELOPER_DIR=$X/Contents/Developer
TC=$X/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift
SDK=$(xcrun --sdk iphoneos --show-sdk-path); echo "== sdk: $SDK"
echo "== prebuilt-modules top:"; ls "$TC/iphoneos/prebuilt-modules" 2>/dev/null | head -20
echo "== prebuilt-modules tree depth 2:"; find "$TC/iphoneos/prebuilt-modules" -maxdepth 2 2>/dev/null | head -25
echo "== arm64 binary modules under prebuilt-modules: $(find "$TC/iphoneos/prebuilt-modules" -name 'arm64-apple-ios.swiftmodule' 2>/dev/null | wc -l | tr -d ' ')"
echo "== arm64e binary modules under prebuilt-modules: $(find "$TC/iphoneos/prebuilt-modules" -name 'arm64e-apple-ios.swiftmodule' 2>/dev/null | wc -l | tr -d ' ')"
echo "== all binary module names (first 15):"; find "$TC/iphoneos/prebuilt-modules" -name '*.swiftmodule' -type f 2>/dev/null | head -15
echo "== Swift core prebuilt:"; find "$TC/iphoneos/prebuilt-modules" -path '*Swift.swiftmodule*' 2>/dev/null | head -8
F=$(find "$TC/iphoneos/prebuilt-modules" -name 'arm64-apple-ios.swiftmodule' -type f 2>/dev/null | head -1)
echo "== first arm64 module: ${F:-<none>} size=$(ls -l "$F" 2>/dev/null | awk '{print $5}')"
[ -n "$F" ] && echo "== it records: $(strings -a "$F" | grep -m2 -E '^swift-6|Apple Swift version|swiftlang-6' | tr '\n' ' ')"
echo "== prebuilt-modules in the SDK: $(ls -d "$SDK/usr/lib/swift/prebuilt-modules" 2>/dev/null || echo none)"
echo "== SDK has a Swift.swiftmodule binary: $(find "$SDK/usr/lib/swift/Swift.swiftmodule" -type f 2>/dev/null | tr '\n' ' ')"
echo "== SDK arm64e Swift interface first lines:"; head -2 "$SDK/usr/lib/swift/Swift.swiftmodule/arm64e-apple-ios.swiftinterface" 2>/dev/null
echo "== a non-core overlay interface, e.g. Foundation:"; find "$SDK/usr/lib/swift" -name 'arm64e-apple-ios.swiftinterface' -path '*Foundation*' 2>/dev/null | head -3
echo "== how many SDK interfaces are arm64e: $(find "$SDK/usr/lib/swift" -name 'arm64e-apple-ios.swiftinterface' 2>/dev/null | wc -l | tr -d ' ')"
echo "== done"
