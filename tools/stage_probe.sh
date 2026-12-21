#!/bin/bash
# swift-log's Sources/Logging/Logger.swift alone segfaults the compiler (rc=139) while the other files only error.
# No backtrace is available on this runner, so this walks the compiler's stages on that one file: whichever stage
# first returns 139 is where it dies.
# usage: stage_probe.sh <run holding sdk26.zip> <run holding swfront-mac>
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
F=$W/swift-log/Sources/Logging/Logger.swift
mkdir -p "$W/mods"
echo "== file: $(wc -l < "$F") lines"
for stage in -typecheck -emit-silgen -emit-sil -emit-ir; do
  cache="$W/cache$stage"; rm -rf "$cache"; mkdir -p "$cache"
  ( cd "$W" && perl -e 'alarm 240; exec @ARGV' "$FRONT" "$stage" -parse-as-library -target arm64-apple-ios15.0 \
      -sdk iPhoneOS.sdk -resource-dir swiftres -module-name Logging -swift-version 5 -enable-objc-interop \
      -runtime-compatibility-version none -disable-autolinking-runtime-compatibility-dynamic-replacements \
      -disable-autolinking-runtime-compatibility-concurrency -package-name swift_log \
      -module-load-mode prefer-serialized -module-cache-path "$cache" -I mods -I iPhoneOS.sdk/binmods \
      -Xcc -fmodules-cache-path="$cache" -Xcc -isysroot -Xcc iPhoneOS.sdk -Xcc -resource-dir -Xcc swiftres/clang \
      -o /tmp/stage$stage.out "$F" ) > "/tmp/stage$stage.log" 2>&1
  echo "   $stage rc=$? $(grep -a 'error:' /tmp/stage$stage.log | head -1 | cut -c1-160)"
done
echo "== the same file without the autolinking flags"
cache="$W/cache-noauto"; rm -rf "$cache"; mkdir -p "$cache"
( cd "$W" && perl -e 'alarm 240; exec @ARGV' "$FRONT" -typecheck -parse-as-library -target arm64-apple-ios15.0 \
    -sdk iPhoneOS.sdk -resource-dir swiftres -module-name Logging -swift-version 5 -enable-objc-interop \
    -package-name swift_log -module-load-mode prefer-serialized -module-cache-path "$cache" \
    -I mods -I iPhoneOS.sdk/binmods -Xcc -fmodules-cache-path="$cache" -Xcc -isysroot -Xcc iPhoneOS.sdk \
    -Xcc -resource-dir -Xcc swiftres/clang "$F" ) > /tmp/stage-noauto.log 2>&1
echo "   typecheck without autolink flags rc=$?"
echo "STAGE_DONE"
