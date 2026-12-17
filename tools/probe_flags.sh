set +uo pipefail
# Does any flag the app passes reproduce the device's "missing return" on the 6.1.2 Swift interface, under
# Apple's 6.2.4 frontend (which compiles that same interface cleanly with no extra flags)?
X16=/Applications/Xcode_16.4.app
X26=/Applications/Xcode_26.3.app
export DEVELOPER_DIR=$X16/Contents/Developer
SDK16=$(xcrun --sdk iphoneos --show-sdk-path)
RES16="$(xcrun clang -print-resource-dir)/include"
FRONT=$X26/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift-frontend
echo "== frontend: $($FRONT -version 2>&1 | head -1)"

OUTZIP=$PWD/sdk16-ifaces.zip
HOSTFRONT="" PREMODS="" bash tools/build_sdk.sh "$RES16" "$OUTZIP" "" "" > build_sdk.log 2>&1
echo "build_sdk rc=$?"; tail -2 build_sdk.log
T=$(mktemp -d); unzip -q "$OUTZIP" -d "$T" || { echo "FATAL unpack"; exit 1; }
SDK=$T/iPhoneOS.sdk; RESD=$T/swiftres
IF=$SDK/usr/lib/swift/Swift.swiftmodule/arm64-apple-ios.swiftinterface
[ -f "$IF" ] || { echo "FATAL no $IF"; exit 1; }
echo "== recorded flags:"; grep -m1 '^// swift-module-flags:' "$IF"
echo "== recorded ignorable flags:"; grep -m1 '^// swift-module-flags-ignorable:' "$IF"
echo "== line 10536 area:"; sed -n '10530,10540p' "$IF"

run() { # $1 = label, rest = extra flags
  local label=$1; shift
  local CACHE=$(mktemp -d)
  if "$FRONT" -compile-module-from-interface "$IF" -o "$T/v.swiftmodule" -module-name Swift -parse-stdlib \
      -target arm64-apple-ios15.0 -sdk "$SDK" -resource-dir "$RESD" -module-cache-path "$CACHE" "$@" \
      > "$T/v.log" 2>&1; then
    echo "PASS  $label"
  else
    echo "FAIL  $label"
    grep -m3 -E 'error:' "$T/v.log" | sed 's/^/      /'
  fi
}
run "baseline (no extra flags)"
run "+ -swift-version 5" -swift-version 5
run "+ -swift-version 6" -swift-version 6
run "+ -runtime-compatibility-version none" -runtime-compatibility-version none
run "+ app set (5, runtime none, objc interop)" -swift-version 5 -runtime-compatibility-version none -enable-objc-interop
run "+ -strict-concurrency=complete" -strict-concurrency=complete
run "+ -enable-upcoming-feature InferSendableFromCaptures" -enable-upcoming-feature InferSendableFromCaptures
run "+ -enable-experimental-feature NonescapableTypes" -enable-experimental-feature NonescapableTypes
run "+ -O" -O
echo "== done"
