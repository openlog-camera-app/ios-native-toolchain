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
if [ -z "${SDKZIP:-}" ]; then
  # No artifact left on that run: take sdk.zip out of the published IPA, which ships the same file.
  TAG=${SHIP_TAG:?no sdk.zip in the run and SHIP_TAG is not set}
  echo "== no sdk.zip in the artifact; taking it from the $TAG IPA"
  ASSET=$(curl -sS -H "Authorization: Bearer $GITHUB_TOKEN" -H "Accept: application/vnd.github+json" \
    "https://api.github.com/repos/$GITHUB_REPOSITORY-private/releases/tags/$TAG" | python3 -c 'import json,sys; print(json.load(sys.stdin)["assets"][0]["id"])')
  curl -sSL -H "Authorization: Bearer $GITHUB_TOKEN" -H "Accept: application/octet-stream" -o ipa.zip \
    "https://api.github.com/repos/$GITHUB_REPOSITORY-private/releases/assets/$ASSET"
  mkdir -p ipa && unzip -qo ipa.zip -d ipa
  SDKZIP=$(find ipa -name 'sdk.zip' | head -1)
  [ -n "${SDKZIP:-}" ] && cp "$SDKZIP" sdk-from-ipa.zip && SDKZIP=$ROOT/timing/sdk-from-ipa.zip
fi
[ -n "${SDKZIP:-}" ] || { echo "FATAL no sdk.zip from the artifact or the release"; exit 1; }
LIVE=$ROOT/timing/live; mkdir -p "$LIVE"
echo "== sdk.zip: $SDKZIP"
# The sdk.zip may nest its contents, so put it somewhere known and check, rather than assuming a layout.
WORK=$LIVE/sdk; mkdir -p "$WORK" && (cd "$WORK" && unzip -qo "$ROOT/timing/$SDKZIP" && mkdir -p modcache dep-modules)
[ -d "$WORK/iPhoneOS.sdk" ] || { echo "FATAL no iPhoneOS.sdk under $WORK after unpacking; contents:"; ls "$WORK"; exit 1; }
echo "== work dir: $WORK (relative paths are from here)"
SD=$WORK/iPhoneOS.sdk/usr/lib/swift/Swift.swiftmodule
echo "== Swift module directory before:"; ls -l "$SD"
FRONT=/Applications/Xcode_26.3.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift-frontend
"$FRONT" -version
# The interface stays: removing it only turns a silent rebuild into an explicit error and destroys the fallback.
echo "== Swift module directory (interface kept):"; ls -l "$SD"
run_limited() { local log=$1; shift; "$@" > "$log" 2>&1 & local pid=$! w=0
  while kill -0 "$pid" 2>/dev/null; do sleep 1; w=$((w+1)); if [ "$w" -ge "$LIMIT" ]; then kill -9 "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; return 124; fi; done; wait "$pid"; }
try_import() { # $1 label, $2 module, $3 = force mode (empty = default)
  printf 'import %s\n' "$2" > "$WORK/p-$1.swift"
  local t0 t1 rc
  t0=$(date +%s)
  ( cd "$WORK" && run_limited "/tmp/bin-$1.log" env ${3:+SWIFT_FORCE_MODULE_LOADING=$3} "$FRONT" -c -target arm64-apple-ios15.0 \
      -sdk iPhoneOS.sdk -resource-dir swiftres -module-name OdWarmup -swift-version 5 -enable-objc-interop \
      -runtime-compatibility-version none -module-cache-path modcache -I dep-modules \
      -Xcc -fmodules-cache-path=modcache -Xcc -isysroot -Xcc iPhoneOS.sdk \
      -Rmodule-loading -Rmodule-interface-rebuild "p-$1.swift" -o "/tmp/bin-$1.o" )
  rc=$?; t1=$(date +%s)
  echo "== $1: rc=$rc elapsed=$((t1-t0))s"
  echo "-- source: lines (this is the answer - read what it names):"; grep -aE "source:" "/tmp/bin-$1.log" | head -6
  echo "-- rebuild remarks:"; grep -aiE "rebuilding module|prebuilt module|out of date|not up to date" "/tmp/bin-$1.log" | head -6
  echo "-- errors:"; grep -a "error:" "/tmp/bin-$1.log" | head -4
  echo "-- swiftmodule entries in cache: $(ls "$WORK/modcache" 2>/dev/null | grep -c '\.swiftmodule$')"
  echo "-- last lines:"; tail -4 "/tmp/bin-$1.log"
}
try_import swift-forced Swift only-serialized
try_import foundation-forced Foundation only-serialized
try_import swift-default Swift ""
try_import foundation-default Foundation ""
echo "== verdict: compare the forced and default runs. A 'source:' naming the .swiftmodule means the binary was loaded; a 'source:' naming the .swiftinterface plus a rebuild remark means it was not."
