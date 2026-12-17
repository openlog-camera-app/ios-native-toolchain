#!/bin/bash
# Times our own 6.2.4 frontend (the macOS build from stage C) on the same package the device stalls on, with the
# same flags and the same SDK subset, twice: cold and warm. Answers two questions with one run and no phone -
# does that -emit-module call hang or is it merely slow, and how much of the device's cost is the compiler itself.
# usage: frontend_timing.sh <app-run-id-with-app-out> <run-id-with-swfront-mac> [timeout-seconds]
set -uo pipefail
APP_RUN=${1:?app run id holding the app-out artifact}
FRONT_RUN=${2:?run id holding the swfront-mac artifact}
LIMIT=${3:-900}
EMITTER=${4:-artifact}
ROOT=$PWD
mkdir -p timing && cd timing
echo "== fetch app-out (sdk.zip lives inside the IPA) and the host frontend"
curl -sSL -H "Authorization: Bearer $GITHUB_TOKEN" -H "Accept: application/vnd.github+json" \
  "https://api.github.com/repos/$GITHUB_REPOSITORY/actions/artifacts" > /dev/null 2>&1 || true
python3 - "$APP_RUN" "$FRONT_RUN" <<'PY'
import json, os, subprocess, sys
app_run, front_run = sys.argv[1], sys.argv[2]
tok = os.environ.get("GITHUB_TOKEN", "")
repo = os.environ["GITHUB_REPOSITORY"]
def artifacts(run):
    out = subprocess.run(["curl","-sSL","-H","Authorization: Bearer "+tok,"-H","Accept: application/vnd.github+json",
                          "https://api.github.com/repos/%s/actions/runs/%s/artifacts" % (repo, run)],
                         capture_output=True, text=True).stdout
    return {a["name"]: a["id"] for a in json.loads(out).get("artifacts", [])}
ids_app = artifacts(app_run)
for run, name, dest in ((app_run, "sdk.zip" if "sdk.zip" in ids_app else "app-out", "app.zip"), (front_run, "swfront-mac", "swf.zip")):
    ids = artifacts(run)
    if name not in ids:
        print("FATAL no %s artifact in run %s (have: %s)" % (name, run, ", ".join(ids) or "none")); sys.exit(1)
    subprocess.run(["curl","-sSL","-H","Authorization: Bearer "+tok,"-H","Accept: application/vnd.github+json",
                    "-o", dest, "https://api.github.com/repos/%s/actions/artifacts/%d/zip" % (repo, ids[name])], check=True)
    print("downloaded", name, os.path.getsize(dest), "bytes")
PY
[ -f app.zip ] && [ -f swf.zip ] || { echo "FATAL download failed"; exit 1; }
mkdir -p app swf && unzip -qo app.zip -d app && unzip -qo swf.zip -d swf
mkdir -p sdk
SDKZIP=$(find app -name 'sdk.zip' | head -1)
if [ -n "$SDKZIP" ]; then
  echo "sdk.zip from the artifact: $SDKZIP"
  (cd sdk && unzip -qo "../$SDKZIP")
else
  echo "sdk.zip from inside the IPA"
  (cd app && unzip -qo outapp/NativeIPA.ipa && cd sdk 2>/dev/null || true)
  (cd sdk && unzip -qo ../app/Payload/NativeIPA.app/sdk.zip)
