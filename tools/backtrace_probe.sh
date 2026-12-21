#!/bin/bash
# The swift-log module compile segfaults our frontend in seconds against the 26.2 subset (rc=139, 118 MB peak).
# A bare rc=139 says nothing about where. This runs the same compile with core dumps enabled and prints the
# backtrace, so the next step is a frame and not a guess.
# usage: backtrace_probe.sh <run holding sdk26.zip> <run holding swfront-mac>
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
    print("FATAL no %s in run %s (have: %s)" % (name, run, ", ".join(ids) or "none")); sys.exit(1)
subprocess.run(["curl","-sSL","-H","Authorization: Bearer "+tok,"-H","Accept: application/vnd.github+json",
                "-o",dest,"https://api.github.com/repos/%s/actions/artifacts/%d/zip" % (repo, ids[pick])], check=True)
print("downloaded", pick, os.path.getsize(dest), "bytes")
PY
}
fetch "$SDK_RUN" sdk26 sdkart.zip
fetch "$FRONT_RUN" swfront-mac swf.zip
mkdir -p sdkart swf && unzip -qo sdkart.zip -d sdkart && unzip -qo swf.zip -d swf
Z=$(find sdkart \( -name 'sdk26.zip' -o -name 'sdk.zip' \) | head -1); [ -n "$Z" ] || { echo "FATAL no subset zip"; exit 1; }
W=$ROOT/timing/work; mkdir -p "$W" && (cd "$W" && unzip -qo "$ROOT/timing/$Z")
FRONT=$ROOT/timing/swf/swfront-mac/bin/swift-frontend; chmod +x "$FRONT"
git clone -q --depth 1 --branch 1.18.0 https://github.com/apple/swift-log.git "$W/swift-log" || true
mkdir -p "$W/mods" "$W/cache" "$W/cores"
SRCS=$(find "$W/swift-log/Sources/Logging" -name '*.swift' | tr '\n' ' ')
echo "== sources: $(echo "$SRCS" | wc -w | tr -d ' ') file(s); frontend $("$FRONT" -version | head -1)"
ulimit -c unlimited || echo "== could not raise the core limit"
echo "== core pattern: $(sysctl -n kern.corefile 2>/dev/null || echo '?')"
( cd "$W" && ulimit -c unlimited && "$FRONT" -emit-module -parse-as-library -target arm64-apple-ios15.0 \
    -sdk iPhoneOS.sdk -resource-dir swiftres -module-name Logging -swift-version 5 -enable-objc-interop \
    -runtime-compatibility-version none -disable-autolinking-runtime-compatibility-dynamic-replacements \
    -disable-autolinking-runtime-compatibility-concurrency -module-load-mode prefer-serialized \
    -package-name swift_log -module-cache-path cache -I mods -I iPhoneOS.sdk/binmods \
    -Xcc -fmodules-cache-path=cache -Xcc -isysroot -Xcc iPhoneOS.sdk -Xcc -resource-dir -Xcc swiftres/clang \
    -emit-module-path mods/Logging.swiftmodule -Rmodule-loading $SRCS ) > /tmp/bt.log 2>&1
echo "== rc=$?"
echo "== cores found:"; find / -maxdepth 3 -name 'core.*' -newermt '-10 minutes' 2>/dev/null | head -5; ls -l "$W/cores" 2>/dev/null | head -3
CORE=$(find /cores /tmp "$W" -maxdepth 2 -name 'core*' -newermt '-10 minutes' 2>/dev/null | head -1)
if [ -n "${CORE:-}" ]; then
  echo "== backtrace from $CORE"
  lldb -c "$CORE" --batch -o 'bt 25' -o quit 2>&1 | grep -vE "^\s*$" | head -40
else
  echo "== no core written; trying lldb directly on a rerun"
  ( cd "$W" && lldb --batch -o 'run' -o 'bt 25' -o quit -- "$FRONT" -emit-module -parse-as-library \
      -target arm64-apple-ios15.0 -sdk iPhoneOS.sdk -resource-dir swiftres -module-name Logging -swift-version 5 \
      -enable-objc-interop -runtime-compatibility-version none -module-load-mode prefer-serialized \
      -package-name swift_log -module-cache-path cache -I mods -I iPhoneOS.sdk/binmods \
      -emit-module-path mods/Logging.swiftmodule $SRCS ) 2>&1 | grep -E "frame #|stop reason|SIGSEGV|EXC_BAD" | head -30
fi
echo "BACKTRACE_DONE"
