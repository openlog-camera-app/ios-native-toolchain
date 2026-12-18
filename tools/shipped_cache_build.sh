#!/bin/bash
# Builds the module cache on CI the way the phone will use it, then proves a second compile reuses it.
# Relative SDK paths keep the clang context hash stable (probe 50304876114) and per-file mtimes survive the zip
# round trip (CI test "mtime round trip ok"), so the cache this job emits can be shipped inside the IPA.
# usage: shipped_cache_build.sh <app-run-id-with-app-out> [limit-seconds]
set -uo pipefail
APP_RUN=${1:?app run id holding the app-out artifact}
LIMIT=${2:-900}
ROOT=$PWD
mkdir -p timing && cd timing
python3 - "$APP_RUN" <<'PY'
import json, os, subprocess, sys
run = sys.argv[1]; tok = os.environ.get("GITHUB_TOKEN",""); repo = os.environ["GITHUB_REPOSITORY"]
out = subprocess.run(["curl","-sSL","-H","Authorization: Bearer "+tok,"-H","Accept: application/vnd.github+json",
                      "https://api.github.com/repos/%s/actions/runs/%s/artifacts" % (repo, run)], capture_output=True, text=True).stdout
ids = {a["name"]: a["id"] for a in json.loads(out).get("artifacts", [])}
name = "sdk.zip" if "sdk.zip" in ids else "app-out"
if name not in ids:
    print("FATAL no sdk.zip or app-out artifact (have: %s)" % (", ".join(ids) or "none")); sys.exit(1)
subprocess.run(["curl","-sSL","-H","Authorization: Bearer "+tok,"-H","Accept: application/vnd.github+json",
                "-o","app.zip","https://api.github.com/repos/%s/actions/artifacts/%d/zip" % (repo, ids[name])], check=True)
print("downloaded", name, os.path.getsize("app.zip"), "bytes")
PY
mkdir -p app && unzip -qo app.zip -d app
SDKZIP=$(find app -name 'sdk.zip' | head -1)
# The layout the app has on device: a working directory with sdk/ and the module cache beside it, addressed by
# relative paths only, so the context hash is the same string in every container.
LIVE=$ROOT/timing/live
mkdir -p "$LIVE" && (cd "$LIVE" && unzip -qo "$ROOT/timing/$SDKZIP" && mkdir -p modcache dep-modules)
[ -d "$LIVE/iPhoneOS.sdk" ] || { echo "FATAL no iPhoneOS.sdk"; exit 1; }
FRONT=/Applications/Xcode_26.3.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift-frontend
"$FRONT" -version
run_limited() { local log=$1; shift; "$@" > "$log" 2>&1 & local pid=$! w=0
  while kill -0 "$pid" 2>/dev/null; do sleep 1; w=$((w+1)); if [ "$w" -ge "$LIMIT" ]; then kill -9 "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; return 124; fi; done; wait "$pid"; }
warm() { # $1 = label, $2 = module to import
  printf 'import %s\n' "$2" > "$LIVE/warm-$1.swift"
  local t0 t1 rc
  t0=$(date +%s)
  ( cd "$LIVE" && run_limited "/tmp/ship-$1.log" "$FRONT" -emit-module -parse-as-library \
      -target arm64-apple-ios15.0 -sdk iPhoneOS.sdk -resource-dir swiftres \
      -module-name OdWarmup -swift-version 5 -enable-objc-interop -runtime-compatibility-version none \
      -disable-autolinking-runtime-compatibility-dynamic-replacements \
      -disable-autolinking-runtime-compatibility-concurrency \
      -module-cache-path modcache -I dep-modules \
      -Xcc -fmodules-cache-path=modcache -Xcc -isysroot -Xcc iPhoneOS.sdk \
      -Xcc -resource-dir -Xcc swiftres/clang \
      -emit-module-path "/tmp/ship-$1.swiftmodule" "warm-$1.swift" )
  rc=$?; t1=$(date +%s)
  echo "== warm $2: rc=$rc elapsed=$((t1-t0))s"
  echo "-- context dirs: $(find "$LIVE/modcache" -maxdepth 1 -mindepth 1 -type d | sed "s|$LIVE/modcache/||" | sort | tr '\n' ' ')"
  echo "-- pcm: $(find "$LIVE/modcache" -name '*.pcm' | wc -l | tr -d ' ')  swiftmodule: $(find "$LIVE/modcache" -name '*.swiftmodule' | wc -l | tr -d ' ')  size: $(du -sh "$LIVE/modcache" | cut -f1)"
}
count_swift() { find "$LIVE/modcache" -name 'Swift-*.swiftmodule' -o -name 'SwiftOnoneSupport-*.swiftmodule' 2>/dev/null | wc -l | tr -d ' '; }
warm first Foundation
warm second FoundationEssentials
warm third UIKit
BEFORE=$(count_swift)
echo "== Swift stdlib entries in the cache after the build: $BEFORE"
ls "$LIVE/modcache" | grep -E '^Swift(-|OnoneSupport-)' | head -5
# The proof: one more identical compile must not add any Swift stdlib entry.
warm seeded Foundation
AFTER=$(count_swift)
echo "== Swift stdlib entries after the seeded compile: $AFTER (was $BEFORE)"
if [ "$AFTER" -eq "$BEFORE" ]; then echo "SEEDED CACHE REUSED: no new Swift entries"; else echo "SEEDED CACHE NOT REUSED: $((AFTER-BEFORE)) new Swift entries"; fi
(cd "$LIVE" && zip -qry -X "$ROOT/odmodcache.zip" modcache && cd "$ROOT" && shasum -a 256 odmodcache.zip | tee odmodcache.sha256)
echo "== cache archive: $(ls -l "$ROOT/odmodcache.zip" | awk '{print $5}') bytes"
