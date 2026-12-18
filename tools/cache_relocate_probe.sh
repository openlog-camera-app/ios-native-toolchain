#!/bin/bash
# Is the clang module cache relocatable? Build it once with the SDK addressed by a RELATIVE path, then run the
# same compile from a different absolute directory with the same relative layout. If the second run reuses the
# PCMs, the context hash holds the literal path string rather than the resolved one - which means a cache built
# once can survive a reinstall, because a relative path is the same string in every container.
# A third run with absolute paths is the control: it must rebuild, or the test is not sensitive.
# usage: cache_relocate_probe.sh <app-run-id-with-app-out> [limit-seconds]
set -uo pipefail
APP_RUN=${1:?app run id holding the app-out artifact}
LIMIT=${2:-900}
ROOT=$PWD
mkdir -p timing && cd timing
python3 - "$APP_RUN" <<'PY'
import json, os, subprocess, sys
run = sys.argv[1]
tok = os.environ.get("GITHUB_TOKEN", "")
repo = os.environ["GITHUB_REPOSITORY"]
out = subprocess.run(["curl","-sSL","-H","Authorization: Bearer "+tok,"-H","Accept: application/vnd.github+json",
                      "https://api.github.com/repos/%s/actions/runs/%s/artifacts" % (repo, run)], capture_output=True, text=True).stdout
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
echo "sdk.zip: $SDKZIP"
(cd sdk && unzip -qo "../$SDKZIP")
[ -d sdk/iPhoneOS.sdk ] || { echo "FATAL no iPhoneOS.sdk"; exit 1; }
FRONT=/Applications/Xcode_26.3.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift-frontend
"$FRONT" -version
# Two different absolute roots with the same relative layout inside them.
R1=$(mktemp -d); R2=$(mktemp -d)
# -p preserves mtimes: a PCM is invalidated by a header whose mtime changed, so a plain copy would rebuild
# everything for the wrong reason and prove nothing about paths.
cp -Rp sdk "$R1/sdk"; cp -Rp sdk "$R2/sdk"
CACHE=$(mktemp -d); MODS=$(mktemp -d)
echo "R1=$R1"; echo "R2=$R2"; echo "cache=$CACHE"
H=$(cd sdk/iPhoneOS.sdk/usr/include && ls | head -1)
echo "mtime check (must match): $H in R1=$(stat -f %m "$R1/sdk/iPhoneOS.sdk/usr/include/$H" 2>/dev/null) R2=$(stat -f %m "$R2/sdk/iPhoneOS.sdk/usr/include/$H" 2>/dev/null)"
printf 'import Foundation\n' > /tmp/reloc-warmup.swift
run_limited() { # $1 log, rest = command
  local log=$1; shift
  "$@" > "$log" 2>&1 &
  local pid=$! waited=0
  while kill -0 "$pid" 2>/dev/null; do
    sleep 1; waited=$((waited + 1))
    if [ "$waited" -ge "$LIMIT" ]; then kill -9 "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; return 124; fi
  done
  wait "$pid"
}
snapshot() {
  echo "-- [$1] hash subdirs: $(find "$CACHE" -maxdepth 1 -mindepth 1 -type d | sed "s|$CACHE/||" | sort | tr '\n' ' ')"
  echo "-- [$1] pcm: $(find "$CACHE" -name '*.pcm' | wc -l | tr -d ' ')  size: $(du -sh "$CACHE" | cut -f1)"
  echo "-- [$1] newest: $(find "$CACHE" -name '*.pcm' -exec stat -f '%m %N' {} \; 2>/dev/null | sort -rn | head -1 | sed "s|$CACHE/||")"
}
# $1 label, $2 cwd, $3 sdk arg, $4 resource arg
attempt() {
  local label=$1 dir=$2 sdkarg=$3 resarg=$4 t0 t1 rc
  t0=$(date +%s)
  ( cd "$dir" && run_limited "/tmp/reloc-$label.log" "$FRONT" -c -target arm64-apple-ios15.0 \
      -sdk "$sdkarg" -resource-dir "$resarg" -module-name OdWarmup -swift-version 5 -enable-objc-interop \
      -runtime-compatibility-version none -module-cache-path "$CACHE" \
      -Xcc -fmodules-cache-path="$CACHE" -Xcc -isysroot -Xcc "$sdkarg" -I "$MODS" \
      /tmp/reloc-warmup.swift -o "/tmp/reloc-$label.o" )
  rc=$?
  t1=$(date +%s)
  echo "== $label: rc=$rc elapsed=$((t1-t0))s (cwd=$dir, sdk=$sdkarg)"
  echo "-- [$label] errors: $(grep -ac 'error:' "/tmp/reloc-$label.log")"
  snapshot "$label"
}
attempt relative-1 "$R1" "sdk/iPhoneOS.sdk" "sdk/swiftres"
attempt relative-2 "$R2" "sdk/iPhoneOS.sdk" "sdk/swiftres"
attempt absolute-2 "$R2" "$R2/sdk/iPhoneOS.sdk" "$R2/sdk/swiftres"
echo "== verdict: if relative-2 is ~1s with unchanged subdirs, the hash holds the literal path and the cache is relocatable."
echo "== if absolute-2 rebuilt (new subdirs, ~tens of seconds), the test was sensitive."
