#!/bin/bash
# Emits the SDK binary Swift modules once, on their own, so an app build does not have to.
# Runs tools/build_sdk.sh with a throwaway clang resource dir: that builds the SDK subset, patches the
# interfaces (macros stripped, -O and -sil-debug-serialization dropped) and emits a module next to each
# one. The zip is unpacked to swmods/ so the modules can be uploaded as an artifact and dropped into any
# later sdk.zip in seconds.
set -uo pipefail
ROOT=$PWD
mkdir -p /tmp/emptyres
bash "$ROOT/tools/build_sdk.sh" /tmp/emptyres "$ROOT/swmods.zip" xcode
rc=$?
echo "BUILD_SDK_RC=$rc"
rm -rf "$ROOT/swmods"; mkdir -p "$ROOT/swmods"
if [ -f "$ROOT/swmods.zip" ]; then
  (cd "$ROOT/swmods" && unzip -qo ../swmods.zip)
fi
N=$(find "$ROOT/swmods" -name '*-apple-ios.swiftmodule' | wc -l)
N=$(printf '%s' "$N" | tr -d ' ')
SZ=$(du -sh "$ROOT/swmods" 2>/dev/null | cut -f1)
echo "MODULES_IN_ARTIFACT=$N SIZE=$SZ"
if [ "$N" -eq 0 ]; then echo "no modules emitted"; exit 1; fi
exit 0
