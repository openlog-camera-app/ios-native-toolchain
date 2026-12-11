#!/bin/bash
# usage: swift_remit.sh [path-to-host-swift-frontend]
# Re-emits the stdlib module with a host frontend that was built elsewhere, at two targets, and
# probes each. Exists so a frontend build does not have to be repeated to test a flag or target change.
set -uo pipefail
ROOT=$PWD
FRONT=${1:-$ROOT/swhost/swift-frontend}
[ -x "$FRONT" ] || { echo "no executable frontend at $FRONT"; exit 1; }
X=$(ls -d /Applications/Xcode_16.4.app 2>/dev/null || ls -d /Applications/Xcode_*.app | sort -V | tail -1)
sudo xcode-select -s "$X"; xcodebuild -version
SDK=$(xcrun --sdk iphoneos --show-sdk-path)
RES=$(dirname "$(xcrun --find swift-frontend)")/../lib/swift
RAW=$SDK/usr/lib/swift/Swift.swiftmodule/arm64-apple-ios.swiftinterface
$FRONT -version 2>&1 | head -2
echo "SDK=$SDK"; echo "RES=$RES"

PD=$ROOT/patched/usr/lib/swift/Swift.swiftmodule; mkdir -p $PD
cp "$RAW" $PD/
python3 tools/strip_macros.py $ROOT/patched 2>&1 | tail -3
PIF=$PD/arm64-apple-ios.swiftinterface
# strip_macros.py appends -sil-debug-serialization for the device fallback, but that flag makes the
# interface build trap in Mandatory Debug Serialization (and the -O client with it), so drop it here
# as well: the shipped interface must not carry it.
sed -i '' 's/ -sil-debug-serialization//' "$PIF"
PFLAGS=$(grep -m1 '^// swift-module-flags:' "$PIF" | sed 's#^// swift-module-flags: ##')
AFLAGS=$(printf '%s' "$PFLAGS" | sed 's/ -sil-debug-serialization//')
DFLAGS=$(printf '%s' "$AFLAGS" | sed 's#-target arm64-apple-ios18.5#-target arm64-apple-ios15.0#')
echo "AFLAGS=$AFLAGS"
echo "DFLAGS=$DFLAGS"
mkdir -p xcA/Swift.swiftmodule xcD/Swift.swiftmodule xciface/Swift.swiftmodule t
cp "$PIF" xciface/Swift.swiftmodule/
cat > t/main.swift <<'SW'
public func probe() -> String {
  if #available(iOS 16.0, *) { return "new" }
  return "old"
}
SW

emit() { # $1 dir, $2 label, $3 flags
  local T0=$(date +%s)
  # shellcheck disable=SC2086
  "$FRONT" -emit-module -parse-as-library -emit-module-path "$1/Swift.swiftmodule/arm64-apple-ios.swiftmodule" \
    -module-cache-path "/tmp/mc$2" -sdk "$SDK" -resource-dir "$RES" $3 "$PIF" >"/tmp/emit$2.log" 2>&1
  local rc=$?
  local sz=$(stat -f%z "$1/Swift.swiftmodule/arm64-apple-ios.swiftmodule" 2>/dev/null || echo 0)
  echo "${2}_RC=$rc ${2}_SECS=$(( $(date +%s) - T0 )) ${2}_BYTES=$sz"
  if [ $rc -ne 0 ]; then echo "--- ${2} last 12 lines"; tail -12 "/tmp/emit$2.log"; fi
}
echo "=== our frontend, emit A (no -O, no -sil-debug-serialization, target as recorded)"
emit $ROOT/xcA A "$AFLAGS"
echo "=== our frontend, emit D (same flags, -target arm64-apple-ios15.0)"
emit $ROOT/xcD D "$DFLAGS"

SDKMOD=$SDK/usr/lib/swift/Swift.swiftmodule
echo "=== SDK Swift module dir before: $(ls $SDKMOD | tr '\n' ' ')"
sudo cp -f "$PIF" "$SDKMOD/arm64-apple-ios.swiftinterface"
XCOMPILE=(-c -target arm64-apple-ios15.0 -sdk "$SDK" -resource-dir "$RES" -O -enable-objc-interop
          -swift-version 5 -runtime-compatibility-version none -Xcc -isysroot -Xcc "$SDK"
          -F "$SDK/System/Library/Frameworks" -Rmodule-loading t/main.swift)
probe() { # $1 module file (empty = none), $2 label
  sudo rm -f "$SDKMOD/arm64-apple-ios.swiftmodule"
  [ -n "$1" ] && sudo cp -f "$1" "$SDKMOD/arm64-apple-ios.swiftmodule"
  echo "--- $2 module dir: $(ls $SDKMOD | tr '\n' ' ')"
  "$FRONT" "${XCOMPILE[@]}" -module-cache-path "/tmp/mc$2" -module-name "P$2" -o "/tmp/p$2.o" >"/tmp/probe$2.log" 2>&1
  local rc=$?
  echo "$2_RC=$rc"
  echo "--- $2 load decision:"; grep -E "loaded module 'Swift'" "/tmp/probe$2.log" | head -3
  if [ $rc -ne 0 ]; then echo "--- $2 first 20 lines"; head -20 "/tmp/probe$2.log"; fi
  return 0
}
gate() { stat -f%z "$1/Swift.swiftmodule/arm64-apple-ios.swiftmodule" 2>/dev/null || echo 0; }
echo "=== CONTROL first: client at -O, patched interface in place, no binary module."
echo "    This is the one that says whether our frontend reproduces the phone's trap at all."
probe "" CONTROL
for V in A D; do
  SZ=$(gate $ROOT/xc$V)
  if [ "$SZ" -ge 5000000 ]; then
    echo "=== ${V}PROBE: client at -O, ${V}'s module installed in the SDK dir (${SZ} bytes)"
    probe $ROOT/xc$V/Swift.swiftmodule/arm64-apple-ios.swiftmodule ${V}PROBE
  else
    echo "${V}PROBE_RC=gated: no usable module from emit $V (size $SZ)"
  fi
done
