#!/bin/bash
# Does the clang module cache actually get reused inside one session?
# Runs the identical warm-up (compile `import Foundation`) twice against the same module cache dir,
# and prints the hash-named cache subdirectory, the .pcm count and the newest .pcm mtime after each,
# so a changing hash directory (no reuse) is visible instead of inferred.
# usage: frontend_reuse_probe.sh <app-run-id-with-app-out> [apple|artifact] [timeout-seconds] [front-run-id] [vary-i]
# `vary-i` gives the second warm-up a different -I directory (same cache), which is the question the device log
# raises: if clang's context hash covers the header search paths, a per-build -I path means a new PCM universe on
# every build and nothing is ever reused across builds.
set -uo pipefail
APP_RUN=${1:?app run id holding the app-out artifact}
EMITTER=${2:-apple}
LIMIT=${3:-900}
VARY=${5:-}
ROOT=$PWD
mkdir -p timing && cd timing
echo "== fetch app-out (sdk.zip lives inside it)"
python3 - "$APP_RUN" <<'PY'
import json, os, subprocess, sys
run = sys.argv[1]
tok = os.environ.get("GITHUB_TOKEN", "")
repo = os.environ["GITHUB_REPOSITORY"]
out = subprocess.run(["curl","-sSL","-H","Authorization: Bearer "+tok,"-H","Accept: application/vnd.github+json",
                      "https://api.github.com/repos/%s/actions/runs/%s/artifacts" % (repo, run)],
                     capture_output=True, text=True).stdout
ids = {a["name"]: a["id"] for a in json.loads(out).get("artifacts", [])}
name = "sdk.zip" if "sdk.zip" in ids else "app-out"
if name not in ids:
    print("FATAL no sdk.zip or app-out artifact in run %s (have: %s)" % (run, ", ".join(ids) or "none")); sys.exit(1)
subprocess.run(["curl","-sSL","-H","Authorization: Bearer "+tok,"-H","Accept: application/vnd.github+json",
                "-o","app.zip","https://api.github.com/repos/%s/actions/artifacts/%d/zip" % (repo, ids[name])], check=True)
print("downloaded", name, os.path.getsize("app.zip"), "bytes")
PY
mkdir -p app sdk && unzip -qo app.zip -d app
SDKZIP=$(find app -name 'sdk.zip' | head -1)
echo "sdk.zip from the artifact: $SDKZIP"
(cd sdk && unzip -qo "../$SDKZIP")
SDK=$ROOT/timing/sdk/iPhoneOS.sdk
RES=$ROOT/timing/sdk/swiftres
[ -d "$SDK" ] || { echo "FATAL no iPhoneOS.sdk in sdk.zip"; exit 1; }
[ -d "$RES" ] || { echo "FATAL no swiftres in sdk.zip"; exit 1; }
if [ "$EMITTER" = "artifact" ]; then
  FRONT_RUN=${4:?artifact emitter needs a run id holding swfront-mac}
  python3 - "$FRONT_RUN" <<'PY'
import json, os, subprocess, sys
run = sys.argv[1]
tok = os.environ.get("GITHUB_TOKEN", "")
repo = os.environ["GITHUB_REPOSITORY"]
out = subprocess.run(["curl","-sSL","-H","Authorization: Bearer "+tok,"-H","Accept: application/vnd.github+json",
                      "https://api.github.com/repos/%s/actions/runs/%s/artifacts" % (repo, run)],
                     capture_output=True, text=True).stdout
ids = {a["name"]: a["id"] for a in json.loads(out).get("artifacts", [])}
if "swfront-mac" not in ids:
    print("FATAL no swfront-mac artifact in run %s (have: %s)" % (run, ", ".join(ids) or "none")); sys.exit(1)
subprocess.run(["curl","-sSL","-H","Authorization: Bearer "+tok,"-H","Accept: application/vnd.github+json",
                "-o","swf.zip","https://api.github.com/repos/%s/actions/artifacts/%d/zip" % (repo, ids["swfront-mac"])], check=True)
print("downloaded swfront-mac", os.path.getsize("swf.zip"), "bytes")
PY
  mkdir -p swf && unzip -qo swf.zip -d swf
  FRONT=$ROOT/timing/swf/swfront-mac/bin/swift-frontend
  echo "frontend: our swfront-mac build"
else
  FRONT=/Applications/Xcode_26.3.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift-frontend
  echo "frontend: Apple's Xcode 26.3 swift-frontend"
