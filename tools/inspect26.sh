#!/bin/bash
# Where does Xcode 26.3 keep the iOS Swift stdlib modules? Its iPhoneOS SDK has no arm64-apple-ios.swiftinterface
# in usr/lib/swift/Swift.swiftmodule, so the lift has to take them from wherever they now live. This prints the
# layout, the stamps, and the counts the lift needs, without building anything.
set -uo pipefail
X=${1:-/Applications/Xcode_26.3.app}
DEVP=$X/Contents/Developer
export DEVELOPER_DIR=$DEVP
SDK=$(xcrun --sdk iphoneos --show-sdk-path)
FRONT=$DEVP/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift-frontend
TCLIB=$(cd "$(dirname "$FRONT")/../lib/swift" && pwd)
echo "== xcode: $X"; xcodebuild -version | head -2
echo "== sdk: $SDK"
echo "== frontend: $("$FRONT" -version | head -1)"
echo "== toolchain swift lib: $TCLIB"
echo "== SDK usr/lib/swift, first entries:"; ls "$SDK/usr/lib/swift" 2>/dev/null | head -12
echo "== SDK swiftmodule dirs: $(find "$SDK/usr/lib/swift" -maxdepth 1 -name '*.swiftmodule' -type d 2>/dev/null | wc -l | tr -d ' ')"
echo "== SDK arm64 interfaces: $(find "$SDK" -name 'arm64-apple-ios.swiftinterface' 2>/dev/null | wc -l | tr -d ' ')"
echo "== toolchain iphoneos dir:"; ls "$TCLIB/iphoneos" 2>/dev/null | head -8
PM=$(ls -d "$TCLIB"/iphoneos/prebuilt-modules/*/ 2>/dev/null | tail -1)
echo "== prebuilt-modules newest: ${PM:-<none>}"
if [ -n "${PM:-}" ]; then
  echo "   entries: $(ls "$PM" | wc -l | tr -d ' ')"
  echo "   first: $(ls "$PM" | head -5 | tr '\n' ' ')"
  echo "   arm64 binary modules: $(find "$PM" -name 'arm64-apple-ios.swiftmodule' | wc -l | tr -d ' ')"
  echo "   arm64 interfaces:     $(find "$PM" -name 'arm64-apple-ios.swiftinterface' | wc -l | tr -d ' ')"
  if [ -d "$PM/Swift.swiftmodule" ]; then
    echo "   Swift.swiftmodule holds: $(ls "$PM/Swift.swiftmodule" | tr '\n' ' ')"
    echo "   interface stamp: $(grep -m1 'swift-compiler-version' "$PM/Swift.swiftmodule/arm64-apple-ios.swiftinterface" 2>/dev/null | cut -c1-120)"
    echo "   module stamp:    $(strings -a "$PM/Swift.swiftmodule/arm64-apple-ios.swiftmodule" 2>/dev/null | grep -m1 -E 'Swift version [0-9]' | cut -c1-100)"
    ls -l "$PM/Swift.swiftmodule" 2>/dev/null | awk '{print "   "$5" "$9}'
  fi
fi
echo "== tbd stubs in the SDK: $(find "$SDK/usr/lib" -maxdepth 1 -name '*.tbd' | wc -l | tr -d ' ')"
echo "== SDK version file: $(grep -m1 -o '"Version": "[^"]*"' "$SDK/SDKSettings.json" 2>/dev/null)"

echo "== what the SDK's swiftmodule dirs actually hold"
for m in Swift Foundation UIKit; do
  d=$(find "$SDK" -maxdepth 6 -type d -name "$m.swiftmodule" | head -1)
  [ -n "$d" ] && echo "   $m: $(ls "$d" | tr '\n' ' ')"
done
echo "== SDK-wide slices:"
echo "   arm64-apple-ios.swiftmodule (binary): $(find "$SDK" -name 'arm64-apple-ios.swiftmodule' | wc -l | tr -d ' ')"
echo "   arm64e-apple-ios.swiftmodule (binary): $(find "$SDK" -name 'arm64e-apple-ios.swiftmodule' | wc -l | tr -d ' ')"
echo "   any *.swiftinterface: $(find "$SDK" -name '*.swiftinterface' | wc -l | tr -d ' ')"
echo "== prebuilt-modules slices:"
if [ -n "${PM:-}" ]; then
  echo "   arm64 binary: $(find "$PM" -name 'arm64-apple-ios.swiftmodule' | wc -l | tr -d ' ')"
  echo "   arm64e binary: $(find "$PM" -name 'arm64e-apple-ios.swiftmodule' | wc -l | tr -d ' ')"
  echo "   interfaces: $(find "$PM" -name '*.swiftinterface' | wc -l | tr -d ' ')"
  echo "   Foundation holds: $(ls "$PM/Foundation.swiftmodule" 2>/dev/null | tr '\n' ' ')"
fi
echo "== other Xcodes on this image:"; ls -d /Applications/Xcode*.app
for X2 in /Applications/Xcode*.app; do
  S2="$X2/Contents/Developer/Platforms/iPhoneOS.platform/Developer/SDKs"
  echo "   $X2 -> $(ls "$S2" 2>/dev/null | tr '\n' ' ')"
done
echo "INSPECT_DONE"
