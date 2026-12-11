#!/bin/bash
# usage: build_modules.sh <host-swift-frontend|xcode> <unpacked-sdk-dir> <swift-resource-dir>
# Emits a binary <triple>.swiftmodule next to every .swiftinterface inside the SDK subset, so the phone
# deserializes the SDK modules instead of building them from source at compile time (the source build is
# what trips the stdlib performance diagnostic and then the SIGTRAP on device).
#
# Input must be the *patched* interfaces that ship inside sdk.zip: macros stripped (the frontend has no
# SWIFT_BUILD_SWIFT_SYNTAX) and -O dropped from the recorded flags. build_sdk.sh runs this after
# strip_macros.py, so that holds.
# bash 3.2 safe: no mapfile, no associative arrays, no temp list files.
set -uo pipefail
FRONT=${1:?frontend path, or xcode for the runner own}
SDK=${2:?unpacked iPhoneOS.sdk path}
RES=${3:?swift resource dir (shims + clang include)}
if [ "$FRONT" = "xcode" ]; then FRONT=$(xcrun -f swift-frontend); fi
[ -x "$FRONT" ] || { echo "no executable host frontend at $FRONT"; exit 1; }
[ -d "$SDK/usr/lib/swift" ] || { echo "no usr/lib/swift in $SDK"; exit 1; }

# The module records the emitting compiler's revision string and the phone's loader compares it with its
# own. Xcode's frontend would record "swiftlang-...", which our compiler rejects as RevisionIncompatible,
# so force our tag at emission. This is the compiler's own debug hook for exactly this case
# (lib/Serialization/Serialization.cpp writes whatever SWIFT_DEBUG_FORCE_SWIFTMODULE_REVISION holds).
SWIFT_SERIALIZATION_TAG=${SWIFT_SERIALIZATION_TAG:-swift-6.1.2-RELEASE}
export SWIFT_DEBUG_FORCE_SWIFTMODULE_REVISION="$SWIFT_SERIALIZATION_TAG"
echo "serialization tag stamped into every module: $SWIFT_SERIALIZATION_TAG"
echo "module target: ${MODULE_TARGET:-arm64-apple-ios15.0}"
echo "host frontend: $("$FRONT" -version 2>&1 | head -2 | tr '\n' ' ')"
echo "sdk: $SDK"
echo "resource-dir: $RES"

CACHE=$(mktemp -d)
LOG=$(mktemp)

IFACES=$(find "$SDK/usr/lib/swift" "$SDK/System/Library/Frameworks" -name '*-apple-ios.swiftinterface' 2>/dev/null | sort)
# Optional restriction: emitting every interface in the SDK takes over an hour on a runner, so the app
# build ships a core set instead. MODULE_LIST is a file of module names, one per line. build_app.sh runs
# from the app/ directory, so a repo-relative path has to be resolved against the repository root, and a
# list that was asked for but cannot be found is a hard error: silently emitting everything is how three
# builds spent ninety minutes each on the full set.
if [ -n "${MODULE_LIST:-}" ] && [ ! -f "$MODULE_LIST" ]; then
  ALT="$(cd "$(dirname "$0")/.." && pwd)/$MODULE_LIST"
  if [ -f "$ALT" ]; then MODULE_LIST="$ALT"; fi
fi
if [ -n "${MODULE_LIST:-}" ] && [ ! -f "$MODULE_LIST" ]; then
  echo "MODULE_LIST was set to '$MODULE_LIST' but no such file exists"; exit 1
fi
if [ -n "${MODULE_LIST:-}" ]; then
  FILTERED=""
  while IFS= read -r IF; do
    if [ -z "$IF" ]; then continue; fi
    M=$(basename "$(dirname "$IF")" .swiftmodule)
    if grep -qxF "$M" "$MODULE_LIST"; then FILTERED="$FILTERED$IF"$'\n'; fi
  done <<< "$IFACES"
  IFACES="$FILTERED"
  echo "restricted to the module list in $MODULE_LIST"
fi

N=$(printf '%s\n' "$IFACES" | grep -c . || true)
echo "interfaces: $N"
# A module list whose lines do not match any interface (CRLF, a trailing space, a module with no
# interface such as SwiftShims) selected nothing and still exited 0, so the build shipped no modules
# and called it success.
if [ "$N" -eq 0 ]; then echo "FATAL no interfaces selected (module list: ${MODULE_LIST:-all})"; exit 1; fi

emit() { # $1 = interface path
  local IF=$1
  local OUT="${1%.swiftinterface}.swiftmodule"
  local FLAGS MODNAME TGT
  # the interface does not carry its target or module name on the command line, so derive both:
  # without -target the frontend falls back to the host triple and cannot load the stdlib,
  # without -module-name it takes the file name ("arm64-apple-ios"), which is not an identifier.
  MODNAME=$(basename "$(dirname "$IF")" .swiftmodule)
  # Emit at the deployment target the phone compiles for, not the SDK's own (ios18.5). Both load, so this
  # is not a correctness fix, it just removes a variable from the comparison.
  TGT=${MODULE_TARGET:-arm64-apple-ios15.0}
  if "$FRONT" -compile-module-from-interface "$IF" -o "$OUT" -module-name "$MODNAME" -target "$TGT" \
       -sdk "$SDK" -resource-dir "$RES" -module-cache-path "$CACHE" >>"$LOG" 2>&1; then
    return 0
  fi
  # fallback for a frontend without that mode: feed the recorded flags by hand
  FLAGS=$(grep -m1 '^// swift-module-flags:' "$IF" | sed 's#^// swift-module-flags: ##')
  if [ -z "$FLAGS" ]; then return 1; fi
  # shellcheck disable=SC2086
  "$FRONT" -emit-module -parse-as-library -emit-module-path "$OUT" $FLAGS \
    -sdk "$SDK" -resource-dir "$RES" -module-cache-path "$CACHE" "$IF" >>"$LOG" 2>&1
}

ok=0
FAILED=""
while IFS= read -r IF; do
  if [ -z "$IF" ]; then continue; fi
  if emit "$IF"; then ok=$((ok+1)); else FAILED="$FAILED$IF"$'\n'; fi
done <<< "$IFACES"

# second pass: a module can fail only because a dependency had not been emitted yet
nfail=0
if [ -n "$FAILED" ]; then
  STILL=""
  while IFS= read -r IF; do
    if [ -z "$IF" ]; then continue; fi
    if emit "$IF"; then ok=$((ok+1)); else STILL="$STILL$IF"$'\n'; nfail=$((nfail+1)); fi
  done <<< "$FAILED"
  if [ "$nfail" -gt 0 ]; then
    echo "MODULES_FAILED=$nfail"
    while IFS= read -r IF; do
      if [ -n "$IF" ]; then echo "  fail $(basename "$(dirname "$IF")")"; fi
    done <<< "$STILL"
    echo "--- last 40 log lines"; tail -40 "$LOG"
  fi
fi

echo "MODULES_OK=$ok MODULES_FAIL=$nfail"
NBIN=$(find "$SDK" -name '*-apple-ios.swiftmodule' | wc -l)
NBIN=$(printf '%s' "$NBIN" | tr -d ' ')
SDKSZ=$(du -sh "$SDK" 2>/dev/null | cut -f1)
echo "binary modules in sdk: $NBIN of $N"
echo "sdk size now: $SDKSZ"
if [ "$nfail" -ne 0 ]; then exit 1; fi
exit 0
