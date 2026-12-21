#!/bin/bash
# Load matrix: does the compiler load the binary module, or rebuild it from the interface?
# Three module sets (Swift alone, Foundation, every module the subset ships a binary for) x three loading modes
# (only-serialized, default, prefer-serialized). Each combination is compiled twice against its own module
# cache: the first run is cold, the second is warm, so the clang PCM cost and the Swift decision are separable.
# Every remark and note is printed, not only the errors.
#
# usage: loadmatrix_probe.sh <run-with-sdk.zip-or-sdk-lift62> <run-with-swfront-mac> [limit-seconds]
set -uo pipefail
SDK_RUN=${1:?run id holding sdk.zip / sdk-lift62 / app-out}
FRONT_RUN=${2:?run id holding swfront-mac}
LIMIT=${3:-900}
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
order = [name, "sdk.zip", "sdk-lift62", "app-out"]
pick = next((n for n in order if n in ids), None)
if not pick:
    print("FATAL no %s/sdk.zip/sdk-lift62/app-out in run %s (have: %s)" % (name, run, ", ".join(ids) or "none")); sys.exit(1)
subprocess.run(["curl","-sSL","-H","Authorization: Bearer "+tok,"-H","Accept: application/vnd.github+json",
                "-o",dest,"https://api.github.com/repos/%s/actions/artifacts/%d/zip" % (repo, ids[pick])], check=True)
print("downloaded", pick, os.path.getsize(dest), "bytes")
PY
}
fetch "$SDK_RUN" sdk.zip sdkart.zip
fetch "$FRONT_RUN" swfront-mac swf.zip
mkdir -p sdkart swf && unzip -qo sdkart.zip -d sdkart && unzip -qo swf.zip -d swf
SDKZIP=$(find sdkart \( -name 'sdk.zip' -o -name 'sdk-lift62.zip' \) | head -1)
[ -n "$SDKZIP" ] || { echo "FATAL the artifact holds no sdk.zip or sdk-lift62.zip"; exit 1; }
echo "== sdk zip: $SDKZIP ($(stat -f%z "$SDKZIP" 2>/dev/null || stat -c%s "$SDKZIP") bytes)"
W=$ROOT/timing/work; mkdir -p "$W" && (cd "$W" && unzip -qo "$ROOT/timing/$SDKZIP")
[ -d "$W/iPhoneOS.sdk" ] || { echo "FATAL no iPhoneOS.sdk in the zip"; exit 1; }
FRONT=$ROOT/timing/swf/swfront-mac/bin/swift-frontend; chmod +x "$FRONT"
echo "== our frontend:"; "$FRONT" -version

echo "== stamp consistency of the zip being tested:"
python3 "$ROOT/tools/sdk_stamp_check.py" "$ROOT/timing/$SDKZIP" 2>&1 | sed -n '1,6p'

MODS=$(cd "$W" && find . -name 'arm64-apple-ios.swiftmodule' | sed 's|^\./||; s|/[^/]*\.swiftmodule/arm64-apple-ios\.swiftmodule$||; s|.*/||' | sort -u)
NMOD=$(echo "$MODS" | grep -c . )
echo "== binary modules in the subset (arm64): $NMOD"

run_limited() { local log=$1; shift; "$@" > "$log" 2>&1 & local pid=$! w=0
  while kill -0 "$pid" 2>/dev/null; do sleep 1; w=$((w+1)); if [ "$w" -ge "$LIMIT" ]; then kill -9 "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; return 124; fi; done; wait "$pid"; }

compile() { # $1 label, $2 source, $3 cache dir, $4 mode, $5 log
  local cache=$3 mode=$4
  local args=(-c -parse-as-library -module-name Matrix -target arm64-apple-ios15.0 -sdk iPhoneOS.sdk
              -resource-dir swiftres -module-cache-path "$cache"
              -Xcc -fmodules-cache-path="$cache" -Xcc -isysroot -Xcc iPhoneOS.sdk
              -Rmodule-loading -Rmodule-interface-rebuild)
  case "$mode" in
    only) args+=(-module-load-mode only-serialized);;
    prefer) args+=(-module-load-mode prefer-serialized);;
    default) ;;
  esac
  local t0=$(date +%s)
  ( cd "$W" && if [ "$mode" = "only" ]; then
      run_limited "$5" env SWIFT_FORCE_MODULE_LOADING=only-serialized "$FRONT" "${args[@]}" "$2" -o /tmp/matrix.o
    else
      run_limited "$5" "$FRONT" "${args[@]}" "$2" -o /tmp/matrix.o
    fi )
  echo "$(( $(date +%s) - t0 ))"
}

for SET in swift foundation all; do
  case "$SET" in
    swift) printf 'import Swift\npublic func f() -> Int { 42 }\n' > "$W/M-$SET.swift";;
    foundation) printf 'import Foundation\npublic func f() -> Int { NSLock().hash }\n' > "$W/M-$SET.swift";;
    all) : > "$W/M-$SET.swift"; for m in $MODS; do echo "import $m" >> "$W/M-$SET.swift"; done
         echo 'public func f() -> Int { 42 }' >> "$W/M-$SET.swift";;
  esac
  echo "===== set: $SET ($(wc -l < "$W/M-$SET.swift") lines)"
  for MODE in only default prefer; do
    CACHE=$W/cache-$SET-$MODE; rm -rf "$CACHE"; mkdir -p "$CACHE"
    cold=$(compile "$SET/$MODE/cold" "$W/M-$SET.swift" "$CACHE" "$MODE" /tmp/matrix-$SET-$MODE-1.log)
    rc1=$?
    warm=$(compile "$SET/$MODE/warm" "$W/M-$SET.swift" "$CACHE" "$MODE" /tmp/matrix-$SET-$MODE-2.log)
    LOG=/tmp/matrix-$SET-$MODE-2.log
    echo "  -- mode=$MODE  cold=${cold}s warm=${warm}s"
    echo "     rc(cold)=$rc1 rc(warm)=$?  rebuilds=$(grep -ac 'rebuilding module' "$LOG") out-of-date=$(grep -aci 'out of date' "$LOG")"
    echo "     Swift source line: $(grep -a "source:" "$LOG" | grep -a "'Swift'" | head -1 | sed 's/.*source:/source:/' | cut -c1-160)"
    echo "     notes: $(grep -a -i 'out of date' "$LOG" | head -2 | tr '\n' ' ' | cut -c1-220)"
    echo "     errors: $(grep -a 'error:' "$LOG" | head -2 | tr '\n' ' ' | cut -c1-220)"
  done
done
echo "DONE"
