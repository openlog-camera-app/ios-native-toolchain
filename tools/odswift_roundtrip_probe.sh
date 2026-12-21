#!/bin/bash
# Does odswift accept a module odswift itself built? Build a trivial module with our own frontend against the iOS
# SDK subset we ship, then import it with SWIFT_FORCE_MODULE_LOADING=only-serialized, so no interface fallback is
# possible. The stdlib comes from the subset (interface path), so the only thing under test is our own round trip.
# usage: odswift_roundtrip_probe.sh <run-id-with-app-out> <run-id-with-swfront-mac> [limit]
set -uo pipefail
APP_RUN=${1:?run id holding app-out/sdk.zip}
FRONT_RUN=${2:?run id holding swfront-mac}
LIMIT=${3:-300}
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
mkdir -p app sdk swf && unzip -qo app.zip -d app && unzip -qo swf.zip -d swf
SDKZIP=$(find app -name 'sdk.zip' | head -1)
W=$ROOT/timing/work; mkdir -p "$W" && (cd "$W" && unzip -qo "$ROOT/timing/$SDKZIP" && mkdir -p mods modcache)
[ -d "$W/iPhoneOS.sdk" ] || { echo "FATAL no iPhoneOS.sdk"; exit 1; }
FRONT=$ROOT/timing/swf/swfront-mac/bin/swift-frontend; chmod +x "$FRONT"
echo "== our frontend:"; "$FRONT" -version
COMMON=(-target arm64-apple-ios15.0 -sdk iPhoneOS.sdk -resource-dir swiftres -swift-version 5 -enable-objc-interop
        -module-cache-path modcache -Xcc -fmodules-cache-path=modcache -Xcc -isysroot -Xcc iPhoneOS.sdk)
printf 'public func answer() -> Int { 42 }\n' > "$W/Trivial.swift"
printf 'import Trivial\npublic func useIt() -> Int { answer() }\n' > "$W/Use.swift"
run_limited() { local log=$1; shift; "$@" > "$log" 2>&1 & local pid=$! w=0
  while kill -0 "$pid" 2>/dev/null; do sleep 1; w=$((w+1)); if [ "$w" -ge "$LIMIT" ]; then kill -9 "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; return 124; fi; done; wait "$pid"; }
echo "== 1. build Trivial.swiftmodule with odswift"
t0=$(date +%s)
( cd "$W" && run_limited /tmp/rt-build.log "$FRONT" -emit-module -parse-as-library -module-name Trivial "${COMMON[@]}" \
    -emit-module-path mods/Trivial.swiftmodule Trivial.swift )
echo "   rc=$? in $(( $(date +%s) - t0 ))s"; grep -a "error:" /tmp/rt-build.log | head -3; tail -2 /tmp/rt-build.log
echo "-- revision strings in odswift's own module:"; strings -a "$W/mods/Trivial.swiftmodule" 2>/dev/null | grep -E "swift-|swiftlang-" | head -4
echo "== 2. import it with only-serialized"
t0=$(date +%s)
( cd "$W" && run_limited /tmp/rt-use.log env SWIFT_FORCE_MODULE_LOADING=only-serialized "$FRONT" -c -parse-as-library \
    -module-name Use "${COMMON[@]}" -I mods -Rmodule-loading -Rmodule-interface-rebuild Use.swift -o /tmp/rt-use.o )
echo "   rc=$? in $(( $(date +%s) - t0 ))s"
echo "-- source: lines naming Trivial:"; grep -a "source:" /tmp/rt-use.log | grep -i trivial | head -3
echo "-- errors:"; grep -a "error:" /tmp/rt-use.log | head -3
echo "-- tail:"; tail -3 /tmp/rt-use.log
