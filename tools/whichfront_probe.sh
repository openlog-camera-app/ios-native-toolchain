#!/bin/bash
# The one-line files are fine, so the crash needs something in swift-log's Logger.swift. The next question is
# whose compiler crashes: ours (swfront-mac, built from the swift-6.2.4-RELEASE tag) or Apple's 6.2.4 as well.
# Same file, same subset, same flags, two frontends.
# usage: whichfront_probe.sh <run holding sdk26.zip> <run holding swfront-mac>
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
OURS=$ROOT/timing/swf/swfront-mac/bin/swift-frontend; chmod +x "$OURS"
APPLE=/Applications/Xcode_26.3.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/swift-frontend
git clone -q --depth 1 --branch 1.18.0 https://github.com/swift-server/swift-log.git "$W/swift-log" 2>/dev/null || \
  git clone -q --depth 1 --branch 1.18.0 https://github.com/apple/swift-log.git "$W/swift-log"
F=$W/swift-log/Sources/Logging/Logger.swift
echo "== ours:   $("$OURS" -version | head -1)"
echo "== apple:  $("$APPLE" -version 2>/dev/null | head -1)"
mkdir -p "$W/mods"
for pair in "ours:$OURS" "apple:$APPLE"; do
  label=${pair%%:*}; bin=${pair#*:}
  cache="$W/c-$label"; rm -rf "$cache"; mkdir -p "$cache"
  ( cd "$W" && perl -e 'alarm 240; exec @ARGV' "$bin" -typecheck -parse-as-library -target arm64-apple-ios15.0 \
      -sdk iPhoneOS.sdk -resource-dir swiftres -module-name Logging -swift-version 5 -enable-objc-interop \
      -module-load-mode prefer-serialized -module-cache-path "$cache" -I mods -I iPhoneOS.sdk/binmods \
      -Xcc -fmodules-cache-path="$cache" -Xcc -isysroot -Xcc iPhoneOS.sdk -Xcc -resource-dir -Xcc swiftres/clang \
      "$F" ) > "/tmp/wf-$label.log" 2>&1
  echo "   $label rc=$? errors=$(grep -ac 'error:' "/tmp/wf-$label.log") first=$(grep -a 'error:' /tmp/wf-$label.log | head -1 | cut -c1-110)"
done
echo "== the whole target, both frontends"
for pair in "ours:$OURS" "apple:$APPLE"; do
  label=${pair%%:*}; bin=${pair#*:}
  cache="$W/ca-$label"; rm -rf "$cache"; mkdir -p "$cache"
  ( cd "$W" && perl -e 'alarm 300; exec @ARGV' "$bin" -emit-module -parse-as-library -target arm64-apple-ios15.0 \
      -sdk iPhoneOS.sdk -resource-dir swiftres -module-name Logging -swift-version 5 -enable-objc-interop \
      -package-name swift_log -module-load-mode prefer-serialized -module-cache-path "$cache" \
      -I mods -I iPhoneOS.sdk/binmods -Xcc -fmodules-cache-path="$cache" -Xcc -isysroot -Xcc iPhoneOS.sdk \
      -Xcc -resource-dir -Xcc swiftres/clang -emit-module-path "mods/L-$label.swiftmodule" \
      $(find "$W/swift-log/Sources/Logging" -name '*.swift') ) > "/tmp/wa-$label.log" 2>&1
  echo "   $label rc=$? first=$(grep -a 'error:' /tmp/wa-$label.log | head -1 | cut -c1-140)"
done
echo "WHICHFRONT_DONE"