fi
chmod +x "$FRONT" 2>/dev/null || { echo "FATAL no usable frontend binary"; exit 1; }
"$FRONT" -version
CACHE=$(mktemp -d)
echo "cache dir: $CACHE"
MODA=$(mktemp -d); MODB=$(mktemp -d)
# A second copy of the SDK at a different path: the app's SDK lives inside its data container, so its path changes
# on every reinstall. If the context hash covers -isysroot, a reinstall invalidates the whole PCM cache.
SDKB=$ROOT/timing/sdk-copy/iPhoneOS.sdk
if [ "$VARY" = "vary-sdk" ]; then mkdir -p "$ROOT/timing/sdk-copy" && cp -R "$SDK" "$SDKB" && echo "second SDK at $SDKB"; fi
echo "-I for warmup1: $MODA"; echo "-I for warmup2: $MODB (vary-i=${VARY:-off})"
base=(-c -target arm64-apple-ios15.0 -sdk "$SDK" -resource-dir "$RES"
      -module-name OdWarmup -swift-version 5 -enable-objc-interop -runtime-compatibility-version none
      -module-cache-path "$CACHE" -Xcc -fmodules-cache-path="$CACHE"
      -Xcc -isysroot -Xcc "$SDK" -Xcc -v)
printf 'import Foundation\n' > /tmp/warmup.swift
run_limited() { # $1 = log file, rest = command
  local log=$1; shift
  "$@" > "$log" 2>&1 &
  local pid=$! waited=0
  while kill -0 "$pid" 2>/dev/null; do
    sleep 1; waited=$((waited + 1))
    if [ "$waited" -ge "$LIMIT" ]; then kill -9 "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; return 124; fi
  done
  wait "$pid"
}
snapshot() { # $1 = label
  echo "-- [$1] top-level entries in the cache: $(ls "$CACHE" | tr '\n' ' ')"
  echo "-- [$1] hash subdirectories: $(find "$CACHE" -maxdepth 2 -mindepth 1 -type d | sed "s|$CACHE/||" | tr '\n' ' ')"
  echo "-- [$1] pcm count: $(find "$CACHE" -name '*.pcm' | wc -l | tr -d ' ')"
  echo "-- [$1] swiftmodule count: $(find "$CACHE" -name '*.swiftmodule' | wc -l | tr -d ' ')"
  echo "-- [$1] newest pcm: $(find "$CACHE" -name '*.pcm' -exec stat -f '%m %N' {} \; 2>/dev/null | sort -rn | head -1)"
  echo "-- [$1] cache size: $(du -sh "$CACHE" 2>/dev/null | cut -f1)"
}
warmup() { # $1 = label
  local label=$1 t0 t1 rc
  t0=$(date +%s)
  local inc="$MODA"
  local args=("${base[@]}")
  if [ "$label" = "warmup2" ] && [ "$VARY" = "vary-i" ]; then inc="$MODB"; fi
  if [ "$label" = "warmup2" ] && [ "$VARY" = "vary-sdk" ]; then
    args=(-c -target arm64-apple-ios15.0 -sdk "$SDKB" -resource-dir "$RES"
          -module-name OdWarmup -swift-version 5 -enable-objc-interop -runtime-compatibility-version none
          -module-cache-path "$CACHE" -Xcc -fmodules-cache-path="$CACHE"
          -Xcc -isysroot -Xcc "$SDKB" -Xcc -v)
  fi
  run_limited "/tmp/front-$label.log" "$FRONT" "${args[@]}" -I "$inc" /tmp/warmup.swift -o "/tmp/warmup-$label.o"
  rc=$?
  t1=$(date +%s)
  echo "== $label: rc=$rc elapsed=$((t1-t0))s (timeout ${LIMIT}s)"
  if grep -qa 'this SDK is not supported by the compiler' "/tmp/front-$label.log"; then
    echo "== PROBE ARTIFACT: the frontend and this SDK disagree on version, so this timing is meaningless."
    grep -a 'this SDK is not supported' "/tmp/front-$label.log" | head -2
  fi
  echo "-- [$label] clang module-cache lines:"
  grep -a -iE 'module cache|Building module|module dependency' "/tmp/front-$label.log" | head -8
  echo "-- [$label] error count: $(grep -ac 'error:' "/tmp/front-$label.log")"
  snapshot "$label"
  echo "-- [$label] tail:"; tail -5 "/tmp/front-$label.log"
}
warmup warmup1
warmup warmup2
echo "== done: warmup2 much faster than warmup1 means the clang module cache is reused inside one session."
