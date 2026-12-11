#!/bin/bash
# Patch the SDK interface exactly as sdk.zip ships it, then prove the mechanism with the runner's own
# Xcode swift-frontend. Needs no LLVM and no host build, so it answers the mechanism question in
# minutes; the host frontend built in the other job must reproduce the same result.
set -uo pipefail
ROOT=$PWD
X=$(ls -d /Applications/Xcode_16.4.app 2>/dev/null || ls -d /Applications/Xcode_*.app | sort -V | tail -1)
sudo xcode-select -s "$X"; xcodebuild -version
SDK=$(xcrun --sdk iphoneos --show-sdk-path)
RES=$(dirname "$(xcrun --find swift-frontend)")/../lib/swift
IF=$SDK/usr/lib/swift/Swift.swiftmodule/arm64-apple-ios.swiftinterface
echo "SDK=$SDK"; echo "RES=$RES"; ls -la "$IF" || exit 1

echo "=== patch the interface exactly as sdk.zip ships it (strip macros, drop -O)"
PD=$ROOT/patched/usr/lib/swift/Swift.swiftmodule; mkdir -p $PD
cp "$IF" $PD/
python3 tools/strip_macros.py $ROOT/patched 2>&1 | tail -5
PIF=$PD/arm64-apple-ios.swiftinterface
echo "macro decls left: $(grep -c '#externalMacro' "$PIF" || true)"
grep -m1 '^// swift-module-flags:' "$PIF"
PFLAGS=$(grep -m1 '^// swift-module-flags:' "$PIF" | sed 's#^// swift-module-flags: ##')
echo "PFLAGS=$PFLAGS"

XF=$(xcrun -f swift-frontend); $XF -version 2>&1 | head -2
mkdir -p xc/Swift.swiftmodule xciface/Swift.swiftmodule t
cp "$PIF" xciface/Swift.swiftmodule/
T3=$(date +%s)
# shellcheck disable=SC2086
$XF -emit-module -parse-as-library -emit-module-path xc/Swift.swiftmodule/arm64-apple-ios.swiftmodule \
  -module-cache-path /tmp/mcx -sdk "$SDK" -resource-dir "$RES" $PFLAGS "$PIF" 2>&1 | tail -8
echo "XMOD_RC=${PIPESTATUS[0]} XMOD_SECS=$(( $(date +%s) - T3 ))"
du -h xc/Swift.swiftmodule/arm64-apple-ios.swiftmodule 2>/dev/null
cat > t/main.swift <<'SW'
public func probe() -> String {
  if #available(iOS 16.0, *) { return "new" }
  return "old"
}
SW
XCOMPILE=(-c -target arm64-apple-ios15.0 -sdk "$SDK" -resource-dir "$RES" -O -enable-objc-interop
          -swift-version 5 -runtime-compatibility-version none -Xcc -isysroot -Xcc "$SDK" t/main.swift)
echo "=== XPROBE: client at -O with the binary module built from the patched interface"
$XF "${XCOMPILE[@]}" -module-cache-path /tmp/mcx2 -module-name XOptProbe -I $ROOT/xc -o /tmp/xprobe.o 2>&1 | tail -12
echo "XPROBE_RC=${PIPESTATUS[0]}"
echo "=== XCONTROL: same compile, patched interface instead of the binary module"
$XF "${XCOMPILE[@]}" -module-cache-path /tmp/mcx3 -module-name XOptProbe2 -I $ROOT/xciface -o /tmp/xprobe2.o 2>&1 | tail -12
echo "XCONTROL_RC=${PIPESTATUS[0]}"
echo "=== XCONTROL diagnostic lines (must be the performance/availability one):"
$XF "${XCOMPILE[@]}" -module-cache-path /tmp/mcx4 -module-name XOptProbe3 -I $ROOT/xciface -o /tmp/xprobe3.o 2>&1 | grep -iE 'Int32|metadata|availability|error:' | head -10
