#!/bin/bash
# The compiler segfaults (rc=139) at -typecheck on a single swift-log file that also has a type error, and it does
# so with and without the app's autolinking flags. That points at the diagnostics path rather than at code
# generation. This compiles tiny files that are only wrong, and one that is right, to find the smallest crash.
# usage: minimal_probe.sh <run holding sdk26.zip> <run holding swfront-mac> [run holding the old sdk.zip]
set -uo pipefail
SDK_RUN=${1:?}; FRONT_RUN=${2:?}; OLD_RUN=${3:-}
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
FRONT=$ROOT/timing/swf/swfront-mac/bin/swift-frontend; chmod +x "$FRONT"
echo "== frontend: $("$FRONT" -version | head -1)"

run_cases() { # $1 label, $2 zip
  local label=$1 z=$2
  local W=$ROOT/timing/w-$label; rm -rf "$W"; mkdir -p "$W" && (cd "$W" && unzip -qo "$z")
  echo "===== subset $label"
  for case in ok missing-type missing-member; do
    case $case in
      ok) printf 'public func f() -> Int { 42 }\n' > "$W/t.swift";;
      missing-type) printf 'public func f(_ a: NoSuchType) -> Int { 1 }\n' > "$W/t.swift";;
      missing-member) printf 'import Foundation\npublic func f() -> Int { return NoSuchThing.value }\n' > "$W/t.swift";;
    esac
    cache="$W/c-$case"; rm -rf "$cache"; mkdir -p "$cache"
    ( cd "$W" && perl -e 'alarm 120; exec @ARGV' "$FRONT" -typecheck -target arm64-apple-ios15.0 -sdk iPhoneOS.sdk \
        -resource-dir swiftres -module-name T -swift-version 5 -enable-objc-interop \
        -module-load-mode prefer-serialized -module-cache-path "$cache" -I iPhoneOS.sdk/binmods \
        -Xcc -fmodules-cache-path="$cache" -Xcc -isysroot -Xcc iPhoneOS.sdk -Xcc -resource-dir -Xcc swiftres/clang \
        t.swift ) > "/tmp/min-$label-$case.log" 2>&1
    echo "   $case rc=$? $(grep -a 'error:' /tmp/min-$label-$case.log | head -1 | cut -c1-110)"
  done
}
run_cases new "$ROOT/timing/$(find sdkart \( -name 'sdk26.zip' -o -name 'sdk.zip' \) | head -1 | sed 's|.*/sdkart/||' | sed 's|^|sdkart/|')"
if [ -n "${OLD_RUN:-}" ]; then
  fetch "$OLD_RUN" sdk.zip oldart.zip
  mkdir -p oldart && unzip -qo oldart.zip -d oldart
  OZ=$(find oldart \( -name 'sdk.zip' -o -name 'sdk26.zip' \) | head -1)
  [ -n "$OZ" ] && run_cases old "$ROOT/timing/$OZ"
fi
echo "MINIMAL_DONE"
