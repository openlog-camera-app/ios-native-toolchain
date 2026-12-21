#!/bin/bash
# Builds the module cache that ships inside the app: same relative-path form the app uses, per-file mtimes kept
# by `zip -X`. usage: build_shipped_cache.sh <sdk.zip> <swift-frontend> <out.zip> [modules...]
set -uo pipefail
SDKZIP=${1:?sdk.zip}; FRONT=${2:?swift-frontend}; OUT=${3:?output zip}
shift 3
MODULES=("$@"); [ ${#MODULES[@]} -eq 0 ] && MODULES=(Foundation UIKit)
LIVE=$(mktemp -d); CACHE=$LIVE/modcache
echo "== shipped cache: sdk.zip=$SDKZIP frontend=$FRONT modules=${MODULES[*]}"
mkdir -p "$CACHE" "$LIVE/dep-modules"
(cd "$LIVE" && unzip -qo "$SDKZIP")
[ -d "$LIVE/iPhoneOS.sdk" ] || { echo "FATAL no iPhoneOS.sdk in $SDKZIP"; exit 1; }
[ -d "$LIVE/swiftres" ] || { echo "FATAL no swiftres in $SDKZIP"; exit 1; }
FAILED=0
for m in "${MODULES[@]}"; do
  printf 'import %s\n' "$m" > "$LIVE/w-$m.swift"
  t0=$(date +%s)
  # EXACTLY the app's own argument list (PackageBuilder.commonArgs + the warm-up's -emit-module). A hand-written
  # approximation produced a different option set, hence a different clang context hash and a different Swift
  # module hash, and the phone rebuilt the stdlib on top of the seeded PCMs. Every flag the app passes is here:
  # the two -disable-autolinking flags, -I modules, and -Xcc -resource-dir in particular.
  ( cd "$LIVE" && "$FRONT" -emit-module -parse-as-library \
      -target arm64-apple-ios15.0 -sdk iPhoneOS.sdk -resource-dir swiftres \
      -module-name OdWarmup -swift-version 5 -enable-objc-interop -runtime-compatibility-version none \
      -disable-autolinking-runtime-compatibility-dynamic-replacements \
      -disable-autolinking-runtime-compatibility-concurrency \
      -module-cache-path modcache -I iPhoneOS.sdk/binmods -I dep-modules \
      -Xcc -fmodules-cache-path=modcache -Xcc -isysroot -Xcc iPhoneOS.sdk \
      -Xcc -resource-dir -Xcc swiftres/clang \
      -emit-module-path "/tmp/ship-$m.swiftmodule" "w-$m.swift" ) > "/tmp/ship-$m.log" 2>&1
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
