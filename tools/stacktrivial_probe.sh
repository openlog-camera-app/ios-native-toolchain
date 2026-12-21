#!/bin/bash
# Does the 64 MB appetite come from swift-log's code or from loading the stdlib/Foundation modules at all?
# Same stack ladder, one trivial file that imports Foundation and does nothing else.
# usage: stacktrivial_probe.sh <run holding sdk26.zip> <run holding swfront-mac>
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
printf 'import Foundation\npublic func f() -> Int { 42 }\n' > "$W/trivial.swift"
echo "== stack ladder, trivial Foundation file, then swift-log's Logging target, same flags"
for kb in 1024 8192 16384 32768 65536; do
  for case in trivial logging; do
    cache="$W/c-$kb-$case"; rm -rf "$cache"; mkdir -p "$cache"
    if [ "$case" = trivial ]; then SRCS="$W/trivial.swift"; else SRCS=$(find "$W/swift-log/Sources/Logging" -name '*.swift' | tr '\n' ' '); fi
    ( ulimit -s $kb 2>/dev/null
      cd "$W" && perl -e 'alarm 300; exec @ARGV' "$FRONT" -emit-module -parse-as-library -target arm64-apple-ios15.0 \
        -sdk iPhoneOS.sdk -resource-dir swiftres -module-name M -swift-version 5 -enable-objc-interop \
        -package-name pkg -module-load-mode prefer-serialized -module-cache-path "$cache" \
        -I mods -I iPhoneOS.sdk/binmods -Xcc -fmodules-cache-path="$cache" -Xcc -isysroot -Xcc iPhoneOS.sdk \
        -Xcc -resource-dir -Xcc swiftres/clang -emit-module-path "mods/M-$kb-$case.swiftmodule" $SRCS ) > "/tmp/st2-$kb-$case.log" 2>&1
    echo "   stack=${kb}KB $case rc=$?"
  done
done
echo "STACKTRIVIAL_DONE"
