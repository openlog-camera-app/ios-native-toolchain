#!/bin/bash
# Patch the SDK interface exactly as sdk.zip ships it, then establish the mechanism with the runner's
# own Xcode swift-frontend, which needs no LLVM and no host build. Three emits and one probe/control
# pair, each printed with its RC so the log carries the evidence rather than an assertion:
#   A  patched interface, recorded flags minus -O and minus -sil-debug-serialization  (expect 0)
#   B  patched interface, recorded flags minus -O only (keeps -sil-debug-serialization)
#   C  patched interface, recorded flags untouched (keeps -O)                          (expect failure)
#   APROBE    client at -O with A's binary module          (expect 0)
#   ACONTROL  client at -O with the interface, no module    (must fail)
set -uo pipefail
ROOT=$PWD
X=$(ls -d /Applications/Xcode_16.4.app 2>/dev/null || ls -d /Applications/Xcode_*.app | sort -V | tail -1)
sudo xcode-select -s "$X"; xcodebuild -version
SDK=$(xcrun --sdk iphoneos --show-sdk-path)
RES=$(dirname "$(xcrun --find swift-frontend)")/../lib/swift
RAW=$SDK/usr/lib/swift/Swift.swiftmodule/arm64-apple-ios.swiftinterface
echo "SDK=$SDK"; echo "RES=$RES"; ls -la "$RAW" || exit 1

echo "=== patch the interface exactly as sdk.zip ships it (strip macros, drop -O)"
PD=$ROOT/patched/usr/lib/swift/Swift.swiftmodule; mkdir -p $PD
cp "$RAW" $PD/
python3 tools/strip_macros.py $ROOT/patched 2>&1 | tail -5
PIF=$PD/arm64-apple-ios.swiftinterface
echo "macro decls left: $(grep -c '#externalMacro' "$PIF" || true)"
# strip_macros.py appends -sil-debug-serialization for the device fallback, but that flag makes the
# interface build trap in Mandatory Debug Serialization (and the -O client with it), so drop it here
# as well: the shipped interface must not carry it.
sed -i '' 's/ -sil-debug-serialization//' "$PIF"
PFLAGS=$(grep -m1 '^// swift-module-flags:' "$PIF" | sed 's#^// swift-module-flags: ##')
AFLAGS=$(printf '%s' "$PFLAGS" | sed 's/ -sil-debug-serialization//')
OFLAGS=$(grep -m1 '^// swift-module-flags:' "$RAW" | sed 's#^// swift-module-flags: ##')
echo "PFLAGS=$PFLAGS"
echo "AFLAGS=$AFLAGS"
echo "OFLAGS=$OFLAGS"

XF=$(xcrun -f swift-frontend); $XF -version 2>&1 | head -2
mkdir -p xcA/Swift.swiftmodule xcB/Swift.swiftmodule xcC/Swift.swiftmodule xciface/Swift.swiftmodule t
cp "$PIF" xciface/Swift.swiftmodule/
cat > t/main.swift <<'SW'
public func probe() -> String {
  if #available(iOS 16.0, *) { return "new" }
  return "old"
}
SW

emit() { # $1 = out dir, $2 = label, $3 = flags
  local T0=$(date +%s)
  # shellcheck disable=SC2086
  "$XF" -emit-module -parse-as-library -emit-module-path "$1/Swift.swiftmodule/arm64-apple-ios.swiftmodule" \
    -module-cache-path "/tmp/mc$2" -sdk "$SDK" -resource-dir "$RES" $3 "$PIF" >"/tmp/emit$2.log" 2>&1
  local rc=$?
  echo "${2}_RC=$rc ${2}_SECS=$(( $(date +%s) - T0 )) bytes=$(stat -f%z "$1/Swift.swiftmodule/arm64-apple-ios.swiftmodule" 2>/dev/null || echo none)"
  if [ $rc -ne 0 ]; then echo "--- ${2} first 12 log lines"; head -12 "/tmp/emit$2.log"; echo "--- ${2} last 12 log lines"; tail -12 "/tmp/emit$2.log"; fi
}
echo "=== emit A: patched interface, no -O, no -sil-debug-serialization"
emit $ROOT/xcA A "$AFLAGS"
# emit B (flag kept) is skipped: it traps in Mandatory Debug Serialization, recorded in runs
# 48735574281 and 48737611725 (B_RC=132).
echo "=== emit C: patched interface, recorded flags untouched (keeps -O)"
emit $ROOT/xcC C "$OFLAGS"
echo "=== emit D: as A but -target arm64-apple-ios15.0, matching the probe client"
mkdir -p $ROOT/xcD/Swift.swiftmodule
DFLAGS=$(printf '%s' "$AFLAGS" | sed 's#-target arm64-apple-ios18.5#-target arm64-apple-ios15.0#')
emit $ROOT/xcD D "$DFLAGS"

SDKMOD=$SDK/usr/lib/swift/Swift.swiftmodule
echo "=== SDK Swift module dir before: $(ls $SDKMOD | tr '\n' ' ')"
# Ship the patched interface into the SDK's own module directory: that is where sdk.zip puts it and
# the only place the loader looks first.
sudo cp -f "$PIF" "$SDKMOD/arm64-apple-ios.swiftinterface"
XCOMPILE=(-c -target arm64-apple-ios15.0 -sdk "$SDK" -resource-dir "$RES" -O -enable-objc-interop
          -swift-version 5 -runtime-compatibility-version none -Xcc -isysroot -Xcc "$SDK"
          -F "$SDK/System/Library/Frameworks" -Rmodule-loading t/main.swift)
probe() { # $1 module file (empty = none), $2 label
  sudo rm -f "$SDKMOD/arm64-apple-ios.swiftmodule"
  [ -n "$1" ] && sudo cp -f "$1" "$SDKMOD/arm64-apple-ios.swiftmodule"
  echo "--- $2 module dir: $(ls $SDKMOD | tr '\n' ' ')"
  "$XF" "${XCOMPILE[@]}" -module-cache-path "/tmp/mc$2" -module-name "P$2" -o "/tmp/p$2.o" >"/tmp/probe$2.log" 2>&1
  local rc=$?
  echo "$2_RC=$rc"
  echo "--- $2 load decision:"; grep -E "loaded module 'Swift'" "/tmp/probe$2.log" | head -3
  if [ $rc -ne 0 ]; then echo "--- $2 first 20 lines"; head -20 "/tmp/probe$2.log"; fi
  return 0
}
MODA=$ROOT/xcA/Swift.swiftmodule/arm64-apple-ios.swiftmodule
MODD=$ROOT/xcD/Swift.swiftmodule/arm64-apple-ios.swiftmodule
if [ "$(stat -f%z "$MODA" 2>/dev/null || echo 0)" -lt 5000000 ]; then
  echo "APROBE_RC=gated: no usable module from emit A"
else
  echo "=== APROBE: client at -O, A's module installed in the SDK dir (target as recorded)"
  probe "$MODA" APROBE
fi
if [ "$(stat -f%z "$MODD" 2>/dev/null || echo 0)" -lt 5000000 ]; then
  echo "DPROBE_RC=gated: no usable module from emit D"
else
  echo "=== DPROBE: client at -O, D's module installed in the SDK dir (target ios15.0)"
  probe "$MODD" DPROBE
fi
echo "=== CONTROL: identical compile, patched interface in place, no binary module"
probe "" ACONTROL
echo "--- control diagnostic grep:"; grep -iE 'Int32|metadata|availability|error:' /tmp/probeACONTROL.log | head -10
