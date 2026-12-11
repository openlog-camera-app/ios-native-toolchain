#!/bin/bash
# usage: build_modules.sh <host-swift-frontend> <unpacked-sdk-dir> <swift-resource-dir>
# Emits a binary <triple>.swiftmodule next to every .swiftinterface inside the SDK subset, using the
# macOS host swift-frontend built from the same swift-6.1.2-RELEASE checkout as odswift, so the phone
# deserializes the stdlib instead of building it (a deserialized module never runs the diagnostic pass
# that traps on device).
#
# Input must be the *patched* interfaces that ship inside sdk.zip: macros stripped (the frontend has no
# SWIFT_BUILD_SWIFT_SYNTAX) and -O dropped from the recorded flags. build_sdk.sh runs this after
# strip_macros.py, so that holds.
# bash 3.2 safe: no mapfile, no associative arrays.
set -uo pipefail
FRONT=${1:?host swift-frontend path, or "xcode" for the runner's own}
SDK=${2:?unpacked iPhoneOS.sdk path}
RES=${3:?swift resource dir (shims + clang include)}
if [ "$FRONT" = "xcode" ]; then FRONT=$(xcrun -f swift-frontend); fi
[ -x "$FRONT" ] || { echo "no executable host frontend at $FRONT"; exit 1; }

# The module records the emitting compiler's revision string and the phone's loader compares it with its
# own. Xcode's frontend would record "swiftlang-...", which our compiler rejects as RevisionIncompatible,
# so force our tag at emission. This is the compiler's own debug hook for exactly this case
# (lib/Serialization/Serialization.cpp writes whatever SWIFT_DEBUG_FORCE_SWIFTMODULE_REVISION holds).
SWIFT_SERIALIZATION_TAG=${SWIFT_SERIALIZATION_TAG:-swift-6.1.2-RELEASE}
export SWIFT_DEBUG_FORCE_SWIFTMODULE_REVISION="$SWIFT_SERIALIZATION_TAG"
echo "serialization tag stamped into every module: $SWIFT_SERIALIZATION_TAG"
[ -d "$SDK/usr/lib/swift" ] || { echo "no usr/lib/swift in $SDK"; exit 1; }

echo "host frontend: $("$FRONT" -version 2>&1 | head -2 | tr '\n' ' ')"
echo "sdk: $SDK"
echo "resource-dir: $RES"

CACHE=$(mktemp -d); LOG=$(mktemp); LIST=$(mktemp)
find "$SDK/usr/lib/swift" "$SDK/System/Library/Frameworks" -name '*-apple-ios.swiftinterface' 2>/dev/null | sort > "$LIST"
N=$(wc -l < "$LIST" | tr -d ' ')
echo "interfaces: $N"

emit() { # $1 = interface path
  local IF=$1 OUT="${1%.swiftinterface}.swiftmodule" FLAGS MODNAME TGT
  # the interface does not carry its target or module name on the command line, so derive both:
  # without -target the frontend falls back to the host triple and cannot load the stdlib,
  # without -module-name it takes the file name ("arm64-apple-ios"), which is not an identifier.
  MODNAME=$(basename "$(dirname "$IF")" .swiftmodule)
  TGT=$(grep -m1 '^// swift-module-flags:' "$IF" | sed -n 's/.*-target \([^ ]*\) .*/\1/p')
  [ -n "$TGT" ] || TGT=arm64-apple-ios16.0
  # preferred form: the frontend reads the interface's own recorded swift-module-flags
  if "$FRONT" -compile-module-from-interface "$IF" -o "$OUT" -module-name "$MODNAME" -target "$TGT" \
       -sdk "$SDK" -resource-dir "$RES" -module-cache-path "$CACHE" >>"$LOG" 2>&1; then
    return 0
  fi
  # fallback for a frontend without that mode: feed the recorded flags by hand
  FLAGS=$(grep -m1 '^// swift-module-flags:' "$IF" | sed 's#^// swift-module-flags: ##')
  [ -n "$FLAGS" ] || return 1
  # shellcheck disable=SC2086
  "$FRONT" -emit-module -parse-as-library -emit-module-path "$OUT" $FLAGS \
    -sdk "$SDK" -resource-dir "$RES" -module-cache-path "$CACHE" "$IF" >>"$LOG" 2>&1
}

ok=0; FAILED=$(mktemp)
while IFS= read -r IF; do
  if emit "$IF"; then ok=$((ok+1)); else echo "$IF" >> "$FAILED"; fi
done < "$LIST"

# second pass: a module can fail only because a dependency had not been emitted yet
nfail=$(wc -l < "$FAILED" | tr -d ' ')
if [ "$nfail" -gt 0 ]; then
  RETRY=$(mktemp)
  while IFS= read -r IF; do
    if emit "$IF"; then ok=$((ok+1)); else echo "$IF" >> "$RETRY"; fi
  done < "$FAILED"
  nfail=$(wc -l < "$RETRY" | tr -d ' ')
  if [ "$nfail" -gt 0 ]; then
    echo "MODULES_FAILED=$nfail"
    while IFS= read -r IF; do echo "  fail $(basename "$(dirname "$IF")")"; done < "$RETRY"
    echo "--- last 40 log lines"; tail -40 "$LOG"
  fi
fi

echo "MODULES_OK=$ok MODULES_FAIL=$nfail"
echo "binary modules in sdk: $(find "$SDK" -name '*-apple-ios.swiftmodule' | wc -l | tr -d ' ') of $N"
echo "sdk size now: $(du -sh "$SDK" 2>/dev/null | cut -f1)"
[ "$nfail" -eq 0 ]
