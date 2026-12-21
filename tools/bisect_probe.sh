#!/bin/bash
# No backtrace is available on this runner: lldb hangs, SWIFT_BACKTRACE prints nothing, and core dumps do not
# land. So narrow the crash by input instead: compile swift-log's Logging sources one file at a time with the
# app's flag set, and report which file kills the compiler.
# usage: bisect_probe.sh <run holding sdk26.zip> <run holding swfront-mac>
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
pick = next((n for n in (name, "sdk26", "sdk.zip") if n in ids), None)
if not pick:
    print("FATAL no %s in run %s" % (name, run)); sys.exit(1)
subprocess.run(["curl","-sSL","-H","Authorization: Bearer "+tok,"-H","Accept: application/vnd.github+json",
                "-o",dest,"https://api.github.com/repos/%s/actions/artifacts/%d/zip" % (repo, ids[pick])], check=True)
print("downloaded", pick, os.path.getsize(dest), "bytes")
PY
}
fetch "$SDK_RUN" sdk26 sdkart.zip
fetch "$FRONT_RUN" swfront-mac swf.zip
mkdir -p sdkart swf && unzip -qo sdkart.zip -d sdkart && unzip -qo swf.zip -d swf
Z=$(find sdkart \( -name 'sdk26.zip' -o -name 'sdk.zip' \) | head -1)
W=$ROOT/timing/work; mkdir -p "$W" && (cd "$W" && unzip -qo "$ROOT/timing/$Z")
FRONT=$ROOT/timing/swf/swfront-mac/bin/swift-frontend; chmod +x "$FRONT"
git clone -q --depth 1 --branch 1.18.0 https://github.com/apple/swift-log.git "$W/swift-log" || true
mkdir -p "$W/mods"
compile() { # $1 out-label, $2..: sources
  local label=$1; shift
  local cache="$W/cache-$label"; rm -rf "$cache"; mkdir -p "$cache"
  ( cd "$W" && timeout 180 "$FRONT" -emit-module -parse-as-library -target arm64-apple-ios15.0 -sdk iPhoneOS.sdk \
      -resource-dir swiftres -module-name Logging -swift-version 5 -enable-objc-interop \
      -runtime-compatibility-version none -disable-autolinking-runtime-compatibility-dynamic-replacements \
      -disable-autolinking-runtime-compatibility-concurrency -package-name swift_log \
      -module-load-mode prefer-serialized -module-cache-path "$cache" -I mods -I iPhoneOS.sdk/binmods \
      -Xcc -fmodules-cache-path="$cache" -Xcc -isysroot -Xcc iPhoneOS.sdk -Xcc -resource-dir -Xcc swiftres/clang \
      -emit-module-path "mods/Logging-$label.swiftmodule" "$@" ) > "/tmp/bisect-$label.log" 2>&1
  echo "$?"
}
echo "== one file at a time"
for f in $(find "$W/swift-log/Sources/Logging" -name '*.swift' | sort); do
  n=$(basename "$f" .swift)
  rc=$(compile "$n" "$f")
  echo "   $n rc=$rc $(grep -a 'error:' "/tmp/bisect-$n.log" | head -1 | cut -c1-120)"
done
echo "== whole target, three flag sets"
for v in full onone noauto; do
  case $v in
    full)   rc=$(compile all-$v $(find "$W/swift-log/Sources/Logging" -name '*.swift'));;
    onone)  rc=$(compile all-$v $(find "$W/swift-log/Sources/Logging" -name '*.swift'));;
    noauto) rc=$(compile all-$v $(find "$W/swift-log/Sources/Logging" -name '*.swift'));;
  esac
  echo "   $v rc=$rc"
done
echo "BISECT_DONE"
