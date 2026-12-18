#!/bin/bash
# Builds the module cache that ships inside the app: same relative-path form the app uses, per-file mtimes kept
# by `zip -X`. usage: build_shipped_cache.sh <sdk.zip> <swift-frontend> <out.zip> [modules...]
set -uo pipefail
SDKZIP=${1:?sdk.zip}; FRONT=${2:?swift-frontend}; OUT=${3:?output zip}
shift 3
MODULES=("$@"); [ ${#MODULES[@]} -eq 0 ] && MODULES=(Foundation UIKit)
LIVE=$(mktemp -d); CACHE=$LIVE/modcache
echo "== shipped cache: sdk.zip=$SDKZIP frontend=$FRONT modules=${MODULES[*]}"
mkdir -p "$CACHE"
(cd "$LIVE" && unzip -qo "$SDKZIP")
[ -d "$LIVE/iPhoneOS.sdk" ] || { echo "FATAL no iPhoneOS.sdk in $SDKZIP"; exit 1; }
[ -d "$LIVE/swiftres" ] || { echo "FATAL no swiftres in $SDKZIP"; exit 1; }
FAILED=0
for m in "${MODULES[@]}"; do
  printf 'import %s\n' "$m" > "$LIVE/w-$m.swift"
  t0=$(date +%s)
  ( cd "$LIVE" && "$FRONT" -c -target arm64-apple-ios15.0 -sdk iPhoneOS.sdk -resource-dir swiftres \
      -module-name OdWarmup -swift-version 5 -enable-objc-interop -runtime-compatibility-version none \
      -module-cache-path modcache -Xcc -fmodules-cache-path=modcache -Xcc -isysroot -Xcc iPhoneOS.sdk \
      "w-$m.swift" -o "/tmp/ship-$m.o" ) > "/tmp/ship-$m.log" 2>&1
  rc=$?; t1=$(date +%s)
  echo "== warm $m: rc=$rc in $((t1-t0))s (pcm $(find "$CACHE" -name '*.pcm' | wc -l | tr -d ' '), swiftmodule $(find "$CACHE" -name '*.swiftmodule' | wc -l | tr -d ' '))"
  [ "$rc" -ne 0 ] && { FAILED=1; echo "-- last lines:"; tail -5 "/tmp/ship-$m.log"; }
done
if [ "$(find "$CACHE" -name '*.pcm' | wc -l)" -eq 0 ]; then echo "FATAL the cache is empty; not shipping one"; exit 1; fi
rm -f "$OUT"
# Entries at the archive root, not under a "modcache/" directory: the app extracts this straight into its module
# cache, and clang looks for its context directories there. Nesting them one level down made the seeded cache
# invisible to the compiler - the device log showed `226 pcm in modcache` and a brand-new context directory beside it.
(cd "$LIVE/modcache" && zip -qry -X "$OUT" .)
echo "== shipped cache: $(ls -l "$OUT" | awk '{print $5}') bytes, $(find "$CACHE" -type f | wc -l | tr -d ' ') files"
[ "$FAILED" -eq 0 ] || echo "== note: at least one module failed to warm; the cache still ships what it has"
