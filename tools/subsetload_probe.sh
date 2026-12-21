#!/bin/bash
# The subset now holds Apple's 6.2.0 interfaces beside Apple's 6.2.4 binary modules in the same directory, and the
# default loads the interface (19 s) instead of the binary. This asks where the binary has to be for the default
# invocation to load it: nowhere special, or on the import path ahead of the interface.
#
# usage: subsetload_probe.sh <run holding sdk26.zip> <run holding swfront-mac>
set -uo pipefail
SDK_RUN=${1:?run holding sdk26.zip}
FRONT_RUN=${2:?run holding swfront-mac}
ROOT=$PWD
mkdir -p timing && cd timing
fetch() {
  python3 - "$1" "$2" "$3" <<'PY'
import json, os, subprocess, sys
run, name, dest = sys.argv[1], sys.argv[2], sys.argv[3]
tok = os.environ.get("GITHUB_TOKEN",""); repo = os.environ["GITHUB_REPOSITORY"]
out = subprocess.run(["curl","-sSL","-H","Authorization: Bearer "+tok,"-H","Accept: application/vnd.github+json",
                      "https://api.github.com/repos/%s/actions/runs/%s/artifacts" % (repo, run)], capture_output=True, text=True).stdout
ids = {a["name"]: a["id"] for a in json.loads(out).get("artifacts", [])}
pick = next((n for n in (name, "sdk26", "sdk-lift62", "app-out", "sdk.zip") if n in ids), None)
if not pick:
    print("FATAL no %s in run %s (have: %s)" % (name, run, ", ".join(ids) or "none")); sys.exit(1)
subprocess.run(["curl","-sSL","-H","Authorization: Bearer "+tok,"-H","Accept: application/vnd.github+json",
                "-o",dest,"https://api.github.com/repos/%s/actions/artifacts/%d/zip" % (repo, ids[pick])], check=True)
print("downloaded", pick, os.path.getsize(dest), "bytes")
PY
}
fetch "$SDK_RUN" sdk26 sdkart.zip
fetch "$FRONT_RUN" swfront-mac swf.zip
mkdir -p sdkart swf && unzip -qo sdkart.zip -d sdkart && unzip -qo swf.zip -d swf
Z=$(find sdkart -name 'sdk26.zip' -o -name 'sdk.zip' -o -name 'sdk-lift62.zip' | head -1)
[ -n "$Z" ] || { echo "FATAL no subset zip in the artifact"; exit 1; }
W=$ROOT/timing/work; mkdir -p "$W" && (cd "$W" && unzip -qo "$ROOT/timing/$Z")
FRONT=$ROOT/timing/swf/swfront-mac/bin/swift-frontend; chmod +x "$FRONT"
echo "== our frontend: $("$FRONT" -version | head -1)"
echo "== subset: $Z ($(stat -f%z "$ROOT/timing/$Z" 2>/dev/null || stat -c%s "$ROOT/timing/$Z") bytes)"
echo "== Swift.swiftmodule holds: $(ls "$W/iPhoneOS.sdk/usr/lib/swift/Swift.swiftmodule" | tr '\n' ' ')"
# A binaries-only tree: the same modules, with no interface beside them.
BIN=$W/binmods; mkdir -p "$BIN"
for d in "$W"/iPhoneOS.sdk/usr/lib/swift/*.swiftmodule; do
  n=$(basename "$d"); mkdir -p "$BIN/$n"
  cp "$d"/*-apple-ios.swiftmodule "$BIN/$n"/ 2>/dev/null
done
echo "== binaries-only tree: $(find "$BIN" -name '*-apple-ios.swiftmodule' | wc -l | tr -d ' ') modules, $(find "$BIN" -name '*.swiftinterface' | wc -l | tr -d ' ') interfaces"
printf 'import Swift\nimport Foundation\npublic func f() -> Int { 42 }\n' > "$W/P.swift"
for CASE in plain binpath only; do
  CACHE=$W/cache-$CASE; rm -rf "$CACHE"; mkdir -p "$CACHE"
  EXTRA=(); PRE=()
  [ "$CASE" = binpath ] && EXTRA=(-I "$BIN")
  [ "$CASE" = only ] && PRE=(env SWIFT_FORCE_MODULE_LOADING=only-serialized)
  LOG=$W/$CASE.log
  t0=$(date +%s)
  ( cd "$W" && ${PRE[@]+"${PRE[@]}"} "$FRONT" -c -parse-as-library -module-name P -target arm64-apple-ios15.0 \
      -sdk "$W/iPhoneOS.sdk" -resource-dir "$W/swiftres" -module-cache-path "$CACHE" \
      -Xcc -fmodules-cache-path="$CACHE" -Xcc -isysroot -Xcc "$W/iPhoneOS.sdk" \
      ${EXTRA[@]+"${EXTRA[@]}"} -Rmodule-loading P.swift -o "$W/$CASE.o" ) > "$LOG" 2>&1
  echo "== case=$CASE rc=$? in $(( $(date +%s) - t0 ))s rebuilds=$(grep -ac 'rebuilding module' "$LOG")"
  echo "   Swift source: $(grep -a "source:" "$LOG" | grep -a "'Swift'" | head -1 | sed 's/.*source:/source:/' | cut -c1-150)"
  echo "   errors: $(grep -a 'error:' "$LOG" | head -2 | tr '\n' ' ' | cut -c1-200)"
done
echo "SUBSETLOAD_DONE"
