#!/bin/bash
# Emits the SDK binary Swift modules once, on their own, so an app build does not have to.
# Runs tools/build_sdk.sh with a throwaway clang resource dir: that builds the SDK subset, patches the
# interfaces (macros stripped, -O and -sil-debug-serialization dropped) and emits a module next to each
# one. The zip is unpacked to swmods/ so the modules can be uploaded as an artifact and dropped into any
# later sdk.zip in seconds.
set -uo pipefail
ROOT=$PWD
# The pin used to be "Xcode_16.4.app if present, otherwise the newest", silently. The newest Xcode is a
# different Swift frontend, which changes what a module is emitted with and makes the serialization tag
# a claim rather than a fact. Keep the pin, and say out loud when it is not the pinned one.
X=${XCODE_APP:-/Applications/Xcode_16.4.app}
if [ ! -d "$X" ]; then
  X=$(ls -d /Applications/Xcode_*.app 2>/dev/null | sort -V | tail -1)
  echo "WARN ${XCODE_APP:-/Applications/Xcode_16.4.app} is not installed; falling back to $X"
fi
if [ -z "$X" ] || [ ! -d "$X" ]; then echo "FATAL no Xcode under /Applications"; exit 1; fi
sudo xcode-select -s "$X"; xcodebuild -version
mkdir -p /tmp/emptyres
bash "$ROOT/tools/build_sdk.sh" /tmp/emptyres "$ROOT/swmods.zip" xcode
rc=$?
echo "BUILD_SDK_RC=$rc"
# This used to echo the rc and carry on to exit 0, so a failed emission published an artifact of
# interfaces (or of nothing) as if it were a modules build.
if [ "$rc" -ne 0 ]; then echo "FATAL build_sdk failed with rc=$rc"; exit 1; fi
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
