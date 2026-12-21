#!/bin/bash
# Why does a default compile rebuild Swift from the interface when a binary module is right there?
# Step 1: default invocation + -Rmodule-loading -Rmodule-interface-rebuild, and read the note.
# Step 2: the same compile + -module-load-mode prefer-serialized, no environment variable.
#
# usage: odloadmode_probe.sh <run-id-with-app-out> <run-id-with-swfront-mac> [limit]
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
pick = name if name in ids else ("sdk.zip" if "sdk.zip" in ids else ("app-out" if "app-out" in ids else ("sdk-lift62" if "sdk-lift62" in ids else None)))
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
SDKZIP=$(find app \( -name 'sdk.zip' -o -name 'sdk-lift62.zip' \) | head -1)
W=$ROOT/timing/work; mkdir -p "$W" && (cd "$W" && unzip -qo "$ROOT/timing/$SDKZIP" && mkdir -p modcache)
[ -d "$W/iPhoneOS.sdk" ] || { echo "FATAL no iPhoneOS.sdk"; exit 1; }
FRONT=$ROOT/timing/swf/swfront-mac/bin/swift-frontend; chmod +x "$FRONT"
echo "== our frontend:"; "$FRONT" -version

SW=$W/iPhoneOS.sdk/usr/lib/swift/Swift.swiftmodule
echo "== mtimes in the unpacked subset:"
ls -lT "$SW/arm64-apple-ios.swiftmodule" "$SW/arm64-apple-ios.swiftinterface" 2>/dev/null | awk '{print "   "$6" "$7" "$8" "$9"  "$NF}'
echo "== -module-load-mode support:"; "$FRONT" -help-hidden 2>&1 | grep -i "module-load-mode" | head -3

BASE=(-target arm64-apple-ios15.0 -sdk iPhoneOS.sdk -resource-dir swiftres -module-cache-path modcache
      -Xcc -fmodules-cache-path=modcache -Xcc -isysroot -Xcc iPhoneOS.sdk)
run_limited() { local log=$1; shift; "$@" > "$log" 2>&1 & local pid=$! w=0
  while kill -0 "$pid" 2>/dev/null; do sleep 1; w=$((w+1)); if [ "$w" -ge "$LIMIT" ]; then kill -9 "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; return 124; fi; done; wait "$pid"; }
printf 'public func useIt() -> Int { 42 }\n' > "$W/Use.swift"

echo "== STEP 1. default invocation + -Rmodule-loading -Rmodule-interface-rebuild"
t0=$(date +%s)
( cd "$W" && run_limited /tmp/lm1.log "$FRONT" -c -parse-as-library -module-name Use "${BASE[@]}" \
    -Rmodule-loading -Rmodule-interface-rebuild Use.swift -o /tmp/lm1.o )
echo "   rc=$? in $(( $(date +%s) - t0 ))s"
echo "   -- every remark mentioning Swift:"; grep -a "remark:" /tmp/lm1.log | grep -a -iE "'Swift'|out of date|rebuild" | head -6
echo "   -- any 'out of date' note:"; grep -a -i "out of date" /tmp/lm1.log | head -4
echo "   -- errors:"; grep -a "error:" /tmp/lm1.log | head -3

echo "== STEP 2. same compile + -module-load-mode prefer-serialized (no environment variable)"
t0=$(date +%s)
( cd "$W" && run_limited /tmp/lm2.log "$FRONT" -c -parse-as-library -module-name Use "${BASE[@]}" \
    -module-load-mode prefer-serialized -Rmodule-loading -Rmodule-interface-rebuild Use.swift -o /tmp/lm2.o )
echo "   rc=$? in $(( $(date +%s) - t0 ))s"
echo "   -- Swift source: lines:"; grep -a "remark:" /tmp/lm2.log | grep -a "'Swift'" | head -3
echo "   -- any 'out of date' note:"; grep -a -i "out of date" /tmp/lm2.log | head -4
echo "   -- errors:"; grep -a "error:" /tmp/lm2.log | head -3
echo "   -- tail:"; tail -3 /tmp/lm2.log
echo "DONE"
