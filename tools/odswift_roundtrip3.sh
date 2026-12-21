#!/bin/bash
# Settle two things in one job:
#   A. who built the Swift binary module that ships in the SDK subset. Load it with APPLE's frontend under
#      only-serialized. If Apple's compiler refuses it, the module was built by ours; if Apple's accepts it,
#      it is Apple's own module and today's pass was not a round trip.
#   B. the round trip that matters: build a module with OUR frontend, then import it with OUR frontend under
#      only-serialized, so no interface fallback is possible.
#
# usage: odswift_roundtrip3.sh <run-id-with-app-out> <run-id-with-swfront-mac> [limit]
set -uo pipefail
APP_RUN=${1:?run id holding app-out/sdk.zip}
FRONT_RUN=${2:?run id holding swfront-mac}
LIMIT=${3:-600}
ROOT=$PWD
mkdir -p timing && cd timing
fetch() { # $1 run, $2 artifact name, $3 output
  python3 - "$1" "$2" "$3" <<'PY'
import json, os, subprocess, sys
run, name, dest = sys.argv[1], sys.argv[2], sys.argv[3]
tok = os.environ.get("GITHUB_TOKEN",""); repo = os.environ["GITHUB_REPOSITORY"]
out = subprocess.run(["curl","-sSL","-H","Authorization: Bearer "+tok,"-H","Accept: application/vnd.github+json",
                      "https://api.github.com/repos/%s/actions/runs/%s/artifacts" % (repo, run)], capture_output=True, text=True).stdout
ids = {a["name"]: a["id"] for a in json.loads(out).get("artifacts", [])}
pick = name if name in ids else ("sdk.zip" if "sdk.zip" in ids else ("app-out" if "app-out" in ids else None))
if not pick:
    print("FATAL no %s/sdk.zip/app-out in run %s (have: %s)" % (name, run, ", ".join(ids) or "none")); sys.exit(1)
subprocess.run(["curl","-sSL","-H","Authorization: Bearer "+tok,"-H","Accept: application/vnd.github+json",
                "-o",dest,"https://api.github.com/repos/%s/actions/artifacts/%d/zip" % (repo, ids[pick])], check=True)
print("downloaded", pick, os.path.getsize(dest), "bytes")
PY
}
fetch "$APP_RUN" sdk.zip app.zip
fetch "$FRONT_RUN" swfront-mac swf.zip
mkdir -p app swf && unzip -qo app.zip -d app && unzip -qo swf.zip -d swf
SDKZIP=$(find app -name 'sdk.zip' | head -1)
W=$ROOT/timing/work; mkdir -p "$W" && (cd "$W" && unzip -qo "$ROOT/timing/$SDKZIP" && mkdir -p mods modcache)
[ -d "$W/iPhoneOS.sdk" ] || { echo "FATAL no iPhoneOS.sdk"; exit 1; }
OURS=$ROOT/timing/swf/swfront-mac/bin/swift-frontend; chmod +x "$OURS"
APPLE=$(xcrun -f swift-frontend)
APPLE_RES=$(cd "$(dirname "$APPLE")/../lib/swift" 2>/dev/null && pwd)
echo "== our frontend:"; "$OURS" -version
echo "== Apple's frontend: $APPLE"; "$APPLE" -version | head -2
echo "== Apple's resource dir: ${APPLE_RES:-<none>}"

SDKMOD=$W/iPhoneOS.sdk/usr/lib/swift/Swift.swiftmodule/arm64-apple-ios.swiftmodule
echo "== the subset's Swift binary module: $(stat -f%z "$SDKMOD" 2>/dev/null || stat -c%s "$SDKMOD") bytes"
strings -a "$SDKMOD" | grep -aE "swift-[0-9]|swiftlang-|Apple Swift version" | sort -u | sed 's/^/   /'

BASE=(-target arm64-apple-ios15.0 -sdk iPhoneOS.sdk -resource-dir swiftres -module-cache-path modcache
      -Xcc -fmodules-cache-path=modcache -Xcc -isysroot -Xcc iPhoneOS.sdk)
run_limited() { local log=$1; shift; "$@" > "$log" 2>&1 & local pid=$! w=0
  while kill -0 "$pid" 2>/dev/null; do sleep 1; w=$((w+1)); if [ "$w" -ge "$LIMIT" ]; then kill -9 "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; return 124; fi; done; wait "$pid"; }

printf 'public func useIt() -> Int { 42 }\n' > "$W/Use.swift"

echo "== A. Apple's frontend loads the subset's Swift binary module, only-serialized"
t0=$(date +%s)
( cd "$W" && run_limited /tmp/rt3-a.log env SWIFT_FORCE_MODULE_LOADING=only-serialized "$APPLE" -c -parse-as-library \
    -module-name UseA -target arm64-apple-ios15.0 -sdk iPhoneOS.sdk -resource-dir "$APPLE_RES" \
    -module-cache-path modcache-a -Xcc -fmodules-cache-path=modcache-a -Xcc -isysroot -Xcc iPhoneOS.sdk \
    -Rmodule-loading -Rmodule-interface-rebuild Use.swift -o /tmp/rt3-a.o )
echo "   rc=$? in $(( $(date +%s) - t0 ))s"
echo "   -- Swift source: lines:"; grep -a "source:" /tmp/rt3-a.log | grep -a "'Swift'" | head -2
echo "   -- errors:"; grep -a "error:" /tmp/rt3-a.log | head -2
echo "   -- rebuild remarks: $(grep -ac 'rebuilding module' /tmp/rt3-a.log)"

echo "== B. our frontend builds Trivial.swiftmodule"
printf 'public func answer() -> Int { 42 }\n' > "$W/Trivial.swift"
t0=$(date +%s)
( cd "$W" && run_limited /tmp/rt3-b.log "$OURS" -emit-module -parse-as-library -module-name Trivial "${BASE[@]}" \
    -emit-module-path mods/Trivial.swiftmodule Trivial.swift )
echo "   rc=$? in $(( $(date +%s) - t0 ))s"
grep -a "error:" /tmp/rt3-b.log | head -3
if [ -f "$W/mods/Trivial.swiftmodule" ]; then
  echo "   Trivial.swiftmodule: $(stat -f%z "$W/mods/Trivial.swiftmodule" 2>/dev/null || stat -c%s "$W/mods/Trivial.swiftmodule") bytes"
  strings -a "$W/mods/Trivial.swiftmodule" | grep -aE "swift-[0-9]|swiftlang-|Swift version" | sort -u | sed 's/^/     /'
else
  echo "   no Trivial.swiftmodule written"
fi

echo "== C. our frontend imports our own module, only-serialized"
printf 'import Trivial\npublic func useIt() -> Int { answer() }\n' > "$W/Use2.swift"
t0=$(date +%s)
( cd "$W" && run_limited /tmp/rt3-c.log env SWIFT_FORCE_MODULE_LOADING=only-serialized "$OURS" -c -parse-as-library \
    -module-name Use "${BASE[@]}" -I mods -Rmodule-loading -Rmodule-interface-rebuild Use2.swift -o /tmp/rt3-c.o )
echo "   rc=$? in $(( $(date +%s) - t0 ))s"
echo "   -- source: lines naming Trivial:"; grep -a "source:" /tmp/rt3-c.log | grep -a -i trivial | head -2
echo "   -- errors:"; grep -a "error:" /tmp/rt3-c.log | head -3
echo "   -- rebuild remarks: $(grep -ac 'rebuilding module' /tmp/rt3-c.log)"
echo "   -- tail:"; tail -2 /tmp/rt3-c.log
echo "DONE"
