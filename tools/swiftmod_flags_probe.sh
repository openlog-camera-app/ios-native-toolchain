#!/bin/bash
# Why does the frontend build the Swift stdlib module from its interface when the SDK ships a binary one?
# Runs the same `import Foundation` compile under three flag sets, each with a fresh module cache, and reports
# whether the cache gained Swift-*.swiftmodule entries (built from the interface) or not (binary module loaded).
# A: exactly what the app passes. B: without -runtime-compatibility-version none. C: without -swift-version 5.
# usage: swiftmod_flags_probe.sh <app-run-id-with-app-out> [limit-seconds]
set -uo pipefail
APP_RUN=${1:?app run id holding the app-out artifact}
LIMIT=${2:-600}
ROOT=$PWD
mkdir -p timing && cd timing
python3 - "$APP_RUN" <<'PY'
import json, os, subprocess, sys
run = sys.argv[1]
tok = os.environ.get("GITHUB_TOKEN", ""); repo = os.environ["GITHUB_REPOSITORY"]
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
mkdir -p app sdk && unzip -qo app.zip -d app
SDKZIP=$(find app -name 'sdk.zip' | head -1); (cd sdk && unzip -qo "../$SDKZIP")
SDK=$ROOT/timing/sdk/iPhoneOS.sdk; RES=$ROOT/timing/sdk/swiftres
[ -d "$SDK" ] || { echo "FATAL no iPhoneOS.sdk"; exit 1; }
echo "Swift binary module: $(ls -l "$SDK/usr/lib/swift/Swift.swiftmodule/" 2>/dev/null | tr '\n' ' ')"
FRONT=/Applications/Xcode_26.3.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift-frontend
"$FRONT" -version
printf 'import Foundation\n' > /tmp/swm.swift
run_limited() { local log=$1; shift; "$@" > "$log" 2>&1 & local pid=$! w=0
  while kill -0 "$pid" 2>/dev/null; do sleep 1; w=$((w+1)); if [ "$w" -ge "$LIMIT" ]; then kill -9 "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; return 124; fi; done; wait "$pid"; }
attempt() { # $1 label, $2 target, rest = extra flags
  local label=$1 tgt=$2; shift 2
  local cache; cache=$(mktemp -d)
  local t0 t1 rc
  t0=$(date +%s)
  run_limited "/tmp/swm-$label.log" "$FRONT" -c -target "$tgt" -sdk "$SDK" -resource-dir "$RES" \
    -module-name OdWarmup -enable-objc-interop -module-cache-path "$cache" \
    -Xcc -fmodules-cache-path="$cache" -Xcc -isysroot -Xcc "$SDK" "$@" /tmp/swm.swift -o "/tmp/swm-$label.o"
  rc=$?; t1=$(date +%s)
  local built; built=$(ls "$cache" 2>/dev/null | grep -c '\.swiftmodule$' || true)
  echo "== $label: rc=$rc elapsed=$((t1-t0))s; swift modules built into the cache: $built"
  echo "-- [$label] cache top level: $(ls "$cache" | tr '\n' ' ' | cut -c1-400)"
  echo "-- [$label] first error: $(grep -m1 'error:' "/tmp/swm-$label.log" | cut -c1-200)"
}
attempt A-app-flags arm64-apple-ios15.0 -swift-version 5 -runtime-compatibility-version none
attempt D-sdk-target arm64-apple-ios18.5 -swift-version 5 -runtime-compatibility-version none
echo "== A building Swift from the interface while B or C does not names the flag that decides it."
