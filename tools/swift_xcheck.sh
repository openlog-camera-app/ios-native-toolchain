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

# swift-frontend invoked directly does not add the SDK's Swift module path the way the driver does,
# so _StringProcessing and friends are invisible without this.
XCOMPILE=(-c -target arm64-apple-ios15.0 -sdk "$SDK" -resource-dir "$RES" -O -enable-objc-interop
          -swift-version 5 -runtime-compatibility-version none -Xcc -isysroot -Xcc "$SDK"
          -I "$SDK/usr/lib/swift" -F "$SDK/System/Library/Frameworks" -Rmodule-loading t/main.swift)
MOD=$ROOT/xcA/Swift.swiftmodule/arm64-apple-ios.swiftmodule
MODSZ=$(stat -f%z "$MOD" 2>/dev/null || echo 0)
probe() { # $1 dir, $2 label
  "$XF" "${XCOMPILE[@]}" -module-cache-path "/tmp/mc$2" -module-name "P$2" -I "$1" -o "/tmp/p$2.o" >"/tmp/probe$2.log" 2>&1
  local rc=$?
  echo "$2_RC=$rc"
  echo "--- $2 module load decisions:"; grep -iE "loading module 'Swift'|loaded module 'Swift'|building module 'Swift'|Swift.swiftmodule" "/tmp/probe$2.log" | head -6
  if [ $rc -ne 0 ]; then echo "--- $2 first 20 lines"; head -20 "/tmp/probe$2.log"; fi
  return $rc
}
if [ "$MODSZ" -lt 5000000 ]; then
  echo "APROBE_RC=gated: no usable module (size $MODSZ, need >= 5 MB) - the probe would prove nothing"
  echo "ACONTROL_RC=gated"
else
  echo "=== APROBE: client at -O with A's binary module (module targets ios18.5)"
  probe $ROOT/xcA APROBE || true
  DSZ=$(stat -f%z $ROOT/xcD/Swift.swiftmodule/arm64-apple-ios.swiftmodule 2>/dev/null || echo 0)
  if [ "$DSZ" -ge 5000000 ]; then
    echo "=== DPROBE: client at -O with D's binary module (module targets ios15.0, same as the client)"
    probe $ROOT/xcD DPROBE || true
  else
    echo "DPROBE_RC=gated: no usable module from emit D (size $DSZ)"
  fi
fi
echo "=== ACONTROL: identical compile, patched interface instead of a binary module"
$XF "${XCOMPILE[@]}" -module-cache-path /tmp/mcp2 -module-name XOptProbe2 -I $ROOT/xciface -o /tmp/xprobe2.o >/tmp/ctrl.log 2>&1
echo "ACONTROL_RC=$?"
echo "--- control output, first 25 lines"; head -25 /tmp/ctrl.log
echo "--- control diagnostic grep:"; grep -iE 'Int32|metadata|availability|error:' /tmp/ctrl.log | head -10
