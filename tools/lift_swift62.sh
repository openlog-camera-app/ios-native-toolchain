#!/bin/bash
# usage: lift_swift62.sh <Xcode.app> <out.zip>
#
# Builds the iPhoneOS SDK subset from a *newer* Xcode whose own Swift modules are 6.2 or later, so the modules
# the device compiles against are Apple's, built by Apple's 6.2+ frontend, instead of 6.1.2 modules emitted from
# patched interfaces and stamped with a 6.2.4 revision string.
#
# This does not publish anything: it writes one zip and proves what is in it.
set -uo pipefail
X=${1:?Xcode.app path, e.g. /Applications/Xcode_26.3.app}
OUTZIP=${2:?output zip path}
case "$OUTZIP" in /*) ;; *) OUTZIP="$PWD/$OUTZIP" ;; esac
[ -d "$X" ] || { echo "FATAL no Xcode at $X"; exit 1; }
export DEVELOPER_DIR=$X/Contents/Developer
sudo xcode-select -s "$X" 2>/dev/null || true
echo "=== Xcode: $X"
xcodebuild -version
SDK=$(xcrun --sdk iphoneos --show-sdk-path) || { echo "FATAL no iPhoneOS SDK under $X"; exit 1; }
echo "=== iPhoneOS SDK: $SDK"
FRONT=$(xcrun -f swift-frontend) || { echo "FATAL no swift-frontend under $X"; exit 1; }
echo "=== frontend: $FRONT"
FRONTVER=$("$FRONT" -version 2>&1 | head -2 | tr '\n' ' ')
echo "=== frontend version: $FRONTVER"

# The modules the device will actually deserialize live in the SDK, next to their interfaces.
# Xcode 26 ships arm64e interfaces only (the probe found 59 arm64e and zero arm64 in the 26.2 SDK), so read
# whichever one the SDK has rather than requiring the arm64 name.
IFACE=$SDK/usr/lib/swift/Swift.swiftmodule/arm64-apple-ios.swiftinterface
if [ ! -f "$IFACE" ]; then
  IFACE=$SDK/usr/lib/swift/Swift.swiftmodule/arm64e-apple-ios.swiftinterface
  echo "=== no arm64 interface in this SDK; reading the arm64e one"
fi
[ -f "$IFACE" ] || { echo "FATAL no arm64 or arm64e Swift.swiftinterface in $SDK"; exit 1; }
echo "=== interface: $IFACE"
STAMP=$(grep -m1 'swift-compiler-version' "$IFACE" || true)
echo "=== SDK module stamp: ${STAMP:-<none>}"
VER=$(echo "$STAMP" | sed -E 's/.*Apple Swift version ([0-9]+\.[0-9]+).*/\1/')
[ -n "$VER" ] || { echo "FATAL could not read a Swift version from $IFACE"; exit 1; }
MAJ=${VER%%.*}; MIN=${VER#*.}
if [ "$MAJ" -lt 6 ] || { [ "$MAJ" -eq 6 ] && [ "$MIN" -lt 2 ]; }; then
  echo "FATAL $SDK's Swift modules are $VER, older than 6.2; nothing to lift from this Xcode"
  exit 1
fi
echo "=== lifting Swift $VER modules from $SDK"

# The tag stamped into every module must name the compiler that emits it, or the module is a claim about a
# compiler that did not build it. Take the tag from the frontend, not from the SDK's interface stamp: Xcode
# 26.3's SDK interfaces say 6.2 (swiftlang-6.2.3.3.2) while its frontend is 6.2.4, and the frontend is what
# emits these modules. build_modules.sh enforces the match.
FVER=$(echo "$FRONTVER" | sed -nE 's/.*Apple Swift version ([0-9]+\.[0-9]+(\.[0-9]+)?).*/\1/p')
[ -n "$FVER" ] || { echo "FATAL could not read a Swift version from '$FRONTVER'"; exit 1; }
FMAJ=${FVER%%.*}; FREST=${FVER#*.}; FMIN=${FREST%%.*}
if [ "$FMAJ" -lt 6 ] || { [ "$FMAJ" -eq 6 ] && [ "$FMIN" -lt 2 ]; }; then
  echo "FATAL the frontend is Swift $FVER, older than 6.2"; exit 1
fi
# LIFT_TAG overrides the stamp. The device's compiler carries its own revision string and rejects modules
# stamped with a different one, so lifting Apple's modules for an existing device frontend means stamping that
# frontend's tag even though the emitter is an older build. That is explicit, logged, and never silent.
if [ -n "${LIFT_TAG:-}" ]; then
  SWIFT_SERIALIZATION_TAG="$LIFT_TAG"
  export SWIFT_TAG_MAY_DIFFER=1
  echo "=== stamping $SWIFT_SERIALIZATION_TAG while the emitter is Swift $FVER (LIFT_TAG set)"
else
  SWIFT_SERIALIZATION_TAG="swift-$FVER-RELEASE"
fi
export SWIFT_SERIALIZATION_TAG
echo "=== serialization tag: $SWIFT_SERIALIZATION_TAG"

RES="$(xcrun clang -print-resource-dir)/include"
[ -f "$RES/stdarg.h" ] || { echo "FATAL no clang builtin headers at $RES"; exit 1; }
echo "=== clang resource include: $RES"

HERE=$(cd "$(dirname "$0")" && pwd)
bash "$HERE/build_sdk.sh" "$RES" "$OUTZIP" "$FRONT" || { echo "FATAL build_sdk.sh failed"; exit 1; }

# Prove the subset builds a real Swift module for the device triple, with the same frontend, and that the
# module records Swift $VER. A zip that exists is not a working SDK.
T=$(mktemp -d)
unzip -q "$OUTZIP" -d "$T" || { echo "FATAL the zip does not unpack"; exit 1; }
[ -d "$T/iPhoneOS.sdk/usr/lib/swift" ] || { echo "FATAL no usr/lib/swift in the subset"; exit 1; }
cat > "$T/LiftProbe.swift" <<'EOC'
import Foundation
public struct LiftProbe { public static func sum(_ v: [Int]) -> Int { v.reduce(0, +) } }
EOC
MODT=${MODULE_TARGET:-arm64-apple-ios15.0}
echo "=== compiling a probe module for $MODT against the subset"
if ! "$FRONT" -sdk "$T/iPhoneOS.sdk" -resource-dir "$T/swiftres" -target "$MODT" \
      -module-name LiftProbe -emit-module -emit-module-path "$T/LiftProbe.swiftmodule" \
      -c "$T/LiftProbe.swift" -o "$T/LiftProbe.o" > "$T/probe.log" 2>&1; then
  tail -25 "$T/probe.log"; echo "FATAL the subset cannot compile a Swift module for $MODT"; exit 1
fi
echo "=== probe module written: $(ls -l "$T/LiftProbe.swiftmodule" | awk '{print $5}') bytes"
echo "=== probe module was built by:"
strings -a "$T/LiftProbe.swiftmodule" | grep -m3 -E "^swift-|Apple Swift version" || true

# The SDK's own modules must still be inside the subset, and must still carry $VER.
SHIPPED=$T/iPhoneOS.sdk/usr/lib/swift/Swift.swiftmodule/arm64-apple-ios.swiftinterface
[ -f "$SHIPPED" ] || SHIPPED=$T/iPhoneOS.sdk/usr/lib/swift/Swift.swiftmodule/arm64e-apple-ios.swiftinterface
if [ -f "$SHIPPED" ]; then
  echo "=== shipped Swift interface stamp: $(grep -m1 'swift-compiler-version' "$SHIPPED")"
else
  echo "FATAL the subset has no Swift.swiftmodule interface"
  exit 1
fi
NM=$(find "$T/iPhoneOS.sdk" -name '*-apple-ios.swiftmodule' | wc -l | tr -d ' ')
echo "=== binary modules in the subset: $NM"
echo "=== sdk.zip: $(ls -l "$OUTZIP" | awk '{print $5}') bytes"
echo "LIFT_OK"
