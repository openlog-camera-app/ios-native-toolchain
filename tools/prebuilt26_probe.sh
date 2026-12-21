#!/bin/bash
# Xcode 26.3 ships the iOS Swift stdlib as arm64e binary modules only, with no interfaces and no arm64 slice.
# The question this answers: can a compiler building for arm64 load Apple's own 6.2.4 modules from that tree?
# No subset is built here: the SDK is 26.3's own, and the prebuilt module tree is put on the import path.
#
# usage: prebuilt26_probe.sh <run-with-swfront-mac> [xcode path]
set -uo pipefail
FRONT_RUN=${1:?run id holding swfront-mac}
X=${2:-/Applications/Xcode_26.3.app}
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
if name not in ids:
    print("FATAL no %s in run %s (have: %s)" % (name, run, ", ".join(ids) or "none")); sys.exit(1)
subprocess.run(["curl","-sSL","-H","Authorization: Bearer "+tok,"-H","Accept: application/vnd.github+json",
                "-o",dest,"https://api.github.com/repos/%s/actions/artifacts/%d/zip" % (repo, ids[name])], check=True)
print("downloaded", name, os.path.getsize(dest), "bytes")
PY
}
fetch "$FRONT_RUN" swfront-mac swf.zip
mkdir -p swf && unzip -qo swf.zip -d swf
FRONT=$ROOT/timing/swf/swfront-mac/bin/swift-frontend; chmod +x "$FRONT"
echo "== our frontend: $("$FRONT" -version 2>&1 | head -2 | tr '\n' ' ')"
DEVP=$X/Contents/Developer
SDK=$(ls -d "$DEVP"/Platforms/iPhoneOS.platform/Developer/SDKs/iPhoneOS*.sdk | tail -1)
PM=$(ls -d "$DEVP"/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift/iphoneos/prebuilt-modules/*/ | tail -1)
RES=$DEVP/Toolchains/XcodeDefault.xctoolchain/usr/lib/swift
echo "== sdk: $SDK"
echo "== prebuilt modules: $PM"
echo "== Swift module there: $(ls "$PM/Swift.swiftmodule" 2>/dev/null | tr '\n' ' ')"
W=$ROOT/timing/work; mkdir -p "$W"
printf 'import Swift\nimport Foundation\npublic func f() -> Int { 42 }\n' > "$W/P.swift"
for TGT in arm64-apple-ios15.0 arm64e-apple-ios15.0; do
  for MODE in default only; do
    CACHE=$W/cache-$TGT-$MODE; rm -rf "$CACHE"; mkdir -p "$CACHE"
    LOG=$W/log-$TGT-$MODE.txt
    t0=$(date +%s)
    if [ "$MODE" = only ]; then
      ( cd "$W" && env SWIFT_FORCE_MODULE_LOADING=only-serialized "$FRONT" -c -parse-as-library -module-name P \
          -target "$TGT" -sdk "$SDK" -resource-dir "$RES" -I "$PM" -module-cache-path "$CACHE" \
          -Xcc -fmodules-cache-path="$CACHE" -Xcc -isysroot -Xcc "$SDK" -Rmodule-loading P.swift -o /tmp/p.o ) > "$LOG" 2>&1
    else
      ( cd "$W" && "$FRONT" -c -parse-as-library -module-name P \
          -target "$TGT" -sdk "$SDK" -resource-dir "$RES" -I "$PM" -module-cache-path "$CACHE" \
          -Xcc -fmodules-cache-path="$CACHE" -Xcc -isysroot -Xcc "$SDK" -Rmodule-loading P.swift -o /tmp/p.o ) > "$LOG" 2>&1
    fi
    echo "== target=$TGT mode=$MODE rc=$? in $(( $(date +%s) - t0 ))s"
    echo "   Swift source: $(grep -a "source:" "$LOG" | grep -a "'Swift'" | head -1 | sed 's/.*source:/source:/' | cut -c1-170)"
    echo "   rebuilds=$(grep -ac 'rebuilding module' "$LOG") errors: $(grep -a 'error:' "$LOG" | head -2 | tr '\n' ' ' | cut -c1-240)"
  done
done
echo "PREBUILT_DONE"
