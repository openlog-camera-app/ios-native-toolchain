#!/bin/bash
# Is the shipped binary Swift.swiftmodule usable at all? Remove the interface so the frontend cannot fall back to
# building from source, then compile `import Swift` and `import Foundation` with -Rmodule-loading, which prints the
# module file the compiler actually loads. One of two answers: it loads the .swiftmodule in seconds, or it fails.
# usage: swiftmod_binary_probe.sh <app-run-id-with-app-out> [limit-seconds]
set -uo pipefail
APP_RUN=${1:?app run id holding the app-out artifact}
LIMIT=${2:-300}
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
LIVE=$ROOT/timing/live; mkdir -p "$LIVE" && (cd "$LIVE" && unzip -qo "$ROOT/timing/$SDKZIP" && mkdir -p modcache dep-modules)
SD=$LIVE/iPhoneOS.sdk/usr/lib/swift/Swift.swiftmodule
echo "== Swift module directory before:"; ls -l "$SD"
FRONT=/Applications/Xcode_26.3.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift-frontend
"$FRONT" -version
rm -f "$SD/arm64-apple-ios.swiftinterface"
echo "== Swift module directory after removing the interface:"; ls -l "$SD"
run_limited() { local log=$1; shift; "$@" > "$log" 2>&1 & local pid=$! w=0
  while kill -0 "$pid" 2>/dev/null; do sleep 1; w=$((w+1)); if [ "$w" -ge "$LIMIT" ]; then kill -9 "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; return 124; fi; done; wait "$pid"; }
try_import() { # $1 label, $2 module
  printf 'import %s\n' "$2" > "$LIVE/p-$1.swift"
  local t0 t1 rc
  t0=$(date +%s)
  ( cd "$LIVE" && run_limited "/tmp/bin-$1.log" "$FRONT" -c -target arm64-apple-ios15.0 \
      -sdk iPhoneOS.sdk -resource-dir swiftres -module-name OdWarmup -swift-version 5 -enable-objc-interop \
      -runtime-compatibility-version none -module-cache-path modcache -I dep-modules \
      -Xcc -fmodules-cache-path=modcache -Xcc -isysroot -Xcc iPhoneOS.sdk \
      -Rmodule-loading "p-$1.swift" -o "/tmp/bin-$1.o" )
  rc=$?; t1=$(date +%s)
  echo "== $1: rc=$rc elapsed=$((t1-t0))s"
  echo "-- module-loading lines:"; grep -aE "loading module|loaded module|module file" "/tmp/bin-$1.log" | head -8
  echo "-- errors:"; grep -a "error:" "/tmp/bin-$1.log" | head -4
  echo "-- swiftmodule entries in cache: $(ls "$LIVE/modcache" 2>/dev/null | grep -c '\.swiftmodule$')"
}
try_import swift Swift
try_import foundation Foundation
echo "== verdict: if rc=0 in seconds with a 'loading module ... .swiftmodule' line, the binary module is usable and the device simply is not reaching it."
