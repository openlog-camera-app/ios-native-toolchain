#!/bin/bash
# Step 3: the clang PCM cache against the 26.2 subset. Build it with our clang at relative paths, measure a first
# build with and without it, and say what a first build actually touches.
# usage: cache26_probe.sh <run holding sdk26.zip> <run holding swfront-mac>
set -uo pipefail
SDK_RUN=${1:?}; FRONT_RUN=${2:?}
ROOT=$PWD
mkdir -p timing && cd timing
fetch() {
  python3 - "$1" "$2" "$3" <<'PY'
import json, os, subprocess, sys
run, name, dest = sys.argv[1], sys.argv[2], sys.argv[3]
tok = os.environ.get("GITHUB_TOKEN",""); repo = os.environ["GITHUB_REPOSITORY"]
out = subprocess.run(["curl","-sSL","-H","Authorization: Bearer "+tok,"-H","Accept: application/vnd.github+json",
                      "https://api.github.com/repos/%s/actions/runs/%s/artifacts" % (repo, run)], capture_output=True, text=True).stdout
ids = {a["name"]: a["id"] for a in json.loads(out).get("artifacts", [])}
pick = next((n for n in (name, "sdk26", "sdk.zip", "app-out") if n in ids), None)
if not pick:
    print("FATAL no %s in run %s (have: %s)" % (name, run, ", ".join(ids) or "none")); sys.exit(1)
subprocess.run(["curl","-sSL","-H","Authorization: Bearer "+tok,"-H","Accept: application/vnd.github+json",
                "-o",dest,"https://api.github.com/repos/%s/actions/artifacts/%d/zip" % (repo, ids[pick])], check=True)
print("downloaded", pick, os.path.getsize(dest), "bytes")
PY
}
fetch "$SDK_RUN" sdk26 sdkart.zip
fetch "$FRONT_RUN" swfront-mac swf.zip
mkdir -p sdkart swf && unzip -qo sdkart.zip -d sdkart && unzip -qo swf.zip -d swf
Z=$(find sdkart \( -name 'sdk26.zip' -o -name 'sdk.zip' \) | head -1); [ -n "$Z" ] || { echo "FATAL no subset zip in the artifact"; exit 1; }
FRONT=$ROOT/timing/swf/swfront-mac/bin/swift-frontend; chmod +x "$FRONT"
echo "== frontend: $("$FRONT" -version | head -1)"
echo "== subset: $Z"
echo "== building the cache with our clang at relative paths"
bash "$ROOT/tools/build_shipped_cache.sh" "$ROOT/timing/$Z" "$FRONT" "$ROOT/timing/cache26.zip" Foundation UIKit 2>&1 | tail -14
CACHEZIP=$ROOT/timing/cache26.zip
[ -f "$CACHEZIP" ] || { echo "FATAL the cache was not built"; exit 1; }
echo "== cache26.zip: $(stat -f%z "$CACHEZIP" 2>/dev/null || stat -c%s "$CACHEZIP") bytes, $(unzip -l "$CACHEZIP" | tail -1 | awk '{print $2}') entries"
W=$ROOT/timing/work; rm -rf "$W"; mkdir -p "$W"
(cd "$W" && unzip -qo "$ROOT/timing/$Z")
NB=$(find "$W/iPhoneOS.sdk/binmods" -name '*-apple-ios.swiftmodule' 2>/dev/null | wc -l | tr -d ' ')
if [ "$NB" -eq 0 ]; then
  # The subset predates binmods; build the same tree the app gets, from the modules it does carry.
  mkdir -p "$W/iPhoneOS.sdk/binmods"
  for d in "$W"/iPhoneOS.sdk/usr/lib/swift/*.swiftmodule "$W"/iPhoneOS.sdk/System/Library/Frameworks/*/Modules/*.swiftmodule; do
    [ -d "$d" ] || continue
    n=$(basename "$d"); mkdir -p "$W/iPhoneOS.sdk/binmods/$n"
    cp "$d"/*-apple-ios.swiftmodule "$W/iPhoneOS.sdk/binmods/$n"/ 2>/dev/null
  done
  NB=$(find "$W/iPhoneOS.sdk/binmods" -name '*-apple-ios.swiftmodule' | wc -l | tr -d ' ')
  echo "== binmods built locally from the subset: $NB modules"
else
  echo "== binmods in the subset: $NB modules"
fi
run_first() { # $1 label, $2 seeded(yes/no)
  local label=$1 seeded=$2
  rm -rf "$W/modcache"; mkdir -p "$W/modcache" "$W/dep-modules"
  if [ "$seeded" = yes ]; then (cd "$W" && unzip -qo "$CACHEZIP"); fi
  local before=$(find "$W/modcache" -name '*.pcm' 2>/dev/null | wc -l | tr -d ' ')
  printf 'import Foundation\nimport UIKit\npublic func f() -> Int { 42 }\n' > "$W/first.swift"
  local t0=$(date +%s)
  ( cd "$W" && "$FRONT" -emit-module -parse-as-library -target arm64-apple-ios15.0 -sdk iPhoneOS.sdk \
      -resource-dir swiftres -module-name OdWarmup -swift-version 5 -enable-objc-interop \
      -runtime-compatibility-version none \
      -disable-autolinking-runtime-compatibility-dynamic-replacements \
      -disable-autolinking-runtime-compatibility-concurrency \
      -module-cache-path modcache -I iPhoneOS.sdk/binmods -I dep-modules \
      -Xcc -fmodules-cache-path=modcache -Xcc -isysroot -Xcc iPhoneOS.sdk \
      -Xcc -resource-dir -Xcc swiftres/clang \
      -emit-module-path /tmp/first-$label.swiftmodule first.swift ) > "/tmp/first-$label.log" 2>&1
  local rc=$? secs=$(( $(date +%s) - t0 ))
  local after=$(find "$W/modcache" -name '*.pcm' 2>/dev/null | wc -l | tr -d ' ')
  echo "== first build $label: rc=$rc in ${secs}s, pcm before=$before after=$after"
  echo "   Swift source: $(grep -a "source:" "/tmp/first-$label.log" | grep -a "'Swift'" | head -1 | sed 's/.*source:/source:/' | cut -c1-140)"
  echo "   rebuilds=$(grep -ac 'rebuilding module' "/tmp/first-$label.log") errors: $(grep -a 'error:' "/tmp/first-$label.log" | head -2 | tr '\n' ' ' | cut -c1-200)"
}
run_first cold no
run_first seeded yes
echo "== pcm files the seeded build still wrote (newest 10):"
find "$W/modcache" -name '*.pcm' -newermt '-5 minutes' 2>/dev/null | head -10 | sed 's|.*/modcache/||'
echo "CACHE26_DONE"
