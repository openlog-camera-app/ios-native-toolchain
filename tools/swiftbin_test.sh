#!/bin/bash
# Validate that a binary Swift.swiftmodule, built from the SDK's own Swift.swiftinterface by the
# same compiler, removes the -O performance diagnostic ("Using type 'Int32' can cause metadata
# allocation or locks"). Also measures build time and module size.
# Runs on a macOS runner with Xcode (Apple's swiftc, same 6.1.2 source as our on-device frontend).
set -uo pipefail
X=$(ls -d /Applications/Xcode_16.4.app 2>/dev/null || ls -d /Applications/Xcode_*.app | sort -V | tail -1)
sudo xcode-select -s "$X"
xcodebuild -version
swiftc --version 2>&1 | head -3
SDK=$(xcrun --sdk iphoneos --show-sdk-path)
echo "SDK=$SDK"
IF="$SDK/usr/lib/swift/Swift.swiftmodule/arm64-apple-ios.swiftinterface"
ls -la "$IF" || exit 1
echo "=== interface header:"
head -4 "$IF" | cut -c1-500
echo "=== binaries already in the SDK's Swift.swiftmodule dir:"
ls -la "$SDK/usr/lib/swift/Swift.swiftmodule/" | head -12

mkdir -p t && cat > t/main.swift <<'SW'
import Foundation
func probe() -> String {
  if #available(iOS 16.0, *) {
    return "new \(ProcessInfo.processInfo.operatingSystemVersionString)"
  }
  return "old"
}
print(probe())
SW

echo "=== A: -O, interface only (expect the Int32 metadata diagnostic)"
swiftc -O -target arm64-apple-ios15.0 -sdk "$SDK" -c t/main.swift -o /tmp/a.o 2>&1 | tail -14
echo "A_RC=${PIPESTATUS[0]}"

echo "=== B: build the binary module from the interface at -Onone"
mkdir -p bm/Swift.swiftmodule
FLAGS=$(grep -m1 '^// swift-module-flags:' "$IF" | sed 's#^// swift-module-flags: ##')
echo "FLAGS=$FLAGS"
T0=$(date +%s)
# shellcheck disable=SC2086
swiftc -emit-module -parse-as-library -emit-module-path bm/Swift.swiftmodule/arm64-apple-ios.swiftmodule $FLAGS "$IF" 2>&1 | tail -14
echo "B_RC=${PIPESTATUS[0]} B_SECS=$(( $(date +%s) - T0 ))"
ls -la bm/Swift.swiftmodule/ 2>/dev/null
du -sh bm 2>/dev/null

echo "=== C: -O with the binary module searched first (expect success)"
swiftc -O -I bm -target arm64-apple-ios15.0 -sdk "$SDK" -c t/main.swift -o /tmp/c.o 2>&1 | tail -14
echo "C_RC=${PIPESTATUS[0]}"
ls -la /tmp/c.o 2>/dev/null

echo "=== D: same compile, -Onone, no binary module (v0.7.3 baseline)"
swiftc -Onone -target arm64-apple-ios15.0 -sdk "$SDK" -c t/main.swift -o /tmp/d.o 2>&1 | tail -6
echo "D_RC=${PIPESTATUS[0]}"

echo "=== E: confirm the module really was loaded from bm (verbose module loading)"
swiftc -O -I bm -target arm64-apple-ios15.0 -sdk "$SDK" -c t/main.swift -o /tmp/e.o -Xfrontend -debug-module-loading 2>&1 | grep -i "Swift.swiftmodule\|Swift.swiftinterface" | head -8
echo "E_RC=${PIPESTATUS[0]}"
