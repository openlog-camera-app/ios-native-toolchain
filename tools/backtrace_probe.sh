#!/bin/bash
# The swift-log module compile segfaults our frontend in seconds against the 26.2 subset (rc=139, 118 MB peak).
# Core dumps do not land on this runner, so this runs the compile under lldb and prints the stop reason and the
# backtrace, for the app's flag set and for three variants that separate a compiler bug from a flag interaction.
#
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
SRCS=$(find "$W/swift-log/Sources/Logging" -name '*.swift' | tr '\n' ' ')
echo "== frontend: $("$FRONT" -version | head -1); sources: $(echo "$SRCS" | wc -w | tr -d ' ') file(s)"
echo "== lldb: $(command -v lldb || echo '<none>')"

try_swiftbt() { # one variant, with Swift's own crash handler instead of lldb
  local label=swiftbt
  local cache="$W/cache-$label"; rm -rf "$cache"; mkdir -p "$cache"
  echo "===== $label (SWIFT_BACKTRACE=enable=yes)"
  ( cd "$W" && env SWIFT_BACKTRACE=enable=yes,threads=all "$FRONT" -emit-module -parse-as-library \
      -target arm64-apple-ios15.0 -sdk iPhoneOS.sdk -resource-dir swiftres -module-name Logging -swift-version 5 \
      -enable-objc-interop -runtime-compatibility-version none \
      -disable-autolinking-runtime-compatibility-dynamic-replacements \
      -disable-autolinking-runtime-compatibility-concurrency -package-name swift_log \
      -module-load-mode prefer-serialized -module-cache-path "$cache" -I mods -I iPhoneOS.sdk/binmods \
      -Xcc -fmodules-cache-path="$cache" -Xcc -isysroot -Xcc iPhoneOS.sdk -Xcc -resource-dir -Xcc swiftres/clang \
      -emit-module-path mods/Logging-swiftbt.swiftmodule $SRCS ) > /tmp/bt-swiftbt.log 2>&1
  echo "   exit=$?"
  grep -aE "Thread [0-9]+ .crashed|frame #[0-9]+|Program crashed|SIGSEGV|Fatal error" /tmp/bt-swiftbt.log | head -24 | sed 's/^/   /'
  echo "   -- raw tail:"; tail -6 /tmp/bt-swiftbt.log | sed 's/^/   /'
}

try_swiftbt
try() { # $1 label, rest: extra flags
  local label=$1; shift
  local cache="$W/cache-$label"; rm -rf "$cache"; mkdir -p "$cache"
  echo "===== $label"
  ( cd "$W" && perl -e 'alarm 180; exec @ARGV' lldb --batch -o run -o 'bt 18' -o quit -- "$FRONT" -emit-module -parse-as-library \
      -target arm64-apple-ios15.0 -sdk iPhoneOS.sdk -resource-dir swiftres -module-name Logging -swift-version 5 \
      -enable-objc-interop -module-load-mode prefer-serialized -module-cache-path "$cache" \
      -I mods -I iPhoneOS.sdk/binmods -Xcc -fmodules-cache-path="$cache" -Xcc -isysroot -Xcc iPhoneOS.sdk \
      -Xcc -resource-dir -Xcc swiftres/clang -emit-module-path mods/Logging-$label.swiftmodule \
      "$@" $SRCS ) > "/tmp/bt-$label.log" 2>&1
  echo "   exit=$?"
  grep -aE "stop reason|EXC_BAD|SIGSEGV|frame #|error: " "/tmp/bt-$label.log" | head -14 | sed 's/^/   /'
  grep -ac "frame #" "/tmp/bt-$label.log" | sed 's/^/   frames: /'
}

try appflags -runtime-compatibility-version none \
    -disable-autolinking-runtime-compatibility-dynamic-replacements \
    -disable-autolinking-runtime-compatibility-concurrency -package-name swift_log
echo "BACKTRACE_DONE"
