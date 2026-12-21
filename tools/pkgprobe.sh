#!/bin/bash
# The device crashed inside a package module compile (swift-log/Logging) with the log ending in the call and no
# message. In-process that looks the same whether the frontend segfaulted or the app was killed for memory, so
# this runs the same compile in a separate process on the Mac and reports the exit status and the peak RSS.
#
# usage: pkgprobe.sh <run holding the app's sdk.zip> <run holding swfront-mac>
set -uo pipefail
SDK_RUN=${1:?}; FRONT_RUN=${2:?}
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
pick = next((n for n in (name, "sdk.zip", "app-out", "sdk26") if n in ids), None)
if not pick:
    print("FATAL no %s in run %s (have: %s)" % (name, run, ", ".join(ids) or "none")); sys.exit(1)
subprocess.run(["curl","-sSL","-H","Authorization: Bearer "+tok,"-H","Accept: application/vnd.github+json",
                "-o",dest,"https://api.github.com/repos/%s/actions/artifacts/%d/zip" % (repo, ids[pick])], check=True)
print("downloaded", pick, os.path.getsize(dest), "bytes")
PY
}
fetch "$SDK_RUN" sdk.zip sdkart.zip
fetch "$FRONT_RUN" swfront-mac swf.zip
mkdir -p sdkart swf && unzip -qo sdkart.zip -d sdkart && unzip -qo swf.zip -d swf
Z=$(find sdkart \( -name 'sdk.zip' -o -name 'sdk26.zip' \) | head -1); [ -n "$Z" ] || { echo "FATAL no subset zip"; exit 1; }
W=$ROOT/timing/work; mkdir -p "$W" && (cd "$W" && unzip -qo "$ROOT/timing/$Z")
FRONT=$ROOT/timing/swf/swfront-mac/bin/swift-frontend; chmod +x "$FRONT"
echo "== frontend: $("$FRONT" -version | head -1)"
echo "== subset: $(stat -f%z "$ROOT/timing/$Z" 2>/dev/null || stat -c%s "$ROOT/timing/$Z") bytes"
echo "== binmods: $(find "$W/iPhoneOS.sdk/binmods" -name '*-apple-ios.swiftmodule' 2>/dev/null | wc -l | tr -d ' ') modules"
echo "== swift-log present in binmods? $(ls "$W/iPhoneOS.sdk/binmods/Logging.swiftmodule" 2>/dev/null | tr '\n' ' ')"
git clone -q --depth 1 --branch 1.18.0 https://github.com/apple/swift-log.git "$W/swift-log" || git clone -q --depth 1 https://github.com/apple/swift-log.git "$W/swift-log"
echo "== swift-log: $(cd "$W/swift-log" && git describe --tags --always 2>/dev/null)"
mkdir -p "$W/mods" "$W/cache"
ARGS=(-emit-module -parse-as-library -target arm64-apple-ios15.0 -sdk iPhoneOS.sdk -resource-dir swiftres
      -module-name Logging -swift-version 5 -enable-objc-interop -runtime-compatibility-version none
      -disable-autolinking-runtime-compatibility-dynamic-replacements
      -disable-autolinking-runtime-compatibility-concurrency
      -module-load-mode prefer-serialized -package-name swift_log
      -module-cache-path cache -I mods -I iPhoneOS.sdk/binmods
      -Xcc -fmodules-cache-path=cache -Xcc -isysroot -Xcc iPhoneOS.sdk -Xcc -resource-dir -Xcc swiftres/clang
      -emit-module-path mods/Logging.swiftmodule -Rmodule-loading)
SRCS=$(find "$W/swift-log/Sources/Logging" -name '*.swift' | tr '\n' ' ')
echo "== sources: $(echo "$SRCS" | wc -w | tr -d ' ') file(s)"
echo "== running the module compile in a separate process, with peak RSS"
( cd "$W" && /usr/bin/time -l "$FRONT" "${ARGS[@]}" $SRCS ) > /tmp/pkgprobe.log 2>&1
RC=$?
echo "   rc=$RC"
echo "   -- peak memory lines:"; grep -aE "maximum resident set size|peak memory footprint" /tmp/pkgprobe.log | head -4
echo "   -- Swift source: $(grep -a "source:" /tmp/pkgprobe.log | grep -a "'Swift'" | head -1 | sed 's/.*source:/source:/' | cut -c1-140)"
echo "   -- rebuilds: $(grep -ac 'rebuilding module' /tmp/pkgprobe.log)"
echo "   -- errors: $(grep -a 'error:' /tmp/pkgprobe.log | head -3 | tr '\n' ' ' | cut -c1-300)"
echo "   -- last lines:"; tail -4 /tmp/pkgprobe.log
echo "== mtimes: Swift module (usr/lib/swift) vs interface vs binmods copy"
ls -lT "$W/iPhoneOS.sdk/usr/lib/swift/Swift.swiftmodule/" 2>/dev/null | awk '{print "   "$6" "$7" "$8" "$9" "$NF}'
ls -lT "$W/iPhoneOS.sdk/binmods/Swift.swiftmodule/" 2>/dev/null | awk '{print "   binmods: "$6" "$7" "$8" "$9" "$NF}'
echo "== second attempt after stamping the binary modules newer than every interface"
find "$W/iPhoneOS.sdk/binmods" -name '*-apple-ios.swiftmodule' -exec touch {} +
rm -rf "$W/cache2"; mkdir -p "$W/cache2"
ARGS2=("${ARGS[@]/#-module-cache-path}")
( cd "$W" && /usr/bin/time -l "$FRONT" -emit-module -parse-as-library -target arm64-apple-ios15.0 -sdk iPhoneOS.sdk \
    -resource-dir swiftres -module-name Logging -swift-version 5 -enable-objc-interop -runtime-compatibility-version none \
    -disable-autolinking-runtime-compatibility-dynamic-replacements -disable-autolinking-runtime-compatibility-concurrency \
    -module-load-mode prefer-serialized -package-name swift_log -module-cache-path cache2 -I mods -I iPhoneOS.sdk/binmods \
    -Xcc -fmodules-cache-path=cache2 -Xcc -isysroot -Xcc iPhoneOS.sdk -Xcc -resource-dir -Xcc swiftres/clang \
    -emit-module-path mods/Logging.swiftmodule -Rmodule-loading $SRCS ) > /tmp/pkgprobe2.log 2>&1
echo "   rc=$?"
echo "   Swift source: $(grep -a "source:" /tmp/pkgprobe2.log | grep -a "'Swift'" | head -1 | sed 's/.*source:/source:/' | cut -c1-150)"
echo "   errors: $(grep -a 'error:' /tmp/pkgprobe2.log | head -2 | tr '\n' ' ' | cut -c1-200)"
echo "   peak: $(grep -a 'peak memory footprint' /tmp/pkgprobe2.log | tail -1)"
echo "PKGPROBE_DONE"
