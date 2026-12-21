#!/bin/bash
# Hypothesis: the segfault is a stack overflow, not a memory shortage (118 MB RSS) and not a code bug that Apple's
# 6.2.4 would also have (it compiles the same target fine). The app calls the frontend on a thread it controls, and
# a thread stack is far smaller than a shell's. This runs the crashing compile at several stack sizes.
# usage: stack_probe.sh <run holding sdk26.zip> <run holding swfront-mac>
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
if not pick: print("FATAL no %s in run %s" % (name, run)); sys.exit(1)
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
echo "== default stack limit: $(ulimit -s) KB"
for kb in 512 1024 8192 65536 unlimited; do
  cache="$W/c-$kb"; rm -rf "$cache"; mkdir -p "$cache"
  ( ulimit -s $kb 2>/dev/null || { echo "   stack=$kb KB not settable"; exit 0; }
    cd "$W" && perl -e 'alarm 300; exec @ARGV' "$FRONT" -emit-module -parse-as-library -target arm64-apple-ios15.0 \
      -sdk iPhoneOS.sdk -resource-dir swiftres -module-name Logging -swift-version 5 -enable-objc-interop \
      -package-name swift_log -module-load-mode prefer-serialized -module-cache-path "$cache" \
      -I mods -I iPhoneOS.sdk/binmods -Xcc -fmodules-cache-path="$cache" -Xcc -isysroot -Xcc iPhoneOS.sdk \
      -Xcc -resource-dir -Xcc swiftres/clang -emit-module-path "mods/L-$kb.swiftmodule" \
      $(find "$W/swift-log/Sources/Logging" -name '*.swift') ) > "/tmp/stack-$kb.log" 2>&1
  echo "   stack=$kb KB rc=$? $(grep -a 'error:' /tmp/stack-$kb.log | head -1 | cut -c1-110)"
done
echo "STACK_DONE"
