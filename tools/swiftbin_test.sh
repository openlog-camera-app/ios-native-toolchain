#!/bin/bash
# Does a binary Swift.swiftmodule built from the SDK's Swift.swiftinterface (same flags the loader uses,
# minus the optimization level) get accepted by the compiler, and does it remove the -O performance
# diagnostic? Apple's swiftc stands in for our on-device frontend here, which is the same 6.1.2 source.
set -uo pipefail
. "$(cd "$(dirname "$0")" && pwd)/ci_env.sh"
ci_header
X=$(pick_xcode) || { echo "FATAL no Xcode under $XCODE_ROOT"; exit 1; }
echo "xcode selected: $X"
sudo -n xcode-select -s "$X" 2>/dev/null || { export DEVELOPER_DIR=$X/Contents/Developer; echo "note: no passwordless sudo; DEVELOPER_DIR=$DEVELOPER_DIR"; }
xcodebuild -version
swiftc --version 2>&1 | head -2
SDK=$(xcrun --sdk iphoneos --show-sdk-path)
XF=$(xcrun -f swift-frontend)
RES=$(cd "$(dirname "$XF")/../lib/swift" && pwd)
echo "SDK=$SDK"; echo "XF=$XF"; echo "RES=$RES"
IF="$SDK/usr/lib/swift/Swift.swiftmodule/arm64-apple-ios.swiftinterface"
ls -la "$IF" || exit 1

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

echo "=== A: -O, interface only (client compile; our device hits the Int32 diagnostic here)"
swiftc -O -target arm64-apple-ios15.0 -sdk "$SDK" -c t/main.swift -o /tmp/a.o 2>&1 | tail -8
echo "A_RC=${PIPESTATUS[0]}"

echo "=== B: interface build at -Onone with the interface's own module flags (what the app will do)"
FLAGS=$(grep -m1 '^// swift-module-flags:' "$IF" | sed 's#^// swift-module-flags: ##' | sed 's/ -O / /; s/ -O$//')
echo "FLAGS=$FLAGS"
mkdir -p bm/Swift.swiftmodule /tmp/mc
T0=$(date +%s)
# shellcheck disable=SC2086
"$XF" -emit-module -parse-as-library -emit-module-path bm/Swift.swiftmodule/arm64-apple-ios.swiftmodule \
  -module-cache-path /tmp/mc -sdk "$SDK" -resource-dir "$RES" $FLAGS "$IF" 2>&1 | tail -10
echo "B_RC=${PIPESTATUS[0]} B_SECS=$(( $(date +%s) - T0 ))"
ls -la bm/Swift.swiftmodule/ 2>/dev/null; du -sh bm/Swift.swiftmodule/*.swiftmodule 2>/dev/null

echo "=== C: -O client with that binary module searched first"
swiftc -O -I bm -target arm64-apple-ios15.0 -sdk "$SDK" -c t/main.swift -o /tmp/c.o 2>&1 | tail -8
echo "C_RC=${PIPESTATUS[0]}"; ls -la /tmp/c.o 2>/dev/null

echo "=== D: proof the binary module is the one loaded"
swiftc -O -I bm -target arm64-apple-ios15.0 -sdk "$SDK" -c t/main.swift -o /tmp/d.o -Xfrontend -debug-module-loading 2>&1 | grep -i "Swift.swiftmodule\|Swift.swiftinterface" | head -6
echo "D_RC=${PIPESTATUS[0]}"

echo "=== E: sanity, module still validates when the client targets a newer min OS"
swiftc -O -I bm -target arm64-apple-ios17.0 -sdk "$SDK" -c t/main.swift -o /tmp/e.o 2>&1 | tail -5
echo "E_RC=${PIPESTATUS[0]}"