fi
[ -d sdk/iPhoneOS.sdk ] || { echo "FATAL no iPhoneOS.sdk after unpacking"; ls -R sdk | head -20; exit 1; }
ls sdk | head
curl -sSL -o asn1.zip https://codeload.github.com/apple/swift-asn1/zip/refs/tags/1.6.0
mkdir -p asn1 && unzip -qo asn1.zip -d asn1
SRC=$(ls -d asn1/*/Sources/SwiftASN1)
FILES=()
while IFS= read -r f; do FILES+=("$f"); done < <(find "$SRC" -name '*.swift' | sort)
echo "source files: ${#FILES[@]}"
if [ "$EMITTER" = "apple" ]; then
  FRONT=/Applications/Xcode_26.3.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift-frontend
  echo "frontend: Apple's Xcode 26.3 swift-frontend"
else
  FRONT=$ROOT/timing/swf/swfront-mac/bin/swift-frontend
  echo "frontend: our swfront-mac build"
fi
chmod +x "$FRONT" 2>/dev/null || { echo "FATAL no host frontend in the artifact"; exit 1; }
"$FRONT" -version
echo "-- binary modules the frontend can see in the subset: $(find $ROOT/timing/sdk -name 'arm64-apple-ios.swiftmodule' -type f | wc -l | tr -d ' ')"
echo "-- Foundation binary module: $(find $ROOT/timing/sdk -name 'Foundation.swiftmodule' -maxdepth 9 -type d | head -1)"
SDK=$ROOT/timing/sdk/iPhoneOS.sdk
RES=$ROOT/timing/sdk/swiftres
[ -d "$SDK" ] || { echo "FATAL no iPhoneOS.sdk in the sdk.zip"; exit 1; }
[ -d "$RES" ] || { echo "FATAL no swiftres in the sdk.zip"; exit 1; }
MODS=$(mktemp -d); OUTD=$(mktemp -d); CACHE=$(mktemp -d)
ARGS=(-emit-module -parse-as-library -target arm64-apple-ios15.0 -sdk "$SDK" -resource-dir "$RES"
      -module-name SwiftASN1 -swift-version 5 -enable-objc-interop -runtime-compatibility-version none
      -module-cache-path "$CACHE" -I "$MODS"
      -Xcc -fmodules-cache-path="$CACHE" -Xcc -isysroot -Xcc "$SDK")
# macOS has no timeout(1); this is the portable equivalent, and 124 means "still running when the limit hit".
run_limited() { # $1 = log file, rest = command
  local log=$1; shift
  "$@" > "$log" 2>&1 &
  local pid=$! waited=0
  while kill -0 "$pid" 2>/dev/null; do
    sleep 1; waited=$((waited + 1))
    if [ "$waited" -ge "$LIMIT" ]; then
      kill -9 "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; return 124
    fi
  done
  wait "$pid"
}

run() {
  local label=$1 t0 t1 rc
  t0=$(date +%s)
  run_limited "/tmp/front-$label.log" "$FRONT" "${ARGS[@]}" -emit-module-path "$OUTD/$label.swiftmodule" "${FILES[@]}"
  rc=$?
  t1=$(date +%s)
  echo "== $label: rc=$rc elapsed=$((t1-t0))s (timeout ${LIMIT}s)"
  echo "-- module cache entries after $label: $(ls "$CACHE" 2>/dev/null | tr '\n' ' ')"
  echo "-- module cache after $label: $(ls "$CACHE" 2>/dev/null | wc -l | tr -d ' ') entr(ies); swiftmodule: $(ls "$CACHE" 2>/dev/null | grep -c swiftmodule || true); pcm: $(ls "$CACHE" 2>/dev/null | grep -c '\.pcm' || true)"
  echo "-- last lines of /tmp/front-$label.log:"
  tail -25 "/tmp/front-$label.log"
}
warmup() {
  local t0 t1 rc
  printf 'import Foundation\n' > /tmp/warmup.swift
  t0=$(date +%s)
  run_limited /tmp/front-warmup.log "$FRONT" -c "${ARGS[@]}" -Xcc -v -module-name OdWarmup /tmp/warmup.swift -o /tmp/warmup.o
  rc=$?
  t1=$(date +%s)
  echo "== warmup (import Foundation only): rc=$rc elapsed=$((t1-t0))s"
  echo "-- clang's own lines about the module cache:"
  grep -a -iE 'module cache|clang -cc1|include path' /tmp/front-warmup.log | head -10
  echo "-- .pcm files anywhere in the sandbox after the warmup:"
  find /var/folders /tmp "$HOME/Library" -name '*.pcm' 2>/dev/null | head -20
  echo "-- .pcm count: $(find /var/folders /tmp "$HOME/Library" -name '*.pcm' 2>/dev/null | wc -l | tr -d ' ')"
  tail -10 /tmp/front-warmup.log
}
warmup
run cold
run warm
ls -l "$OUTD"
echo "== cold and warm done: rc=124 on either means it was still running at the timeout"
