#!/bin/bash
# The app's exact Swift module build, replayed on the Mac with our own 6.2.4 frontend, then loaded back.
#
# Why: the previous probe built a project module with hand-written flags (-swift-version 5, no -parse-stdlib)
# and our frontend failed to type-check Apple's Swift.swiftinterface. The device does get through it, and the
# device builds it by replaying the interface's own `// swift-module-flags:` line with -O stripped
# (SwiftStdlibModule.swift). This probe does exactly that, and nothing else.
#
# Phases, in order, each printed before the next starts:
#   0b. a module our frontend emits with no stdlib import at all (-parse-stdlib, empty file) -> its revision string
#   0c. Apple's shipped arm64-apple-ios.swiftmodule -> its revision string (strings + llvm-bcanalyzer -dump)
#   1.  Swift.swiftmodule built by our frontend from the interface, with the app's flag replay
#   2.  that module loaded back with SWIFT_FORCE_MODULE_LOADING=only-serialized: does odswift accept odswift's module?
#
# usage: odswift_roundtrip2.sh <run-id-with-app-out> <run-id-with-swfront-mac> [limit]
set -uo pipefail
APP_RUN=${1:?run id holding app-out/sdk.zip}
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

IFACE=$W/iPhoneOS.sdk/usr/lib/swift/Swift.swiftmodule/arm64-apple-ios.swiftinterface
APPLE=$W/iPhoneOS.sdk/usr/lib/swift/Swift.swiftmodule/arm64-apple-ios.swiftmodule
[ -f "$IFACE" ] || { echo "FATAL no Swift interface in the subset"; exit 1; }

BASE=(-target arm64-apple-ios15.0 -sdk iPhoneOS.sdk -resource-dir swiftres -module-cache-path modcache
      -Xcc -fmodules-cache-path=modcache -Xcc -isysroot -Xcc iPhoneOS.sdk)

run_limited() { local log=$1; shift; "$@" > "$log" 2>&1 & local pid=$! w=0
  while kill -0 "$pid" 2>/dev/null; do sleep 1; w=$((w+1)); if [ "$w" -ge "$LIMIT" ]; then kill -9 "$pid" 2>/dev/null; wait "$pid" 2>/dev/null; return 124; fi; done; wait "$pid"; }

BCAN=$(command -v llvm-bcanalyzer || xcrun -f llvm-bcanalyzer 2>/dev/null || true)
echo "== llvm-bcanalyzer: ${BCAN:-<not on this runner>}"

revision_strings() { # $1 module file, $2 label
  local m=$1 label=$2
  [ -f "$m" ] || { echo "   $label: no module file"; return; }
  echo "   $label: $(stat -f%z "$m" 2>/dev/null || stat -c%s "$m") bytes"
  echo "   $label strings:"; strings -a "$m" | grep -aE "swift-[0-9]|swiftlang-|Apple Swift version" | sort -u | head -6 | sed 's/^/     /'
  if [ -n "$BCAN" ]; then
    echo "   $label bcanalyzer:"
    "$BCAN" -dump "$m" 2>/dev/null | grep -aiE "swift-[0-9]|swiftlang-|Apple Swift version" | sort -u | head -6 | sed 's/^/     /'
  fi
}

echo "== 0b. a module our frontend emits with no stdlib import at all (-parse-stdlib, empty file)"
: > "$W/Tiny.swift"
( cd "$W" && "$FRONT" -emit-module -parse-as-library -parse-stdlib -module-name Tiny "${BASE[@]}" \
    -emit-module-path mods/Tiny.swiftmodule Tiny.swift ) > /tmp/rt2-tiny.log 2>&1
echo "   rc=$?"; grep -a "error:" /tmp/rt2-tiny.log | head -3
revision_strings "$W/mods/Tiny.swiftmodule" "Tiny.swiftmodule"

echo "== 0c. Apple's shipped module"
revision_strings "$APPLE" "apple arm64-apple-ios.swiftmodule"

echo "== interface flags line:"
grep -m1 '^// swift-module-flags:' "$IFACE" | cut -c1-400

# the app's replay: the interface's own recorded flags, -Xfrontend pairs unwrapped, -driver-mode dropped, -O stripped
RAW=$(grep -m1 '^// swift-module-flags:' "$IFACE" | sed 's|^// swift-module-flags:||')
read -r -a RAWARR <<< "$RAW"
FLAGS=(); i=0
while [ $i -lt ${#RAWARR[@]} ]; do
  f=${RAWARR[$i]}
  case "$f" in
    -Xfrontend) i=$((i+1)); [ $i -lt ${#RAWARR[@]} ] && FLAGS+=("${RAWARR[$i]}"); i=$((i+1));;
    -driver-mode) i=$((i+2));;
    -driver-mode=*) i=$((i+1));;
    *) FLAGS+=("$f"); i=$((i+1));;
  esac
done
NOOPT=(); for f in "${FLAGS[@]}"; do case "$f" in -O|-Ounchecked|-Osize) ;; *) NOOPT+=("$f");; esac; done
echo "   replaying ${#NOOPT[@]} flags: ${NOOPT[*]:0:12} ..."

echo "== 1. build Swift.swiftmodule with odswift, app's exact flags"
mkdir -p "$W/mods/Swift.swiftmodule"
t0=$(date +%s)
( cd "$W" && run_limited /tmp/rt2-build.log "$FRONT" -emit-module -parse-as-library \
    -emit-module-path mods/Swift.swiftmodule/arm64-apple-ios.swiftmodule \
    -module-cache-path modcache -sdk iPhoneOS.sdk -resource-dir swiftres "${NOOPT[@]}" "$IFACE" )
echo "   rc=$? in $(( $(date +%s) - t0 ))s"
grep -a "error:" /tmp/rt2-build.log | head -3
echo "   tail: $(tail -2 /tmp/rt2-build.log | tr '\n' ' ' | cut -c1-300)"
revision_strings "$W/mods/Swift.swiftmodule/arm64-apple-ios.swiftmodule" "our Swift.swiftmodule"

echo "== 2. load it back, only-serialized"
[ -f "$APPLE" ] && cp "$APPLE" "$W/apple-Swift.swiftmodule"
if [ -f "$W/mods/Swift.swiftmodule/arm64-apple-ios.swiftmodule" ]; then
  cp "$W/mods/Swift.swiftmodule/arm64-apple-ios.swiftmodule" "$APPLE"
  echo "   installed our module at the SDK's own module path"
else
  echo "   no module to install; loading the shipped one (control)"
fi
printf 'public func useIt() -> Int { 42 }\n' > "$W/Use.swift"
t0=$(date +%s)
( cd "$W" && run_limited /tmp/rt2-use.log env SWIFT_FORCE_MODULE_LOADING=only-serialized "$FRONT" -c -parse-as-library \
    -module-name Use "${BASE[@]}" -Rmodule-loading -Rmodule-interface-rebuild Use.swift -o /tmp/rt2-use.o )
echo "   rc=$? in $(( $(date +%s) - t0 ))s"
echo "   -- source: lines naming Swift:"; grep -a "source:" /tmp/rt2-use.log | grep -i "swift" | head -3
echo "   -- rebuild remarks:"; grep -ac "rebuilding module" /tmp/rt2-use.log
echo "   -- errors:"; grep -a "error:" /tmp/rt2-use.log | head -3
echo "   -- tail:"; tail -3 /tmp/rt2-use.log
echo "DONE"
